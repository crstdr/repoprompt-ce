import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Live-view-model regressions for the cross-session send transaction.
///
/// The reducer, envelope, and bridge suites cover the transaction's *inputs*; this suite covers the
/// ordering and non-consumption guarantees that only exist once a real `AgentModeViewModel`, a real
/// composer claim, and real persistence are in play. Codex reports its own send outcome,
/// while Claude/ACP report physical dispatch separately from run startup.
@MainActor
final class AgentSessionLinkSendTransactionLiveTests: XCTestCase {
    // MARK: - Configuration-only model transaction

    private func advertiseModel(_ raw: String = "test-native:high", agent: AgentProviderKind = .claudeCode) -> String {
        AgentModelCatalogRuntime.shared.record([
            AgentModelOption(
                rawValue: raw,
                displayName: "Test model",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        ], for: agent, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: agent))
        return AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: raw).rawValue
    }

    private func setModel(
        _ fixture: Fixture, modelID: String,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = {
            .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
        },
        fence: @MainActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkModelOutcome {
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSetModel(
            to: fixture.candidate, modelID: modelID, liveness: liveness,
            availability: { .init() }, reauthorize: fence
        )
    }

    func testRoleModelSelectionUsesRealTransactionAndCannotChangeProviderOrReviveLease() async throws {
        for crossProvider in [false, true] {
            for revoked in [false, true] {
                let fixture = try makeFixture()
                defer { fixture.session.saveDebounceTask?.cancel() }
                let agent: AgentProviderKind = crossProvider ? .codexExec : .claudeCode
                _ = advertiseModel("test-native:high", agent: agent)
                defer { AgentModelCatalogRuntime.shared.invalidate(agent) }
                let before = fixture.session.selectedModelRaw
                let generation = fixture.session.saveRequestGeneration
                let result = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSetModel(
                    to: fixture.candidate, modelID: "explore",
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    availability: { .init() },
                    roleSelectionProvider: { _, _ in .init(agent: agent, modelRaw: "test-native:high") },
                    reauthorize: { revoked ? .managementRevoked : .committed }
                )
                if crossProvider {
                    guard case let .refused(_, message, _) = result else { return XCTFail("Cross-provider role must refuse") }
                    XCTAssertTrue(message.contains("same-agent"))
                } else if revoked {
                    guard case .blocked(.managementRevoked) = result else { return XCTFail("Original revoked lease must refuse") }
                } else {
                    guard case let .accepted(receipt) = result else { return XCTFail("Role must use real model commit") }
                    XCTAssertEqual(receipt.modelID, "claudeCode:test-native:high")
                    continue
                }
                XCTAssertEqual(fixture.session.selectedModelRaw, before)
                XCTAssertEqual(fixture.session.saveRequestGeneration, generation)
                XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            }
        }
    }

    func testModelRefusalOffersOnlyBoundedAdvertisedSameAgentAlternatives() async throws {
        let fixture = try makeFixture()
        let catalog = AgentModelCatalogRuntime.shared
        defer { catalog.invalidate(.claudeCode) }
        let options = (0 ..< 20).map { index in
            AgentModelOption(
                rawValue: "alternative-\(index)",
                displayName: "Alternative",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        }
        catalog.record(options, for: .claudeCode, generation: catalog.productionGeneration(for: .claudeCode))
        let before = fixture.session.selectedModelRaw
        let outcome = await setModel(fixture, modelID: "claudeCode:not-advertised")
        guard case let .refused(code, _, alternatives) = outcome else { return XCTFail("Expected catalog refusal") }
        XCTAssertEqual(code, "model_not_advertised")
        XCTAssertEqual(alternatives.count, 8)
        for id in alternatives {
            XCTAssertTrue(id.hasPrefix("claudeCode:"))
            XCTAssertNoThrow(try catalog.selection(id, availability: .init()))
        }
        XCTAssertEqual(fixture.session.selectedModelRaw, before)
    }

    func testSetModelChangesOnlyNextTurnConfigurationAndPreservesStagedHandoff() async throws {
        let fixture = try makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let modelID = advertiseModel()
        fixture.session.pendingHandoff = AgentModeViewModel.PendingHandoffState(
            payload: "staged handoff", createdAt: Date(timeIntervalSince1970: 10), sourceItemID: UUID(),
            defersProviderLockUntilSend: true, isStagedForSend: true
        )
        fixture.session.acpModelParameterSelections = [.init(
            providerID: .openCode, baseModelRaw: "vendor/old", kind: .thinking,
            configID: "effort", valueRaw: "high"
        )]
        fixture.session.codexConversationID = "preserved-thread"
        fixture.session.providerSessionID = "preserved-native"
        fixture.session.draftText = "local draft"
        let handoff = fixture.session.pendingHandoff
        let pins = fixture.session.acpModelParameterSelections
        let binding = fixture.session.persistentSessionBindingIdentity
        let saveGeneration = fixture.session.saveRequestGeneration
        let globals = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        guard case let .accepted(receipt) = await setModel(fixture, modelID: modelID) else {
            return XCTFail("Expected configuration acceptance")
        }
        XCTAssertTrue(receipt.changed)
        XCTAssertEqual(receipt.modelID, modelID)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, "high")
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, fixture.session.selectedModelRaw)
        XCTAssertEqual(fixture.viewModel.ui.composer.props.selectedModelRaw, fixture.session.selectedModelRaw)
        XCTAssertEqual(fixture.viewModel.ui.composer.props.selectedReasoningEffortDisplayName, "High")
        XCTAssertFalse(fixture.viewModel.isRestoringState)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertEqual(fixture.session.acpModelParameterSelections, pins)
        XCTAssertEqual(fixture.session.persistentSessionBindingIdentity, binding)
        XCTAssertEqual(fixture.session.codexConversationID, "preserved-thread")
        XCTAssertEqual(fixture.session.providerSessionID, "preserved-native")
        XCTAssertEqual(fixture.session.draftText, "local draft")
        XCTAssertEqual(UserDefaults.standard.dictionaryRepresentation() as NSDictionary, globals)
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertNil(fixture.session.runID)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration + 1)
        XCTAssertFalse(fixture.events.contains(.save), "Only schedule persistence; never flush inside set_model")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        guard case let .accepted(noop) = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected no-op") }
        XCTAssertFalse(noop.changed)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration + 1)
    }

    func testModelTabIndexTracksNestedEditsReplacementAmbiguityAndActiveWorkspace() throws {
        let fixture = try makeFixture()
        let manager = fixture.manager
        let workspaceID = fixture.candidate.workspaceID
        let tabID = fixture.candidate.tabID
        let original = try XCTUnwrap(manager.activeWorkspace)
        XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.activeAgentSessionID, fixture.candidate.sessionID)
        manager.workspaces[0].composeTabs.insert(ComposeTabState(id: UUID(), name: "Before"), at: 0)
        XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.activeAgentSessionID, fixture.candidate.sessionID)
        manager.workspaces[0].composeTabs.removeLast()
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
        manager.workspaces = [original]
        manager.workspaces[0].composeTabs.append(original.composeTabs[0])
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "Duplicate tabs are not last-wins")
        manager.workspaces = [original, original]
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "Duplicate workspaces are not last-wins")
        manager.workspaces = [original]
        XCTAssertNotNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
        manager.activeWorkspace = nil
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "An indexed inactive workspace is not a live model endpoint")
        manager.activeWorkspace = original
        XCTAssertNotNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
    }

    func testModelCandidatesUseConfigurationFreeProviderLabels() throws {
        let fixture = try makeFixture()
        for agent: AgentProviderKind in [.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
            fixture.session.selectedAgent = agent
            let candidate = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkModelCandidate(for: fixture.candidate.domainEndpoint))
            XCTAssertEqual(candidate.providerDisplayName, agent.rawValue, "Model admission must not load a compatible backend's configured display name")
            XCTAssertNil(candidate.locationLabel)
            XCTAssertEqual(candidate.domainEndpoint, fixture.candidate.domainEndpoint)
        }
    }

    func testSetModelRejectsCrossAgentBeforeColdCatalogueAdmission() async throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .codexExec
        AgentModelCatalogRuntime.shared.invalidate(.devin)
        let originalModel = fixture.session.selectedModelRaw
        let originalEffort = fixture.session.selectedReasoningEffortRaw
        let saveGeneration = fixture.session.saveRequestGeneration
        var fenceCount = 0
        let result = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSetModel(
            to: fixture.candidate, modelID: "devin:default",
            liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
            availability: { .init(devinAvailable: true) },
            reauthorize: {
                fenceCount += 1
                return .committed
            }
        )
        guard case let .refused(_, message, _) = result else { return XCTFail("Expected same-agent refusal") }
        XCTAssertTrue(message.contains("set_model cannot change agent kind (current: codexExec)"))
        XCTAssertTrue(message.contains("Usable same-agent model_ids:"))
        XCTAssertTrue(message.contains("roles_only: false"))
        XCTAssertEqual(fenceCount, 0)
        XCTAssertEqual(fixture.session.selectedModelRaw, originalModel)
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, originalEffort)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSetModelRejectsRuntimeBindingReplacementDuringFinalFence() async throws {
        let fixture = try makeFixture()
        let original = fixture.session.selectedModelRaw
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: modelID, fence: {
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            ))
            return .committed
        })
        guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Replaced binding must lose final fence") }
        XCTAssertEqual(fixture.session.selectedModelRaw, original)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSetModelUsesWriterWithoutPresentationAndDoesNotElectFromSidebar() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let runtime = fixture.viewModel.linkExecutionRuntime
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        let presentation = command.writer.scope.presentation
        let attachment = presentation.attach(fixture.session, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in },
            turnComplete: { _ in }, turnFailed: { _, _ in }
        ))
        presentation.detach(attachment)
        let projectedModel = fixture.viewModel.selectedModelRaw
        let modelID = advertiseModel()
        let result = await setModel(fixture, modelID: modelID, fence: {
            // The sidebar is only a projection; the supplied liveness proof and runtime binding
            // remain current. It must not replace the exact writer's command admission.
            fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
            return .committed
        })
        guard case .accepted = result else { return XCTFail("Detached writer must commit configuration") }
        XCTAssertTrue(command.isCurrent)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, projectedModel, "Detached presentation is not required for the commit")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testProgrammaticComposerClaimIgnoresLocalWorkspaceSwitchAndSidebarProjection() throws {
        let fixture = try makeFixture()
        defer {
            fixture.viewModel.test_setWorkspaceSwitchInFlight(false)
            fixture.session.saveDebounceTask?.cancel()
        }
        let runtime = fixture.viewModel.linkExecutionRuntime
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        fixture.session.draftText = "untouched local draft"
        let generation = fixture.session.draftMutationGeneration
        fixture.viewModel.test_setWorkspaceSwitchInFlight(true)
        fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
        XCTAssertTrue(command.isCurrent)
        XCTAssertNil(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        let target = try XCTUnwrap(runtime.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        let claim = try XCTUnwrap(runtime.claimComposerSubmitAttempt(attempt))
        XCTAssertTrue(runtime.composerSubmitClaimIsCurrent(claim))
        XCTAssertEqual(fixture.session.draftText, "untouched local draft")
        XCTAssertEqual(fixture.session.draftMutationGeneration, generation)
        XCTAssertTrue(runtime.releaseComposerSubmitClaim(claim))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testTerminalMaterializationUsesWriterWhileSidebarMismatchStillRefusesPresentation() async throws {
        let fixture = try makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        let command = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(fixture.candidate))
        XCTAssertTrue(fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session))
        fixture.session.appendItem(.user("terminal request", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.session.appendItem(.assistant("terminal answer", sequenceIndex: fixture.session.nextSequenceIndex))
        let pending = fixture.session.derivedTranscriptRefreshTask
        fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
        XCTAssertTrue(command.isCurrent)
        XCTAssertFalse(fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session))

        command.writer.scope.observation.prepareTerminalPublication(for: fixture.session)
        XCTAssertNil(fixture.session.derivedTranscriptRefreshTask)
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: fixture.session)
        XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(
            for: fixture.session, projectionProtection: protection
        ))
        XCTAssertFalse(fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session))
        await pending?.value
    }

    func testSetModelRejectsRetirementDuringReauthorizationWithoutPartialCommit() async throws {
        let fixture = try makeFixture()
        let command = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(fixture.candidate))
        let beforeModel = fixture.session.selectedModelRaw
        let beforeEffort = fixture.session.selectedReasoningEffortRaw
        let beforeSave = fixture.session.saveRequestGeneration
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: modelID, fence: {
            command.writer.scope.beginRetirement()
            return .committed
        })
        guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Retirement must refuse new configuration") }
        XCTAssertTrue(command.writer.isCurrent)
        XCTAssertFalse(command.isCurrent)
        XCTAssertEqual(fixture.session.selectedModelRaw, beforeModel)
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, beforeEffort)
        XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testDelegatedEffortRequiresLeaseAndExactWriterAtCommit() throws {
        for boundary in ["current", "revoked", "rebound"] {
            let fixture = try makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            let runtime = fixture.viewModel.linkExecutionRuntime
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let beforeEffort = fixture.session.selectedReasoningEffortRaw
            let beforeClaudeEffort = fixture.session.selectedClaudeEffortRaw
            let beforeSave = fixture.session.saveRequestGeneration
            let effort = try XCTUnwrap(AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: fixture.session.selectedModelRaw, agentKind: fixture.session.selectedAgent
            ).map(\.rawValue).first { $0 != beforeClaudeEffort })
            let result = runtime.delegationSetReasoningEffort(command: command, effort: effort) {
                if boundary == "rebound" {
                    XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                        sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
                    ))
                }
                return boundary != "revoked"
            }
            if boundary == "current" {
                guard case .applied(changed: true, _) = result else { return XCTFail("Exact writer should accept effort") }
                XCTAssertEqual(fixture.session.selectedClaudeEffortRaw, effort)
                XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, effort)
                XCTAssertEqual(fixture.viewModel.selectedReasoningEffortRaw, effort)
                XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave + 1)
            } else {
                guard case .blocked = result else { return XCTFail("\(boundary) must refuse effort") }
                XCTAssertEqual(fixture.session.selectedClaudeEffortRaw, beforeClaudeEffort)
                XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, beforeEffort)
                XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave)
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelNoopStillRefusesBusyAndPostFenceReadinessLoss() async throws {
        let blockers: [(String, (AgentModeViewModel.TabSession) -> Void)] = [
            ("run", { $0.runState = .running }),
            ("follow-up", { $0.mcpFollowUpRunPending = true }),
            ("location", { $0.isChangingExecutionLocation = true })
        ]
        for (label, block) in blockers {
            for duringFence in [false, true] {
                let fixture = try makeFixture()
                let modelID = advertiseModel()
                fixture.session.selectedModelRaw = "test-native:high"
                fixture.session.selectedReasoningEffortRaw = "high"
                if !duringFence { block(fixture.session) }
                var fences = 0
                let result = await setModel(fixture, modelID: modelID, fence: {
                    fences += 1
                    if duringFence { block(fixture.session) }
                    return .committed
                })
                guard case .blocked(.targetNotIdle) = result else { return XCTFail("\(label): expected idle refusal") }
                XCTAssertEqual(fences, duringFence ? 1 : 0, label)
                XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
                XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
                fixture.session.runState = .idle
                fixture.session.mcpFollowUpRunPending = false
                fixture.session.isChangingExecutionLocation = false
            }
        }
        AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
    }

    func testSetModelRechecksCatalogueAndExactLivenessAfterFinalFence() async throws {
        for removeCatalogue in [false, true] {
            let fixture = try makeFixture()
            let before = fixture.session.selectedModelRaw
            let modelID = advertiseModel()
            var live = true
            let result = await setModel(fixture, modelID: modelID, liveness: {
                .init(observerEndpointIsLive: live, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }) {
                if removeCatalogue { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                else { live = false }
                return .committed
            }
            if removeCatalogue {
                guard case .refused = result else { return XCTFail("Missing catalogue must fail closed") }
            } else {
                guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Stale endpoint must fail closed") }
            }
            XCTAssertEqual(fixture.session.selectedModelRaw, before)
            XCTAssertFalse(fixture.events.contains(.save))
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelBackgroundSelectionDoesNotFocusOrOverwriteActiveBindings() async throws {
        let fixture = try makeFixture()
        let modelID = advertiseModel()
        defer { fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let otherTab = UUID()
        fixture.viewModel.test_setCurrentTabIDOverride(otherTab)
        let oldModel = fixture.viewModel.selectedModelRaw
        guard case .accepted = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected acceptance") }
        XCTAssertEqual(fixture.viewModel.currentTabID, otherTab)
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, oldModel)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
    }

    func testSetModelLosesToComposerClaimDuringFinalHop() async throws {
        let fixture = try makeFixture()
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let before = fixture.session.selectedModelRaw
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "local")
        let result = await setModel(fixture, modelID: modelID, fence: {
            guard case .claimed = fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                XCTFail("Fixture must acquire real composer claim")
                return .linkRevoked
            }
            return .committed
        })
        guard case .blocked(.targetNotIdle) = result else { return XCTFail("A concurrent ordinary send must win") }
        XCTAssertEqual(fixture.session.selectedModelRaw, before)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertFalse(fixture.events.contains(.save))
    }

    // MARK: - Fixture

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let events: LiveSendEventLog
        let driftHook: LiveSendDriftHook
        let codexEvents: LifecycleRecorder
    }

    /// Lets a test land a lifecycle change inside the delivery flush.
    ///
    /// The flush is the transaction's last await before provider dispatch, so it is exactly where a
    /// close, in-place rebind, or workspace switch can slip between the durable commit and the turn
    /// start.
    @MainActor
    final class LiveSendDriftHook {
        var duringDeliveryFlush: (() -> Void)?
        var duringProviderConstruction: (() -> Void)?
    }

    private var retainedViewModels: [AgentModeViewModel] = []

    override func tearDown() {
        retainedViewModels.removeAll()
        super.tearDown()
    }

    private func makeFixture(
        saverBehavior: LiveSendEventLog.SaverBehavior = .succeed,
        acpProvider: AgentSessionLinkCapturingACPProvider? = nil,
        claudeSendFailure: NativeAgentRuntimeControllerError? = nil,
        claudeSupportsPhysicalSend: Bool = false,
        restoredWorkspace: WorkspaceModel? = nil,
        restoredSessionID: UUID? = nil
    ) throws -> Fixture {
        let events = LiveSendEventLog()
        let codexEvents = LifecycleRecorder()
        let driftHook = LiveSendDriftHook()
        let tabID = restoredWorkspace?.activeComposeTabID ?? UUID()
        let fileManager = WorkspaceFilesViewModel()
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { acpProvider != nil }
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = restoredWorkspace ?? WorkspaceModel(
            name: "Cross-session send",
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)],
            activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace

        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                events.record(.providerControllerCreated)
                return LifecycleNoopCodexController(recorder: codexEvents)
            },
            claudeControllerFactory: { _, _, _, _ in
                events.record(.providerControllerCreated)
                driftHook.duringProviderConstruction?()
                return LiveSendStubNativeController(
                    supportsPhysicalSend: claudeSupportsPhysicalSend, sendFailure: claudeSendFailure,
                    onSendEntry: { events.record(.providerSendEntered) }, onSend: { events.record(.providerMessageSent) },
                    onPayload: { events.recordPayload($0) }
                )
            },
            acpProviderFactory: { _, _ in acpProvider },
            acpControllerFactory: { provider, request in
                events.record(.providerControllerCreated)
                return try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
            },
            // No real MCP policy work: the transaction only needs the runner to reach its provider
            // handoff, and a real installer would do network/process work in the background.
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: acpProvider == nil ? nil : prompt
        )
        retainedViewModels.append(viewModel)
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { agentSession, _, _ in
            let saveIndex = events.recordSave(items: agentSession.toLiveItems())
            // Runs *inside* the delivery flush, which is the only await between the durable commit
            // and provider dispatch. It is where a close, rebind, or workspace switch actually lands.
            if saveIndex == 0 { driftHook.duringDeliveryFlush?() }
            switch saverBehavior {
            case .succeed:
                break
            case .fail:
                throw LiveSendEventLog.SaveFailure()
            case .failFirst:
                if saveIndex == 0 { throw LiveSendEventLog.SaveFailure() }
            }
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString).json")
        }

        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        // This transaction starts from an existing restored session, not an unfinished allocation.
        let sessionID = restoredSessionID ?? UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        if restoredSessionID == nil {
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertNil(session.operationAdmissionFailureMessage)
        }
        let candidate = try XCTUnwrap(
            viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Build API",
                isWindowClosing: false
            ),
            "expected a live oversight endpoint candidate"
        )

        return Fixture(
            viewModel: viewModel,
            manager: manager,
            workspaceID: workspace.id,
            tabID: tabID,
            sessionID: sessionID,
            session: session,
            candidate: candidate,
            events: events,
            driftHook: driftHook,
            codexEvents: codexEvents
        )
    }

    /// A synthetic observer incarnation. The observer normally lives in another window, so these
    /// suites never need it to be locally resolvable — only stable and exact.
    private static let observerEndpoint = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2,
        workspaceID: UUID(),
        tabID: UUID(),
        sessionID: UUID(),
        persistentBindingGeneration: UUID(),
        bindingTransitionGeneration: 1
    )

    /// Both endpoints live and the target window open: the ordinary case.
    private static let liveLiveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true,
        targetEndpointIsLive: true,
        targetWindowIsClosing: false
    )

    private func makeRequest(
        message: String = "Please rerun the failing test.",
        workflow: AgentWorkflowDefinition? = nil
    ) -> AgentSessionLinkSendRequest {
        AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning",
            message: message,
            workflow: workflow
        )
    }

    private func send(
        _ fixture: Fixture,
        request: AgentSessionLinkSendRequest? = nil,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = { liveLiveness },
        commit: @escaping @MainActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkSendTransactionOutcome {
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSend(
            to: fixture.candidate,
            request: request ?? makeRequest(),
            liveness: liveness,
            commitAuthorization: commit
        )
    }

    // MARK: - Durable acceptance and start reporting

    func testAgentsMapIdleVisualClaudeDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualCodexDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .codexExec, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualClaudeFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualCodexFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .codexExec, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualAntigravityDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualAntigravityFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualAntigravityLateFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .closeAfterPromptProof)
    }

    func testAgentsMapIdleVisualSecondaryRootChangeDuringInputPreparation() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .changeRootAfterAugmentation)
    }

    func testAgentsMapIdleVisualClaudeDefiniteNoWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .claudeDefiniteNoWrite)
    }

    func testAgentsMapIdleVisualClaudeUnconfirmedWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .claudeUnconfirmedWrite)
    }

    func testAgentsMapIdleVisualAntigravityUnconfirmedWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpUnconfirmedWrite)
    }

    func testAgentsMapIdleVisualAntigravityWaitsForPromptAcceptance() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .delayedACPAcceptance)
    }

    func testExternalClientIdleVisualDispatchAcrossProviders() async throws {
        for agent in [AgentProviderKind.claudeCode, .codexExec, .antigravity] {
            try await assertAgentsMapIdleDispatch(agent: agent, scenario: .dispatch, metadata: .init(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>"))
        }
    }

    private enum VisualDispatchScenario {
        case dispatch, closeDuringConstruction, closeAfterPromptProof, changeRootAfterAugmentation
        case claudeDefiniteNoWrite, claudeUnconfirmedWrite, acpUnconfirmedWrite, delayedACPAcceptance

        var expectedDispatch: Bool {
            self == .dispatch || self == .delayedACPAcceptance
        }

        var expectedWrite: Bool {
            expectedDispatch || self == .claudeUnconfirmedWrite || self == .acpUnconfirmedWrite
        }

        var expectedReason: AgentsMapDirectSend.Reason? {
            if expectedDispatch { return nil }
            if expectedWrite { return .init(.outcomeUnknown, acceptanceUnknown: true) }
            return .init(.dispatchFailed)
        }
    }

    private func assertAgentsMapIdleDispatch(agent: AgentProviderKind, scenario: VisualDispatchScenario, metadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map")) async throws {
        let provider: AgentSessionLinkCapturingACPProvider?
        var rpcLog: URL?
        var gate: AgentSessionLinkACPResponseGate?
        if agent == .antigravity {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
            let script = try AgentSessionLinkACPServerScript.write(to: directory)
            let log = directory.appendingPathComponent("rpc.jsonl")
            rpcLog = log
            var environment = ["ACP_RPC_LOG": log.path]
            if scenario == .acpUnconfirmedWrite { environment["ACP_FAIL_METHOD"] = "session/prompt" }
            if scenario == .delayedACPAcceptance {
                let responseGate = try AgentSessionLinkACPResponseGate(directory: directory)
                gate = responseGate
                environment["ACP_HOLD_METHOD"] = "session/prompt"
                environment["ACP_RESPONSE_GATE"] = responseGate.path
            }
            provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: environment)
        } else { provider = nil }
        defer { gate?.release() }
        let claudeFailure: NativeAgentRuntimeControllerError? = switch scenario {
        case .claudeDefiniteNoWrite: .configurationNotCurrent
        case .claudeUnconfirmedWrite: .inputWriteFailed("injected ambiguous write")
        default: nil
        }
        let fixture = try makeFixture(acpProvider: provider, claudeSendFailure: claudeFailure, claudeSupportsPhysicalSend: agent == .claudeCode)
        fixture.session.selectedAgent = agent
        let model = fixture.viewModel
        // The real run service still owns startup and dispatch. Supply the fake MCP transport's
        // routing acknowledgement and PID-policy arming, not an override of run acceptance.
        model.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }, expectedPIDPolicyArmer: { _ in true })
        let resident = try XCTUnwrap(model.mcpResidentTarget(sessionID: fixture.sessionID, requiringLoadedState: true))
        let writer = try XCTUnwrap(model.agentsMapResidentWriter(resident))
        let endpoint = resident.endpoint
        if agent == .claudeCode {
            let connectionID = UUID()
            model.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
                guard windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
                return .init(
                    runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                )
            }
            model.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
                token.connectionID == connectionID && tabID == endpoint.tabID
            }
        }
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        var windowCurrent = true
        var driftReached = false
        if scenario == .closeAfterPromptProof {
            model.runService.testAtACPStartupBoundary = { boundary in
                if boundary == .providerInputProved {
                    driftReached = true
                    windowCurrent = false
                }
            }
        }
        if scenario == .changeRootAfterAugmentation {
            let primary = FileManager.default.currentDirectoryPath
            let secondary = try XCTUnwrap(rpcLog?.deletingLastPathComponent().path)
            let index = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            fixture.manager.workspaces[index].repoPaths = [primary, secondary]
            XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [primary, secondary])
            model.test_afterProviderInputAugmentation = {
                driftReached = true
                fixture.manager.workspaces[index].repoPaths = [primary]
                XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [primary])
                XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.workspaceID)
                XCTAssertTrue(writer.isCurrent)
            }
        }
        defer {
            model.runService.testAtACPStartupBoundary = nil
            model.test_afterProviderInputAugmentation = nil
        }
        let requestID = UUID()
        var responseCompleted = false
        let submission = Task { @MainActor in
            let reply = await model.agentsMapSubmitResidentTask(
                resident, incarnation: incarnation, requestID: requestID, text: "Run the test", writer: writer, externalInputMetadata: metadata,
                windowIsCurrent: {
                    windowCurrent && (scenario != .closeDuringConstruction || !fixture.events.contains(.providerControllerCreated))
                }
            )
            responseCompleted = true
            return reply
        }
        if let gate {
            try await gate.waitUntilEntered()
            XCTAssertFalse(responseCompleted, "A written ACP prompt is not yet an accepted prompt")
            gate.release()
        }
        let reply = await submission.value
        guard case let .receipt(id, status, accepted, persisted, dispatched, itemID, target, reason) = reply else {
            return XCTFail("Expected receipt")
        }
        XCTAssertEqual(id, requestID)
        XCTAssertEqual(status, scenario.expectedDispatch ? .sent : .error, "\(fixture.session.items.filter { $0.kind == .error }.map(\.text))")
        XCTAssertTrue(accepted)
        XCTAssertTrue(persisted)
        XCTAssertEqual(dispatched, scenario.expectedDispatch)
        XCTAssertEqual(target, incarnation)
        XCTAssertEqual(reason, scenario.expectedReason)
        let row = try XCTUnwrap(fixture.session.items.last { $0.kind == .user })
        XCTAssertEqual(itemID, row.id.uuidString)
        XCTAssertEqual(row.text, "Run the test")
        XCTAssertEqual(row.externalInputMetadata, metadata)
        XCTAssertNil(row.userInputOrigin)
        if scenario.expectedDispatch {
            XCTAssertTrue(row.dispatchedProviderText?.contains(AgentModeViewModel.externalClientMessageFrame("Run the test", context: metadata.context)) == true)
        }
        XCTAssertEqual(fixture.events.contains(.providerControllerCreated), scenario != .changeRootAfterAugmentation)
        if scenario == .closeAfterPromptProof || scenario == .changeRootAfterAugmentation { XCTAssertTrue(driftReached) }
        XCTAssertTrue(fixture.events.saveHappenedBeforeProviderStart())
        let sends: Int
        if let rpcLog {
            let trace = (try? String(contentsOf: rpcLog, encoding: .utf8)) ?? ""
            sends = trace.split(separator: "\n").count { line in
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      object["direction"] as? String == "request", let request = object["payload"] as? [String: Any] else { return false }
                return request["method"] as? String == "session/prompt"
            }
        } else if agent == .codexExec {
            sends = fixture.codexEvents.events.count(where: { $0 == "codex:send" })
        } else {
            sends = fixture.events.count(.providerMessageSent)
        }
        XCTAssertEqual(sends, scenario.expectedWrite ? 1 : 0)
        if agent == .claudeCode {
            XCTAssertEqual(fixture.events.contains(.providerSendEntered), scenario != .closeDuringConstruction)
        }
        await model.runService.cancelRun(tabID: fixture.tabID, session: fixture.session, completion: .terminalTeardownCompleted)
    }

    func testPeerQueueCapacityAndPausedBudgetRefusalDoNotPersistRows() async throws {
        let fixture = try makeFixture()
        let runtime = fixture.viewModel.linkExecutionRuntime
        let recipient = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let settings = GlobalSettingsStore.shared
        let wasPaused = settings.automaticWakesPaused()
        let wasEnabled = settings.agentMessagingEnabled()
        settings.setAgentMessagingEnabled(true)
        settings.setAutomaticWakesPaused(true, commit: false)
        defer {
            runtime.dropAllPeerMessages()
            settings.setAgentMessagingEnabled(wasEnabled)
            settings.setAutomaticWakesPaused(wasPaused, commit: false)
        }
        runtime.peerEndpointIsEligible = { _ in true }
        func makeEntry() -> AgentPeerMessageEntry {
            let sender = DomainAgentSessionLinkEndpointIdentity(
                windowID: recipient.windowID + 1, workspaceID: recipient.workspaceID,
                tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: recipient.persistentBindingGeneration,
                bindingTransitionGeneration: recipient.bindingTransitionGeneration
            )
            return .init(sender: sender, recipient: recipient, metadata: .init(origin: .peerAgent, sourceSessionID: sender.sessionID), body: "Peer input")
        }
        let first = makeEntry()
        let queued = await runtime.submitPeerMessage(first)
        XCTAssertEqual(queued, .queued(paused: true))
        let duplicate = await runtime.submitPeerMessage(first)
        XCTAssertEqual(duplicate, .refused(.messagePending))
        for _ in 1 ..< 8 {
            let outcome = await runtime.submitPeerMessage(makeEntry())
            XCTAssertEqual(outcome, .queued(paused: true))
        }
        let overCapacity = await runtime.submitPeerMessage(makeEntry())
        XCTAssertEqual(overCapacity, .refused(.messageQueueFull))
        for _ in 0 ..< 8 {
            XCTAssertTrue(runtime.peerTurnBudgets[recipient, default: AgentPeerTurnBudget()].reserve(currentEpoch: fixture.session.peerTurnBudgetEpoch))
        }
        let exhausted = await runtime.submitPeerMessage(makeEntry())
        XCTAssertEqual(exhausted, .refused(.turnBudgetExhausted))
        settings.setAgentMessagingEnabled(false)
        XCTAssertTrue(runtime.peerMessages.isEmpty)
        XCTAssertFalse(fixture.session.items.contains { $0.kind == .user })
    }

    func testPeerBudgetSurvivesReloadUntilRetainedComposerInput() async throws {
        for compacted in [false, true] {
            try await assertReloadedPeerBudget(compacted: compacted)
        }
    }

    func testReloadedPeerBudgetStopsAtCompactedComposerBoundary() async throws {
        try await assertReloadedPeerBudget(compacted: true, hasSavedHumanBoundary: true)
    }

    func testReloadedSevenPeerTurnsAndAgentsMapInputAllowOnlyOnePhysicalDispatch() async throws {
        for compacted in [false, true] {
            try await assertReloadedPeerBudget(compacted: compacted, dispatchEighth: true)
        }
    }

    private func assertReloadedPeerBudget(compacted: Bool, hasSavedHumanBoundary: Bool = false, dispatchEighth: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PeerBudget-\(UUID())")
        let tabID = UUID(), sessionID = UUID()
        let workspace = WorkspaceModel(
            name: "Peer budget",
            repoPaths: [],
            customStoragePath: root,
            composeTabs: [ComposeTabState(id: tabID)],
            activeComposeTabID: tabID
        )
        let service = AgentSessionDataService()
        let peer = AgentExternalInputMetadata(origin: .peerAgent, sourceSessionID: Self.observerEndpoint.sessionID)
        let requests = (0 ... 9).map { index in
            if dispatchEighth, index == 7 {
                return AgentChatItem.user("Agents Map input", sequenceIndex: index * 2, externalInputMetadata: .init(origin: .agentsMap))
            }
            return AgentChatItem.user(
                "Request \(index)", sequenceIndex: index * 2,
                userInputOrigin: hasSavedHumanBoundary && index == 8 ? .localComposer : nil,
                externalInputMetadata: index < 8 || (hasSavedHumanBoundary && index == 9) ? peer : nil
            )
        }
        let rows = requests.flatMap { [$0, AgentChatItem.assistant("Response", sequenceIndex: $0.sequenceIndex + 1)] }
        var transcript = AgentTranscriptIO.buildTranscript(from: rows, terminalState: .completed)
        if compacted {
            for index in 0 ..< (hasSavedHumanBoundary ? 9 : 6) {
                transcript.turns[index].retentionTier = .archived
            }
            transcript = AgentTranscriptCompactor.compact(transcript)
        }
        let saved = AgentSession(
            id: sessionID,
            workspaceID: workspace.id,
            composeTabID: tabID,
            name: "Peer budget",
            transcript: transcript,
            agentKind: "claudeCode",
            lastRunState: "completed"
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try await service.saveAgentSession(saved, for: workspace, preparation: .alreadyCanonicalTranscript)
        let loaded = try await service.preparePersistedHydration(.init(
            workspace: workspace, tabID: tabID, sessionID: sessionID, resolvedDisplayName: "Peer budget",
            hasPendingQuestionUI: false, transcriptViewportState: .init(isDetachedFromLiveBottom: false),
            isCompressedHistoryRevealed: false, initialPerformanceSnapshot: .empty
        ))
        let payload = try XCTUnwrap(loaded)
        let fixture = try makeFixture(claudeSupportsPhysicalSend: dispatchEighth, restoredWorkspace: workspace, restoredSessionID: sessionID)
        let session = fixture.session
        let runtime = fixture.viewModel.linkExecutionRuntime
        let scope = try XCTUnwrap(runtime.scope)
        defer {
            runtime.dropAllPeerMessages()
            session.saveDebounceTask?.cancel()
            scope.replaceSessions([:])
        }
        let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
            session, in: scope, transition: session.persistentBindingTransitionToken()
        ))
        let applied = try XCTUnwrap(AgentSessionHydrationRuntime.apply(
            payload, attempt: attempt, selection: .init(agent: .claudeCode, modelRaw: "sonnet", explicitReasoningEffortRaw: nil),
            codexPolicy: .init(options: [], defaultEffort: nil, lastUsed: nil), indexedPlacement: nil, usage: scope.usage
        ))
        XCTAssertTrue(applied.commitReadiness())
        XCTAssertTrue(runtime.peerTurnBudgets.isEmpty, "Hydration must not seed the budget")
        let peerCount = dispatchEighth ? 7 : (hasSavedHumanBoundary ? 9 : 8)
        XCTAssertEqual(session.transcript.turns.count(where: { $0.request?.externalInputMetadata?.origin == .peerAgent }), peerCount)
        XCTAssertEqual(session.items.count(where: { $0.externalInputMetadata?.origin == .peerAgent }), hasSavedHumanBoundary ? 1 : peerCount - (compacted ? 6 : 0))

        let recipient = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: tabID))
        let entry = AgentPeerMessageEntry(sender: Self.observerEndpoint, recipient: recipient, metadata: peer, body: "After reload")
        let settings = GlobalSettingsStore.shared
        let wasEnabled = settings.agentMessagingEnabled(), wasPaused = settings.automaticWakesPaused()
        settings.setAgentMessagingEnabled(true)
        settings.setAutomaticWakesPaused(true, commit: false)
        defer {
            runtime.dropAllPeerMessages()
            settings.setAgentMessagingEnabled(wasEnabled)
            settings.setAutomaticWakesPaused(wasPaused, commit: false)
        }
        runtime.peerEndpointIsEligible = { _ in true }
        if dispatchEighth {
            XCTAssertEqual(session.transcript.turns[7].request?.externalInputMetadata?.origin, .agentsMap)
            let events = fixture.events
            fixture.viewModel.test_setAgentSessionSaver { payload, _, count in
                _ = events.recordSave(items: payload.toLiveItems())
                return try await service.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            }
            configurePeerPhysicalRoute(fixture, recipient: recipient)
            settings.setAutomaticWakesPaused(false, commit: false)
            let eighth = await runtime.submitPeerMessage(entry)
            XCTAssertEqual(eighth, .sent)
            XCTAssertTrue(events.saveHappenedBeforeProviderStart())
            XCTAssertEqual(events.count(.providerMessageSent), 1)
            XCTAssertTrue(runtime.peerInFlight.isEmpty)
            XCTAssertTrue(runtime.peerMessages.isEmpty)
            XCTAssertEqual(runtime.peerTurnBudgets[recipient]?.count(currentEpoch: session.peerTurnBudgetEpoch), 8)
            let saves = events.count(.save)
            let ninth = await runtime.submitPeerMessage(.init(sender: entry.sender, recipient: recipient, metadata: peer, body: "Ninth peer request"))
            XCTAssertEqual(ninth, .refused(.turnBudgetExhausted))
            XCTAssertEqual(events.count(.save), saves)
            XCTAssertEqual(events.count(.providerMessageSent), 1)
            XCTAssertFalse(session.items.contains { $0.text == "Ninth peer request" })
            let persisted = try await service.loadAgentSession(from: file)
            let anchors = try XCTUnwrap(persisted.transcript).turns.compactMap(\.request)
            XCTAssertEqual(anchors.count(where: { $0.externalInputMetadata?.origin == .peerAgent }), 8)
            XCTAssertEqual(anchors.count(where: { $0.text == entry.body }), 1)
            XCTAssertFalse(anchors.contains { $0.text == "Ninth peer request" })
            await fixture.viewModel.runService.cancelRun(tabID: tabID, session: session, completion: .terminalTeardownCompleted)
            settings.setAutomaticWakesPaused(true, commit: false)
        } else {
            let outcome = await runtime.submitPeerMessage(entry)
            if hasSavedHumanBoundary {
                XCTAssertFalse(session.items.contains { $0.userInputOrigin == .localComposer })
                XCTAssertEqual(outcome, .queued(paused: true))
                XCTAssertEqual(runtime.peerTurnBudgets[recipient]?.count(currentEpoch: session.peerTurnBudgetEpoch), 1)
                return
            }
            XCTAssertEqual(outcome, .refused(.turnBudgetExhausted), "Compacted: \(compacted)")
            XCTAssertTrue(runtime.peerMessages.isEmpty)
        }

        let composer = AgentChatItem.user("Human follow-up", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(composer)
        let candidate = session.registerLocalComposerCandidate(itemID: composer.id, at: session.items.count - 1)
        XCTAssertTrue(session.settleLocalComposerOrigin(candidate, disposition: .retained))
        let afterHuman = await runtime.submitPeerMessage(entry)
        XCTAssertEqual(afterHuman, .queued(paused: true))
        XCTAssertEqual(runtime.peerTurnBudgets[recipient]?.count(currentEpoch: session.peerTurnBudgetEpoch), 0)
    }

    func testPeerFileMentionStaysLiteralAtPhysicalProviderBoundaryAndEighthTurnIsLast() async throws {
        try await assertPeerPhysicalBoundary(addInteractionDuringPreparation: false)
    }

    func testPeerInteractionArrivingDuringProviderPreparationPreventsPhysicalDispatch() async throws {
        try await assertPeerPhysicalBoundary(addInteractionDuringPreparation: true)
    }

    private func configurePeerPhysicalRoute(_ fixture: Fixture, recipient: DomainAgentSessionLinkEndpointIdentity) {
        let model = fixture.viewModel
        model.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }, expectedPIDPolicyArmer: { _ in true })
        let connectionID = UUID()
        model.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
            guard windowID == recipient.windowID, tabID == recipient.tabID else { return nil }
            return .init(runID: runID, observerEndpoint: recipient, connectionID: connectionID, routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1)
        }
        model.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
            token.connectionID == connectionID && tabID == recipient.tabID
        }
    }

    private func assertPeerPhysicalBoundary(addInteractionDuringPreparation: Bool) async throws {
        let fixture = try makeFixture(claudeSupportsPhysicalSend: true)
        let model = fixture.viewModel
        let runtime = model.linkExecutionRuntime
        let recipient = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let sender = Self.observerEndpoint
        let settings = GlobalSettingsStore.shared
        let priorEnabled = settings.agentMessagingEnabled()
        let priorPaused = settings.automaticWakesPaused()
        settings.setAgentMessagingEnabled(true)
        settings.setAutomaticWakesPaused(false, commit: false)
        defer {
            settings.setAgentMessagingEnabled(priorEnabled)
            settings.setAutomaticWakesPaused(priorPaused, commit: false)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let secret = "fixture-sentinel-\(UUID().uuidString)"
        try secret.write(to: directory.appendingPathComponent("peer-readable.txt"), atomically: true, encoding: .utf8)
        let workspaceIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
        fixture.manager.workspaces[workspaceIndex].repoPaths = [directory.path]
        XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [directory.path])
        configurePeerPhysicalRoute(fixture, recipient: recipient)
        runtime.peerEndpointIsEligible = { $0 == recipient || $0 == sender }
        var augmentationRan = false
        runtime.commands.input.test_onUserInputAugmentation = { augmentationRan = true }
        var interactionInjected = false
        if addInteractionDuringPreparation {
            fixture.driftHook.duringProviderConstruction = {
                interactionInjected = true
                fixture.session.waitingPrompt = "Wait for the user"
            }
        }
        defer {
            runtime.commands.input.test_onUserInputAugmentation = nil
            fixture.driftHook.duringProviderConstruction = nil
        }
        let epoch = fixture.session.peerTurnBudgetEpoch
        for _ in 0 ..< 7 {
            XCTAssertTrue(runtime.peerTurnBudgets[recipient, default: AgentPeerTurnBudget()].reserve(currentEpoch: epoch))
        }
        let body = "Inspect @peer-readable.txt"
        let metadata = AgentExternalInputMetadata(origin: .peerAgent, sourceSessionID: sender.sessionID)
        let outcome = await runtime.submitPeerMessage(.init(sender: sender, recipient: recipient, metadata: metadata, body: body))
        XCTAssertFalse(augmentationRan, "Peer text must never enter user-input enrichment")
        XCTAssertEqual(interactionInjected, addInteractionDuringPreparation)
        if addInteractionDuringPreparation {
            XCTAssertEqual(outcome, .recordedNotStarted)
            XCTAssertNil(fixture.events.lastPayload())
        } else {
            XCTAssertEqual(outcome, .sent)
            let payload = try XCTUnwrap(fixture.events.lastPayload())
            XCTAssertTrue(payload.contains("<body>\(body)</body>"))
            XCTAssertFalse(payload.contains("<file_contents"))
            XCTAssertFalse(payload.contains(secret))
            let next = await runtime.submitPeerMessage(.init(sender: sender, recipient: recipient, metadata: metadata, body: body))
            XCTAssertEqual(next, .refused(.turnBudgetExhausted))
        }
        XCTAssertEqual(runtime.peerTurnBudgets[recipient]?.count(currentEpoch: epoch), 8)
        XCTAssertEqual(fixture.session.items.count(where: { $0.kind == .user }), 1)
        await model.runService.cancelRun(tabID: fixture.tabID, session: fixture.session, completion: .terminalTeardownCompleted)
    }

    func testPeerPersistenceFenceRetainsEighthRowWhenPolicyChangesDuringFlush() async throws {
        enum Drift: CaseIterable { case pause, disable, senderComputerUse, recipientComputerUse, interaction }
        let settings = GlobalSettingsStore.shared
        let wasPaused = settings.automaticWakesPaused()
        let wasEnabled = settings.agentMessagingEnabled()
        defer {
            settings.setAgentMessagingEnabled(wasEnabled)
            settings.setAutomaticWakesPaused(wasPaused, commit: false)
        }
        for drift in Drift.allCases {
            settings.setAgentMessagingEnabled(true)
            settings.setAutomaticWakesPaused(false, commit: false)
            let fixture = try makeFixture()
            let runtime = fixture.viewModel.linkExecutionRuntime
            let recipient = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            let sender = Self.observerEndpoint
            var senderIsEligible = true
            runtime.peerEndpointIsEligible = { endpoint in
                endpoint == sender ? senderIsEligible : !fixture.session.isExcludedFromOverseerMessages
            }
            defer { runtime.peerEndpointIsEligible = { _ in false } }
            fixture.driftHook.duringDeliveryFlush = {
                switch drift {
                case .pause: settings.setAutomaticWakesPaused(true, commit: false)
                case .disable: settings.setAgentMessagingEnabled(false)
                case .senderComputerUse: senderIsEligible = false
                case .recipientComputerUse: fixture.session.codexComputerUseArmingRequestID = UUID()
                case .interaction: fixture.session.waitingPrompt = "Wait for the user"
                }
            }
            let epoch = fixture.session.peerTurnBudgetEpoch
            for _ in 0 ..< 7 {
                XCTAssertTrue(runtime.peerTurnBudgets[recipient, default: AgentPeerTurnBudget()].reserve(currentEpoch: epoch))
            }
            let metadata = AgentExternalInputMetadata(origin: .peerAgent, sourceSessionID: sender.sessionID)
            let outcome = await runtime.submitPeerMessage(.init(sender: sender, recipient: recipient, metadata: metadata, body: "Peer input"))
            XCTAssertEqual(outcome, .recordedNotStarted, "\(drift)")
            XCTAssertTrue(fixture.events.contains(.save))
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            XCTAssertEqual(runtime.peerTurnBudgets[recipient]?.count(currentEpoch: epoch), 8)
            let rows = fixture.session.items.filter { $0.kind == .user }
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.externalInputMetadata, metadata)
            XCTAssertNil(rows.first?.userInputOrigin)
            fixture.driftHook.duringDeliveryFlush = nil
        }
    }

    func testDirectManagedHostPersistenceBoundarySurvivesRollbackAndCannotReopenSealedOwner() async throws {
        for afterSeal in [false, true] {
            let f = try makeFixture(saverBehavior: .failFirst)
            let owner = f.session.beginRunAttempt(source: "direct-host-terminal-window")
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            if afterSeal {
                f.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
            }
            let before = f.session.quietLedger.facts
            let target = try XCTUnwrap(f.viewModel.makeComposerSubmitTarget(tabID: f.tabID, session: f.session))
            let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
            guard case let .claimed(claim) = f.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                return XCTFail("Expected direct-host claim")
            }
            // Same persistence/start seam used by managed-host submissions, without fabricated link authority.
            let outcome = await f.viewModel.linkExecutionRuntime.persistAndStartNoncomposerTurn(
                session: f.session, tabID: f.tabID, workspaceID: f.workspaceID, claim: claim,
                displayText: "programmatic task", providerMessage: "programmatic task", workflow: nil,
                attribution: nil, stopFence: AgentRunStartStopFence(session: f.session), dispatchIsCurrent: { true }
            )
            guard case .blocked = outcome else { return XCTFail("Expected persistence rollback") }
            XCTAssertFalse(f.session.items.contains { $0.kind == .user })
            XCTAssertFalse(f.events.contains(.providerControllerCreated))
            if afterSeal {
                XCTAssertEqual(f.session.quietLedger.facts, before)
                XCTAssertEqual(before?.ordinaryThrough, 1, "A routine origin without an accepted declaration seals ordinary")
            } else {
                XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner))
                f.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
                XCTAssertEqual(f.session.quietLedger.facts?.ordinaryThrough, 1)
            }
        }
    }

    func testAcceptedProviderSwitchDoesNotBlockFreshLinkedOrNoncomposerInput() async throws {
        for saveFailed in [false, true] {
            for linked in [true, false] {
                let fixture = try makeFixture()
                let session = fixture.session
                let runtime = fixture.viewModel.linkExecutionRuntime
                let acceptedID = UUID()
                let carrier = "already accepted handover"
                let request = makeRequest()
                session.pendingHandoff = .init(payload: carrier, createdAt: Date(), providerSwitchDelivery: .sending)
                session.pendingHandoff.providerSwitchAcceptedID = acceptedID
                session.providerSwitchConfirmationSaveFailed = saveFailed

                let outcome: AgentSessionLinkSendTransactionOutcome
                if linked {
                    outcome = await send(fixture, request: request)
                } else {
                    let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: session))
                    let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
                    guard case let .claimed(claim) = fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                        return XCTFail("Expected direct-host claim")
                    }
                    outcome = await runtime.persistAndStartNoncomposerTurn(
                        session: session, tabID: fixture.tabID, workspaceID: fixture.workspaceID, claim: claim,
                        displayText: request.message, providerMessage: request.message, workflow: nil,
                        attribution: nil, stopFence: .init(session: session), dispatchIsCurrent: { true }
                    )
                }
                guard case let .delivered(delivery) = outcome else {
                    XCTFail("Known acceptance must allow fresh input, got \(outcome)")
                    continue
                }
                XCTAssertEqual(delivery.deliveryState, .runStarted)
                let rows = session.items.filter { $0.kind == .user }
                XCTAssertEqual(rows.map(\.id), [delivery.targetItemID])
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row.text, request.message)
                XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, linked ? request.observerSessionID : nil)
                XCTAssertFalse(try XCTUnwrap(row.dispatchedProviderText).contains(carrier))
                XCTAssertTrue(fixture.events.saveHappenedBeforeProviderStart())
                XCTAssertEqual(session.pendingHandoff.providerSwitchAcceptedID, acceptedID)
            }
        }
    }

    func testDeliversAttributedRowDurablyBeforeProviderStart() async throws {
        let fixture = try makeFixture()
        let request = makeRequest()

        let outcome = await send(fixture, request: request)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)

        let userRows = fixture.session.items.filter { $0.kind == .user }
        XCTAssertEqual(userRows.count, 1)
        let row = try XCTUnwrap(userRows.first)
        XCTAssertEqual(row.id, delivery.targetItemID)
        XCTAssertEqual(row.text, request.message, "The row stores the raw message, not the envelope.")
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.linkID, request.linkID)
        XCTAssertEqual(row.crossSessionAttribution?.sourceName, "Planning")
        XCTAssertEqual(row.dispatchedProviderText, AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: request.observerSessionID, sourceName: request.observerDisplayName,
            linkID: request.linkID, linkGeneration: request.linkGeneration,
            message: request.message, framing: .coordination
        ))

        // Persistence is the delivery linearization point: the durable payload already contained the
        // attributed row, and it committed before the provider controller was ever created.
        XCTAssertTrue(
            fixture.events.savedItemsContainAttributedRow(id: row.id),
            "The attributed row must be inside the durable payload, not saved afterwards"
        )
        XCTAssertTrue(
            fixture.events.saveHappenedBeforeProviderStart(),
            "Provider start must never precede durable persistence"
        )
    }

    /// Delivery needs no proof about the caller's own turn, and the row it commits is still
    /// structurally attributed to the exact granted observer.
    ///
    /// The user's direct grant is the delegation, so the same request that would once have been
    /// refused as "not started by your own user" now commits — while attribution, which is what stops
    /// an observer from speaking as the target's user, is unchanged.
    func testDeliveryNeedsNoLocalTurnProofAndStaysStructurallyAttributed() async throws {
        let fixture = try makeFixture()
        let request = AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning",
            message: "ping back",
            workflow: nil
        )

        let outcome = await send(fixture, request: request)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a durable delivery, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(row.text, "ping back")
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.linkID, request.linkID)
        XCTAssertTrue(fixture.events.savedItemsContainAttributedRow(id: row.id))
    }

    /// Regression for the non-Codex reporting gap: `AgentModeRunComposition.startRun` returns `nil` for
    /// both success and pre-start failure on Claude/ACP/headless, so an unresolvable execution
    /// workspace used to be reported to the observer as `run_started`.
    func testNonCodexPreProviderStartFailureReportsRunStartFailed() async throws {
        let fixture = try makeFixture()
        fixture.session.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: UUID().uuidString,
                repositoryID: "repo",
                repoKey: "repo",
                logicalRootPath: FileManager.default.currentDirectoryPath,
                worktreeID: "missing",
                worktreeRootPath: "/var/empty/repoprompt-missing-worktree-\(UUID().uuidString)",
                source: "test"
            )
        ]

        let outcome = await send(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(
            delivery.deliveryState,
            .runStartFailed,
            "A non-Codex run rejected before provider startup must not be reported as started"
        )
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "No provider should have been created"
        )
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.kind == .user }),
            1,
            "The durably accepted row is preserved after a start failure"
        )
    }

    // MARK: - Non-consumption of next-local-composer state

    func testLeavesWorkflowInterviewAndPendingHandoffUntouched() async throws {
        let fixture = try makeFixture()
        let workflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Review",
            iconName: "checkmark",
            template: "<workflow>{{input}}</workflow>"
        )
        fixture.session.selectedWorkflow = workflow
        fixture.viewModel.selectedWorkflow = workflow
        fixture.viewModel.interviewFirst = true
        fixture.session.pendingHandoff = AgentModeViewModel.PendingHandoffState(
            payload: "<forked_session>prior context</forked_session>",
            createdAt: Date(timeIntervalSince1970: 10),
            sourceItemID: UUID(),
            defersProviderLockUntilSend: true,
            isStagedForSend: false
        )
        let handoffBefore = fixture.session.pendingHandoff

        // A leading slash would be a skill invocation in a local composer send.
        let request = makeRequest(message: "/deploy staging now")
        let outcome = await send(fixture, request: request)

        guard case .delivered = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }

        XCTAssertEqual(
            fixture.session.selectedWorkflow,
            workflow,
            "A cross-session send must not consume the target's staged Workflow"
        )
        XCTAssertTrue(
            fixture.viewModel.interviewFirst,
            "A cross-session send must not consume the target's Interview toggle"
        )
        XCTAssertEqual(
            fixture.session.pendingHandoff,
            handoffBefore,
            "The staged handoff belongs to the target's next local send: not prepended, not staged, not cleared"
        )
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        XCTAssertTrue(fixture.session.pendingHandoff.defersProviderLockUntilSend)

        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(
            row.text,
            "/deploy staging now",
            "The row is the raw message: no workflow wrapper, no interview block, no slash expansion"
        )
        XCTAssertNil(row.workflow, "A cross-session row must not be badged with the target's workflow")
    }

    /// A per-message workflow is applied to the provider payload and to nothing else.
    ///
    /// The target's composer selection is not saved-and-restored around the send — it is never read
    /// or written at all, which is what makes preservation structural rather than a cleanup step a
    /// failure path could skip.
    func testPerMessageWorkflowWrapsTheEnvelopeWithoutBecomingComposerState() async throws {
        let fixture = try makeFixture()
        let targetOwnWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Target choice",
            iconName: "checkmark",
            template: "TARGET-TEMPLATE $ARGUMENTS"
        )
        fixture.session.selectedWorkflow = targetOwnWorkflow
        fixture.viewModel.selectedWorkflow = targetOwnWorkflow

        let override = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Sender choice",
            iconName: "wand.and.stars",
            template: "OVERRIDE-PREFIX\n$ARGUMENTS\nOVERRIDE-SUFFIX"
        )
        let request = makeRequest(message: "Please rerun the failing test.", workflow: override)

        let outcome = await send(fixture, request: request)

        guard case .delivered = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(
            fixture.session.selectedWorkflow,
            targetOwnWorkflow,
            "A one-shot workflow must not replace what the target's own user selected"
        )
        XCTAssertEqual(fixture.viewModel.selectedWorkflow, targetOwnWorkflow)

        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(row.text, request.message, "The row still stores the raw message")
        XCTAssertFalse(
            row.text.contains("OVERRIDE-PREFIX"),
            "The workflow belongs to the provider payload, not to the stored transcript text"
        )
        XCTAssertEqual(
            row.workflow,
            override,
            "The attributed row is badged with the workflow this turn actually ran under"
        )
    }

    // MARK: - Races and refusals

    func testLosingTheLocalComposerClaimRefusesWithoutMutating() async throws {
        let fixture = try makeFixture()
        let target = try XCTUnwrap(
            fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session)
        )
        let localAttempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: "local user text"
        )
        guard case .claimed = fixture.viewModel.claimComposerSubmitAttempt(
            localAttempt,
            requireActiveTabOwnership: false
        ) else {
            return XCTFail("Expected the local submit to win the claim")
        }

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.targetNotIdle))
        XCTAssertTrue(fixture.session.items.isEmpty, "A lost claim must mutate nothing")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testPersistenceFailureRollsBackTheStagedRowAndStartsNoRun() async throws {
        // The delivery flush fails and the compensating rollback flush succeeds, so the durable copy
        // provably does not contain the row and the key is safe to retry.
        let fixture = try makeFixture(saverBehavior: .failFirst)

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceFailed))
        XCTAssertTrue(
            fixture.session.items.isEmpty,
            "A failed durable commit must roll the staged row back out of the transcript"
        )
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "Persistence failure must start no provider turn"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim must be released")
    }

    /// Regression: an unconfirmable rollback must not report a plain retryable persistence failure.
    ///
    /// The failed delivery flush may already have written the row. If the compensating flush also
    /// fails, the durable state is unknown, and reporting `persistence_failed` would release the
    /// idempotency key for a retry that could produce a second copy of the same logical message.
    func testUnconfirmableRollbackReportsAnIndeterminateOutcomeRatherThanARetryableFailure()
        async throws
    {
        let fixture = try makeFixture(saverBehavior: .fail)

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        XCTAssertFalse(
            AgentSessionLinkSendFailure.persistenceIndeterminate.isRetryable,
            "An indeterminate durable outcome must never be advertised as retryable"
        )
        XCTAssertTrue(
            AgentSessionLinkSendFailure.persistenceIndeterminate.isDeliveryIndeterminate
        )
        XCTAssertTrue(
            fixture.session.items.isEmpty,
            "The in-memory rollback still runs even when it cannot be durably confirmed"
        )
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testCommittedQueuedDrainCannotDispatchAfterUserStopGenerationAdvances() async throws {
        let fixture = try makeFixture()
        var request = makeRequest(message: "committed queue entry")
        request.startStopFence = AgentRunStartStopFence(session: fixture.session)
        fixture.driftHook.duringDeliveryFlush = {
            // The queued entry crossed its commit cutoff, so Stop cannot withdraw it.
            fixture.session.stopState.invalidateScheduledStarts()
        }
        let outcome = await send(fixture, request: request)
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("expected durable-only delivery, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    /// Internal lifecycle cancellations (instruction timeout, location change, runtime shutdown)
    /// fence the target's own deferred starts but never withdraw an overseer's queued send.
    func testQueuedSendSurvivesInternalLifecycleCancellations() async throws {
        let fixture = try makeFixture()
        var request = makeRequest(message: "queued before an internal cancellation")
        let queuedFence = AgentRunStartStopFence(session: fixture.session)
        request.startStopFence = queuedFence
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .internalLifecycle
        )
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .executionLocationChange, origin: .explicitStop
        )
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .runtimeShutdown, origin: .internalLifecycle
        )
        XCTAssertFalse(queuedFence.permitsStart(of: fixture.session), "deferred starts stay fenced")
        XCTAssertTrue(queuedFence.permitsQueuedDelivery(to: fixture.session))

        let outcome = await send(fixture, request: request)
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("expected delivery after a non-Stop cancellation, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
    }

    func testQueuedSendIsWithdrawnAfterExplicitStop() async throws {
        let fixture = try makeFixture()
        var request = makeRequest(message: "queued before the user pressed Stop")
        request.startStopFence = AgentRunStartStopFence(session: fixture.session)
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .explicitStop
        )

        let outcome = await send(fixture, request: request)
        guard case .blocked(.targetStopped) = outcome else {
            return XCTFail("expected target_stopped after an explicit Stop, got \(outcome)")
        }
        XCTAssertTrue(fixture.session.items.filter { $0.kind == .user }.isEmpty)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testEndpointDriftAfterTheCommitFenceAbortsBeforeMutating() async throws {
        let fixture = try makeFixture()

        let outcome = await send(fixture, commit: { [fixture] in
            // Rebind the runtime writer, not merely its sidebar projection, while the fence waits.
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            ))
            return .committed
        })

        XCTAssertEqual(outcome, .blocked(.endpointPostSession))
        XCTAssertTrue(fixture.session.items.isEmpty, "A drifted endpoint must never receive the row")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    /// Regression: the delivery flush awaits, so the admitted target must be re-proven after it.
    ///
    /// `startAgentRun(tabID:)` acts on whatever occupies the tab *now*. An in-place rebind during the
    /// flush left the previously admitted facts unchecked, so the observer's turn could be dispatched
    /// against a replacement binding the grant never covered. Writer loss also prevents a qualified
    /// save acknowledgement or compensating mutation of the successor: report uncertainty, retain
    /// the staged row and withhold provider start.
    func testWriterDriftDuringTheDeliveryFlushRetainsTheRowWithoutAcknowledgingOrStarting() async throws {
        let fixture = try makeFixture()
        fixture.driftHook.duringDeliveryFlush = { [fixture] in
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            ))
        }

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.kind == .user }))
        XCTAssertNotNil(row.crossSessionAttribution, "Writer loss must not compensate against the replacement binding")
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "No provider turn may start against a binding that replaced the admitted one"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim must be released")
        XCTAssertNil(
            row.dispatchedProviderText,
            "An unacknowledged row must never be handed to the provider"
        )
    }

    func testDeliveryQueuedBehindSaveKeepsItsOriginalWriter() async throws {
        for drift in ["reacquired", "replacement", "retiring"] {
            let fixture = try makeFixture()
            let runtime = fixture.viewModel.linkExecutionRuntime
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let scope = command.writer.scope
            let persistence = scope.persistence
            let staged = expectation(description: "attributed row staged before required-save queue wait")
            var observedRow = false
            let attachment = scope.presentation.attach(fixture.session, sink: .init(
                activityChanged: { _, _ in }, refresh: { _, _, _ in },
                turnComplete: { _ in }, turnFailed: { _, _ in }, binding: { session in
                    if !observedRow, session.items.contains(where: { $0.crossSessionAttribution != nil }) {
                        observedRow = true
                        staged.fulfill()
                    }
                }
            ))
            XCTAssertTrue(persistence.queue.begin(sessionID: fixture.sessionID))
            var ownsQueueSlot = true
            var successor: AgentTabSession?
            let delivery = Task { await self.send(fixture) }
            defer {
                if ownsQueueSlot { _ = persistence.queue.finish(sessionID: fixture.sessionID) }
                delivery.cancel()
                fixture.session.saveDebounceTask?.cancel()
                successor?.saveDebounceTask?.cancel()
                scope.presentation.detach(attachment)
            }
            await fulfillment(of: [staged], timeout: 3)
            XCTAssertFalse(fixture.events.contains(.save))
            switch drift {
            case "reacquired":
                scope.replaceSessions([:])
                scope.replaceSessions([fixture.tabID: fixture.session])
            case "replacement":
                let next = scope.makeSession(tabID: fixture.tabID)
                try next.installPersistentSessionBinding(XCTUnwrap(fixture.session.persistentSessionBindingIdentity))
                next.recordRestorationAuthoritative(.persistedPayloadApplied)
                next.isDirty = false
                successor = next
                scope.replaceSessions([fixture.tabID: next])
            default:
                scope.beginRetirement()
            }
            XCTAssertFalse(command.isCurrent)
            XCTAssertEqual(command.writer.isCurrent, drift == "retiring")
            _ = persistence.queue.finish(sessionID: fixture.sessionID)
            ownsQueueSlot = false
            let outcome = await delivery.value
            if drift == "retiring" {
                guard case let .delivered(receipt) = outcome else { return XCTFail("An original retiring writer retains its final-write capability") }
                XCTAssertEqual(receipt.deliveryState, .persisted)
                XCTAssertEqual(fixture.events.count(.save), 1)
            } else {
                XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
                XCTAssertFalse(fixture.events.contains(.save), "The waiting send must not persist through a replacement claim")
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertNotNil(fixture.session.items.first(where: { $0.crossSessionAttribution != nil }))
            if let successor {
                XCTAssertTrue(successor.items.isEmpty)
                XCTAssertFalse(successor.isDirty)
            }
        }
    }

    // MARK: - Host-backed liveness across the committed send

    /// Regression: an observer rebind/close between the commit fence and the transcript append must
    /// not produce a durable row or a provider dispatch.
    ///
    /// The request used to carry only the observer's session UUID and the transaction only ever
    /// revalidated the *target*, so nothing could notice the granted observer incarnation vanishing
    /// across the commit's suspension.
    func testObserverEndpointLossAfterTheCommitFenceDeliversNothing() async throws {
        let fixture = try makeFixture()
        var observerIsLive = true

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: observerIsLive,
                    targetEndpointIsLive: true,
                    targetWindowIsClosing: false
                )
            },
            commit: {
                // The observer rebinds or closes while the authority commit is in flight.
                observerIsLive = false
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostObserver))
        XCTAssertTrue(fixture.session.items.isEmpty, "no row may exist for a vanished observer")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testEndpointSubreasonDistinguishesWindowRoutingFromProbeTeardown() {
        let closingWindow = AgentSessionLinkSendLiveness(
            observerEndpointIsLive: true,
            targetEndpointIsLive: false,
            targetWindowIsClosing: true
        )
        XCTAssertEqual(AgentSessionLinkSendFailure.invalidated(closingWindow), .endpointWindow)
        XCTAssertEqual(
            AgentSessionLinkSendFailure.invalidated(closingWindow, postCommit: true),
            .endpointPostWindow
        )
        XCTAssertEqual(AgentSessionLinkSendFailure.invalidated(.unavailable), .endpointProbeHost)
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointHost.subreason, "host")
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointProbeHost.subreason, "probe_host")
    }

    func testUnavailableHostProbeAfterCommitDeliversNothing() async throws {
        let fixture = try makeFixture()
        var hostAvailable = true

        let outcome = await send(
            fixture,
            liveness: { hostAvailable ? Self.liveLiveness : .unavailable },
            commit: {
                hostAvailable = false
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointProbeHost))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testClaimLostDuringCommitReportsClaimWithoutDelivering() async throws {
        let fixture = try makeFixture()
        let outcome = await send(fixture, commit: { [fixture] in
            fixture.session.activeComposerSubmitAttempt = nil
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.endpointClaim))
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointClaim.wireResult, "endpoint_invalidated")
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointClaim.subreason, "claim")
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    /// Regression: the target *window* entering its closing state must block before the append.
    ///
    /// The transaction runs on the target's view model, which cannot see its own window's teardown
    /// flag; it used to assert `isClosing: false` unconditionally.
    func testTargetWindowClosingAfterTheCommitFenceDeliversNothing() async throws {
        let fixture = try makeFixture()
        var windowIsClosing = false

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: true,
                    targetEndpointIsLive: !windowIsClosing,
                    targetWindowIsClosing: windowIsClosing
                )
            },
            commit: {
                windowIsClosing = true
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostWindow))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    /// A window already closing at admission is refused with no mutation at all.
    func testTargetWindowAlreadyClosingRefusesBeforeTheCommitFence() async throws {
        let fixture = try makeFixture()
        var commitCalls = 0

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: true,
                    targetEndpointIsLive: false,
                    targetWindowIsClosing: true
                )
            },
            commit: {
                commitCalls += 1
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointWindow))
        XCTAssertEqual(commitCalls, 0, "a closing target window must not even consume the commit fence")
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
    }

    /// Regression: after the persistence await, endpoint/window liveness still gates provider start.
    ///
    /// The row is already durably the target's, so drift retains the delivery and withholds only the
    /// turn — rolling back here would contradict the linearization point.
    func testEndpointLossDuringTheDeliveryFlushRetainsTheRowButStartsNoProvider() async throws {
        let fixture = try makeFixture()
        var observerIsLive = true
        fixture.driftHook.duringDeliveryFlush = { observerIsLive = false }

        let outcome = await send(fixture, liveness: {
            AgentSessionLinkSendLiveness(
                observerEndpointIsLive: observerIsLive,
                targetEndpointIsLive: true,
                targetWindowIsClosing: false
            )
        })

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected the durable delivery to be retained, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "no provider turn may start once an endpoint of the grant is gone"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    /// The exact granted observer incarnation travels with the request, not just its session UUID.
    func testRequestCarriesTheExactObserverIncarnation() async throws {
        let fixture = try makeFixture()
        let request = makeRequest()

        XCTAssertEqual(request.observerEndpoint, Self.observerEndpoint)
        XCTAssertEqual(
            request.observerSessionID,
            Self.observerEndpoint.sessionID,
            "attribution stays session-scoped while the fences get the full identity"
        )

        let outcome = await send(fixture, request: request)
        guard case .delivered = outcome else { return XCTFail("expected delivery, got \(outcome)") }
        let attributed = try XCTUnwrap(fixture.session.items.first)
        XCTAssertEqual(
            attributed.crossSessionAttribution?.sourceSessionID,
            Self.observerEndpoint.sessionID
        )
    }

    func testRevocationAtTheCommitFenceLeavesTheTargetUntouched() async throws {
        let fixture = try makeFixture()

        let outcome = await send(fixture, commit: { .linkRevoked })

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }
}

