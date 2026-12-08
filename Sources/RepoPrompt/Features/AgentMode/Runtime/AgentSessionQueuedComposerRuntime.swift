import Foundation
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Scope-owned authority for local-composer acceptance, deferred queued-turn materialization,
/// exact-row rollback, and lossless FIFO composer restoration.
@MainActor
final class AgentSessionQueuedComposerRuntime {
    struct BindingFence: Equatable {
        let persistentBinding: AgentPersistentSessionBindingIdentity?
        let transitionGeneration: UInt64

        @MainActor
        init(session: AgentTabSession) {
            persistentBinding = session.persistentSessionBindingIdentity
            transitionGeneration = session.bindingTransitionGeneration
        }

        @MainActor
        func matches(_ session: AgentTabSession) -> Bool {
            session.bindingTransitionGeneration == transitionGeneration
                && (persistentBinding == nil || session.persistentSessionBindingIdentity == persistentBinding)
        }
    }

    struct AcceptedTurn {
        let userItem: AgentChatItem
        let localComposerCandidate: UUID?
        let anchorRollback: AgentTurnUserAnchorRollbackState
        let abortedBeforeNotifications: Bool
        /// Rows already following a reclaimed sequence slot cannot constitute post-dispatch activity.
        let preexistingSuffixIDs: Set<UUID>

        init(
            userItem: AgentChatItem,
            localComposerCandidate: UUID?,
            anchorRollback: AgentTurnUserAnchorRollbackState,
            abortedBeforeNotifications: Bool = false,
            preexistingSuffixIDs: Set<UUID> = []
        ) {
            self.userItem = userItem
            self.localComposerCandidate = localComposerCandidate
            self.anchorRollback = anchorRollback
            self.abortedBeforeNotifications = abortedBeforeNotifications
            self.preexistingSuffixIDs = preexistingSuffixIDs
        }
    }

    struct RestorableEntry {
        let id: UUID?
        let rawDraftText: String
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let workflow: AgentWorkflowDefinition?
        let workflowMutationGeneration: UInt64?

        init(
            id: UUID? = nil,
            rawDraftText: String,
            taggedFileAttachments: [AgentTaggedFileAttachment] = [],
            workflow: AgentWorkflowDefinition? = nil,
            workflowMutationGeneration: UInt64? = nil
        ) {
            self.id = id
            self.rawDraftText = rawDraftText
            self.taggedFileAttachments = taggedFileAttachments
            self.workflow = workflow
            self.workflowMutationGeneration = workflowMutationGeneration
        }

        static func from(_ instruction: AgentRunPendingInstruction) -> RestorableEntry? {
            switch instruction.payload {
            case let .materialized(_, localDraftText, _):
                guard let draft = localDraftText, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return RestorableEntry(id: instruction.id, rawDraftText: draft)
            case let .deferredLocalComposer(turn):
                let draft = turn.repromptedText ?? turn.rawDraftText
                guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !turn.taggedFileAttachments.isEmpty
                    || turn.selectedWorkflow != nil
                else { return nil }
                return RestorableEntry(
                    id: instruction.id,
                    rawDraftText: draft,
                    taggedFileAttachments: turn.taggedFileAttachments,
                    workflow: turn.selectedWorkflow,
                    workflowMutationGeneration: turn.workflowMutationGeneration
                )
            }
        }
    }

