import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct AgentPersistentBindingTransitionToken: Equatable {
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier
    let binding: AgentPersistentSessionBindingIdentity?
    let transitionGeneration: UInt64
    let sourceItemsRevision: Int

    @MainActor
    func matches(_ session: AgentTabSession) -> Bool {
        session.tabID == tabID && ObjectIdentifier(session) == sessionIdentity
            && session.persistentSessionBindingIdentity == binding
            && session.bindingTransitionGeneration == transitionGeneration
            && session.sourceItemsRevision == sourceItemsRevision
    }
}

/// Reads and commits persisted payloads for an exact runtime incarnation. Optional display
/// updates pass through the presentation owner; no attached UI is needed to earn readiness.
@MainActor
enum AgentSessionHydrationRuntime {
    /// An operation-local capture made before reading storage. A binding token alone survives
    /// removal/reacquisition of the same object; the existing writer incarnation does not.
    @MainActor
    struct Attempt {
        let writer: AgentSessionRuntimeStore.Writer
        let transition: AgentPersistentBindingTransitionToken

        static func capture(
            _ session: AgentTabSession,
            in scope: AgentSessionRuntimeStore.Scope,
            transition: AgentPersistentBindingTransitionToken
        ) -> Attempt? {
            guard let binding = transition.binding,
                  let workspaceID = binding.workspaceID,
                  case let .unique(writer) = scope.resolveWriter(sessionID: binding.sessionID, expectedWorkspaceID: workspaceID),
                  writer.scope === scope, writer.session === session
            else { return nil }
            let attempt = Self(writer: writer, transition: transition)
            return attempt.ownsBinding ? attempt : nil
        }

        /// Revision drift is classified separately, and field application itself advances the
        /// revision. Neither permits an old operation to acquire a successor's writer.
        var ownsBinding: Bool {
            let session = writer.session
            return writer.isCurrent && !writer.scope.isRetiring
                && session.tabID == transition.tabID
                && ObjectIdentifier(session) == transition.sessionIdentity
                && session.persistentSessionBindingIdentity == transition.binding
                && session.bindingTransitionGeneration == transition.transitionGeneration
        }

        var isCurrent: Bool {
            ownsBinding && transition.matches(writer.session)
        }
    }

    enum ReadOutcome {
        case payload(AgentSessionHydrationPayload)
        case missing
        case failed(Error)
        case cancelled(Error?)
        // Candidates only: the presenter must still own its exact presentation attempt.
        case sourceSuperseded
        case localProjection(Error?)
        case obsolete
    }

    /// Runs on the caller's task so cancellation retains the loader's existing meaning.
    /// Reading never grants readiness; the same writer must separately commit its outcome.
    static func read(
        _ request: AgentSessionHydrationRequest,
        attempt: Attempt,
        dataService: AgentSessionDataService
    ) async -> ReadOutcome {
        guard attempt.ownsBinding,
              request.tabID == attempt.transition.tabID,
              request.sessionID == attempt.transition.binding?.sessionID,
              request.workspace.id == attempt.writer.identity.workspaceID
        else { return .obsolete }
        do {
            let payload = try await dataService.preparePersistedHydration(request)
            guard attempt.ownsBinding else { return .obsolete }
            // Revision drift is interpreted before cancellation/nil. A cancelled drift keeps
            // the local projection without manufacturing a terminal restoration proof.
            guard attempt.isCurrent else {
                return Task.isCancelled ? .localProjection(nil) : .sourceSuperseded
            }
            guard !Task.isCancelled else { return .cancelled(nil) }
            return payload.map(ReadOutcome.payload) ?? .missing
        } catch {
            print("[AgentSessionHydrationRuntime] Failed to load session: \(error)")
            guard attempt.ownsBinding else { return .obsolete }
            guard attempt.isCurrent else { return .localProjection(error) }
            return error is CancellationError || Task.isCancelled ? .cancelled(error) : .failed(error)
        }
    }

    /// Commits only the original writer's terminal proof, before its compatibility latch.
    /// Source supersession additionally requires the caller's current presentation-attempt
    /// check; it alone may settle despite revision drift. This is not a retry or payload apply.
    @discardableResult
    static func settleTerminal(_ attempt: Attempt, reason: AgentSessionRestorationReadiness.Failure) -> Bool {
        let canSettle = reason == .sourceRevisionSuperseded
            ? attempt.ownsBinding && !attempt.isCurrent
            : attempt.isCurrent
        guard canSettle else { return false }
        let session = attempt.writer.session
        session.recordRestorationTerminal(reason)
        session.hasLoadedPersistedState = true
        return true
    }

