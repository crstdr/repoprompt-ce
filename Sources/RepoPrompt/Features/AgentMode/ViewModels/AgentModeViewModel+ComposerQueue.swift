import Foundation

extension AgentModeViewModel {
    enum QueueComposerMessageResult: Equatable {
        case queued
        case notEligible
        case refused(message: String)
    }

    /// Derived, O(1) gate for opt-in composer queueing. Only enabled when the active session's
    /// provider runtime has a proven turn-boundary drain path for follow-up instructions.
    func canQueueComposerMessage(for session: TabSession) -> Bool {
        let activeRewriteInTab = repromptOperations[session.tabID].map {
            $0.phase.isBusy || $0.phase == .clarifying
        } ?? false
        guard session.runState == .running
            || session.runState == .waitingForApproval
            || session.runState == .waitingForQuestion,
            session.purpose == nil,
            !activeRewriteInTab,
            !session.isComposerSubmissionInFlight,
            !session.isPreparingInitialWorktree,
            !session.isChangingExecutionLocation,
            !session.bindingTransitionInProgress,
            !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            session.operationAdmissionFailureMessage == nil
        else { return false }

        if session.selectedAgent == .codexExec {
            return codexCoordinator.canAcceptUserQueuedTurn(session: session)
        }
        if session.selectedAgent.usesClaudeNativeRuntime {
            return true
        }
        if session.selectedAgent.acpProviderID != nil {
            return session.acpController != nil
        }
        return false
    }

    /// Derived, O(1) gate for promoting an unreserved queued message to immediate steer (`Send now`).
    func canPromoteQueuedComposerMessage(for session: TabSession) -> Bool {
        let activeRewriteInTab = repromptOperations[session.tabID].map {
            $0.phase.isBusy || $0.phase == .clarifying
        } ?? false
        guard !session.hasActiveQueuedFollowUpDispatch,
              !runtimeSessionStore.continuation.hasPendingStarts(for: session),
              !activeRewriteInTab,
              !session.isComposerSubmissionInFlight,
              !session.terminalCommitInProgress,
              !session.isPreparingInitialWorktree,
              !session.isChangingExecutionLocation,
              !session.bindingTransitionInProgress,
              !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
              session.operationAdmissionFailureMessage == nil,
              session.pendingHandoff.providerSwitchDelivery == nil
              || session.pendingHandoff.providerSwitchAcceptedID != nil
        else { return false }

        if session.runState == .waitingForUser {
            return session.instructionContinuation != nil
        }
        if session.runState.isActive {
            if session.selectedAgent == .codexExec {
                return codexCoordinator.canImmediatelySteerActiveTurn(session: session)
            }
            if session.selectedAgent.usesClaudeNativeRuntime {
                return session.runState == .running || session.runState == .waitingForApproval
            }
            if session.selectedAgent.acpProviderID != nil {
                return session.runState == .running
            }
            return false
        }
        return true
    }

