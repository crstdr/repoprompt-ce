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

        init(
            userItem: AgentChatItem,
            localComposerCandidate: UUID?,
            anchorRollback: AgentTurnUserAnchorRollbackState,
            abortedBeforeNotifications: Bool = false
        ) {
            self.userItem = userItem
            self.localComposerCandidate = localComposerCandidate
            self.anchorRollback = anchorRollback
            self.abortedBeforeNotifications = abortedBeforeNotifications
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
                    || turn.workflow != nil
                else { return nil }
                return RestorableEntry(
                    id: instruction.id,
                    rawDraftText: draft,
                    taggedFileAttachments: turn.taggedFileAttachments,
                    workflow: turn.workflow,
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
            onAfterAppendShouldAbort: ((_ publicationStillOwnsRow: Bool) -> Bool)? = nil
        )
        /// Materializing a deferred local-composer turn at turn-boundary continuation or Codex fallback dispatch.
        case deferredQueueMaterialization(
            turn: AgentQueuedComposerTurn,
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

    private weak var scope: AgentSessionRuntimeStore.Scope?

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    /// Single scope-owned composer acceptance seam shared across ordinary submission,
    /// deferred queue materialization (canonical, compatibility, Codex), and instruction-wait delivery.
    func acceptTurn(
        session: AgentTabSession,
        mode: AcceptanceMode
    ) -> AcceptedTurn {
        guard let owner = scope else {
            let fallbackItem: AgentChatItem = switch mode {
            case let .ordinarySubmission(userItem, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                userItem
            case let .deferredQueueMaterialization(turn, _),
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
        let onAfterAppendShouldAbort: ((_ publicationStillOwnsRow: Bool) -> Bool)?

        switch mode {
        case let .ordinarySubmission(
            item, rawDraftText, localInput, managed, codexAttemptID, origin,
            restorationWorkflow, publication, host, rAudit, aeAudit, rpAudit, routerSettings, shouldCancelWake, abortCheck
        ):
            userItem = item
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
            dischargesRestartRecovery = localInput && managed == nil && codexAttemptID == nil
            onAfterAppendShouldAbort = abortCheck

        case let .deferredQueueMaterialization(turn, routerSettings):
            userItem = makeDeferredUserItem(from: turn, session: session)
            isLocalComposerInput = true
            isManagedTurn = false
            hasCodexAttemptID = false
            composerOrigin = .localComposer
            restorationSelectedWorkflow = turn.workflow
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
            onAfterAppendShouldAbort = nil

        case let .instructionWaitDelivery(turn, routerSettings):
            userItem = makeDeferredUserItem(from: turn, session: session)
            isLocalComposerInput = true
            isManagedTurn = false
            hasCodexAttemptID = false
            composerOrigin = .localComposer
            restorationSelectedWorkflow = turn.workflow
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
            onAfterAppendShouldAbort = nil
        }

        if !isManagedTurn {
            autoSelectTaggedFiles?(session.tabID, rawTextForAutoSelect, taggedFilesForAutoSelect)
        }

        owner.linkExecution?.agentSelfCompactCancelForAcceptedLocalInput(session)
        session.noteAcceptedTaskInput()

        let anchorRollback = owner.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
        session.appendItem(userItem)
        if isLocalComposerInput, !isManagedTurn, !hasCodexAttemptID {
            session.composerStartCancellation?.recordOptimisticInput(
                userItem.id, on: session, workflow: restorationSelectedWorkflow
            )
        }

        let publicationStillOwnsRow = canonicalPublication.map {
            canonicalHost?.scope.membership(of: session)?.identity == $0.membership.identity
                && session.sourceItemsRevision == $0.expectedSourceRevision
                && session.items.last == $0.item
        } ?? true
        let hasSubstantiveText = !userItem.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let localComposerCandidate = composerOrigin == .localComposer && isLocalComposerInput
            && !isManagedTurn && !hasCodexAttemptID && hasSubstantiveText && publicationStillOwnsRow
            ? session.registerLocalComposerCandidate(itemID: userItem.id, at: session.items.count - 1)
            : nil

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
        owner.persistence.scheduleSave(for: session)

        return AcceptedTurn(
            userItem: userItem,
            localComposerCandidate: localComposerCandidate,
            anchorRollback: anchorRollback
        )
    }

    /// Fenced rollback of an exact materialized deferred `.user` row when dispatch is definitively
    /// known not to have reached the provider. Refuses rollback if the binding changed or non-error
    /// transcript activity already followed the row.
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
              session.items[(index + 1)...].allSatisfy({ $0.kind == .error })
        else {
            session.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
            return false
        }
        _ = session.removeItem(at: index)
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

        var seenPaths = Set(session.pendingTaggedFileAttachments.map(\.relativePath))
        let restoredTags = entries
            .flatMap(\.taggedFileAttachments)
            .filter { seenPaths.insert($0.relativePath).inserted }
        if !restoredTags.isEmpty {
            session.pendingTaggedFileAttachments = restoredTags + session.pendingTaggedFileAttachments
        }

        if session.selectedWorkflow == nil,
           let workflowEntry = entries.first(where: { $0.workflow != nil }),
           let workflow = workflowEntry.workflow,
           workflowEntry.workflowMutationGeneration == nil
           || session.userWorkflowSelectionMutationGeneration == workflowEntry.workflowMutationGeneration
        {
            session.selectedWorkflow = workflow
        }

        let orderedDrafts = entries
            .map(\.rawDraftText)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !orderedDrafts.isEmpty {
            let combined = orderedDrafts.joined(separator: "\n")
            owner.drafts.restore(
                tabID: session.tabID,
                text: combined,
                message: message,
                strategy: .prependAlways
            )
        }

        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        owner.persistence.scheduleSave(for: session)
    }

    private func makeDeferredUserItem(from turn: AgentQueuedComposerTurn, session: AgentTabSession) -> AgentChatItem {
        AgentChatItem.user(
            turn.displayText,
            attachments: [],
            taggedFileAttachments: turn.taggedFileAttachments,
            sequenceIndex: session.nextSequenceIndex,
            workflow: turn.workflow,
            dispatchedProviderText: turn.repromptedText != nil ? turn.composedBaseText : nil
        )
    }
}
