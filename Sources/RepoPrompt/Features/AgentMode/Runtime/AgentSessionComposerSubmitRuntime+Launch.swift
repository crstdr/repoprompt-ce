import Foundation

extension AgentSessionComposerSubmitRuntime {
    /// Original publication evidence only. It cannot admit a command after revocation.
    struct PublicationCleanup {
        let attemptID: UUID
        let membership: AgentSessionRuntimeStore.Membership
        let item: AgentChatItem
        let expectedSourceRevision: Int
        let draftGeneration: UInt64
        let workflowGeneration: UInt64
    }

    func captureCanonicalPublication(
        claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost, item: AgentChatItem
    ) -> PublicationCleanup? {
        let owner = claim.scope
        let session = claim.sourceSession
        guard owner.submissions === self, host.scope === owner, owner.executableHost === host,
              host.workspaceActivation?.isCurrent == true, isCurrent(claim),
              let command = claim.command, command.writer.scope === owner,
              command.writer.session === session, command.isCurrent,
              let membership = owner.membership(of: session), !session.items.contains(where: { $0.id == item.id })
        else { return nil }
        return .init(
            attemptID: claim.attempt.id,
            membership: membership,
            item: item,
            expectedSourceRevision: session.sourceItemsRevision &+ 1,
            draftGeneration: session.draftMutationGeneration,
            workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
    }

    /// An immutable submitted payload, not an admission or a second submission ledger.
    struct PreparedTurn {
        let publication: PublicationCleanup
        let message: String
        let attachments: [AgentFileAttachment]
        let taggedFiles: [AgentTaggedFileAttachment]
        let providerTaggedFiles: [AgentTaggedFileAttachment]
        let userItemID: UUID
        let draftText: String
        let workflow: AgentWorkflowDefinition?
        let workflowMutationGeneration: UInt64?
        let anchorRollback: AgentTurnUserAnchorRollbackState
        let autoEffortSelection: AutoEffortTurnSelection?
        let options: AgentDirectRunStartOptions
        let providerSwitchPreparation: AgentProviderSwitchSendPreparation?
        var promotedQueueID: UUID?
        var promotedDispatchObservation: AgentRunDispatchObservation?
    }

    /// Refusal recovery consumes only the original publication evidence, not fresh admission.
    /// A changed transcript/composer is retained instead of guessing which successor bytes to undo.
    @discardableResult
    func rollbackCanonicalPublication(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, message: String
    ) -> Bool {
        let owner = claim.scope
        let session = claim.sourceSession
        let receipt = turn.publication
        guard owner.submissions === self, claim.attempt.id == receipt.attemptID,
              owner.membership(of: session)?.identity == receipt.membership.identity,
              turn.userItemID == receipt.item.id,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              session.items.contains(receipt.item),
              session.draftMutationGeneration == receipt.draftGeneration
              || (session.draftText.isEmpty && session.draftMutationGeneration == claim.cancellation.ownedDraftClearGeneration),
              session.userWorkflowSelectionMutationGeneration == receipt.workflowGeneration
        else { return false }
        // Preserve owed user data before row removal can synchronously notify a presenter.
        let originalDraftIsStillPresent = session.draftMutationGeneration == receipt.draftGeneration
            && session.draftText == turn.draftText
        let draft = claim.cancellation.didRestoreDraft || originalDraftIsStillPresent
            ? "" : (claim.cancellation.takeOwedDraftForRecovery() ?? turn.draftText)
        guard owner.drafts.restoreRejectedSubmission(
            session: session, draftText: draft,
            attachments: turn.attachments, taggedFiles: turn.taggedFiles,
            workflow: turn.workflow, workflowMutationGeneration: turn.workflowMutationGeneration, message: message
        ), owner.membership(of: session)?.identity == receipt.membership.identity,
        session.sourceItemsRevision == receipt.expectedSourceRevision,
        let index = session.items.firstIndex(of: receipt.item)
        else { return false }
        owner.turnTiming.rollbackAgentTurnUserAnchor(turn.anchorRollback, session: session)
        guard owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              session.items.indices.contains(index), session.items[index] == receipt.item,
              session.removeItem(at: index) != nil else { return false }
        guard owner.membership(of: session)?.identity == receipt.membership.identity else { return true }
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        if owner.membership(of: session)?.identity == receipt.membership.identity { owner.persistence.scheduleSave(for: session) }
        return true
    }

    enum CanonicalSubmission {
        case queued(Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>)
        case refused(recovered: Bool)
    }

    /// Pin the existing claim, host and writer in the scheduling turn. The producer does not
    /// consult a presenter after the serial gate, and its cleanup cannot target a recycled tab.
    func submitCanonicalTurn(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        rejectedPresentation: ((String) -> Void)? = nil
    ) -> CanonicalSubmission {
        let owner = claim.scope
        let session = claim.sourceSession
        guard owner.submissions === self, host.scope === owner, owner.executableHost === host,
              host.workspaceActivation?.isCurrent == true, isCurrent(claim),
              let command = claim.command, command.writer.session === session,
              command.writer.scope === owner, command.isCurrent,
              let membership = owner.membership(of: session), membership.identity == turn.publication.membership.identity,
              claim.attempt.id == turn.publication.attemptID,
              session.sourceItemsRevision == turn.publication.expectedSourceRevision,
              session.items.contains(turn.publication.item)
        else {
            return .refused(recovered: rollbackCanonicalPublication(
                turn, claim: claim, message: "The originating submission changed before provider dispatch."
            ))
        }
        let agent = session.selectedAgent
        let stop = turn.options.stopFence ?? claim.cancellation.pendingStartFence(for: session)
            ?? AgentRunStartStopFence(session: session)
        let ticket = agent == .codexExec ? session.codexDispatchSerialGate.issueTicket() : nil
        let fallback = ticket.map { ticket in
            AgentTabSession.CodexFallbackSubmissionContext(
                queueID: turn.promotedQueueID ?? UUID(), providerText: turn.message, attachments: turn.attachments,
                taggedFileAttachments: turn.taggedFiles, draftText: turn.draftText,
                optimisticUserItemID: turn.userItemID, origin: .manual, dispatchTicket: ticket,
                stopFence: stop, isLocalUserInput: true
            )
        }
        claim.cancellation.retainProducer()
        return .queued(Task { [self, host] in
            defer { claim.cancellation.releaseProducer() }
            let startupOutcome: AgentRunStartOutcomeRecorder? = if turn.promotedDispatchObservation != nil
                || (agent == .antigravity && turn.providerSwitchPreparation != nil)
            {
                {
                    let recorder = AgentRunStartOutcomeRecorder()
                    recorder.dispatchObservation = turn.promotedDispatchObservation
                    return recorder
                }()
            } else { nil }
            var queuedIntoCodexFallback = false
            defer {
                if !queuedIntoCodexFallback {
                    turn.promotedDispatchObservation?.finish()
                }
                if let promotedQueueID = turn.promotedQueueID {
                    session.clearPreDispatchMaterializedUserItem(queueID: promotedQueueID)
                    session.releaseContinuationOwnedQueuedTurn(id: promotedQueueID)
                }
                if startupOutcome?.outcome.didStart != true {
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained)
                }
            }
            if let ticket {
                guard await session.codexDispatchSerialGate.awaitTurn(ticket) else { return .cancelled }
            }
            defer { if let ticket { session.codexDispatchSerialGate.finish(ticket) } }
            var options = turn.options
            options.stopFence = stop
            startupOutcome?.recoverUnwrittenProviderSwitch = { dispatch in
                await owner.linkExecution?.providerSwitchRecoverUnwrittenDispatch(
                    session: session, dispatchID: dispatch, inputID: turn.userItemID
                ) {
                    let message = "Too long to send with the handover."
                    guard self.rollbackCanonicalPublication(turn, claim: claim, message: message) else { return }
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .rolledBack)
                    rejectedPresentation?(message)
                }
            }
            let result: CodexAgentModeCoordinator.NativeSendOutcome? = if command.isCurrent, isCurrent(claim), session.selectedAgent == agent,
                                                                          stop.permitsStart(of: session), !Task.isCancelled
            {
                if !agent.usesClaudeNativeRuntime,
                   let refusal = AgentSessionAttachmentRuntime.activeSendRefusal(for: session, attachments: turn.attachments)
                {
                    .preDispatchRejected(message: refusal)
                } else {
                    await host.startCanonicalRequest(
                        command: command, message: turn.message, attachments: turn.attachments,
                        taggedFileAttachments: turn.providerTaggedFiles, codexFallbackContext: fallback,
                        autoEffortSelection: turn.autoEffortSelection, options: options, outcome: startupOutcome,
                        providerSwitchPreparation: turn.providerSwitchPreparation
                    )
                }
            } else {
                .preDispatchRejected(message: "The originating session changed before provider dispatch.")
            }
            if case .queuedFallback? = result {
                queuedIntoCodexFallback = true
                return result
            }
            // Pending-start Stop owns recovery before the provider acquires the input.
            guard !claim.cancellation.isWithdrawn else { return result }
            // Ordinary non-Codex startup keeps its retained-row settlement. A file-bearing
            // input or promoted queued turn explicitly refused before dispatch still owes the
            // composer its input.
            let filesRefused: Bool = if case .preDispatchRejected? = result { !turn.attachments.isEmpty } else { false }
            let promotedNotAttempted: Bool
            if let obs = turn.promotedDispatchObservation {
                if case .sent? = result {
                    promotedNotAttempted = false
                } else {
                    if startupOutcome?.outcome.didStart != true {
                        obs.finish()
                    }
                    promotedNotAttempted = await obs.outcome() == .notAttempted
                }
            } else {
                promotedNotAttempted = false
            }
            if agent == .codexExec || filesRefused || promotedNotAttempted {
                let message: String? = switch result {
                case let .preDispatchRejected(message)?: message
                case .cancelled?: "Codex send was cancelled before provider dispatch."
                default: promotedNotAttempted ? "Queued message was not dispatched to the provider." : nil
                }
                if let message, owner.membership(of: session)?.identity == membership.identity {
                    if rollbackCanonicalPublication(turn, claim: claim, message: message) {
                        session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .rolledBack)
                        rejectedPresentation?(message)
                    } else if promotedNotAttempted, let promotedQueueID = turn.promotedQueueID,
                              owner.membership(of: session)?.identity == membership.identity
                    {
                        let bindingFence = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
                        let accepted = AgentSessionQueuedComposerRuntime.AcceptedTurn(
                            userItem: turn.publication.item,
                            localComposerCandidate: turn.options.localComposerCandidate,
                            anchorRollback: turn.anchorRollback
                        )
                        _ = owner.queuedComposer.rollbackExactMaterializedTurn(
                            session: session,
                            accepted: accepted,
                            expectedBinding: bindingFence
                        )
                        owner.queuedComposer.restoreQueuedTurnsFIFO(
                            [.init(
                                id: promotedQueueID,
                                rawDraftText: turn.draftText,
                                taggedFileAttachments: turn.taggedFiles,
                                workflow: turn.workflow,
                                workflowMutationGeneration: turn.workflowMutationGeneration
                            )],
                            to: session,
                            expectedBinding: bindingFence,
                            message: message
                        )
                        rejectedPresentation?(message)
                    } else if filesRefused, owner.membership(of: session)?.identity == membership.identity {
                        // Streaming may invalidate row rollback without taking ownership of unsent files.
                        let draft = claim.cancellation.didRestoreDraft || session.draftText == turn.draftText
                            ? "" : (claim.cancellation.takeOwedDraftForRecovery() ?? turn.draftText)
                        if owner.drafts.restoreRejectedSubmission(
                            session: session, draftText: draft, attachments: turn.attachments, taggedFiles: turn.taggedFiles,
                            workflow: turn.workflow, workflowMutationGeneration: turn.workflowMutationGeneration, message: message
                        ) {
                            rejectedPresentation?(message)
                        }
                    }
                } else if message == nil, owner.membership(of: session)?.identity == membership.identity {
                    session.deferredActiveAgentRunTimerRollback = nil
                }
            }
            return result
        })
    }
}
