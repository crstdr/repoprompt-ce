import Foundation
import RepoPromptInstrumentation

/// Owns follow-up producers and recovery, not a second run lifecycle. Each admitted producer
/// retains its request's startup composition until settlement; presentation is not its task owner.
@MainActor
final class AgentSessionRunContinuationRuntime {
    struct Launch {
        let start: @MainActor (AgentTabSession, AgentTabSession.PendingInstruction, AgentRunStartOutcomeRecorder) async -> Void
    }

    private weak var scope: AgentSessionRuntimeStore.Scope?
    private var pendingStarts: [ObjectIdentifier: [UUID: Task<Void, Never>]] = [:]
    var hasPendingStarts: Bool {
        !pendingStarts.isEmpty
    }

    func hasPendingStarts(for session: AgentTabSession) -> Bool {
        pendingStarts[ObjectIdentifier(session)]?.isEmpty == false
    }

    #if DEBUG
        var test_beforeScheduledACPFollowUpStart: (@MainActor () async -> Void)?
        var test_didFinishScheduledACPFollowUpStart: (@MainActor () -> Void)?
    #endif

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    func makeRunHooks(prepareLaunch: @escaping () -> Launch?) -> AgentModeRunService.RunContinuationHooks {
        makeRunHooks(prepareSessionLaunch: { _ in prepareLaunch() })
    }

    /// Capture the originating command before enqueueing a producer, not after its suspension.
    func makeRunHooks(prepareSessionLaunch: @escaping (AgentTabSession) -> Launch?) -> AgentModeRunService.RunContinuationHooks {
        .init(
            startFollowUpRun: { [self] session, instruction in
                if session.selectedAgent.acpProviderID != nil {
                    scheduleTypedACPFollowUp(session: session, instruction: instruction, launch: prepareSessionLaunch(session))
                } else {
                    let instruction = instruction.retainingStopFence(instruction.stopFence ?? AgentRunStartStopFence(session: session))
                    guard let owner = scope else { return }
                    let launch = prepareSessionLaunch(session)
                    enqueue(owner: owner, session: session) { [self] in
                        await performFollowUp(session: session, instruction: instruction, launch: launch)
                    }
                }
            },
            startTypedACPFollowUpRun: { [self] session, instruction in
                scheduleTypedACPFollowUp(session: session, instruction: instruction, launch: prepareSessionLaunch(session))
            },
            signalMCPInstructionDelivered: { [self] session in
                await scope?.mcp.signalMCPInstructionDelivered(for: session)
            }
        )
    }

    /// Cancelled waiters still join the originating producers. Task cancellation is not a drain receipt.
    func drainPendingStarts(for session: AgentTabSession? = nil) async {
        guard let owner = scope else { return }
        defer { withExtendedLifetime(owner) {} }
        let identity = session.map(ObjectIdentifier.init)
        while true {
            let task = if let identity {
                pendingStarts[identity]?.values.first
            } else {
                pendingStarts.values.first?.values.first
            }
            guard let task else { return }
            await task.value
        }
    }

    @discardableResult
    func trackProducer(
        for session: AgentTabSession,
        operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        guard let owner = scope else { return nil }
        return enqueue(owner: owner, session: session, operation: operation)
    }

    @discardableResult
    private func enqueue(owner: AgentSessionRuntimeStore.Scope, session: AgentTabSession, operation: @escaping () async -> Void) -> Task<Void, Never> {
        let identity = ObjectIdentifier(session)
        let id = UUID()
        let task = Task { [self, owner] in
            defer {
                pendingStarts[identity]?.removeValue(forKey: id)
                if pendingStarts[identity]?.isEmpty == true { pendingStarts.removeValue(forKey: identity) }
                owner.noteSettlementChanged()
                withExtendedLifetime(owner) {}
            }
            await operation()
        }
        pendingStarts[identity, default: [:]][id] = task
        return task
    }