final class AgentPeerMessageTests: XCTestCase {
    func testPeerHistoryBoundsRawVisitsAndFailsClosed() throws {
        let cap = AgentPeerTurnBudget.historyVisitLimit
        let neutral = AgentChatItem.assistant("Not a request")
        let human = AgentChatItem.user("Retained input", userInputOrigin: .localComposer)
        var transcript = AgentTranscriptIO.buildTranscript(from: [human], terminalState: .completed)
        var boundary = try XCTUnwrap(transcript.turns.first)
        boundary.retentionTier = .archived
        var requestless = boundary
        requestless.request = nil

        for rawCount in [cap - 1, cap, cap + 1, cap * 20] {
            let rows = Array(repeating: neutral, count: rawCount)
            transcript.turns = []
            let working = AgentPeerTurnBudget.retainedCount(
                workingItems: rows, transcript: transcript, liveItemIDs: [], hiddenItemIDs: []
            )
            transcript.turns = Array(repeating: requestless, count: rawCount)
            let canonical = AgentPeerTurnBudget.retainedCount(
                workingItems: [], transcript: transcript, liveItemIDs: [], hiddenItemIDs: []
            )
            let expectedCount = rawCount > cap ? AgentPeerTurnBudget.limit : 0
            XCTAssertEqual(working.count, expectedCount)
            XCTAssertEqual(canonical.count, expectedCount)
            XCTAssertEqual(working.workingVisits, min(rawCount, cap))
            XCTAssertEqual(canonical.canonicalVisits, min(rawCount, cap))
        }

        transcript.turns = [requestless, boundary] + Array(repeating: requestless, count: cap - 1)
        let proven = AgentPeerTurnBudget.retainedCount(
            workingItems: [], transcript: transcript, liveItemIDs: [], hiddenItemIDs: []
        )
        XCTAssertEqual(proven.count, 0)
        XCTAssertEqual(proven.canonicalVisits, cap)
        transcript.turns.append(requestless)
        let uncertain = AgentPeerTurnBudget.retainedCount(
            workingItems: [], transcript: transcript, liveItemIDs: [], hiddenItemIDs: []
        )
        XCTAssertEqual(uncertain.count, AgentPeerTurnBudget.limit)
        XCTAssertEqual(uncertain.canonicalVisits, cap)
        var budget = AgentPeerTurnBudget(retainedCount: uncertain.count)
        XCTAssertFalse(budget.reserve(currentEpoch: 0))
        XCTAssertTrue(budget.reserve(currentEpoch: 1), "A retained composer settlement advances the epoch")
    }