    /// Evidence of a full field application, qualified to one binding. Callers finish
    /// synchronous provider repairs before publishing readiness through the existing authority.
    struct AppliedPayload {
        fileprivate let attempt: Attempt

        @MainActor
        @discardableResult
        func commitReadiness() -> Bool {
            guard attempt.ownsBinding else { return false }
            let session = attempt.writer.session
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            guard session.qualifiedRestorationReadiness.isAuthoritative else { return false }
            session.hasLoadedPersistedState = true
            let scope = attempt.writer.scope
            scope.installedInteractions?.adoptReadyApprovalPayload(for: session)
            if attempt.ownsBinding, session.oversight.periodicIdleWakeEnabled,
               let runtime = scope.linkExecution,
               let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID)
            {
                runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
            }
            return true
        }
    }

    struct ComputerUseRestorePreflight {
        let intent: AgentSession.ComputerUseIntent
        let epoch: UUID
        let preferenceRevision: UInt64
        let passed: Bool
    }

    static func preflightComputerUseRestore(
        for persisted: AgentSession, workspace: WorkspaceModel, codex: CodexAgentModeCoordinator
    ) async -> ComputerUseRestorePreflight? {
        guard let intent = persisted.computerUseIntent, !Task.isCancelled, !workspace.isSystemWorkspace,
              CodexComputerUseWorkflow.masterEnabled, persisted.purpose == nil, persisted.parentSessionID == nil,
              persisted.ownedSubagentOf == nil, persisted.createdByOverseerSessionID == nil, !persisted.isMCPOriginated
        else { return nil }
        let settings = GlobalSettingsStore.shared
        let epoch = AppDomainRuntimeComposition.computerUseHelper.policyEpoch
        let revision = settings.computerUsePreferenceRevision
        switch intent {
        case .codexPromptingOnly:
            guard CodexComputerUseWorkflow.isEnabled else { return nil }
        case .helperPromptingOnly:
            guard settings.computerUseHelperPolicy.enabled, let consent = persisted.computerUseHelperConsentID,
                  consent == settings.computerUseHelperConsentID else { return nil }
        }
        var passed = await codex.computerUseRuntimeRequirementMessage() == nil
        if passed, intent == .helperPromptingOnly, !Task.isCancelled {
            passed = await AgentSessionDataService.shared.prepareRestrictedChildLookup(for: workspace)
        }
        return .init(intent: intent, epoch: epoch, preferenceRevision: revision, passed: passed)
    }

    /// Called with no suspension after the exact payload earns restoration readiness.
    static func restoreComputerUse(
        from persisted: AgentSession, preflight: ComputerUseRestorePreflight?,
        attempt: Attempt, workspace: WorkspaceModel, codex: CodexAgentModeCoordinator
    ) {
        guard let intent = persisted.computerUseIntent, !Task.isCancelled, attempt.ownsBinding,
              workspace.id == attempt.writer.identity.workspaceID, persisted.id == attempt.writer.identity.sessionID
        else { return }
        let writer = attempt.writer
        let session = writer.session
        guard session.computerUseRestoreDecision != writer.identity,
              session.codexComputerUseArmingRequestID == nil, session.computerUseParentRequestID == nil else { return }
        let helper = AppDomainRuntimeComposition.computerUseHelper
        defer {
            session.computerUseRestoreDecision = writer.identity
            session.isDirty = true
            writer.scope.persistence.scheduleSave(for: session)
            writer.scope.presentation.requestUIRefresh(for: session, urgent: true)
        }
        let parent = session.computerUseParentIdentity
        let isDirect = intent == .codexPromptingOnly
        func eligible() -> Bool {
            guard let preflight, preflight.intent == intent, preflight.passed,
                  case .success = writer.admitCommand(),
                  !writer.scope.hasComputerUseRestoreVeto(for: writer.identity),
                  session.qualifiedRestorationReadiness.isAuthoritative, session.canRememberComputerUse,
                  helper.policyEpoch == preflight.epoch,
                  GlobalSettingsStore.shared.computerUsePreferenceRevision == preflight.preferenceRevision,
                  persisted.agentKind == session.selectedAgent.rawValue,
                  session.pendingCodexComputerUseActivation == nil, session.computerUseParentGrant == nil,
                  !session.runState.isActive, session.operationAdmissionFailureMessage == nil
            else { return false }
            if isDirect { return session.canRememberDirectComputerUse }
            return GlobalSettingsStore.shared.computerUseHelperPolicy.enabled && parent != nil
                && persisted.computerUseHelperConsentID != nil
                && persisted.computerUseHelperConsentID == GlobalSettingsStore.shared.computerUseHelperConsentID
                && persisted.agentModel == session.selectedModelRaw
        }
        guard eligible() else { return }
        if isDirect {
            _ = codex.restorePromptingComputerUse(for: writer)
        } else if let parent {
            let identity = writer.identity
            session.computerUseParentGrant = helper.issueGrant(for: parent) { [weak scope = writer.scope, weak session] in
                guard let session, session.canRememberComputerUse,
                      case let .unique(current)? = scope?.resolveWriter(sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID)
                else { return false }
                guard current.identity == identity, current.session === session,
                      case .success = current.admitCommand() else { return false }
                return true
            }
        }
    }

    struct Selection {
        let agent: AgentProviderKind
        let modelRaw: String
        let explicitReasoningEffortRaw: String?
    }

    static func selection(
        for payload: AgentSessionHydrationPayload,
        availability: AgentModelCatalog.AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]?
    ) -> Selection {
        let persisted = payload.persistedSession
        let agent = payload.normalizedSelection.agent
        var model = payload.normalizedSelection.modelRaw
        var effort: String?
        if agent == .codexExec,
           let raw = persisted.agentModel, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            model = AgentCodexSelectionPolicy.normalizedModelRaw(from: raw)
            effort = CodexReasoningEffort.parse(persisted.agentReasoningEffort)?.rawValue
                ?? CodexModelSpecifier(raw: raw).reasoningEffort?.rawValue
        }
        if !AgentModelCatalog.isValid(rawModel: model, for: agent, availability: availability, codexDynamicModels: codexDynamicModels) {
            model = AgentModelCatalog.defaultModelRaw(for: agent, availability: availability, codexDynamicModels: codexDynamicModels)
        }
        return .init(agent: agent, modelRaw: model, explicitReasoningEffortRaw: effort)
    }

    /// Commits an app-composed hydration through its original writer. Provider repair owners
    /// remain concrete dependencies; presentation is optional and cannot grant readiness.
    /// The cold saved-target loader deliberately keeps its separate apply/readiness path.
    @discardableResult
    static func commit(
        _ payload: AgentSessionHydrationPayload,
        attempt: Attempt,
        selection: Selection,
        codexPolicy: AgentCodexSelectionPolicy,
        indexedPlacement: AgentSessionIndexEntry?,
        codex: CodexAgentModeCoordinator,
        claude: ClaudeAgentModeCoordinator
    ) -> Bool {
        let scope = attempt.writer.scope
        let session = attempt.writer.session
        guard let applied = apply(
            payload, attempt: attempt, selection: selection, codexPolicy: codexPolicy,
            indexedPlacement: indexedPlacement, usage: scope.usage
        ) else { return false }
        // Field application advances the source revision. Subsequent stages must check the
        // incarnation/binding, not the pre-application source revision. Recheck after each
        // synchronous external callback; this does not fence mutations inside those owners.
        guard attempt.ownsBinding else { return false }
        scope.attachments.repairRetainedAttachmentPathsAfterHydration(session, sessionID: payload.sessionID)
        guard attempt.ownsBinding else { return false }
        scope.presentation.hydrationProjected(session, event: .sortDate(payload.lastUserMessageAt))
        guard attempt.ownsBinding else { return false }
        if session.selectedAgent == .codexExec {
            codex.reconcilePersistedCodexCommandStatusIfNeeded(session: session)
        }
        guard attempt.ownsBinding else { return false }
        scope.presentation.hydrationProjected(session, event: .restored(payload.restoredIndexEntry))
        guard attempt.ownsBinding else { return false }
        if payload.needsReloadMigrationSave { scope.persistence.scheduleSave(for: session) }
        guard applied.commitReadiness() else { return false }
        if let linkExecution = scope.linkExecution,
           let acceptedID = payload.persistedSession.providerSwitchAcceptedID
        {
            linkExecution.providerSwitchConfirmationHydrated(session, acceptedID: acceptedID)
        }
        restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        if attempt.ownsBinding, session.selectedAgent.usesClaudeTooling {
            _ = claude.currentClaudeEffortLevel(for: session)
        }
        return true
    }

    /// Restores restart-recovered queued composer messages into editable draft state after hydration.
    /// Keeps `session.persistedQueuedComposerRecovery` intact until the user sends or clears the draft
    /// so a second restart never drops unconsumed messages.
    static func restoreAdoptedComposerQueueRecoveryIfNeeded(
        for session: AgentTabSession,
        scope: AgentSessionRuntimeStore.Scope
    ) {
        guard !session.pendingHydratedComposerQueueRecovery.isEmpty else { return }
        let entries = session.pendingHydratedComposerQueueRecovery
        session.pendingHydratedComposerQueueRecovery.removeAll()
        let restoredTags = scope.queuedComposer.mergeRestoredTaggedFiles(
            entries.flatMap(\.taggedFileAttachments),
            into: session,
            prepend: true
        )
        var restoredWorkflow: AgentWorkflowDefinition?
        var restoredWorkflowPillIndex: Int?
        let resolvedWorkflows: [AgentWorkflowDefinition?] = entries.map { entry in
            entry.workflowID.flatMap { scope.queuedComposer.resolveWorkflow(id: $0) }
        }
        if session.selectedWorkflow == nil,
           let pillIndex = resolvedWorkflows.indices.first(where: { resolvedWorkflows[$0] != nil }),
           let resolved = resolvedWorkflows[pillIndex]
        {
            session.selectedWorkflow = resolved
            restoredWorkflow = resolved
            restoredWorkflowPillIndex = pillIndex
        }
        var orderedDrafts: [String] = []
        for (index, entry) in entries.enumerated() {
            let trimmed = entry.rawDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                orderedDrafts.append(trimmed)
            } else if index != restoredWorkflowPillIndex, let resolved = resolvedWorkflows[index] {
                orderedDrafts.append(AgentSessionQueuedComposerRuntime.workflowOnlyFallbackDraftLine(for: resolved))
            }
        }
        let combinedDraft = orderedDrafts.joined(separator: "\n")
        if !combinedDraft.isEmpty {
            scope.drafts.restore(
                tabID: session.tabID,
                text: combinedDraft,
                message: AgentTabSession.restartedQueueRecoveryMessage,
                strategy: .prependAlways
            )
        } else if !restoredTags.isEmpty || restoredWorkflow != nil {
            scope.drafts.restore(
                tabID: session.tabID,
                text: scope.drafts.text(for: session.tabID),
                message: AgentTabSession.restartedQueueRecoveryMessage,
                strategy: .replaceAlways
            )
        }
        if !restoredTags.isEmpty || restoredWorkflow != nil {
            session.isDirty = true
            scope.presentation.bindingChanged(session)
            scope.presentation.requestUIRefresh(for: session, urgent: true)
        }
    }

    static func restoreLinkState(from persisted: AgentSession, to session: AgentTabSession) {
        session.oversight.autoWakeOnUpdates = persisted.autoWakeOnOversightUpdates
        session.oversight.autoWakeTargetSessionIDs = persisted.agentSessionLinkAutoWakeTargetSessionIDs
        session.oversight.routineWakeIntervalEnabled = persisted.routineWakeIntervalEnabled
        session.oversight.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(persisted.routineWakeIntervalSeconds)
        session.oversight.periodicIdleWakeEnabled = persisted.periodicIdleWakeEnabled
        session.oversight.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(persisted.periodicIdleWakeIntervalSeconds)
    }

    static func restoreCodexMetadata(from persisted: AgentSession, to session: AgentTabSession) {
        if persisted.codexConversationID == nil || session.codexConversationID != persisted.codexConversationID || session.codexRolloutPath != persisted.codexRolloutPath {
            session.clearCodexConversationIdentity()
        }
        session.codexConversationID = persisted.codexConversationID
        session.codexRolloutPath = persisted.codexRolloutPath
        session.providerCleanupHandle = persisted.resolvedProviderCleanupHandle
        session.codexModel = persisted.codexModel
        session.codexReasoningEffort = persisted.codexReasoningEffort
        session.codexContextUsage = AgentContextUsage(
            modelContextWindow: persisted.codexContextWindow,
            lastTotalTokens: persisted.codexLastTotalTokens,
            totalTotalTokens: persisted.codexTotalTotalTokens
        )
        if session.selectedAgent == .codexExec {
            session.codexNeedsReconnect = persisted.codexConversationID != nil || persisted.codexRolloutPath != nil
        }
    }

    @discardableResult
    static func apply(
        _ payload: AgentSessionHydrationPayload,
        attempt: Attempt,
        selection: Selection,
        codexPolicy: AgentCodexSelectionPolicy,
        indexedPlacement: AgentSessionIndexEntry?,
        usage: AgentSessionUsageRuntime
    ) -> AppliedPayload? {
        let session = attempt.writer.session
        let expected = attempt.transition
        guard attempt.isCurrent,
              expected.binding?.sessionID == payload.sessionID,
              payload.persistedSession.id == payload.sessionID,
              expected.binding?.workspaceID.map({ $0 == payload.sourceWorkspaceID }) ?? true,
              payload.persistedSession.workspaceID.map({ $0 == payload.sourceWorkspaceID }) ?? true,
              indexedPlacement?.purpose.map({ $0 == payload.persistedSession.purpose }) ?? true
        else { return nil }
        let persisted = payload.persistedSession
        session.setItemsSilently(payload.canonicalLiveItems, reason: .persistedSessionHydration)
        // Replacement may sanitize raw tool payloads. There is no suspension or competing
        // writer between it and this application of the matching prepared transcript.
        // The prepared presentation was built from the restored fields and the import policy,
        // not from the session's pre-hydration fields. A later mutation invalidates this proof.
        AgentSessionTranscriptRuntime.apply(
            payload.builtPresentation,
            preparedHydrationSyncState: .init(
                sourceItemsRevision: session.sourceItemsRevision,
                nextSequenceIndex: payload.transcript.nextSequenceIndex,
                runState: payload.normalizedRunState,
                selectedAgent: payload.normalizedSelection.agent,
                hidePendingQuestionToolCall: payload.preparedWithPendingQuestionUI,
                projectionProtection: payload.builtPresentation.projectionProtection
            ),
            to: session
        )
        session.hasSentFirstMessage = payload.transcript.turns.contains { $0.request != nil }
        session.purpose = persisted.purpose
        session.parentSessionID = persisted.parentSessionID
        session.createdByOverseerSessionID = persisted.createdByOverseerSessionID
        session.ownedSubagentOf = persisted.ownedSubagentOf
        // The index wins when placement changed while the payload was being read.
        session.organizationalParentID = indexedPlacement?.organizationalParentID ?? persisted.organizationalParentID
        session.delegationScopeID = indexedPlacement?.delegationScopeID ?? persisted.delegationScopeID
        session.isMCPOriginated = persisted.isMCPOriginated
        session.worktreeBindings = persisted.worktreeBindings
        session.worktreeMergeOperations = persisted.worktreeMergeOperations
        session.nextSequenceIndex = payload.transcript.nextSequenceIndex
        session.lastActivityAt = persisted.savedAt
        session.lastUserMessageAt = payload.lastUserMessageAt
        session.selectedAgent = selection.agent
        session.selectedModelRaw = selection.modelRaw
        session.acpModelParameterSelections = persisted.acpModelParameterSelections
        session.transcriptAnalyticsSnapshot.selectedAgent = selection.agent
        session.autoEditEnabled = persisted.autoEditEnabled
        restoreLinkState(from: persisted, to: session)
        if selection.agent == .claudeCode,
           let pinned = ClaudeAgentModeCoordinator.validatedMCPPinnedEffort(
               modelRaw: selection.modelRaw, agentKind: selection.agent,
               pinnedEffortRaw: persisted.agentReasoningEffort
                   ?? ClaudeModelSpecifier(raw: selection.modelRaw).explicitEffortLevel?.rawValue,
               isMCPOriginated: persisted.isMCPOriginated
           )
        {
            session.selectedReasoningEffortRaw = pinned.rawValue
        } else if selection.agent == .codexExec {
            session.selectedModelRaw = AgentCodexSelectionPolicy.normalizedModelRaw(from: selection.modelRaw)
            session.selectedReasoningEffortRaw = codexPolicy.reasoningEffort(
                modelRaw: selection.modelRaw, explicitRaw: selection.explicitReasoningEffortRaw
            )?.rawValue
        } else {
            session.selectedReasoningEffortRaw = nil
        }
        // A pending seed approves an exact provider/model tuple, not the catalog fallback.
        if persisted.pendingHandoffProviderSwitchDelivery != nil,
           let rawAgent = persisted.agentKind, let agent = AgentProviderKind(rawValue: rawAgent),
           let model = persisted.agentModel, !model.isEmpty
        {
            session.selectedAgent = agent
            session.selectedModelRaw = model
        }
        session.runState = payload.normalizedRunState
        session.providerSessionID = persisted.providerSessionID
        session.providerCleanupHandle = persisted.resolvedProviderCleanupHandle
        session.providerTokenUsageByTurn = persisted.providerTokenUsageByTurn
        session.automationTurnAudit = persisted.automationTurnAudit
        session.providerSwitchConfirmationSaveFailed = false
        session.pendingHandoff = .init(
            payload: persisted.pendingHandoffPayload, createdAt: persisted.pendingHandoffCreatedAt,
            sourceItemID: persisted.pendingHandoffSourceItemID,
            defersProviderLockUntilSend: persisted.pendingHandoffDefersProviderLockUntilSend,
            isStagedForSend: false,
            awaitsLocalClaudeOverflowInput: persisted.pendingHandoffAwaitsLocalClaudeOverflowInput == true && persisted.pendingHandoffPayload?.isEmpty == false,
            executionLocationFailure: persisted.pendingHandoffExecutionLocationFailure,
            providerSwitchDelivery: persisted.pendingHandoffProviderSwitchDelivery,
            providerSwitchAcceptedID: persisted.providerSwitchAcceptedID
        )
        session.selfCompactState = persisted.selfCompactState ?? .init()
        session.selfCompactPersistenceWarning = persisted.selfCompactPersistenceWarning
        if let activeID = session.activeAgentSessionID, activeID != persisted.id {
            session.resetComposerQueueRecoveryAndDispositionState()
        }
        if let persistedQueue = persisted.pendingComposerQueueRecovery, !persistedQueue.isEmpty {
            _ = session.adoptPersistedComposerQueueRecovery(persistedQueue)
        } else {
            session.recordPersistedComposerQueueRecoveryOnDisk([])
        }
        session.contextWindowCapacity = persisted.contextWindowCapacity
        session.claudeWakeCompactionSpentConversation = persisted.claudeWakeCompactionSpentConversation
        session.claudeAutoCompactWindowTokens = nil
        restoreCodexMetadata(from: persisted, to: session)
        switch session.selectedAgent {
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            session.contextCompactedAt = session.providerTokenUsageByTurn.last(where: { $0.contextCompacted })?.timestamp
            if session.codexContextUsage?.lastTotalTokens == nil || session.contextCompactedAt != nil {
                let capacity = usage.claudeContextUsageEstimator.verifiedCapacity(reported: nil, session: session)
                let displayedWindow = session.codexContextUsage?.modelContextWindow ?? capacity
                if var rebuilt = AgentSessionUsageRuntime.contextUsageFromClaudeProviderTokens(
                    session.providerTokenUsageByTurn, modelContextWindow: capacity
                ) {
                    rebuilt.modelContextWindow = displayedWindow
                    session.codexContextUsage = rebuilt
                } else if !session.providerTokenUsageByTurn.isEmpty, let displayedWindow {
                    session.codexContextUsage = AgentContextUsage(modelContextWindow: displayedWindow, lastTotalTokens: nil, totalTotalTokens: nil)
                } else {
                    session.codexContextUsage = nil
                }
            }
        case .codexExec, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            break
        }
        session.contextUsageSnapshot = ContextUsageSnapshot.fromAgentContextUsage(
            session.codexContextUsage, source: .persistedTurns,
            confidence: session.codexContextUsage?.lastTotalTokens != nil ? .bestEffort : .inferred,
            compactedAt: session.contextCompactedAt
        )
        if payload.needsReloadMigrationSave { session.isDirty = true }
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling ? persisted.agentReasoningEffort : nil
        // No suspension separates currency verification and the full field application.
        // The caller retains this proof while completing synchronous provider repairs.
        return AppliedPayload(attempt: attempt)
    }
}