    /// Enqueues the composer's current input onto the session's existing turn-boundary queue
    /// without materializing a `.user` transcript row until dispatch.
    @discardableResult
    func enqueueComposerMessage(
        tabID: UUID,
        rawDraftSnapshot: String? = nil
    ) -> QueueComposerMessageResult {
        guard let session = sessions[tabID] else { return .notEligible }
        if session.selectedAgent == .codexExec,
           session.runState.isActive,
           session.codexControllerFeatureState?.computerUseEnabled == true
        {
            return .refused(
                message: "Computer Use sessions cannot queue follow-up turns; steer the active operation instead."
            )
        }
        guard canQueueComposerMessage(for: session) else { return .notEligible }

        let rawDraft = rawDraftSnapshot ?? draftRuntime.text(for: tabID)
        let trimmedText = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !session.pendingFileAttachments.isEmpty {
            return .refused(
                message: "Queued messages can't include file attachments yet. Send them after this turn finishes."
            )
        }
        guard !trimmedText.isEmpty || !session.pendingTaggedFileAttachments.isEmpty || session.selectedWorkflow != nil else {
            return .notEligible
        }
        if let nativeSlash = resolvedNativeSlashCommand(in: trimmedText, session: session) {
            return .refused(
                message: "Run /\(nativeSlash.command.rawValue) after the current turn finishes."
            )
        }
        let activeWorkflow = session.selectedWorkflow
        if let validationFailure = validateSlashSkillUsage(
            in: trimmedText,
            activeWorkflow: activeWorkflow,
            agentKind: session.selectedAgent
        ), case let .blocked(message) = validationFailure {
            return .refused(message: message)
        }

        let bubbleWorkflow: AgentWorkflowDefinition? = {
            if let activeWorkflow {
                return activeWorkflow
            }
            guard let invocation = providerInputRuntime.resolvedSlashSkillInvocations(
                in: trimmedText,
                agentKind: session.selectedAgent
            ).first else { return nil }
            return invocation.definition.asBubbleWorkflowDefinition()
        }()

        let displayText: String
        if !trimmedText.isEmpty {
            if let workflow = bubbleWorkflow, workflow.displayName.hasPrefix("/") {
                let prefix = workflow.displayName
                if trimmedText.lowercased().hasPrefix(prefix.lowercased()) {
                    let remainder = String(trimmedText.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    displayText = remainder.isEmpty ? trimmedText : remainder
                } else {
                    displayText = trimmedText
                }
            } else {
                displayText = trimmedText
            }
        } else {
            displayText = trimmedText
        }

        let composedBaseText = composeOrdinaryUserTurnText(
            trimmedText,
            computerUseArmed: false,
            includesInterview: false,
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: session.selectedAgent.usesClaudeNativeRuntime
        )
        let taggedFiles = session.pendingTaggedFileAttachments
        let workflowGeneration = session.userWorkflowSelectionMutationGeneration

        let turn = AgentQueuedComposerTurn(
            rawDraftText: rawDraft,
            displayText: displayText,
            composedBaseText: composedBaseText,
            taggedFileAttachments: taggedFiles,
            selectedWorkflow: activeWorkflow,
            bubbleWorkflow: bubbleWorkflow,
            workflowMutationGeneration: workflowGeneration,
            repromptedText: nil,
            repromptAudit: nil,
            skipsSlashExpansion: activeWorkflow != nil
        )
        let stopFence = AgentRunStartStopFence(session: session)

        if session.selectedAgent == .codexExec {
            switch codexCoordinator.enqueueUserQueuedTurn(session: session, turn: turn, stopFence: stopFence) {
            case .queued:
                break
            case let .refused(message):
                return .refused(message: message)
            }
        } else {
            let instruction = AgentRunPendingInstruction(deferredTurn: turn, stopFence: stopFence)
            session.pendingInstructions.append(instruction)
            session.isDirty = true
        }

        session.noteAcceptedTaskInput()
        if let pendingWake = session.oversight.pendingAutoWake,
           pendingWake.phase == .scheduled || pendingWake.phase == .awaitingSettlement,
           let observerEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID)
        {
            linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: observerEndpoint, reason: .eligibilityLost)
        }