    func testPeerHistoryDoesNotAdvanceLookaheadAfterEighthCharge() {
        let peer = AgentChatItem.user("Peer input", externalInputMetadata: .init(origin: .peerAgent))
        let rows = Array(repeating: AgentChatItem.assistant("Older activity"), count: AgentPeerTurnBudget.historyVisitLimit)
            + Array(repeating: peer, count: AgentPeerTurnBudget.limit)
        let scan = AgentPeerTurnBudget.retainedCount(
            workingItems: rows, transcript: AgentTranscriptIO.buildTranscript(from: []), liveItemIDs: [], hiddenItemIDs: []
        )
        XCTAssertEqual(scan.count, AgentPeerTurnBudget.limit)
        XCTAssertEqual(scan.workingVisits, AgentPeerTurnBudget.limit)
        XCTAssertEqual(scan.canonicalVisits, 0)
    }

    func testRecipientBudgetStopsPingPongRingsAndFanIn() {
        for route in [[0, 1], [0, 1, 2], [0]] {
            var budgets = Array(repeating: AgentPeerTurnBudget(), count: route.count)
            var accepted = 0
            for index in 0 ..< 100 {
                let recipient = route[index % route.count]
                guard budgets[recipient].reserve(currentEpoch: 0) else { break }
                accepted += 1
            }
            XCTAssertEqual(accepted, route.count * 8)
            for budget in budgets {
                XCTAssertEqual(budget.count(currentEpoch: 0), 8)
            }
        }
    }