    func scheduleTypedACPFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        capturedStopFence: AgentRunStartStopFence? = nil,
        launch: Launch?
    ) {
        guard let owner = scope else { return }
        let stopFence = capturedStopFence ?? instruction.stopFence ?? AgentRunStartStopFence(session: session)
        let restorationBinding = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
        if case let .deferredLocalComposer(turn) = instruction.payload {
            session.registerContinuationOwnedQueuedTurn(id: instruction.id, turn: turn)
        }
        guard owner.sessions[session.tabID] === session, !owner.hasReleasedWriterClaims,
              !owner.isRetiring, stopFence.permitsStart(of: session)
        else {
            session.releaseContinuationOwnedQueuedTurn(id: instruction.id)
            if owner.sessions[session.tabID] === session,
               stopFence.binding == session.persistentSessionBindingIdentity
            {
                owner.queuedComposer.restoreQueuedInstructionsFIFO(
                    [instruction],
                    to: session,
                    expectedBinding: restorationBinding,
                    message: "Restored local ACP follow-up after cancelled start"
                )
            }
            return
        }
        session.mcpFollowUpRunPending = true
        if var scheduled = session.scheduledACPFollowUp {
            // The first producer owns composition for the whole batch. Appended instructions
            // retain their individual Stop fences, not a second launcher or task owner.
            scheduled.queuedInstructions.append(.init(instruction: instruction, stopFence: stopFence))
            session.scheduledACPFollowUp = scheduled
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
            return
        }
        let scheduled = AgentTabSession.ScheduledACPFollowUp(id: UUID(), instruction: instruction, stopFence: stopFence)
        session.scheduledACPFollowUp = scheduled
        enqueue(owner: owner, session: session) { [self] in
            #if DEBUG
                defer { test_didFinishScheduledACPFollowUpStart?() }
                await test_beforeScheduledACPFollowUpStart?()
            #endif
            guard session.scheduledACPFollowUp?.id == scheduled.id else {
                session.releaseContinuationOwnedQueuedTurn(id: scheduled.instruction.id)
                return
            }
            let outcome = AgentRunStartOutcomeRecorder()
            var headSkippedAsRevoked = false
            if owner.sessions[session.tabID] === session, !owner.isRetiring,
               !owner.hasReleasedWriterClaims, stopFence.permitsStart(of: session)
            {
                if let launchInstruction = recomposeACPManagedFollowUpIfNeeded(
                    instruction, session: session, owner: owner
                ) {
                    outcome.dispatchObservation = owner.turnTiming.materializedDispatchObservation(
                        for: session, userItemIDs: launchInstruction.materializedUserItemIDs
                    )
                    if let managedContext = launchInstruction.acpManagedContext {
                        outcome.acpInitialProvenance = managedContext.segments.map { segment in
                            AgentACPSteeringAttemptLedger.ReplayableUserIntent(
                                sourceID: segment.sourceID,
                                providerText: segment.providerText,
                                managed: segment.managed,
                                runtimeInputAdmission: segment.runtimeInputAdmission
                            )
                        }
                    }
                    await launch?.start(session, launchInstruction.retainingStopFence(stopFence), outcome)
                } else if instruction.acpManagedContext != nil {
                    headSkippedAsRevoked = true
                }
            }
            guard let settled = session.scheduledACPFollowUp, settled.id == scheduled.id else {
                session.releaseContinuationOwnedQueuedTurn(id: scheduled.instruction.id)
                return
            }
            session.scheduledACPFollowUp = nil
            session.releaseContinuationOwnedQueuedTurn(id: settled.instruction.id)
            if outcome.outcome.didStart || headSkippedAsRevoked {
                let eligible = settled.queuedInstructions.filter { $0.stopFence.permitsStart(of: session) }
                let cancelledEntries = settled.queuedInstructions
                    .filter { !$0.stopFence.permitsStart(of: session) }
                    .filter { $0.stopFence.binding == session.persistentSessionBindingIdentity }
                for item in cancelledEntries {
                    session.releaseContinuationOwnedQueuedTurn(id: item.instruction.id)
                }
                if owner.sessions[session.tabID] === session, !cancelledEntries.isEmpty {
                    owner.queuedComposer.restoreQueuedInstructionsFIFO(
                        cancelledEntries.map(\.instruction),
                        to: session,
                        expectedBinding: restorationBinding,
                        message: "Restored local ACP follow-up after cancelled start"
                    )
                }
                if session.runState.isActive {
                    for item in eligible {
                        session.releaseContinuationOwnedQueuedTurn(id: item.instruction.id)
                    }
                    session.pendingInstructions.append(contentsOf: eligible.map { $0.instruction.retainingStopFence($0.stopFence) })
                } else {
                    for next in eligible {
                        scheduleTypedACPFollowUp(session: session, instruction: next.instruction, capturedStopFence: next.stopFence, launch: launch)
                    }
                    // When a revoked head had no sibling in `settled.queuedInstructions`, advance
                    // through canonical `session.pendingInstructions` so healthy FIFO successors
                    // are never stranded without an active run or continuation producer.
                    if headSkippedAsRevoked,
                       session.scheduledACPFollowUp == nil,
                       !session.runState.isActive,
                       owner.sessions[session.tabID] === session,
                       !owner.isRetiring,
                       !owner.hasReleasedWriterClaims
                    {
                        var cancelledCanonical: [AgentRunPendingInstruction] = []
                        while !session.pendingInstructions.isEmpty, session.scheduledACPFollowUp == nil {
                            let next = session.pendingInstructions.removeFirst()
                            if session.reservedPendingInstruction?.instructionID == next.id {
                                session.reservedPendingInstruction = nil
                            }
                            guard !session.isQueuedComposerWriteAttempted(id: next.id) else { continue }
                            let nextFence = next.stopFence ?? AgentRunStartStopFence(session: session)
                            if nextFence.permitsStart(of: session) {
                                scheduleTypedACPFollowUp(
                                    session: session,
                                    instruction: next,
                                    capturedStopFence: nextFence,
                                    launch: launch
                                )
                            } else {
                                if let managedContext = next.acpManagedContext {
                                    withdrawACPManagedFollowUpRows(managedContext, session: session, owner: owner)
                                }
                                if nextFence.binding == session.persistentSessionBindingIdentity {
                                    cancelledCanonical.append(next)
                                }
                            }
                        }
                        if !cancelledCanonical.isEmpty {
                            owner.queuedComposer.restoreQueuedInstructionsFIFO(
                                cancelledCanonical,
                                to: session,
                                expectedBinding: restorationBinding,
                                message: "Restored local ACP follow-up after cancelled start"
                            )
                        }
                    }
                }
            } else if owner.sessions[session.tabID] === session {
                var entriesToRestore: [AgentSessionQueuedComposerRuntime.RestorableEntry] = []
                if !session.isQueuedComposerWriteAttempted(id: settled.instruction.id) {
                    if outcome.deferredTurnHandledByLauncher {
                        if let headEntry = outcome.deferredTurnRestorationEntry,
                           settled.stopFence.binding == session.persistentSessionBindingIdentity
                        {
                            entriesToRestore.append(headEntry)
                        }
                    } else if settled.stopFence.binding == session.persistentSessionBindingIdentity,
                              let headEntry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(settled.instruction)
                    {
                        entriesToRestore.append(headEntry)
                    }
                }
                for item in settled.queuedInstructions {
                    session.releaseContinuationOwnedQueuedTurn(id: item.instruction.id)
                    if let managedContext = item.instruction.acpManagedContext {
                        withdrawACPManagedFollowUpRows(managedContext, session: session, owner: owner)
                    }
                    if !session.isQueuedComposerWriteAttempted(id: item.instruction.id),
                       item.stopFence.binding == session.persistentSessionBindingIdentity,
                       let entry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(item.instruction)
                    {
                        entriesToRestore.append(entry)
                    }
                }
                if let headManagedContext = settled.instruction.acpManagedContext {
                    withdrawACPManagedFollowUpRows(headManagedContext, session: session, owner: owner)
                }
                entriesToRestore.append(contentsOf: withdrawStrandedLocalPendingInstructions(from: session))
                if !entriesToRestore.isEmpty {
                    owner.queuedComposer.restoreQueuedTurnsFIFO(
                        entriesToRestore,
                        to: session,
                        expectedBinding: restorationBinding,
                        message: "Restored local ACP follow-up after failed start"
                    )
                }
            } else {
                for item in settled.queuedInstructions {
                    session.releaseContinuationOwnedQueuedTurn(id: item.instruction.id)
                }
            }
            if session.scheduledACPFollowUp == nil {
                session.mcpFollowUpRunPending = false
                owner.mcp.handleObservedMCPStateChange(for: session)
            }
        }
    }

    func startFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        launch: Launch?
    ) async {
        guard let owner = scope else { return }
        let instruction = instruction.retainingStopFence(instruction.stopFence ?? AgentRunStartStopFence(session: session))
        if case let .deferredLocalComposer(turn) = instruction.payload {
            session.registerContinuationOwnedQueuedTurn(id: instruction.id, turn: turn)
        }
        await enqueue(owner: owner, session: session) { [self] in
            await performFollowUp(session: session, instruction: instruction, launch: launch)
        }.value
    }

    private func performFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        launch: Launch?
    ) async {
        guard let owner = scope else { return }
        defer { withExtendedLifetime(owner) {} }
        let restorationBinding = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
        if case let .deferredLocalComposer(turn) = instruction.payload {
            session.registerContinuationOwnedQueuedTurn(id: instruction.id, turn: turn)
        }
        guard owner.sessions[session.tabID] === session, !owner.hasReleasedWriterClaims else {
            session.releaseContinuationOwnedQueuedTurn(id: instruction.id)
            if session.scheduledACPFollowUp == nil { session.mcpFollowUpRunPending = false }
            #if DEBUG
                session.perfRecorder.increment("run.followUp.dropped.staleSession", tabID: session.tabID)
                session.perfRecorder.event("run.followUp.dropped", tabID: session.tabID, fields: ["reason": "staleSession"])
            #endif
            owner.mcp.handleObservedMCPStateChange(for: session)
            return
        }
        let fence = instruction.stopFence ?? AgentRunStartStopFence(session: session)
        let outcome = AgentRunStartOutcomeRecorder()
        let admitted = !owner.isRetiring && fence.permitsStart(of: session) && launch != nil
        if admitted {
            outcome.dispatchObservation = owner.turnTiming.materializedDispatchObservation(for: session, userItemIDs: instruction.materializedUserItemIDs)
            await launch?.start(session, instruction.retainingStopFence(fence), outcome)
        }
        session.releaseContinuationOwnedQueuedTurn(id: instruction.id)
        if !admitted, owner.sessions[session.tabID] === session,
           session.scheduledACPFollowUp == nil,
           fence.binding == session.persistentSessionBindingIdentity
        {
            session.mcpFollowUpRunPending = false
            owner.mcp.handleObservedMCPStateChange(for: session)
        }
        let canRequeueForClaudeTerminalAnchor = !outcome.outcome.didStart
            && !session.isQueuedComposerWriteAttempted(id: instruction.id)
            && (!outcome.deferredTurnHandledByLauncher || outcome.deferredTurnRestorationEntry != nil)
        if canRequeueForClaudeTerminalAnchor,
           owner.sessions[session.tabID] === session, fence.permitsStart(of: session),
           session.selectedAgent.usesClaudeNativeRuntime,
           session.activeRunOwnership.map({ session.claudeTerminalAnchor?.0 == $0 }) == true
        {
            session.pendingInstructions.insert(instruction.retainingStopFence(fence), at: 0)
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
            return
        }
        if !outcome.outcome.didStart,
           owner.sessions[session.tabID] === session,
           restorationBinding.matches(session)
        {
            var entriesToRestore: [AgentSessionQueuedComposerRuntime.RestorableEntry] = []
            if !session.isQueuedComposerWriteAttempted(id: instruction.id) {
                if outcome.deferredTurnHandledByLauncher {
                    if let entry = outcome.deferredTurnRestorationEntry,
                       fence.binding == session.persistentSessionBindingIdentity
                    {
                        entriesToRestore.append(entry)
                    }
                } else if fence.binding == session.persistentSessionBindingIdentity,
                          let entry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(instruction)
                {
                    entriesToRestore.append(entry)
                }
            }
            entriesToRestore.append(contentsOf: withdrawStrandedLocalPendingInstructions(from: session))
            if !entriesToRestore.isEmpty {
                owner.queuedComposer.restoreQueuedTurnsFIFO(
                    entriesToRestore,
                    to: session,
                    expectedBinding: restorationBinding,
                    message: "Restored queued messages to draft after follow-up could not start."
                )
            }
        }
    }

    /// Withdraws unattempted, deferred local composer FIFO siblings stranded in `pendingInstructions`
    /// when a follow-up producer fails to start and no active run or reservation remains to drain
    /// them. Leaves materialized instructions (managed follow-ups and rejected steering fallbacks) untouched.
    private func withdrawStrandedLocalPendingInstructions(
        from session: AgentTabSession
    ) -> [AgentSessionQueuedComposerRuntime.RestorableEntry] {
        guard !session.runState.isActive,
              session.activeRunOwnership == nil,
              session.reservedPendingInstruction == nil,
              session.scheduledACPFollowUp == nil,
              !session.pendingInstructions.isEmpty
        else { return [] }
        var restored: [AgentSessionQueuedComposerRuntime.RestorableEntry] = []
        var kept: [AgentRunPendingInstruction] = []
        for item in session.pendingInstructions {
            guard item.isDeferredLocalComposer else {
                kept.append(item)
                continue
            }
            guard !session.isQueuedComposerWriteAttempted(id: item.id) else {
                continue
            }
            if item.stopFence == nil || item.stopFence?.binding == session.persistentSessionBindingIdentity,
               let entry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(item)
            {
                restored.append(entry)
            }
        }
        session.pendingInstructions = kept
        return restored
    }

    /// Revalidates each segment of a coalesced ACP managed rollover in FIFO order. Withdraws
    /// only revoked/invalid managed segments and recomposes surviving siblings so one invalid
    /// producer never discards still-authorized siblings.
    private func recomposeACPManagedFollowUpIfNeeded(
        _ instruction: AgentTabSession.PendingInstruction,
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) -> AgentTabSession.PendingInstruction? {
        guard let context = instruction.acpManagedContext else { return instruction }
        var surviving: [AgentRunPendingInstruction.ACPManagedFollowUpContext.Segment] = []
        var revokedManaged: [AgentTabSession.ACPSteeringManagedContext] = []

        for segment in context.segments {
            if let managed = segment.managed {
                let admissionOK = segment.runtimeInputAdmission?.isCurrent() != false
                if admissionOK, acpManagedSegmentIsCurrent(managed, session: session) {
                    surviving.append(segment)
                } else {
                    revokedManaged.append(managed)
                }
            } else {
                surviving.append(segment)
            }
        }

        if !revokedManaged.isEmpty {
            withdrawACPManagedEntries(revokedManaged, session: session, owner: owner)
        }
        guard !surviving.isEmpty else { return nil }
        if surviving.count == context.segments.count {
            return instruction
        }

        let steeringTexts = surviving
            .map(\.providerText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !steeringTexts.isEmpty else { return nil }

        let recomposedProviderText: String
        if context.cancelFirst, !context.interruptedProviderTexts.isEmpty || steeringTexts.count > 1 {
            let interruptedSection = context.interruptedProviderTexts.isEmpty ? "" : """
            <interrupted_user_messages>
            \(context.interruptedProviderTexts.enumerated().map { index, text in
                "<message index=\"\(index + 1)\">\n\(text)\n</message>"
            }.joined(separator: "\n"))
            </interrupted_user_messages>

            """
            let steeringSection = """
            <steering_messages>
            \(steeringTexts.enumerated().map { index, text in
                "<message index=\"\(index + 1)\">\n\(text)\n</message>"
            }.joined(separator: "\n"))
            </steering_messages>
            """
            recomposedProviderText = """
            \(interruptedSection)\(steeringSection)

            The active ACP prompt was cancelled so this steering could be delivered. Treat the interrupted user messages, if any, followed by the steering messages above as the latest user messages in chronological order.
            """
        } else {
            recomposedProviderText = steeringTexts.joined(separator: "\n\n")
        }

        let localDrafts = surviving
            .filter { $0.managed == nil }
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let survivingManagedContext: AgentRunPendingInstruction.ACPManagedFollowUpContext? =
            surviving.contains(where: { $0.managed != nil })
                ? .init(
                    segments: surviving,
                    interruptedProviderTexts: context.interruptedProviderTexts,
                    cancelFirst: context.cancelFirst
                )
                : nil

        return AgentRunPendingInstruction(
            id: surviving.count == 1 ? surviving[0].id : UUID(),
            providerText: recomposedProviderText,
            localDraftText: localDrafts.isEmpty ? nil : localDrafts.joined(separator: "\n"),
            stopFence: instruction.stopFence,
            skipsSlashExpansion: instruction.skipsSlashExpansion,
            materializedUserItemIDs: surviving.compactMap(\.optimisticUserItemID),
            acpManagedContext: survivingManagedContext
        )
    }

    private func acpManagedSegmentIsCurrent(
        _ managed: AgentTabSession.ACPSteeringManagedContext,
        session: AgentTabSession
    ) -> Bool {
        if let liveness = managed.liveness, !liveness().permitsDelivery {
            return false
        }
        let candidate = managed.endpoint
        return session.tabID == candidate.tabID
            && session.activeAgentSessionID == candidate.sessionID
            && session.persistentSessionBindingIdentity?.generation == candidate.persistentBindingGeneration
            && session.bindingTransitionGeneration == candidate.bindingTransitionGeneration
            && !session.bindingTransitionInProgress
            && session.items.contains {
                $0.id == managed.attributedItemID && $0.crossSessionAttribution == managed.attribution
            }
    }

    private func withdrawACPManagedFollowUpRows(
        _ context: AgentRunPendingInstruction.ACPManagedFollowUpContext?,
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        guard let context else { return }
        withdrawACPManagedEntries(context.managedEntries, session: session, owner: owner)
    }

    private func withdrawACPManagedEntries(
        _ entries: [AgentTabSession.ACPSteeringManagedContext],
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        var removedRow = false
        for managed in entries {
            let candidate = managed.endpoint
            if session.tabID == candidate.tabID,
               session.activeAgentSessionID == candidate.sessionID,
               session.persistentSessionBindingIdentity?.generation == candidate.persistentBindingGeneration,
               session.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
               let index = session.items.firstIndex(where: {
                   $0.id == managed.attributedItemID && $0.crossSessionAttribution == managed.attribution
               })
            {
                _ = session.removeItem(at: index)
                removedRow = true
            }
            managed.sink.resolve(.notAccepted(
                message: "The ACP steer was withdrawn before the provider accepted it."
            ))
        }
        if removedRow {
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
        }
    }
}