    enum AcceptanceMode {
        /// Ordinary composer/managed submission where the caller already built `userItem` and audits.
        case ordinarySubmission(
            userItem: AgentChatItem,
            rawDraftText: String,
            hasSubstantiveUserText: Bool,
            isLocalComposerInput: Bool,
            managedTurn: AgentNoncomposerTurn?,
            codexAttemptID: UUID?,
            composerOrigin: AgentUserInputOrigin?,
            restorationSelectedWorkflow: AgentWorkflowDefinition?,
            canonicalPublication: AgentSessionComposerSubmitRuntime.PublicationCleanup?,
            canonicalHost: AgentSessionRuntimeHost?,
            routerAudit: AgentAutomationTurnAudit.Feature?,
            autoEffortAudit: AgentAutomationTurnAudit.Feature?,
            repromptAudit: AgentAutomationTurnAudit.Reprompt?,
            modelRouterSettingsStore: GlobalSettingsStore? = nil,
            cancelsPendingWake: Bool,
            dischargesRestartRecovery: Bool = true,
            preDispatchQueueID: UUID? = nil,
            onAfterAppendShouldAbort: ((_ publicationStillOwnsRow: Bool) -> Bool)? = nil
        )
        /// Materializing a deferred local-composer turn at turn-boundary continuation or Codex fallback dispatch.
        case deferredQueueMaterialization(
            turn: AgentQueuedComposerTurn,
            preDispatchQueueID: UUID? = nil,
            modelRouterSettingsStore: GlobalSettingsStore? = nil
        )
        /// Materializing a deferred local-composer turn at an explicit `wait_for_instruction` boundary.
        case instructionWaitDelivery(
            turn: AgentQueuedComposerTurn,
            modelRouterSettingsStore: GlobalSettingsStore? = nil
        )
    }

    /// Optional presentation-side hook to mirror tagged-file auto-selection in workspace context.
    var autoSelectTaggedFiles: (@MainActor (_ tabID: UUID, _ text: String, _ taggedFiles: [AgentTaggedFileAttachment]) -> Void)?
    var modelRouterSettingsStore: GlobalSettingsStore = .shared
    var workflowResolver: @MainActor (String) -> AgentWorkflowDefinition? = {
        AgentWorkflowStore.shared.resolveWorkflow($0)
    }

    private weak var scope: AgentSessionRuntimeStore.Scope?

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    func resolveWorkflow(id: String) -> AgentWorkflowDefinition? {
        workflowResolver(id)
    }

    /// Unified tagged-file deduplication across live FIFO restoration and restart hydration.
    /// Deduplicates by `relativePath` so duplicate references never accumulate.
    @discardableResult
    func mergeRestoredTaggedFiles(
        _ incoming: [AgentTaggedFileAttachment],
        into session: AgentTabSession,
        prepend: Bool
    ) -> [AgentTaggedFileAttachment] {
        guard !incoming.isEmpty else { return [] }
        var seenPaths = Set(session.pendingTaggedFileAttachments.map(\.relativePath))
        let restored = incoming.filter { seenPaths.insert($0.relativePath).inserted }
        guard !restored.isEmpty else { return [] }
        if prepend {
            session.pendingTaggedFileAttachments = restored + session.pendingTaggedFileAttachments
        } else {
            session.pendingTaggedFileAttachments.append(contentsOf: restored)
        }
        return restored
    }