    func testLateRefundCannotSpendASubsequentHumanEpoch() {
        var budget = AgentPeerTurnBudget()
        for _ in 0 ..< 8 {
            XCTAssertTrue(budget.reserve(currentEpoch: 0))
        }
        XCTAssertFalse(budget.reserve(currentEpoch: 0))
        budget.refund(reservationEpoch: 0, currentEpoch: 0)
        XCTAssertTrue(budget.reserve(currentEpoch: 0))
        XCTAssertTrue(budget.reserve(currentEpoch: 1))
        budget.refund(reservationEpoch: 0, currentEpoch: 1)
        XCTAssertEqual(budget.count(currentEpoch: 1), 1)
    }

    @MainActor
    func testDiscoveryUsesOneCensusPerWindowAtScaleAndExcludesAmbiguousIDs() throws {
        enum CensusError: Error { case ambiguous }
        let ids = (0 ..< 300).map { _ in UUID() }
        var windows = Array(repeating: [UUID: Result<Int?, Error>](), count: 35)
        for (index, id) in ids.enumerated() {
            windows[index % windows.count][id] = .success(index)
        }
        windows[1][ids[0]] = .success(300)
        windows[2][ids[1]] = .failure(CensusError.ambiguous)
        var censuses = 0
        var rowsVisited = 0
        let matches = AgentPeerMessageMCPToolService.uniqueLiveCandidates(in: Array(windows.indices)) { index in
            censuses += 1
            rowsVisited += windows[index].count
            return windows[index]
        }
        XCTAssertEqual(censuses, 35)
        XCTAssertEqual(rowsVisited, 302)
        XCTAssertEqual(matches.count, 298)
        XCTAssertNil(matches[ids[0]])
        XCTAssertNil(matches[ids[1]])
        XCTAssertEqual(try XCTUnwrap(matches[ids[299]]).1, 299)
    }

