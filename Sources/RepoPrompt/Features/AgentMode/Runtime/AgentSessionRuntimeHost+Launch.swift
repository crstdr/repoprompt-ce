import Foundation

extension AgentSessionRuntimeHost {
    /// Capture a request from the supplied writer, then enter the existing startup owner. Never
    /// re-admit a replacement after canonical IO, and never join the worktree producer calling us.
    func startCanonicalRequest(
        command: AgentSessionRuntimeStore.Command, message: String,
        attachments: [AgentFileAttachment] = [], taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        codexFallbackContext: AgentTabSession.CodexFallbackSubmissionContext? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        options: AgentDirectRunStartOptions, outcome: AgentRunStartOutcomeRecorder?,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation? = nil
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        let session = command.writer.session
        var options = options
        let stop = options.stopFence ?? AgentRunStartStopFence(session: session)
        options.stopFence = stop
        let ownership = session.activeRunOwnership
        let runID = session.runID
        let attemptID = session.activeRunAttemptID
        let agent = session.selectedAgent
        let codex = session.codexController
        let claude = session.claudeController
        let acp = session.acpController
        func requestIsCurrent() -> Bool {
            stop.permitsStart(of: session) && session.activeRunOwnership == ownership
                && session.runID == runID && session.activeRunAttemptID == attemptID && session.selectedAgent == agent
                && session.codexController.map(ObjectIdentifier.init) == codex.map(ObjectIdentifier.init)
                && session.claudeController.map(ObjectIdentifier.init) == claude.map(ObjectIdentifier.init)
                && session.acpController.map(ObjectIdentifier.init) == acp.map(ObjectIdentifier.init)
        }
        do {
            try command.requireCurrent()
            guard command.writer.scope === scope, case .restored = command.requirement,
                  let activation = workspaceActivation, activation.isCurrent,
                  let links = scope.linkExecution, requestIsCurrent(), !route.isClosing
            else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            let rootIDs = try await activation.loadedRootIDs(for: command, route: route)
            try Task.checkCancellation()
            try command.requireCurrent()
            guard requestIsCurrent() else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            let resources = try await captureStartupResources(for: command, rootIDs: rootIDs)
            try Task.checkCancellation()
            try command.requireCurrent()
            guard requestIsCurrent(), resources.isCurrent else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            return try await scope.startup.start(
                session: session, initialMessage: message, attachments: attachments,
                taggedFileAttachments: taggedFileAttachments, codexFallbackContext: codexFallbackContext,
                autoEffortSelection: autoEffortSelection, directStartOptions: options,
                startOutcome: outcome, providerSwitchPreparation: providerSwitchPreparation,
                claudeCoordinator: claudeCoordinator, links: links,
                environment: makeStartupEnvironment(resources: resources)
            )
        } catch {
            let message = "The originating session or its canonical launch resources are no longer available."
            outcome?.recordStartFailure(message: message)
            // Resource capture failed before startup entered; no provider can have consumed the files.
            return attachments.isEmpty ? .failed(message: message) : .preDispatchRejected(message: message)
        }
    }

    /// Admission belongs to the continuation producer's scheduling turn. Retain this host and
    /// command in that producer; a delayed launch must not reacquire a replacement writer.
    func makeCanonicalContinuationLaunch(for session: AgentTabSession) -> AgentSessionRunContinuationRuntime.Launch? {
        guard let activation = workspaceActivation, activation.isCurrent, !route.isClosing,
              let workspaceID = activation.key.owner.workspaceID,
              let command = try? scope.admit(session: session, expectedWorkspaceID: workspaceID)
        else { return nil }
        return .init { [self] original, instruction, outcome in
            guard original === command.writer.session else {
                outcome.recordStartFailure(message: "The originating continuation session is unavailable.")
                return
            }
            switch instruction.payload {
            case let .materialized(providerText, _, skipsSlashExpansion):
                _ = await startCanonicalRequest(
                    command: command,
                    message: providerText,
                    options: .init(skipsSlashExpansion: skipsSlashExpansion, stopFence: instruction.stopFence),
                    outcome: outcome
                )
            case let .deferredLocalComposer(turn):
                let restorationBinding = AgentSessionQueuedComposerRuntime.BindingFence(session: original)
                let stopFence = instruction.stopFence ?? AgentRunStartStopFence(session: original)
                guard (try? command.requireCurrent()) != nil,
                      command.writer.scope === scope,
                      workspaceActivation?.isCurrent == true,
                      !route.isClosing,
                      stopFence.permitsStart(of: original),
                      original.pendingHandoff.providerSwitchDelivery == nil
                      || original.pendingHandoff.providerSwitchAcceptedID != nil
                else {
                    outcome.deferredTurnHandledByLauncher = true
                    outcome.deferredTurnRestorationEntry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(instruction)
                    outcome.recordStartFailure(message: "The originating continuation session is unavailable.")
                    return
                }
                let accepted = scope.queuedComposer.acceptTurn(
                    session: original,
                    mode: .deferredQueueMaterialization(turn: turn)
                )
                let dispatchObservation = AgentRunDispatchObservation(onBeginAttempt: { [weak original] in
                    original?.markContinuationOwnedQueuedTurnWriteAttempted(id: instruction.id)
                })
                outcome.dispatchObservation = dispatchObservation
                let nativeOutcome = await startCanonicalRequest(
                    command: command,
                    message: turn.composedBaseText,
                    taggedFileAttachments: turn.taggedFileAttachments,
                    options: .init(
                        skipsSlashExpansion: turn.skipsSlashExpansion,
                        stopFence: stopFence,
                        localComposerCandidate: accepted.localComposerCandidate,
                        initialUserItemID: accepted.userItem.id,
                        restorationDraftText: turn.repromptedText ?? turn.rawDraftText,
                        defersCandidateSettlementToCaller: true
                    ),
                    outcome: outcome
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
                    original.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
                    outcome.deferredTurnRestorationEntry = nil
                case .notAttempted:
                    _ = scope.queuedComposer.rollbackExactMaterializedTurn(
                        session: original,
                        accepted: accepted,
                        expectedBinding: restorationBinding
                    )
                    outcome.deferredTurnRestorationEntry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(instruction)
                    outcome.recordStartFailure(message: "Queued message was not dispatched to the provider.")
                case .unconfirmed:
                    original.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
                    outcome.deferredTurnRestorationEntry = nil
                }
            }
        }
    }

    /// Only canonical activations replace the compatibility launcher. The closure's weak edge
    /// avoids a host/scope cycle; an admitted invocation retains this exact host through startup.
    func installCanonicalContinuationLauncher() {
        guard workspaceActivation != nil else { return }
        scope.worktrees.terminalContinuationLauncher = { [weak self] command, message, options, outcome in
            guard let self else {
                outcome.recordStartFailure(message: "The originating execution host is unavailable.")
                return
            }
            _ = await startCanonicalRequest(command: command, message: message, options: options, outcome: outcome)
        }
    }
}