    /// Durably retires a previously-persisted unsent queue recovery record BEFORE the physical
    /// provider write executes, so a crash after write can never resurrect an attempted message.
    /// Fast-paths in O(1) with zero disk I/O when `id` has never been persisted to disk and no
    /// save is currently in flight for the session.
    func retireQueuedComposerRecoveryBeforeWrite(
        id: UUID,
        session: AgentTabSession
    ) async -> Bool {
        guard let owner = scope, owner.sessions[session.tabID] === session else { return false }
        let binding = BindingFence(session: session)
        session.beginRetiringQueuedComposerRecoveryBeforeWrite(id: id)
        var succeeded = false
        defer {
            if !succeeded, !session.isQueuedComposerWriteAttempted(id: id) {
                session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: id)
            }
        }
        guard let sessionID = session.activeAgentSessionID else {
            succeeded = true
            return true
        }
        for _ in 0 ..< 3 {
            if owner.persistence.hasInFlightSave(sessionID: sessionID) {
                await owner.persistence.waitForInFlightSave(sessionID: sessionID)
                guard !Task.isCancelled,
                      owner.sessions[session.tabID] === session,
                      binding.matches(session)
                else {
                    return false
                }
            }
            guard session.persistedComposerQueueRecoveryIDsOnDisk.contains(id) else {
                succeeded = true
                return true
            }
            // An already-clean saved session (or an intervening save that just finished and
            // cleared `isDirty` while committing `id` to disk) must be marked dirty so the
            // retirement projection actually persists instead of returning `.notRequired`.
            session.isDirty = true
            let result = await owner.persistence.flushSaveResult(for: session.tabID)
            guard !Task.isCancelled,
                  owner.sessions[session.tabID] === session,
                  binding.matches(session)
            else {
                return false
            }
            if !session.persistedComposerQueueRecoveryIDsOnDisk.contains(id) {
                succeeded = true
                return true
            }
            if case .deferred = result, owner.persistence.hasInFlightSave(sessionID: sessionID) {
                continue
            }
            return false
        }
        return false
    }

    /// Shared scope-owned deferred continuation launch settlement used by both canonical and
    /// compatibility launch compositions: pre-flight gates, deferred `.user` materialization,
    /// pre-write durable retirement, dispatch observation, and exact pre-write rollback.
    func runDeferredLaunch(
        session: AgentTabSession,
        instruction: AgentRunPendingInstruction,
        turn: AgentQueuedComposerTurn,
        outcome: AgentRunStartOutcomeRecorder,
        preFlight: @MainActor () -> Bool = { true },
        start: @MainActor (_ options: AgentDirectRunStartOptions) async -> CodexAgentModeCoordinator.NativeSendOutcome?
    ) async {
        let restorationBinding = BindingFence(session: session)
        let stopFence = instruction.stopFence ?? AgentRunStartStopFence(session: session)
        guard preFlight(),
              stopFence.permitsStart(of: session),
              session.pendingHandoff.providerSwitchDelivery == nil
              || session.pendingHandoff.providerSwitchAcceptedID != nil
        else {
            outcome.deferredTurnHandledByLauncher = true
            outcome.deferredTurnRestorationEntry = RestorableEntry.from(instruction)
            outcome.recordStartFailure(message: "Queued message could not start on this session.")
            return
        }
        let accepted = acceptTurn(
            session: session,
            mode: .deferredQueueMaterialization(turn: turn, preDispatchQueueID: instruction.id),
            originalUserSequenceIndex: instruction.deferredProviderInput?.originalUserSequenceIndex
        )
        let dispatchObservation = AgentRunDispatchObservation(
            beforePhysicalWrite: { [weak self, weak session] in
                guard let self, let session else { return false }
                return await retireQueuedComposerRecoveryBeforeWrite(id: instruction.id, session: session)
            },
            onBeginAttempt: { [weak self, weak session] in
                guard let session else { return }
                session.markQueuedComposerWriteAttempted(id: instruction.id)
                session.isDirty = true
                self?.scope?.persistence.scheduleSave(for: session)
            },
            onConfirmNotAttempted: { [weak self, weak session] in
                guard let session else { return }
                session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: instruction.id)
                session.clearPreDispatchMaterializedUserItem(queueID: instruction.id)
                self?.scope?.persistence.scheduleSave(for: session)
            }
        )
        outcome.dispatchObservation = dispatchObservation
        let nativeOutcome = await start(
            .init(
                skipsSlashExpansion: instruction.skipsSlashExpansion,
                stopFence: stopFence,
                localComposerCandidate: accepted.localComposerCandidate,
                initialUserItemID: accepted.userItem.id,
                restorationDraftText: turn.repromptedText ?? turn.rawDraftText,
                defersCandidateSettlementToCaller: true
            )
        )
        let physicalDispatch: AgentRunDispatchObservation.Outcome
        if let nativeOutcome {
            switch nativeOutcome {
            case .sent, .queuedFallback:
                physicalDispatch = .dispatched
            case .preDispatchRejected, .failed, .stale, .cancelled:
                dispatchObservation.finish()
                physicalDispatch = await dispatchObservation.outcome()
            }
        } else if outcome.outcome.didStart {
            physicalDispatch = await dispatchObservation.outcome()
        } else {
            dispatchObservation.finish()
            physicalDispatch = await dispatchObservation.outcome()
        }
        outcome.deferredTurnHandledByLauncher = true
        switch physicalDispatch {
        case .dispatched, .queued:
            session.clearPreDispatchMaterializedUserItem(queueID: instruction.id)
            session.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
            outcome.deferredTurnRestorationEntry = nil
        case .notAttempted:
            session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: instruction.id)
            session.clearPreDispatchMaterializedUserItem(queueID: instruction.id)
            _ = rollbackExactMaterializedTurn(
                session: session,
                accepted: accepted,
                expectedBinding: restorationBinding
            )
            outcome.deferredTurnRestorationEntry = RestorableEntry.from(instruction)
            outcome.recordStartFailure(message: "Queued message was not dispatched to the provider.")
        case .unconfirmed:
            session.clearPreDispatchMaterializedUserItem(queueID: instruction.id)
            session.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
            outcome.deferredTurnRestorationEntry = nil
        }
    }

    /// The original queued snapshot remains owned until the source producer either writes or
    /// explicitly relinquishes it. A zero-write receipt alone is not a destination.
    func makePromotedDispatchObservation(id: UUID, session: AgentTabSession) -> AgentRunDispatchObservation {
        let binding = session.persistentSessionBindingIdentity
        return AgentRunDispatchObservation(
            beforePhysicalWrite: { [weak self, weak session] in
                guard let self, let session,
                      session.persistentSessionBindingIdentity == binding,
                      session.continuationOwnedQueuedTurns.contains(where: { $0.id == id }) else { return false }
                return await retireQueuedComposerRecoveryBeforeWrite(id: id, session: session)
            },
            onCancelPreparedPhysicalWrite: { [weak self, weak session] in
                guard let self, let session,
                      session.persistentSessionBindingIdentity == binding else { return }
                session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: id)
                session.isDirty = true
                scope?.persistence.scheduleSave(for: session)
            },
            onBeginAttempt: { [weak self, weak session] in
                guard let self, let session, session.persistentSessionBindingIdentity == binding,
                      session.continuationOwnedQueuedTurns.contains(where: { $0.id == id }) else { return }
                session.markQueuedComposerWriteAttempted(id: id)
                session.isDirty = true
                scope?.persistence.scheduleSave(for: session)
            },
            onConfirmNotAttempted: { [weak self, weak session] in
                guard let self, let session, session.persistentSessionBindingIdentity == binding,
                      let owned = session.continuationOwnedQueuedTurns.first(where: { $0.id == id }) else { return }
                session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: id)
                if let acceptance = owned.promotedAcceptance {
                    session.registerPreDispatchMaterializedUserItem(queueID: id, userItemID: acceptance.userItem.id)
                }
                session.isDirty = true
                scope?.persistence.scheduleSave(for: session)
            },
            onSettled: { [weak self, weak session] outcome in
                guard outcome != .notAttempted, let self, let session,
                      session.persistentSessionBindingIdentity == binding,
                      let owned = session.releaseContinuationOwnedQueuedTurn(id: id) else { return }
                session.markQueuedComposerWriteAttempted(id: id)
                session.settleLocalComposerOrigin(owned.promotedAcceptance?.localComposerCandidate, disposition: .retained)
                scope?.presentation.bindingChanged(session)
                scope?.persistence.scheduleSave(for: session)
                scope?.presentation.requestUIRefresh(for: session, urgent: true)
            },
            promotedQueueID: id,
            settlePromotion: { [weak self, weak session] stopFence, destination in
                guard let self, let session, session.persistentSessionBindingIdentity == binding else { return false }
                return settleUnattemptedPromotion(id: id, session: session, stopFence: stopFence, destination: destination)
            }
        )
    }

    private func settleUnattemptedPromotion(
        id: UUID, session: AgentTabSession, stopFence: AgentRunStartStopFence?,
        destination: AgentRunDispatchObservation.PromotionDestination
    ) -> Bool {
        guard let owner = scope, owner.sessions[session.tabID] === session,
              session.queuedComposerDisposition(for: id) == .queued,
              let owned = session.continuationOwnedQueuedTurns.first(where: { $0.id == id }) else { return false }
        let binding = session.persistentSessionBindingIdentity
        if let accepted = owned.promotedAcceptance {
            if AgentSessionTranscriptRefreshRuntime.discardUndispatchedRequest(accepted.userItem.id, from: session) {
                owner.turnTiming.rollbackAgentTurnUserAnchor(accepted.anchorRollback, session: session)
            }
            session.automationTurnAudit.removeAll { $0.turnID == accepted.userItem.id }
            session.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .rolledBack)
        }
        guard owner.sessions[session.tabID] === session, session.persistentSessionBindingIdentity == binding else { return false }
        destination(.init(deferredTurn: owned.turn, id: id, stopFence: stopFence))
        guard owner.sessions[session.tabID] === session, session.persistentSessionBindingIdentity == binding else { return true }
        session.clearPreDispatchMaterializedUserItem(queueID: id)
        session.releaseContinuationOwnedQueuedTurn(id: id)
        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.persistence.scheduleSave(for: session)
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        return true
    }

    @discardableResult
    func restoreUnattemptedPromotion(
        _ observation: AgentRunDispatchObservation, session: AgentTabSession, message: String
    ) -> Bool {
        let binding = BindingFence(session: session)
        return observation.settleUnattemptedPromotion { [self] instruction in
            restoreQueuedInstructionsFIFO([instruction], to: session, expectedBinding: binding, message: message)
        }
    }

    /// Single scope-owned composer acceptance seam shared across ordinary submission,
    /// deferred queue materialization (canonical, compatibility, Codex), and instruction-wait delivery.
    func acceptTurn(
        session: AgentTabSession,
        mode: AcceptanceMode,
        originalUserSequenceIndex: Int? = nil,
        defersTurnTiming: Bool = false
    ) -> AcceptedTurn {
        guard let owner = scope else {
            let fallbackItem: AgentChatItem = switch mode {
            case let .ordinarySubmission(userItem, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                userItem
            case let .deferredQueueMaterialization(turn, _, _),
                 let .instructionWaitDelivery(turn, _):
                makeDeferredUserItem(from: turn, session: session)
            }
            return AcceptedTurn(
                userItem: fallbackItem,
                localComposerCandidate: nil,
                anchorRollback: AgentTurnUserAnchorRollbackState(
                    userItemID: fallbackItem.id,
                    previousActiveAgentRunStartedAt: session.activeAgentRunStartedAt
                )
            )
        }

        let userItem: AgentChatItem
        let hasSubstantiveUserText: Bool
        let isLocalComposerInput: Bool
        let isManagedTurn: Bool
        let hasCodexAttemptID: Bool
        let composerOrigin: AgentUserInputOrigin?
        let restorationSelectedWorkflow: AgentWorkflowDefinition?
        let canonicalPublication: AgentSessionComposerSubmitRuntime.PublicationCleanup?
        let canonicalHost: AgentSessionRuntimeHost?
        let routerAudit: AgentAutomationTurnAudit.Feature?
        let autoEffortAudit: AgentAutomationTurnAudit.Feature?
        let repromptAudit: AgentAutomationTurnAudit.Reprompt?
        let resolvedModelRouterSettingsStore: GlobalSettingsStore
        let taggedFilesForAutoSelect: [AgentTaggedFileAttachment]
        let rawTextForAutoSelect: String
        let cancelsPendingWake: Bool
        let dischargesRestartRecovery: Bool
        let preDispatchQueueID: UUID?
        let onAfterAppendShouldAbort: ((_ publicationStillOwnsRow: Bool) -> Bool)?

        switch mode {
        case let .ordinarySubmission(
            item, rawDraftText, substantiveText, localInput, managed, codexAttemptID, origin,
            restorationWorkflow, publication, host, rAudit, aeAudit, rpAudit, routerSettings,
            shouldCancelWake, shouldDischargeRecovery, queueID, abortCheck
        ):
            userItem = item
            hasSubstantiveUserText = substantiveText
            isLocalComposerInput = localInput
            isManagedTurn = managed != nil
            hasCodexAttemptID = codexAttemptID != nil
            composerOrigin = origin
            restorationSelectedWorkflow = restorationWorkflow
            canonicalPublication = publication
            canonicalHost = host
            routerAudit = rAudit
            autoEffortAudit = aeAudit
            repromptAudit = rpAudit
            resolvedModelRouterSettingsStore = routerSettings ?? modelRouterSettingsStore
            taggedFilesForAutoSelect = item.taggedFileAttachments
            rawTextForAutoSelect = rawDraftText
            cancelsPendingWake = shouldCancelWake
            dischargesRestartRecovery = shouldDischargeRecovery && localInput && managed == nil && codexAttemptID == nil
            preDispatchQueueID = queueID
            onAfterAppendShouldAbort = abortCheck

        case let .deferredQueueMaterialization(turn, queueID, routerSettings):
            userItem = makeDeferredUserItem(from: turn, session: session, originalUserSequenceIndex: originalUserSequenceIndex)
            hasSubstantiveUserText = !(turn.repromptedText ?? turn.rawDraftText)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            isLocalComposerInput = true
            isManagedTurn = false
            hasCodexAttemptID = false
            composerOrigin = .localComposer
            restorationSelectedWorkflow = turn.selectedWorkflow
            canonicalPublication = nil
            canonicalHost = nil
            routerAudit = nil
            autoEffortAudit = nil
            repromptAudit = turn.repromptAudit
            resolvedModelRouterSettingsStore = routerSettings ?? modelRouterSettingsStore
            taggedFilesForAutoSelect = turn.taggedFileAttachments
            rawTextForAutoSelect = turn.rawDraftText
            cancelsPendingWake = true
            dischargesRestartRecovery = false
            preDispatchQueueID = queueID
            onAfterAppendShouldAbort = nil

        case let .instructionWaitDelivery(turn, routerSettings):
            userItem = makeDeferredUserItem(from: turn, session: session, originalUserSequenceIndex: originalUserSequenceIndex)
            hasSubstantiveUserText = !(turn.repromptedText ?? turn.rawDraftText)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            isLocalComposerInput = true
            isManagedTurn = false
            hasCodexAttemptID = false
            composerOrigin = .localComposer
            restorationSelectedWorkflow = turn.selectedWorkflow
            canonicalPublication = nil
            canonicalHost = nil
            routerAudit = nil
            autoEffortAudit = nil
            repromptAudit = turn.repromptAudit
            resolvedModelRouterSettingsStore = routerSettings ?? modelRouterSettingsStore
            taggedFilesForAutoSelect = turn.taggedFileAttachments
            rawTextForAutoSelect = turn.rawDraftText
            cancelsPendingWake = true
            dischargesRestartRecovery = false
            preDispatchQueueID = nil
            onAfterAppendShouldAbort = nil
        }

        if !isManagedTurn {
            autoSelectTaggedFiles?(session.tabID, rawTextForAutoSelect, taggedFilesForAutoSelect)
        }

        owner.linkExecution?.agentSelfCompactCancelForAcceptedLocalInput(session)
        session.noteAcceptedTaskInput()

        let anchorRollback = if defersTurnTiming {
            AgentTurnUserAnchorRollbackState(userItemID: userItem.id, previousActiveAgentRunStartedAt: session.activeAgentRunStartedAt)
        } else {
            owner.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
        }
        let promotedQueueID: UUID? = if case .ordinarySubmission = mode { preDispatchQueueID } else { nil }
        if let preDispatchQueueID {
            session.registerPreDispatchMaterializedUserItem(queueID: preDispatchQueueID, userItemID: userItem.id)
        }
        if let promotedQueueID, let index = session.continuationOwnedQueuedTurns.firstIndex(where: { $0.id == promotedQueueID }) {
            session.continuationOwnedQueuedTurns[index].promotedAcceptance = .init(
                userItem: userItem, localComposerCandidate: nil, anchorRollback: anchorRollback
            )
        }
        let preexistingSuffixIDs: Set<UUID> = if originalUserSequenceIndex != nil {
            Set(session.items.reversed().prefix(while: { $0.sequenceIndex > userItem.sequenceIndex }).map(\.id))
        } else { [] }
        session.appendItem(userItem, reclaimingUserSequence: originalUserSequenceIndex != nil)
        if let promotedQueueID,
           !session.continuationOwnedQueuedTurns.contains(where: { $0.id == promotedQueueID })
           || !session.items.contains(where: { $0.id == userItem.id })
        {
            return .init(userItem: userItem, localComposerCandidate: nil, anchorRollback: anchorRollback, abortedBeforeNotifications: true)
        }
        if isLocalComposerInput, !isManagedTurn, !hasCodexAttemptID, preDispatchQueueID == nil {
            session.composerStartCancellation?.recordOptimisticInput(
                userItem.id, on: session, workflow: restorationSelectedWorkflow
            )
        }

        let publicationStillOwnsRow = canonicalPublication.map {
            canonicalHost?.scope.membership(of: session)?.identity == $0.membership.identity
                && session.sourceItemsRevision == $0.expectedSourceRevision
                && session.items.last == $0.item
        } ?? true
        let localComposerCandidate: UUID? = if composerOrigin == .localComposer && isLocalComposerInput
            && !isManagedTurn && !hasCodexAttemptID && hasSubstantiveUserText && publicationStillOwnsRow,
            let position = originalUserSequenceIndex == nil ? session.items.indices.last : session.items.firstIndex(where: { $0.id == userItem.id })
        {
            session.registerLocalComposerCandidate(itemID: userItem.id, at: position)
        } else { nil }

        if let promotedQueueID, let index = session.continuationOwnedQueuedTurns.firstIndex(where: { $0.id == promotedQueueID }) {
            session.continuationOwnedQueuedTurns[index].promotedAcceptance = .init(
                userItem: userItem, localComposerCandidate: localComposerCandidate, anchorRollback: anchorRollback
            )
        }
        if onAfterAppendShouldAbort?(publicationStillOwnsRow) == true {
            return AcceptedTurn(
                userItem: userItem,
                localComposerCandidate: localComposerCandidate,
                anchorRollback: anchorRollback,
                abortedBeforeNotifications: true
            )
        }

        if !isManagedTurn, isLocalComposerInput,
           let endpoint = owner.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID)
        {
            session.observerWaitRelease = (
                session.runID, session.activeRunAttemptID,
                AgentSessionLinkRuntimeBridge.shared.acceptLocalInput(for: endpoint)
            )
        }

        let routerConfiguration = resolvedModelRouterSettingsStore.modelRouterConfiguration()
        let defaultRouterAudit = AgentAutomationTurnAudit.Feature(
            configured: routerConfiguration.enabled,
            eligible: false,
            judgmentRequested: false,
            decision: routerConfiguration.enabled ? .ineligible : .disabled
        )
        let autoEffortEnabled = resolvedModelRouterSettingsStore.autoEffortEnabled()
        let defaultAutoAudit = AgentAutomationTurnAudit.Feature(
            configured: autoEffortEnabled,
            eligible: false,
            judgmentRequested: false,
            decision: autoEffortEnabled ? .ineligible : .disabled
        )
        session.appendAutomationAudit(
            AgentAutomationTurnAudit(
                turnID: userItem.id,
                createdAt: userItem.timestamp,
                router: routerAudit ?? defaultRouterAudit,
                autoEffort: autoEffortAudit ?? defaultAutoAudit,
                acceptedProviderRaw: session.selectedAgent.rawValue,
                acceptedModelRaw: session.selectedModelRaw,
                acceptedEffortRaw: session.selectedReasoningEffortRaw,
                reprompt: repromptAudit
            )
        )
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()

        if cancelsPendingWake,
           let observerEndpoint = owner.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID)
        {
            owner.linkExecution?.cancelAgentSessionLinkAutoWake(for: observerEndpoint, reason: .localUserWon)
        }
        if dischargesRestartRecovery {
            _ = session.dischargePersistedComposerQueueRecovery()
        }

        session.isDirty = true
        owner.presentation.bindingChanged(session)
        if preDispatchQueueID == nil {
            owner.persistence.scheduleSave(for: session)
        }

        return AcceptedTurn(
            userItem: userItem,
            localComposerCandidate: localComposerCandidate,
            anchorRollback: anchorRollback,
            preexistingSuffixIDs: preexistingSuffixIDs
        )
    }

    /// Fenced rollback of an exact materialized deferred `.user` row when dispatch is definitively
    /// known not to have reached the provider. Refuses rollback if the binding changed or new
    /// non-error transcript activity followed the materialization.
    @discardableResult
    func rollbackExactMaterializedTurn(
        session: AgentTabSession,
        accepted: AcceptedTurn,
        expectedBinding: BindingFence
    ) -> Bool {
        guard let owner = scope,
              owner.sessions[session.tabID] === session,
              expectedBinding.matches(session)
        else { return false }
        guard let index = session.items.firstIndex(where: { $0.id == accepted.userItem.id }),
              session.items[index].kind == .user,
              session.items[(index + 1)...].allSatisfy({ $0.kind == .error || accepted.preexistingSuffixIDs.contains($0.id) })
        else {
            session.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
            return false
        }
        AgentSessionTranscriptRefreshRuntime.discardUndispatchedRequest(accepted.userItem.id, from: session)
        owner.turnTiming.rollbackAgentTurnUserAnchor(accepted.anchorRollback, session: session)
        session.automationTurnAudit.removeAll { $0.turnID == accepted.userItem.id }
        session.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .rolledBack)
        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        owner.persistence.scheduleSave(for: session)
        return true
    }

    /// Restores a FIFO batch of pending instructions into the composer in one ordered operation.
    func restoreQueuedInstructionsFIFO(
        _ instructions: [AgentRunPendingInstruction],
        to session: AgentTabSession,
        expectedBinding: BindingFence,
        message: String
    ) {
        let entries = instructions.compactMap(RestorableEntry.from)
        restoreQueuedTurnsFIFO(entries, to: session, expectedBinding: expectedBinding, message: message)
    }

    /// Restores a FIFO batch of unsent queued entries into the composer in one ordered operation,
    /// preserving exact `[A, B]` order above any newer draft text and never mutating a replacement binding.
    func restoreQueuedTurnsFIFO(
        _ entries: [RestorableEntry],
        to session: AgentTabSession,
        expectedBinding: BindingFence,
        message: String
    ) {
        guard let owner = scope,
              !entries.isEmpty,
              owner.sessions[session.tabID] === session,
              expectedBinding.matches(session)
        else { return }

        _ = mergeRestoredTaggedFiles(
            entries.flatMap(\.taggedFileAttachments),
            into: session,
            prepend: true
        )

        let recovery = Self.projectRecoveredDraft(
            entries, selectedWorkflow: session.selectedWorkflow,
            workflowMutationGeneration: session.userWorkflowSelectionMutationGeneration
        )
        if let restoredWorkflow = recovery.workflow { session.selectedWorkflow = restoredWorkflow }
        if !recovery.text.isEmpty {
            owner.drafts.restore(
                tabID: session.tabID,
                text: recovery.text,
                message: message,
                strategy: .prependAlways
            )
        }

        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        owner.persistence.scheduleSave(for: session)
    }

    /// A single composer pill can represent only one recovered entry's workflow. Preserve every
    /// other workflow as editable text beside its own draft, in FIFO order.
    static func projectRecoveredDraft(
        _ entries: [RestorableEntry], selectedWorkflow: AgentWorkflowDefinition?, workflowMutationGeneration: UInt64
    ) -> (text: String, workflow: AgentWorkflowDefinition?) {
        let pillIndex = selectedWorkflow == nil ? entries.lastIndex(where: {
            $0.workflow != nil && ($0.workflowMutationGeneration == nil || $0.workflowMutationGeneration == workflowMutationGeneration)
        }) : nil
        var orderedDrafts: [String] = []
        for (index, entry) in entries.enumerated() {
            if index != pillIndex, let workflow = entry.workflow {
                orderedDrafts.append(workflowOnlyFallbackDraftLine(for: workflow))
            }
            let trimmed = entry.rawDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { orderedDrafts.append(trimmed) }
        }
        return (orderedDrafts.joined(separator: "\n"), pillIndex.flatMap { entries[$0].workflow })
    }

    static func workflowOnlyFallbackDraftLine(for workflow: AgentWorkflowDefinition) -> String {
        "Run workflow: \(workflow.displayName)"
    }

    private func makeDeferredUserItem(
        from turn: AgentQueuedComposerTurn, session: AgentTabSession, originalUserSequenceIndex: Int? = nil
    ) -> AgentChatItem {
        AgentChatItem.user(
            turn.displayText,
            attachments: [],
            taggedFileAttachments: turn.taggedFileAttachments,
            sequenceIndex: session.sequenceIndexForDeferredUserItem(original: originalUserSequenceIndex),
            workflow: turn.bubbleWorkflow,
            dispatchedProviderText: turn.repromptedText != nil ? turn.composedBaseText : nil
        )
    }
}