    func testOlderOriginDecoderRetainsNonHumanProvenance() throws {
        // Model the previous release's tolerant origin decoder without loading an older app.
        struct OlderMetadata: Decodable {
            enum Origin: String, Decodable { case externalClient, agentsMap, mcpResident, unknownExternal }
            enum CodingKeys: String, CodingKey { case origin, clientLabel }
            let origin: Origin
            let clientLabel: String?

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                origin = (try? container.decode(Origin.self, forKey: .origin)) ?? .unknownExternal
                clientLabel = try? container.decode(String.self, forKey: .clientLabel)
            }
        }
        let metadata = AgentExternalInputMetadata(origin: .peerAgent, clientLabel: "Planning", sourceSessionID: UUID())
        let encoded = try JSONEncoder().encode(metadata)
        let restored = try JSONDecoder().decode(OlderMetadata.self, from: encoded)
        XCTAssertEqual(restored.origin, .unknownExternal)
        XCTAssertEqual(restored.clientLabel, "Planning")
    }
}

// MARK: - Event log

/// Ordered record of the two side effects whose relative order is the transaction's contract.
final class LiveSendEventLog: @unchecked Sendable {
    enum Event: Equatable {
        case save
        case providerControllerCreated
        case providerSendEntered
        case providerMessageSent
    }