        // The newly accepted live queue entry now owns crash recovery for the composer's
        // draft, tagged files, and workflow; explicitly discharge any prior restart-recovery
        // records so requeueing recovered tagged-file or workflow-only input never duplicates.
        _ = session.dischargePersistedComposerQueueRecovery()
        session.pendingTaggedFileAttachments.removeAll()
        session.selectedWorkflow = nil
        if currentTabID == tabID {
            selectedWorkflow = nil
        }
        storeDraftText(for: tabID, "")
        session.isDirty = true
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: tabID)
        requestUIRefresh(tabID: tabID, urgent: true)
        return .queued
    }

    /// Cancels an unreserved queued composer message and restores its draft, tagged files,
    /// and generation-matched workflow back into the composer.
    @discardableResult
    func cancelQueuedComposerMessage(tabID: UUID, id: UUID) -> Bool {
        guard let session = sessions[tabID] else { return false }
        let restorationBinding = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
        let removedTurn: AgentQueuedComposerTurn
        if session.selectedAgent == .codexExec {
            guard let turn = codexCoordinator.cancelUserQueuedTurn(id: id, session: session) else {
                return false
            }
            removedTurn = turn
        } else {
            guard session.reservedPendingInstructionID != id,
                  let index = session.pendingInstructions.firstIndex(where: { $0.id == id }),
                  case let .deferredLocalComposer(turn) = session.pendingInstructions[index].payload
            else { return false }
            session.pendingInstructions.remove(at: index)
            session.isDirty = true
            removedTurn = turn
        }
        runtimeSessionStore.queuedComposer.restoreQueuedTurnsFIFO(
            [.init(
                id: id,
                rawDraftText: removedTurn.repromptedText ?? removedTurn.rawDraftText,
                taggedFileAttachments: removedTurn.taggedFileAttachments,
                workflow: removedTurn.selectedWorkflow,
                workflowMutationGeneration: removedTurn.workflowMutationGeneration
            )],
            to: session,
            expectedBinding: restorationBinding,
            message: "Restored cancelled queued message to draft."
        )
        if currentTabID == tabID {
            selectedWorkflow = session.selectedWorkflow
        }
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: tabID)
        requestUIRefresh(tabID: tabID, urgent: true)
        return true
    }

    /// Promotes an unreserved queued composer message to immediate submission/steering (`Send now`),
    /// leaving any newer active composer draft untouched.
    @discardableResult
    func promoteQueuedComposerMessageToSteer(tabID: UUID, id: UUID) -> UserTurnSubmissionResult {
        guard let session = sessions[tabID] else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        if session.hasActiveQueuedFollowUpDispatch || runtimeSessionStore.continuation.hasPendingStarts(for: session) {
            return .blocked(message: "Wait for the current queued message to finish starting before sending another.")
        }
        if session.pendingHandoff.providerSwitchDelivery != nil,
           session.pendingHandoff.providerSwitchAcceptedID == nil
        {
            return .blocked(message: AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal(session).message)
        }
        guard canPromoteQueuedComposerMessage(for: session) else {
            return .blocked(message: "This session cannot steer the active turn right now.")
        }
        guard let target = makeComposerSubmitTarget(tabID: tabID, session: session) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: ""
        )
        guard case let .claimed(claim) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
            return .blocked(message: "Another submission is already in progress.")
        }

        let restorationBinding = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
        let promotedTurn: AgentQueuedComposerTurn
        if session.selectedAgent == .codexExec {
            guard let turn = codexCoordinator.takeUnreservedUserQueuedTurnForPromotion(id: id, session: session) else {
                releaseComposerSubmitClaim(claim)
                return .blocked(message: "This queued message is already starting.")
            }
            promotedTurn = turn
        } else {
            guard session.reservedPendingInstructionID != id,
                  let index = session.pendingInstructions.firstIndex(where: { $0.id == id }),
                  case let .deferredLocalComposer(turn) = session.pendingInstructions[index].payload
            else {
                releaseComposerSubmitClaim(claim)
                return .blocked(message: "This queued message is already starting.")
            }
            session.pendingInstructions.remove(at: index)
            session.isDirty = true
            promotedTurn = turn
        }

        session.registerContinuationOwnedQueuedTurn(id: id, turn: promotedTurn)

        var canonicalRecoveryAlreadyHandled = false
        let promotedDispatchObservation = AgentRunDispatchObservation(
            beforePhysicalWrite: { [weak self, weak session] in
                guard let self, let session else { return false }
                return await runtimeSessionStore.queuedComposer.retireQueuedComposerRecoveryBeforeWrite(
                    id: id,
                    session: session
                )
            },
            onBeginAttempt: { [weak self, weak session] in
                guard let self, let session else { return }
                session.markQueuedComposerWriteAttempted(id: id)
                session.isDirty = true
                persistenceRuntime.scheduleSave(for: tabID)
            },
            onConfirmNotAttempted: { [weak self, weak session] in
                guard let self, let session else { return }
                session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: id)
                session.clearPreDispatchMaterializedUserItem(queueID: id)
                persistenceRuntime.scheduleSave(for: tabID)
            },
            onSettled: { [weak self, weak session] _ in
                guard let self, let session else { return }
                session.releaseContinuationOwnedQueuedTurn(id: id)
                updateBindingsFromSession(session)
                persistenceRuntime.scheduleSave(for: tabID)
                requestUIRefresh(tabID: tabID, urgent: true)
            }
        )

        @MainActor func settlePromotionIngress(_ outcome: UserTurnSubmissionResult) {
            releaseComposerSubmitClaim(claim)
            if case let .blocked(message) = outcome {
                session.releaseContinuationOwnedQueuedTurn(id: id)
                if !session.isQueuedComposerWriteAttempted(id: id) {
                    session.revertQueuedComposerToQueuedOnProvenNotAttempted(id: id)
                    session.clearPreDispatchMaterializedUserItem(queueID: id)
                    if !canonicalRecoveryAlreadyHandled {
                        runtimeSessionStore.queuedComposer.restoreQueuedTurnsFIFO(
                            [.init(
                                id: id,
                                rawDraftText: promotedTurn.repromptedText ?? promotedTurn.rawDraftText,
                                taggedFileAttachments: promotedTurn.taggedFileAttachments,
                                workflow: promotedTurn.selectedWorkflow,
                                workflowMutationGeneration: promotedTurn.workflowMutationGeneration
                            )],
                            to: session,
                            expectedBinding: restorationBinding,
                            message: message
                        )
                        if currentTabID == tabID {
                            selectedWorkflow = session.selectedWorkflow
                        }
                    }
                }
            }
            // Note: on `.submitted`, do NOT mark `id` attempted at the submission-acceptance
            // boundary; `promotedDispatchObservation` carries pre-write retirement, write-attempt
            // marking, pre-dispatch row exclusion, and continuation-owned turn release all the way
            // to the provider's actual physical write boundary.
            updateBindingsFromSession(session)
            persistenceRuntime.scheduleSave(for: tabID)
            requestUIRefresh(tabID: tabID, urgent: true)
        }

        var asyncTaskTransferred = false
        let trimmed = promotedTurn.rawDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = submitPreparedUserTurn(
            tabID: tabID,
            session: session,
            trimmedText: trimmed,
            attachmentsToSend: [],
            taggedFilesToSend: promotedTurn.taggedFileAttachments,
            activeWorkflow: promotedTurn.selectedWorkflow,
            rawDraftText: promotedTurn.repromptedText ?? promotedTurn.rawDraftText,
            composerOrigin: .localComposer,
            repromptedText: promotedTurn.repromptedText,
            repromptAudit: promotedTurn.repromptAudit,
            restorationSelectedWorkflow: promotedTurn.selectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: promotedTurn.workflowMutationGeneration,
            stopFence: AgentRunStartStopFence(session: session),
            isLocalComposerInput: true,
            providerSwitchClaim: claim,
            dischargesRestartRecovery: false,
            clearsLiveComposerStateOnPreparedSend: false,
            promotedQueueID: id,
            promotedDispatchObservation: promotedDispatchObservation,
            onCanonicalRecoveryHandled: { canonicalRecoveryAlreadyHandled = true },
            scheduledProviderSwitchSubmission: { [self] task in
                asyncTaskTransferred = true
                let tracked = runtimeSessionStore.continuation.trackProducer(for: session) {
                    let asyncResult = await task.value
                    settlePromotionIngress(asyncResult)
                }
                if tracked == nil {
                    task.cancel()
                    settlePromotionIngress(.blocked(message: Self.staleComposerSubmitTargetMessage))
                }
            }
        )
        if !asyncTaskTransferred {
            settlePromotionIngress(result)
        } else {
            updateBindingsFromSession(session)
            persistenceRuntime.scheduleSave(for: tabID)
            requestUIRefresh(tabID: tabID, urgent: true)
        }
        return result
    }
}