    enum SaverBehavior {
        case succeed
        case fail
        /// Fails the delivery flush and then lets the compensating rollback flush succeed.
        case failFirst
    }

    struct SaveFailure: Error {}

    private let lock = NSLock()
    private var events: [Event] = []
    private var saveCount = 0
    private var payload: String?
    private var savedItemIDs: Set<UUID> = []
    private var savedAttributedItemIDs: Set<UUID> = []

    func recordPayload(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        payload = text
    }

    func lastPayload() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return payload
    }

    func record(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    /// - Returns: the zero-based index of this save, so a behavior can fail only the first one.
    @discardableResult
    func recordSave(items: [AgentChatItem]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = saveCount
        saveCount += 1
        events.append(.save)
        for item in items {
            savedItemIDs.insert(item.id)
            if item.crossSessionAttribution != nil {
                savedAttributedItemIDs.insert(item.id)
            }
        }
        return index
    }

    func count(_ event: Event) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count(where: { $0 == event })
    }

    func contains(_ event: Event) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return events.contains(event)
    }

    func savedItemsContainAttributedRow(id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return savedAttributedItemIDs.contains(id)
    }

    /// True when a save was recorded and no provider was created before it.
    func saveHappenedBeforeProviderStart() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let saveIndex = events.firstIndex(of: .save) else { return false }
        guard let providerIndex = events.firstIndex(of: .providerControllerCreated) else { return true }
        return saveIndex < providerIndex
    }
}

// MARK: - Provider stubs

/// Minimal native runtime stub. The transaction only needs the Claude runner to reach its provider
/// handoff; nothing here should touch a process, a socket, or the filesystem.
private actor LiveSendStubNativeController: NativeAgentRuntimeControlling {
    private var configuration = SessionLinkNativeConfigurationFixture()
    private let stream: AsyncStream<NativeAgentRuntimeEvent>

    private let onPayload: @Sendable (String) -> Void
    private let onSend: @Sendable () -> Void
    private let onSendEntry: @Sendable () -> Void
    private let sendFailure: NativeAgentRuntimeControllerError?
    private let supportsPhysicalSend: Bool
    private let continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation
    private var active = false

    init(
        supportsPhysicalSend: Bool = false, sendFailure: NativeAgentRuntimeControllerError? = nil,
        onSendEntry: @escaping @Sendable () -> Void = {}, onSend: @escaping @Sendable () -> Void = {},
        onPayload: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.supportsPhysicalSend = supportsPhysicalSend
        self.sendFailure = sendFailure
        self.onSendEntry = onSendEntry
        self.onSend = onSend
        self.onPayload = onPayload
        (stream, continuation) = AsyncStream.makeStream()
        if !supportsPhysicalSend { continuation.finish() }
    }

    var hasActiveSession: Bool {
        active
    }

    var hasTurnInFlight: Bool {
        false
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        stream
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}

    func startOrResume(
        existingSessionID _: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        configuration.replaceProcess()
        active = supportsPhysicalSend
        return NativeAgentRuntimeSessionRef(sessionID: "live-send-stub")
    }

    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "live-send-stub")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        _ = configuration.apply()
    }

    func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
        configuration.apply()
    }

    func sendUserMessage(_ text: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        onSendEntry()
        try configuration.validate(proof)
        if case .configurationNotCurrent? = sendFailure { throw NativeAgentRuntimeControllerError.configurationNotCurrent }
        onSend()
        onPayload(text)
        if let sendFailure { throw sendFailure }
        return UUID()
    }

    func sendUserMessage(_: String) async throws -> UUID {
        onSend()
        return UUID()
    }

    func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }

    func shutdown() {
        active = false
        continuation.finish()
        configuration.replaceProcess()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
}
