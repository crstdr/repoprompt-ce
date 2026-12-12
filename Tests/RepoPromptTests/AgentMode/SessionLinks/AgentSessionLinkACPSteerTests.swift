import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AgentSessionLinkACPSteerTests: XCTestCase {
    private struct Fixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let controller: ACPAgentSessionController
        let provider: AgentSessionLinkCapturingACPProvider
        let directory: URL
        let promptGate: AgentSessionLinkACPResponseGate?
    }

    private var fixtures: [Fixture] = []

    override func tearDown() async throws {
        for fixture in fixtures {
            await fixture.controller.shutdown()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        fixtures.removeAll()
        try await super.tearDown()
    }

    private func makeFixture(failPromptsContaining: String? = nil, holdPrompts: Bool = false, closeStdinOnNew: Bool = false) async throws -> Fixture {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManagedACPSteer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        var environment: [String: String] = [:]
        if closeStdinOnNew { environment["ACP_CLOSE_STDIN_ON_NEW"] = "1" }
        let promptGate = holdPrompts ? try AgentSessionLinkACPResponseGate(directory: directory) : nil
        if let promptGate {
            environment["ACP_HOLD_METHOD"] = "session/prompt"
            environment["ACP_RESPONSE_GATE"] = promptGate.path
        }
        if let failPromptsContaining {
            environment["ACP_FAIL_PROMPTS_CONTAINING"] = failPromptsContaining
        }
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode, commandPath: script.path, environment: environment
        )
        let request = ACPRunRequest(
            agentKind: .openCode, modelString: nil, workspacePath: directory.path,
            resumeSessionID: nil, attachments: [], taskLabelKind: nil
        )
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: ACPAgentSessionAppHost(allowsModelCatalogPublication: false),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()

        let tabID = UUID()
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys, loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        await prompt.awaitInitialModelRefreshCompletion()
        api.isOpenCodeConnected = true // The fixture's real ACP process has already bootstrapped.
        let manager = WorkspaceManagerViewModel(
            fileManager: files, promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "ACP steer target", repoPaths: [], ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)], activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: directory.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: prompt,
            testWorkspaceManager: manager
        )
        viewModel.test_initializeRunService(
            mcpServerEnabler: { true },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            expectedPIDPolicyArmer: { _ in true }
        )
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            directory.appendingPathComponent("\(UUID().uuidString).json")
        }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .openCode
        session.hasLoadedPersistedState = true
        // Steering starts from an existing restored session with a live run, not an unfinished allocation.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? session : nil,
            "The restored fixture must admit operations before waiting on provider gates"
        )
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "ACP steer target", isWindowClosing: false
        ))
        session.providerSessionID = "monitor-acp-session"
        session.acpController = controller
        session.runState = .running
        session.installRunID(UUID())
        let ownership = session.beginRunAttempt(source: "managed-acp-steer-test")
        session.acpSteeringAttemptLedger = AgentACPSteeringAttemptLedger(
            ownership: ownership,
            initiallyReady: true
        )
        session.acpWorkspaceAdmission = .init(
            input: .init(fallbackWorkspacePath: directory.path), ownership: ownership,
            session: session
        )
        let fixture = Fixture(
            viewModel: viewModel, manager: manager, session: session, candidate: candidate,
            controller: controller, provider: provider, directory: directory, promptGate: promptGate
        )
        fixtures.append(fixture)
        return fixture
    }

    func testPromotedACPZeroWriteConversionRetainsStructuredRecoveryUntilStopped() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID
        let scope = vm.runtimeSessionStore
        try "let promotedMarker = 1\n".write(to: fixture.directory.appendingPathComponent("Guide.swift"), atomically: true, encoding: .utf8)
        let prompt = try XCTUnwrap(vm.promptManager)
        _ = try await prompt.workspaceFileContextStore.loadRoot(path: fixture.directory.path)
        let workflow = AgentWorkflow.review.definition
        let tag = AgentTaggedFileAttachment(relativePath: "Guide.swift", displayName: "Guide.swift")
        let oldRunID = try XCTUnwrap(session.runID)
        let oldAttemptID = try XCTUnwrap(session.activeRunAttemptID)
        let stopFence = AgentRunStartStopFence(session: session)
        let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
        let workspace = WorkspaceModel(id: workspaceID, name: "Promoted ACP", repoPaths: [fixture.directory.path])
        var saved: [AgentSession] = []
        scope.persistence.composition = .init(
            workspace: { workspace }, workspaceWithID: { $0 == workspaceID ? workspace : nil },
            displayName: { _ in "Promoted ACP" }, isSuppressed: { false }, bypassesSuppression: { true },
            isPreparedSavedHost: { true }, saveAdmission: { _ in nil }, creationIsCurrent: { _ in true },
            admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
        )
        scope.persistence.saver = { payload, _, _ in
            saved.append(payload)
            return fixture.directory.appendingPathComponent("\(payload.id)-\(saved.count).json")
        }
        session.isMCPInstructionDispatchInProgress = true
        session.pendingTaggedFileAttachments = [tag]
        vm.selectWorkflow(workflow, tabID: tabID)
        vm.storeDraftText(for: tabID, "Promoted ACP input")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let original = try XCTUnwrap(session.pendingInstructions.first)
        vm.storeDraftText(for: tabID, "Newer draft")
        XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: original.id), .submitted)
        await scope.continuation.drainPendingStarts(for: session)
        let rowID = try XCTUnwrap(session.pendingPreDispatchMaterializedUserItemIDs[original.id])
        XCTAssertEqual(session.pendingACPSteeringInstructions.first?.id, original.id)

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        vm.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        defer { vm.test_beforeScheduledACPFollowUpStart = nil
            release.finish(())
        }
        session.runState = .completed
        vm.test_resumeStaleACPFlush(session: session, runID: oldRunID, runAttemptID: oldAttemptID, stopFence: stopFence)
        await entered.value()
        let successor = try XCTUnwrap(session.scheduledACPFollowUp?.instruction)
        XCTAssertEqual(successor.id, original.id)
        XCTAssertEqual(successor.deferredComposerTurn, original.deferredComposerTurn)
        XCTAssertFalse(session.items.contains { $0.id == rowID })
        await scope.persistence.flushSave(for: tabID)
        XCTAssertEqual(saved.last?.pendingComposerQueueRecovery?.map(\.id), [original.id])
        let persistedTranscript = try XCTUnwrap(saved.last?.transcript)
        XCTAssertFalse(AgentTranscriptIO.workingSourceItems(from: persistedTranscript).contains { $0.id == rowID })
        vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        release.finish(())
        await scope.continuation.drainPendingStarts(for: session)
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Promoted ACP input\nNewer draft")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(session.selectedWorkflow, workflow)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    private func makeMixedPromotedACPFollowUps(closeStdinOnNew: Bool = false, holdPrompts: Bool = false) async throws -> (Fixture, AgentRunPendingInstruction, AgentRunPendingInstruction) {
        let fixture = try await makeFixture(holdPrompts: holdPrompts, closeStdinOnNew: closeStdinOnNew)
        let vm = fixture.viewModel
        let session = fixture.session
        let runID = try XCTUnwrap(session.runID)
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let stopFence = AgentRunStartStopFence(session: session)
        session.isMCPInstructionDispatchInProgress = true
        vm.storeDraftText(for: session.tabID, "Promoted A")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID), .queued)
        let original = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: original.id), .submitted)
        let rowID = try XCTUnwrap(session.pendingPreDispatchMaterializedUserItemIDs[original.id])
        XCTAssertEqual(vm.submitUserTurn(text: "Ordinary B", tabID: session.tabID), .submitted)
        XCTAssertEqual(session.pendingACPSteeringInstructions.count, 2)
        vm.test_resumeStaleACPFlush(session: session, runID: runID, runAttemptID: attemptID, stopFence: stopFence)
        XCTAssertEqual(session.pendingInstructions.count, 2)
        let promoted = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertEqual(promoted.id, original.id)
        XCTAssertEqual(promoted.deferredComposerTurn, original.deferredComposerTurn)
        XCTAssertTrue(promoted.providerText.contains("Promoted A"))
        let ordinary = try XCTUnwrap(session.pendingInstructions.last)
        XCTAssertTrue(ordinary.providerText.contains("Ordinary B"))
        XCTAssertFalse(ordinary.providerText.contains("Promoted A"), "The original batch already retains A independently")
        XCTAssertFalse(session.items.contains { $0.id == rowID })
        XCTAssertEqual(session.fullTranscriptProjection.workingBlocks.flatMap(\.rows).filter { $0.kind == .user }.map(\.text), ["Ordinary B"])
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        return (fixture, promoted, ordinary)
    }

    func testReclaimedRequestDoesNotConsumeLaterPendingTimingAnchor() async throws {
        let (fixture, promoted, ordinary) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        let later = try XCTUnwrap(session.items.first { $0.kind == .user })
        let reclaimedSequence = try XCTUnwrap(promoted.deferredProviderInput?.originalUserSequenceIndex)
        XCTAssertLessThan(reclaimedSequence, later.sequenceIndex)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        let firstDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(firstDelivery.text?.contains("Promoted A") == true)
        let request = try XCTUnwrap(session.items.first { $0.kind == .user })
        XCTAssertEqual(request.sequenceIndex, reclaimedSequence)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [request.id])
        let promotedReply = AgentChatItem(kind: .assistant, text: "Promoted reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(promotedReply)
        let secondDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(secondDelivery.text?.contains(ordinary.providerText) == true)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [later.id])
        let reply = AgentChatItem(kind: .assistant, text: "Ordinary reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[promotedReply.id]?.anchorDate, request.timestamp)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, later.timestamp)
    }

    func testReorderedMaterializedDeliveryPreservesQueuedTimingAnchorAndFooters() async throws {
        let (fixture, _, ordinary) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        let b = try XCTUnwrap(session.items.first { $0.kind == .user })
        let aDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(aDelivery.text?.contains("Promoted A") == true)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let aReply = AgentChatItem(kind: .assistant, text: "A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(aReply)
        XCTAssertEqual(vm.submitUserTurn(text: "Ordinary C", tabID: session.tabID), .submitted)
        let c = try XCTUnwrap(session.items.last { $0.kind == .user })
        XCTAssertNil(session.agentMessageRuntimeFootersByItemID[aReply.id])
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [a.id])
        try vm.test_resumeStaleACPFlush(
            session: session, runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID),
            stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(session.pendingInstructions.count, 2)
        XCTAssertEqual(session.pendingInstructions.last?.id, ordinary.id)
        let cDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(cDelivery.text?.contains("Ordinary C") == true)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [c.id])
        let aFooter = try XCTUnwrap(session.agentMessageRuntimeFootersByItemID[aReply.id])
        XCTAssertEqual(aFooter.anchorDate, a.timestamp)
        let cReply = AgentChatItem(kind: .assistant, text: "C reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(cReply)
        let bDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(bDelivery.text?.contains("Ordinary B") == true)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [b.id])
        let bReply = AgentChatItem(kind: .assistant, text: "B reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(bReply)
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[aReply.id], aFooter)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[cReply.id]?.anchorDate, c.timestamp)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[bReply.id]?.anchorDate, b.timestamp)
    }

    func testReclaimedRequestWithoutResponseDoesNotClaimEarlierOutput() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        let priorReply = AgentChatItem(kind: .assistant, text: "Prior output", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(priorReply)
        let aDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(aDelivery.text?.contains("Promoted A") == true)
        let bDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(bDelivery.text?.contains("Ordinary B") == true)
        XCTAssertNil(session.agentMessageRuntimeFootersByItemID[priorReply.id])
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertNil(session.agentMessageRuntimeFootersByItemID[priorReply.id])
    }

    func testDequeuedMaterializedInstructionOwnsNoTimingAnchorDuringPreparation() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        vm.test_afterProviderInputAugmentation = {
            entered.finish(())
            await release.value()
        }
        defer { vm.test_afterProviderInputAugmentation = nil
            release.finish(())
        }
        let delivery = Task { try await vm.waitForNextUserInstruction(tabID: session.tabID) }
        await entered.value()
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [a.id])
        let reply = AgentChatItem(kind: .assistant, text: "A response during preparation", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        _ = vm.runtimeSessionStore.turnTiming.completeNextAgentTurnRuntimeFooterIfNeeded(for: session, endedAt: Date())
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, a.timestamp)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        release.finish(())
        _ = try await delivery.value
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, a.timestamp)
    }

    func testRefusedMaterializedStartLeavesNoAbandonedTimingAnchor() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        vm.test_beforeScheduledACPFollowUpStart = { session.stopState.invalidateScheduledStarts() }
        defer { vm.test_beforeScheduledACPFollowUpStart = nil }
        session.isMCPInstructionDispatchInProgress = false
        await vm.runService.test_publishNaturalCompletion(session, supportsFollowUp: true)
        await vm.runtimeSessionStore.continuation.drainPendingStarts(for: session)
        XCTAssertTrue(vm.draftRuntime.text(for: session.tabID).contains("Ordinary B"))
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        let next = AgentChatItem(kind: .user, text: "Later request", sequenceIndex: session.nextSequenceIndex)
        _ = vm.runtimeSessionStore.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: next)
        session.appendItem(next)
        session.runState = .running
        let reply = AgentChatItem(kind: .assistant, text: "Later reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, next.timestamp)
    }

    func testReclaimedRequestAfterNewerDeliveryUsesPhysicalTimingOrder() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        XCTAssertEqual(vm.submitUserTurn(text: "Ordinary C", tabID: session.tabID), .submitted)
        let c = try XCTUnwrap(session.items.last { $0.kind == .user })
        try vm.test_resumeStaleACPFlush(
            session: session, runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID),
            stopFence: AgentRunStartStopFence(session: session)
        )
        let cDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(cDelivery.text?.contains("Ordinary C") == true)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [c.id])
        let cReply = AgentChatItem(kind: .assistant, text: "C reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(cReply)
        let aDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(aDelivery.text?.contains("Promoted A") == true)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        XCTAssertLessThan(a.sequenceIndex, c.sequenceIndex)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [a.id])
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[cReply.id]?.anchorDate, c.timestamp)
        let aReply = AgentChatItem(kind: .assistant, text: "A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(aReply)
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[cReply.id]?.anchorDate, c.timestamp)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[aReply.id]?.anchorDate, a.timestamp)
    }

    func testUnwrittenTypedFollowUpCannotOverwritePriorFooterAtTerminal() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps(closeStdinOnNew: true)
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let reply = AgentChatItem(kind: .assistant, text: "A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        session.isMCPInstructionDispatchInProgress = false
        await vm.runService.test_publishNaturalCompletion(session, supportsFollowUp: true)
        try await AsyncTestWait.waitUntil("unwritten ACP follow-up failed", timeout: 10) {
            session.runState == .failed && session.scheduledACPFollowUp == nil
        }
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, a.timestamp)
    }

    func testMaterializedBatchCreatesOnePhysicalTimingAnchor() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        session.isMCPInstructionDispatchInProgress = true
        XCTAssertEqual(vm.submitUserTurn(text: "First batch row", tabID: session.tabID), .submitted)
        XCTAssertEqual(vm.submitUserTurn(text: "Last batch row", tabID: session.tabID), .submitted)
        let last = try XCTUnwrap(session.items.last { $0.kind == .user })
        try vm.test_resumeStaleACPFlush(
            session: session, runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID),
            stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(session.pendingInstructions.first?.materializedUserItemIDs.count, 2)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [last.id])
        let reply = AgentChatItem(kind: .assistant, text: "Batch reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, last.timestamp)
    }

    func testKnownQueueRouteKeepsActiveTurnTimingUntilCompletion() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let earlierReply = AgentChatItem(kind: .assistant, text: "Partial A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(earlierReply)
        let timer = session.activeAgentRunStartedAt
        session.acpController = nil
        XCTAssertEqual(vm.submitUserTurn(text: "Queued C", tabID: session.tabID), .submitted)
        XCTAssertEqual(session.pendingInstructions.count, 2)
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [a.id])
        XCTAssertNil(session.agentMessageRuntimeFootersByItemID[earlierReply.id])
        XCTAssertEqual(session.activeAgentRunStartedAt, timer)
        let finalReply = AgentChatItem(kind: .assistant, text: "Final A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(finalReply)
        session.runState = .completed
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[finalReply.id]?.anchorDate, a.timestamp)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
    }

    func testPreparingMaterializedDeliveryDoesNotConsumeQueuedACPSteeringTiming() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps(holdPrompts: true)
        let vm = fixture.viewModel
        let session = fixture.session
        let gate = try XCTUnwrap(fixture.promptGate)
        defer { gate.release() }
        let b = try XCTUnwrap(session.items.first { $0.kind == .user })
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        vm.test_afterProviderInputAugmentation = {
            entered.finish(())
            await release.value()
        }
        defer { vm.test_afterProviderInputAugmentation = nil
            release.finish(())
        }
        let delivery = Task { try await vm.waitForNextUserInstruction(tabID: session.tabID) }
        await entered.value()
        XCTAssertEqual(vm.submitUserTurn(text: "Steer C", tabID: session.tabID), .submitted)
        let c = try XCTUnwrap(session.items.last { $0.kind == .user })
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [a.id])
        release.finish(())
        _ = try await delivery.value
        vm.test_afterProviderInputAugmentation = nil
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [b.id])
        let bReply = AgentChatItem(kind: .assistant, text: "B reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(bReply)
        session.isMCPInstructionDispatchInProgress = false
        let accepted = await vm.runService.submitQueuedACPSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        let flush = try XCTUnwrap(session.acpSteeringFlushTask)
        try await gate.waitUntilEntered()
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [c.id])
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[bReply.id]?.anchorDate, b.timestamp)
        let cReply = AgentChatItem(kind: .assistant, text: "C reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(cReply)
        gate.release()
        await flush.value
        session.runState = .completed
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[cReply.id]?.anchorDate, c.timestamp)
    }

    func testACPSteeringFallbackPreservesActiveTimingUntilDelivery() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let aTimer = session.activeAgentRunStartedAt
        let partial = AgentChatItem(kind: .assistant, text: "Partial A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(partial)
        XCTAssertEqual(vm.submitUserTurn(text: "Steer C", tabID: session.tabID), .submitted)
        try vm.test_resumeStaleACPFlush(
            session: session, runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID),
            stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [a.id])
        XCTAssertEqual(session.activeAgentRunStartedAt, aTimer)
        XCTAssertNil(session.agentMessageRuntimeFootersByItemID[partial.id])
        let reply = AgentChatItem(kind: .assistant, text: "Final A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        session.runState = .completed
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, a.timestamp)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
    }

    func testNaturalCompletionBeforeACPSteeringFallbackPreservesBothFooters() async throws {
        let (fixture, _, _) = try await makeMixedPromotedACPFollowUps(holdPrompts: true)
        let vm = fixture.viewModel
        let session = fixture.session
        let gate = try XCTUnwrap(fixture.promptGate)
        defer { gate.release() }
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        _ = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        let active = try XCTUnwrap(session.items.last { $0.kind == .user })
        XCTAssertEqual(vm.submitUserTurn(text: "Steer C", tabID: session.tabID), .submitted)
        let c = try XCTUnwrap(session.items.last { $0.kind == .user })
        let runID = try XCTUnwrap(session.runID)
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let fence = AgentRunStartStopFence(session: session)
        let reply = AgentChatItem(kind: .assistant, text: "Active reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        session.isMCPInstructionDispatchInProgress = false
        await vm.runService.test_publishNaturalCompletion(session, supportsFollowUp: true)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, active.timestamp)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        vm.test_resumeStaleACPFlush(session: session, runID: runID, runAttemptID: attemptID, stopFence: fence)
        try await gate.waitUntilEntered()
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.map(\.userItemID), [c.id])
        let cReply = AgentChatItem(kind: .assistant, text: "C reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(cReply)
        gate.release()
        try await AsyncTestWait.waitUntil("materialized steer completed", timeout: 10) { !session.runState.isActive }
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[reply.id]?.anchorDate, active.timestamp)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[cReply.id]?.anchorDate, c.timestamp)
    }

    func testUnwrittenMaterializedFollowUpDoesNotAdvanceTiming() async throws {
        let (fixture, _, ordinary) = try await makeMixedPromotedACPFollowUps()
        let session = fixture.session
        let before = session.pendingTurnRuntimeAnchors
        let previousTimer = session.activeAgentRunStartedAt
        let earlier = AgentChatItem(kind: .assistant, text: "Prior output", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(earlier)
        let observation = try XCTUnwrap(fixture.viewModel.runtimeSessionStore.turnTiming.materializedDispatchObservation(
            for: session, userItemIDs: ordinary.materializedUserItemIDs
        ))
        let deliveryStarted = Date()
        observation.beginAttempt()
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.first?.responseSequenceFloor, earlier.sequenceIndex)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(session.activeAgentRunStartedAt), deliveryStarted)
        observation.confirmNotAttempted()
        XCTAssertEqual(session.pendingTurnRuntimeAnchors, before)
        XCTAssertEqual(session.activeAgentRunStartedAt, previousTimer)
        XCTAssertNil(session.agentMessageRuntimeFootersByItemID[earlier.id])
    }

    func testMaterializedTypedFollowUpWithoutResponsePreservesPriorFooter() async throws {
        let (fixture, _, ordinary) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        let b = try XCTUnwrap(session.items.first { $0.kind == .user })
        let aDelivery = try await vm.waitForNextUserInstruction(tabID: session.tabID)
        XCTAssertTrue(aDelivery.text?.contains("Promoted A") == true)
        let a = try XCTUnwrap(session.items.first { $0.kind == .user })
        let aReply = AgentChatItem(kind: .assistant, text: "A reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(aReply)
        session.isMCPInstructionDispatchInProgress = false
        await vm.runService.test_publishNaturalCompletion(session, supportsFollowUp: true)
        try await AsyncTestWait.waitUntil("materialized ACP follow-up completed", timeout: 10) {
            fixture.provider.promptedMessages.count == 1 && !session.runState.isActive && session.pendingInstructions.isEmpty
        }
        XCTAssertEqual(fixture.provider.promptedMessages.map(\.userMessage), [ordinary.providerText])
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertEqual(session.agentMessageRuntimeFootersByItemID[aReply.id]?.anchorDate, a.timestamp)
        XCTAssertNotEqual(session.agentMessageRuntimeFootersByItemID[aReply.id]?.anchorDate, b.timestamp)
    }

    func testMixedPromotedAndOrdinaryACPStaleBatchDoesNotReplayPromotedInput() async throws {
        let (fixture, promoted, ordinary) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        var checkedPreDispatch = false
        vm.runService.testAtACPStartupBoundary = { boundary in
            guard case .taskEntry = boundary,
                  let rematerializedID = session.pendingPreDispatchMaterializedUserItemIDs[promoted.id] else { return }
            checkedPreDispatch = true
            let snapshot = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: session, isActiveOwnedForSave: true, perfRecorder: session.perfRecorder, diagnosticPresentationID: "mixed-ACP-fallback"
            )
            XCTAssertFalse(AgentTranscriptIO.workingSourceItems(from: snapshot.snapshot.transcript).contains { $0.id == rematerializedID })
        }
        defer { vm.runService.testAtACPStartupBoundary = nil }
        session.isMCPInstructionDispatchInProgress = false
        await vm.runService.test_publishNaturalCompletion(session, supportsFollowUp: true)
        try await AsyncTestWait.waitUntil("both ACP follow-ups completed", timeout: 10) {
            fixture.provider.promptedMessages.count == 2 && !session.runState.isActive && session.pendingInstructions.isEmpty
        }
        XCTAssertTrue(checkedPreDispatch)
        XCTAssertEqual(fixture.provider.promptedMessages.map(\.userMessage), [promoted.providerText, ordinary.providerText])
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Promoted A", "Ordinary B"])
        XCTAssertEqual(session.fullTranscriptProjection.workingBlocks.flatMap(\.rows).filter { $0.kind == .user }.map(\.text), ["Promoted A", "Ordinary B"])
    }

    func testMixedACPFallbackRefusalRemovesOnlyReinsertedPromotedRow() async throws {
        let (fixture, promoted, _) = try await makeMixedPromotedACPFollowUps()
        let vm = fixture.viewModel
        let session = fixture.session
        let ordinaryRow = try XCTUnwrap(session.items.first { $0.kind == .user })
        var rematerializedID: UUID?
        vm.runService.testAtACPStartupBoundary = { boundary in
            guard case .providerInputProved = boundary,
                  let id = session.pendingPreDispatchMaterializedUserItemIDs[promoted.id] else { return }
            rematerializedID = id
            session.stopState.invalidateScheduledStarts()
        }
        defer { vm.runService.testAtACPStartupBoundary = nil }
        session.isMCPInstructionDispatchInProgress = false
        await vm.runService.test_publishNaturalCompletion(session, supportsFollowUp: true)
        await vm.runtimeSessionStore.continuation.drainPendingStarts(for: session)
        try await AsyncTestWait.waitUntil("promoted ACP follow-up refused", timeout: 10) {
            rematerializedID != nil && session.continuationOwnedQueuedTurns.isEmpty && !session.runState.isActive
        }
        let rejectedID = try XCTUnwrap(rematerializedID)
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.id), [ordinaryRow.id])
        XCTAssertEqual(session.fullTranscriptProjection.workingBlocks.flatMap(\.rows).filter { $0.kind == .user }.map(\.id), [ordinaryRow.id])
        let saved = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session, isActiveOwnedForSave: true, perfRecorder: session.perfRecorder, diagnosticPresentationID: "mixed-ACP-refusal"
        )
        XCTAssertFalse(AgentTranscriptIO.workingSourceItems(from: saved.snapshot.transcript).contains { $0.id == rejectedID })
        XCTAssertEqual(vm.draftRuntime.text(for: session.tabID), "Promoted A")
        XCTAssertFalse(session.pendingTurnRuntimeAnchors.contains { $0.userItemID == rejectedID })
        XCTAssertFalse(session.automationTurnAudit.contains { $0.turnID == rejectedID })
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    private static let observer = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
        persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
    )

    private static let liveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false
    )

    private func request(_ text: String) -> AgentSessionLinkSendRequest {
        AgentSessionLinkSendRequest(
            linkID: UUID(), linkGeneration: 1, observerEndpoint: Self.observer,
            observerDisplayName: "Overseer", message: text, workflow: nil
        )
    }

    private func steer(_ fixture: Fixture, request: AgentSessionLinkSendRequest) async
        -> AgentSessionLinkSendTransactionOutcome
    {
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSteer(
            to: fixture.candidate, request: request,
            liveness: { Self.liveness }, commitAuthorization: { .committed }
        )
    }

    private func mixedSteeringBatch(
        _ fixture: Fixture,
        localDraft: String = "typed local draft"
    ) -> ([AgentModeViewModel.TabSession.ACPSteeringInstruction], AgentSessionLinkManagedSteerSink) {
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text",
            attachments: [], taggedFileAttachments: [], draftText: localDraft,
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed scheduled direction")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        return ([local, managed], sink)
    }

    private func localSteeringInstruction(_ fixture: Fixture, draft: String) -> AgentModeViewModel.TabSession.ACPSteeringInstruction {
        let row = AgentChatItem.user(draft, sequenceIndex: fixture.session.nextSequenceIndex)
        fixture.session.appendItem(row)
        return .init(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "provider: " + draft,
            attachments: [], taggedFileAttachments: [], draftText: draft,
            optimisticUserItemID: row.id, createdAt: Date()
        )
    }

    private func stopBeforeScheduledACPStart(_ fixture: Fixture) async throws {
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
    }

    func testActiveACPRefusesMissingOrPreviousAttemptWorkspaceWithoutProviderWrite() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let service = fixture.viewModel.test_initializeRunService()
        let admitted = try XCTUnwrap(session.acpWorkspaceAdmission)
        let before = fixture.provider.promptedMessages.count
        session.acpWorkspaceAdmission = nil
        let missing = await service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: "must not reach provider", attachments: [],
            targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            targetController: fixture.controller
        )
        XCTAssertFalse(missing)
        XCTAssertEqual(fixture.provider.promptedMessages.count, before)
        session.acpWorkspaceAdmission = admitted
        session.beginRunAttempt(source: "successor must admit its own workspace")
        let successor = session.activeRunOwnership
        let stale = await service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: "must not reuse old workspace", attachments: [],
            targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            targetController: fixture.controller
        )
        XCTAssertFalse(stale)
        XCTAssertEqual(session.activeRunOwnership, successor)
        XCTAssertEqual(session.runState, .running, "Refusal must not terminalize the successor")
        XCTAssertEqual(fixture.provider.promptedMessages.count, before)
    }

    func testManagedResourceRevocationDuringAugmentationDoesNotDemoteTheLocalSibling() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let service = fixture.viewModel.test_initializeRunService()
        fixture.viewModel.storeDraftText(for: session.tabID, "private composer")
        var resourcesAreCurrent = true
        let (originalBatch, sink) = mixedSteeringBatch(fixture)
        var batch = originalBatch
        batch[1].runtimeInputAdmission = .init(isCurrent: { resourcesAreCurrent }, ownsCleanup: { true })
        session.pendingACPSteeringInstructions = batch
        session.pendingNonCodexUserInputTokenQueue = [11, 17]
        fixture.viewModel.test_afterProviderInputAugmentation = { resourcesAreCurrent = false }
        defer { fixture.viewModel.test_afterProviderInputAugmentation = nil }

        let accepted = await service.submitQueuedACPSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await session.acpSteeringFlushTask?.value
        let outcome = await sink.awaitOutcome(timeoutSeconds: 1)

        guard case .notAccepted = outcome else { return XCTFail("The stale managed entry was not withdrawn: \(outcome)") }
        XCTAssertEqual(fixture.provider.promptedMessages.count, 1)
        XCTAssertTrue(fixture.provider.promptedMessages[0].userMessage.contains("local provider text"))
        XCTAssertFalse(fixture.provider.promptedMessages[0].userMessage.contains("managed scheduled direction"))
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.isEmpty, "A stale managed sibling must not turn healthy local steering into a follow-up")
        XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: session.tabID), "private composer")
    }

    func testMissingWorkspaceAdmissionRequeuesMixedBatchWithoutLosingReceiptOrLocalDraft() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let owner = session.activeRunOwnership
        let before = fixture.provider.promptedMessages.count
        session.acpWorkspaceAdmission = nil
        session.pendingACPSteeringInstructions.append(.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "local provider direction",
            attachments: [], taggedFileAttachments: [], draftText: "local draft",
            optimisticUserItemID: nil, createdAt: Date()
        ))
        let outcome = await steer(fixture, request: request("managed direction"))
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected queued receipt: \(outcome)") }
        await session.acpSteeringFlushTask?.value
        XCTAssertEqual(delivery.deliveryState, .queuedFollowUp)
        XCTAssertEqual(fixture.provider.promptedMessages.count, before)
        XCTAssertEqual(session.activeRunOwnership, owner)
        XCTAssertEqual(session.runState, .running)
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.contains { $0.providerText.contains("managed direction") })
        XCTAssertTrue(session.pendingInstructions.contains { $0.providerText.contains("local provider direction") && $0.localDraftText == "local draft" })
    }

    func testRunningACPManagedSteerDeliversFramedPrompt() async throws {
        let fixture = try await makeFixture()
        let message = request("Keep the parser fix & skip the rest.")
        let outcome = await steer(fixture, request: message)
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected delivery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .steered)
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        XCTAssertTrue(fixture.provider.promptedMessages.last?.userMessage.contains(envelope) == true)
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.id == delivery.targetItemID }))
        XCTAssertEqual(row.text, message.message)
        XCTAssertEqual(row.dispatchedProviderText, envelope)
        XCTAssertEqual(row.crossSessionAttribution, message.attribution)
    }

    func testOpenCodeSteerWithBrokenPipeRequeuesAndRetainsPendingHandoff() async throws {
        let fixture = try await makeFixture(closeStdinOnNew: true)
        let handoff = "<forked_session>Retained OpenCode continuity</forked_session>"
        fixture.session.pendingHandoff = .init(payload: handoff, createdAt: Date())
        let message = request("Follow up after the pipe failure")

        let outcome = await steer(fixture, request: message)

        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected follow-up recovery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .queuedFollowUp)
        XCTAssertEqual(fixture.session.pendingInstructions.count(where: { $0.providerText.contains(message.message) }), 1)
        XCTAssertTrue(fixture.provider.promptedMessages.last?.userMessage.contains(handoff) == true)
        XCTAssertEqual(fixture.session.pendingHandoff.payload, handoff)
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
    }

    func testWrittenACPPromptErrorIsUnconfirmedRatherThanRetried() async throws {
        let fixture = try await makeFixture(failPromptsContaining: "REFUSE_THIS_STEER")
        let message = request("REFUSE_THIS_STEER")
        let outcome = await steer(fixture, request: message)
        XCTAssertEqual(outcome, .blocked(.steerUnconfirmed))
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.items.contains { $0.text == message.message })
    }

    func testMixedLocalAndManagedBatchSettlesManagedOnly() async throws {
        let fixture = try await makeFixture()
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local direction",
            attachments: [], taggedFileAttachments: [], draftText: "local direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        fixture.session.pendingACPSteeringInstructions.append(local)
        let outcome = await steer(fixture, request: request("managed direction"))
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected delivery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .steered)
        let sent = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(sent.contains("local direction"))
        XCTAssertTrue(sent.contains("managed direction"))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
    }

    func testStaleRunRequeuesManagedSteerExactlyOnce() async throws {
        let fixture = try await makeFixture()
        let message = request("direction for the original run")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let sink = AgentSessionLinkManagedSteerSink()
        XCTAssertTrue(fixture.viewModel.submitAgentSessionLinkManagedSteer(
            tabID: fixture.session.tabID,
            session: fixture.session,
            displayText: message.message,
            turn: AgentSessionLinkManagedTurn(
                candidate: fixture.candidate, providerText: envelope,
                attribution: message.attribution, sink: sink
            ),
            route: .acpQueued
        ))
        fixture.session.installRunID(UUID())
        let settled = await sink.awaitOutcome(timeoutSeconds: 2)
        XCTAssertEqual(settled, .delivered(.queuedFollowUp))
        sink.resolve(.notAccepted(message: "late duplicate"))
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertEqual(fixture.session.pendingInstructions.first?.providerText, envelope)
    }

    func testActiveRunStopRestoresOnlyTypedLocalACPFollowUpDraft() async throws {
        let fixture = try await makeFixture()
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text",
            attachments: [], taggedFileAttachments: [], draftText: "local draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed direction")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            [local, managed], session: fixture.session,
            stopFence: AgentRunStartStopFence(session: fixture.session)
        )
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        let queued = try XCTUnwrap(fixture.session.pendingInstructions.first)
        XCTAssertTrue(queued.providerText.contains("local provider text"))
        XCTAssertTrue(queued.providerText.contains(envelope))
        XCTAssertEqual(queued.localDraftText, "local draft")

        XCTAssertEqual(fixture.session.runState, .running)
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID)
        let restored = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertEqual(restored, "local draft")
        XCTAssertFalse(restored.contains("managed direction"))
        XCTAssertFalse(restored.contains("local provider text"))
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testCompletedACPFallbackStopRestoresOnlyScheduledLocalDraft() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        XCTAssertTrue(fixture.session.acpController === fixture.controller)

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text",
            attachments: [], taggedFileAttachments: [], draftText: "typed local draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed scheduled direction")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            [local, managed], session: fixture.session,
            stopFence: AgentRunStartStopFence(session: fixture.session)
        )
        await entered.value()
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertNotNil(fixture.session.scheduledACPFollowUp)
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        release.finish(())
        await finished.value()
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains(message.message))
        XCTAssertFalse(draft.contains(envelope))
    }

    func testWindowCloseJoinsGatedFollowUpWithoutLaunchingAfterRetirement() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        let (batch, sink) = mixedSteeringBatch(fixture)
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            batch, session: fixture.session, stopFence: .init(session: fixture.session)
        )
        await entered.value()
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        let closing = AgentSessionLinkStopSignal<Void>()
        var closed = false
        let close = Task {
            closing.finish(())
            await fixture.viewModel.prepareForWindowClose()
            closed = true
        }
        // prepareForWindowClose fences its private scope before its first suspension.
        // This same-actor signal precedes the call without an intervening await.
        await closing.value()
        XCTAssertFalse(closed)
        release.finish(())
        await finished.value()
        await close.value
        XCTAssertTrue(closed)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains("managed scheduled direction"))
    }

    func testTerminalBarrierFollowUpStopRestoresTypedLocalDraft() async throws {
        let fixture = try await makeFixture()
        let (batch, sink) = mixedSteeringBatch(fixture)
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            batch, session: fixture.session,
            stopFence: AgentRunStartStopFence(session: fixture.session)
        )
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertEqual(fixture.session.pendingInstructions.first?.localDraftText, "typed local draft")

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }

        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session, supportsFollowUp: true)
        await entered.value()
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertNotNil(fixture.session.scheduledACPFollowUp)
        try await stopBeforeScheduledACPStart(fixture)
        release.finish(())
        await finished.value()

        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains("local provider text"))
        XCTAssertFalse(draft.contains("managed scheduled direction"))
    }

    func testViewModelCompletedFallbackStopRestoresTypedLocalDraft() async throws {
        let fixture = try await makeFixture()
        let (batch, sink) = mixedSteeringBatch(fixture)
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }

        let stopFence = AgentRunStartStopFence(session: fixture.session)
        for instruction in batch {
            fixture.viewModel.test_settleRejectedACPSteeringSubmission(
                id: instruction.id, session: fixture.session, stopFence: stopFence
            )
        }
        await entered.value()
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertEqual(fixture.session.scheduledACPFollowUp?.queuedInstructions.count, 1)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        try await stopBeforeScheduledACPStart(fixture)
        release.finish(())
        await finished.value()

        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains("local provider text"))
        XCTAssertFalse(draft.contains("managed scheduled direction"))
    }

    func testFailedSuccessorStartLeavesRemainingSiblingWithdrawableByStop() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let originalFence = AgentRunStartStopFence(session: fixture.session)
        let batch = (1 ... 3).map { index in
            AgentModeViewModel.TabSession.ACPSteeringInstruction(
                id: UUID(), targetRunID: fixture.session.runID,
                targetRunAttemptID: fixture.session.activeRunAttemptID,
                providerText: "pre-Stop payload \(index)",
                attachments: [], taggedFileAttachments: [], draftText: "typed draft \(index)",
                optimisticUserItemID: nil, createdAt: Date()
            )
        }
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)
        let firstFinished = AgentSessionLinkStopSignal<Void>()
        let secondFinished = AgentSessionLinkStopSignal<Void>()
        var starts = 0
        var finishes = 0
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            starts += 1
            if starts == 2 {
                // B reaches the real provider-availability check and fails before a prompt.
                fixture.session.selectedAgent = .cursor
            }
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = {
            finishes += 1
            if finishes == 1 { firstFinished.finish(()) }
            if finishes == 2 { secondFinished.finish(()) }
        }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        for instruction in batch {
            fixture.viewModel.test_settleRejectedACPSteeringSubmission(
                id: instruction.id, session: fixture.session, stopFence: originalFence
            )
        }
        XCTAssertEqual(fixture.session.scheduledACPFollowUp?.queuedInstructions.count, 2)
        await firstFinished.value()
        XCTAssertTrue(fixture.session.runState.isActive, "A must own a running turn before handoff")
        XCTAssertEqual(fixture.session.pendingInstructions.map(\.providerText), [
            "pre-Stop payload 2", "pre-Stop payload 3"
        ])
        XCTAssertTrue(fixture.session.pendingInstructions.allSatisfy { $0.stopFence == originalFence })

        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session, supportsFollowUp: true)
        await secondFinished.value()
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertEqual(fixture.session.pendingInstructions.map(\.providerText), ["pre-Stop payload 3"])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "typed draft 2")
        let snapshot = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: fixture.session, endpointMatchesGrant: true, isClosing: false
        )
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .pendingStart)

        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        let recovered = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertEqual(recovered.components(separatedBy: "\n"), ["typed draft 3", "typed draft 2"])

        fixture.session.selectedAgent = .openCode
        await fixture.viewModel.startAgentRun(tabID: fixture.session.tabID, initialMessage: "fresh run after Stop")
        await fixture.session.agentTask?.value
        let prompted = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(prompted.contains("fresh run after Stop"))
        XCTAssertFalse(prompted.contains("pre-Stop payload 2"))
        XCTAssertFalse(prompted.contains("pre-Stop payload 3"))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), recovered)
    }

    func testFailedScheduledACPStartWithdrawsAllFallbacksBeforeStop() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        let (mixed, sink) = mixedSteeringBatch(fixture, localDraft: "first typed draft")
        let secondLocal = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "second pre-Stop provider payload",
            attachments: [], taggedFileAttachments: [], draftText: "second typed draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let batch = mixed + [secondLocal]
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)

        let finished = AgentSessionLinkStopSignal<Void>()
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            // Cursor is deterministically unavailable in this fixture. Reject before any ACP call,
            // after all three typed fallbacks have been handed to the scheduled-start owner.
            fixture.session.selectedAgent = .cursor
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        let stopFence = AgentRunStartStopFence(session: fixture.session)
        for instruction in batch {
            fixture.viewModel.test_settleRejectedACPSteeringSubmission(
                id: instruction.id, session: fixture.session, stopFence: stopFence
            )
        }
        XCTAssertEqual(fixture.session.scheduledACPFollowUp?.queuedInstructions.count, 2)
        XCTAssertTrue(fixture.session.mcpFollowUpRunPending)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        await finished.value()

        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        let recovered = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertEqual(recovered, "first typed draft\nsecond typed draft")
        XCTAssertFalse(recovered.contains("managed scheduled direction"))

        // Stop now sees a settled, non-running target. A later fresh run must not rediscover
        // the pre-Stop managed envelope or either local provider payload in a handoff queue.
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), recovered)
        fixture.session.selectedAgent = .openCode
        await fixture.viewModel.startAgentRun(tabID: fixture.session.tabID, initialMessage: "fresh run after Stop")
        await fixture.session.agentTask?.value
        XCTAssertEqual(fixture.provider.promptedMessages.count, 1)
        let prompted = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(prompted.contains("fresh run after Stop"))
        XCTAssertFalse(prompted.contains("local provider text"))
        XCTAssertFalse(prompted.contains("second pre-Stop provider payload"))
        XCTAssertFalse(prompted.contains("managed scheduled direction"))
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testOldFlushResumingAfterStopCannotClearSuccessorSteering() async throws {
        let fixture = try await makeFixture()
        let oldRunID = try XCTUnwrap(fixture.session.runID)
        let oldAttemptID = try XCTUnwrap(fixture.session.activeRunAttemptID)
        let oldFence = AgentRunStartStopFence(session: fixture.session)
        // The old flush is held at MCP-idle wait while Stop invalidates its fence. A newly
        // accepted run queues its own steer before that old waiter resumes.
        fixture.session.stopState.invalidateScheduledStarts()
        let successor = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: UUID(), targetRunAttemptID: UUID(),
            providerText: "successor direction",
            attachments: [], taggedFileAttachments: [], draftText: "successor direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        fixture.session.pendingACPSteeringInstructions = [successor]
        fixture.viewModel.test_resumeStaleACPFlush(
            session: fixture.session, runID: oldRunID,
            runAttemptID: oldAttemptID, stopFence: oldFence
        )
        XCTAssertEqual(fixture.session.pendingACPSteeringInstructions.map(\.id), [successor.id])
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testStoppedFlushRestoresOnlyDequeuedLocalACPDraft() async throws {
        let fixture = try await makeFixture()
        let oldFence = AgentRunStartStopFence(session: fixture.session)
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local direction",
            attachments: [], taggedFileAttachments: [], draftText: "local direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed direction")
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "managed direction",
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: nil, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: UUID(),
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        fixture.session.stopState.invalidateScheduledStarts()
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            [local, managed], session: fixture.session, stopFence: oldFence
        )
        guard case .notAccepted = sink.outcome else { return XCTFail("managed steer must be refused") }
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("local direction"))
        XCTAssertFalse(draft.contains("managed direction"))
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testAugmentationSuspensionCannotMutateReboundACPQueueOrComposer() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_afterProviderInputAugmentation = {
            entered.finish(())
            await release.value()
        }
        fixture.session.pendingNonCodexUserInputTokenQueue = [111]
        let message = request("stale managed direction")
        let steering = Task { await self.steer(fixture, request: message) }
        await entered.value()
        fixture.session.stopState.invalidateScheduledStarts()
        fixture.session.installPersistentSessionBinding(
            AgentPersistentSessionBindingIdentity(tabID: fixture.session.tabID, sessionID: UUID())
        )
        fixture.session.pendingNonCodexUserInputTokenQueue = [222]
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "replacement draft")
        release.finish(())
        let outcome = await steering.value
        guard case .blocked = outcome else { return XCTFail("stale steer must not be delivered") }
        XCTAssertEqual(fixture.session.pendingNonCodexUserInputTokenQueue, [222])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "replacement draft")
        XCTAssertTrue(
            fixture.session.items.contains(where: { $0.text == message.message }),
            "a stale flush must not remove a row from the rebound session"
        )
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        fixture.viewModel.test_afterProviderInputAugmentation = nil
    }

    func testCancelWipesManagedQueueWithoutRestoringItsDraft() async throws {
        let fixture = try await makeFixture()
        let message = request("managed queue entry")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        sink.noteAppended(itemID: row.id)
        fixture.session.pendingACPSteeringInstructions.append(.init(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        ))
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID)
        guard case .notAccepted = sink.outcome else { return XCTFail("Queue wipe left a managed sink pending") }
        XCTAssertFalse(fixture.session.items.contains(where: { $0.id == row.id }))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
    }

    func testComposerAcceptanceAdvancesGenerationButManagedInputDoesNot() async throws {
        let fixture = try await makeFixture()
        let endpoint = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.session.tabID))
        let bridge = AgentSessionLinkRuntimeBridge.shared
        // This suite builds a synthetic window. Publish its live endpoint to the shared bridge
        // so ordinary stale-endpoint sweeps cannot retire the generation during provider awaits.
        let host = LiveWindowEndpointHost()
        host.register(fixture.viewModel, windowID: 1)
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        let before = bridge.captureWaitInput(for: endpoint)
        fixture.viewModel.test_beforeACPToolIdleWait = {
            XCTAssertGreaterThan(bridge.captureWaitInput(for: endpoint).generation, before.generation)
        }
        defer { fixture.viewModel.test_beforeACPToolIdleWait = nil }
        // Another MCP dispatch can be awaiting its acknowledgement; this is still local input.
        fixture.session.isMCPInstructionDispatchInProgress = true
        let submitted = fixture.viewModel.submitUserTurn(text: "accepted local input", tabID: fixture.session.tabID)
        fixture.session.isMCPInstructionDispatchInProgress = false
        guard case .submitted = submitted else { return XCTFail("Expected accepted composer input") }
        let after = bridge.captureWaitInput(for: endpoint)
        XCTAssertEqual(after.generation, before.generation + 1)
        let outcome = await steer(fixture, request: request("managed input"))
        guard case .delivered = outcome else { return XCTFail("Expected delivered managed input") }
        XCTAssertEqual(bridge.captureWaitInput(for: endpoint), after)
    }

    func testDeferredMCPInputDoesNotBecomeLocalAfterItsDispatchScopeEnds() async throws {
        let fixture = try await makeFixture()
        let endpoint = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.session.tabID))
        let bridge = AgentSessionLinkRuntimeBridge.shared
        // This suite builds a synthetic window. Publish its live endpoint to the shared bridge
        // so ordinary stale-endpoint sweeps cannot retire the generation during provider awaits.
        let host = LiveWindowEndpointHost()
        host.register(fixture.viewModel, windowID: 1)
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        let before = bridge.captureWaitInput(for: endpoint)
        try await fixture.viewModel.submitUserTurnAfterHydration(
            tabID: fixture.session.tabID,
            originalWriter: XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: XCTUnwrap(fixture.session.activeAgentSessionID))).writer,
            trimmedText: "deferred MCP input", attachmentsToSend: [], taggedFilesToSend: [],
            activeWorkflow: nil, stopFence: AgentRunStartStopFence(session: fixture.session),
            isLocalComposerInput: false
        )
        XCTAssertTrue(fixture.session.items.contains { $0.text == "deferred MCP input" })
        XCTAssertEqual(bridge.captureWaitInput(for: endpoint), before)
    }

    func testInputAcceptedDuringReleaseBarrierMustAlsoFinishBeforeDrain() async throws {
        let fixture = try await makeFixture()
        let first = AgentSessionLinkStopSignal<Void>()
        let second = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { first.finish(())
            second.finish(())
        }
        let firstTask = Task { await first.value() }
        fixture.session.observerWaitRelease = (fixture.session.runID, fixture.session.activeRunAttemptID, firstTask)
        var drained = false
        let drain = Task { @MainActor in
            try await fixture.session.awaitObserverWaitRelease(
                runID: fixture.session.runID!,
                runAttemptID: fixture.session.activeRunAttemptID
            )
            drained = true
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        let secondTask = Task { await second.value() }
        fixture.session.observerWaitRelease = (fixture.session.runID, fixture.session.activeRunAttemptID, secondTask)
        first.finish(())
        await firstTask.value
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(drained, "A newer accepted input still owns a pending barrier")
        second.finish(())
        try await drain.value
        XCTAssertTrue(drained)
    }

    func testAcceptedInputReleaseFinishesBeforeACPToolIdleDrain() async throws {
        let fixture = try await makeFixture()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        var releaseFinished = false
        let forwarding = Task { @MainActor in
            await release.value()
            releaseFinished = true
        }
        fixture.session.observerWaitRelease = (
            fixture.session.runID, fixture.session.activeRunAttemptID, forwarding
        )
        fixture.viewModel.test_beforeACPToolIdleWait = {
            XCTAssertTrue(releaseFinished, "Host idle drain must follow the accepted-input release barrier")
        }
        defer { fixture.viewModel.test_beforeACPToolIdleWait = nil }
        let steering = Task { await self.steer(fixture, request: self.request("ordered steer")) }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(releaseFinished)
        release.finish(())
        let outcome = await steering.value
        guard case .delivered = outcome else { return XCTFail("Expected accepted steering, got \(outcome)") }
    }

    func testUserStopRestoresQueuedLocalACPTextOnceInOrder() async throws {
        let fixture = try await makeFixture()
        let entered = expectation(description: "ACP flush waiting for tool idle")
        let withdrawn = expectation(description: "Stop withdrew queued work")
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeACPToolIdleWait = {
            entered.fulfill()
            await release.value()
        }
        fixture.viewModel.runService.testBeforeCancellationCommit = { _ in withdrawn.fulfill() }
        defer {
            fixture.viewModel.test_beforeACPToolIdleWait = nil
            fixture.viewModel.runService.testBeforeCancellationCommit = nil
        }
        let first = localSteeringInstruction(fixture, draft: "first local draft")
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "still typing")
        let second = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "second provider text",
            attachments: [], taggedFileAttachments: [], draftText: "second local draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        fixture.session.pendingACPSteeringInstructions = [first, second]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11, 22]
        let steering = Task { await self.steer(fixture, request: self.request("withdraw managed direction")) }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(fixture.session.pendingACPSteeringInstructions.count, 3)
        let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID) }
        await fulfillment(of: [withdrawn], timeout: 5)
        release.finish(())
        await stop.value
        fixture.viewModel.runService.testBeforeCancellationCommit = nil
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "first local draft\nsecond local draft\nstill typing")
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "first local draft\nsecond local draft\nstill typing")
    }

    func testUserStopRestoresDequeuedLocalACPTextWithoutManagedEnvelope() async throws {
        let fixture = try await makeFixture()
        let entered = expectation(description: "ACP batch dequeued for augmentation")
        let withdrawn = expectation(description: "Stop withdrew queued work")
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_afterProviderInputAugmentation = {
            entered.fulfill()
            await release.value()
        }
        fixture.viewModel.runService.testBeforeCancellationCommit = { _ in withdrawn.fulfill() }
        defer {
            fixture.viewModel.test_afterProviderInputAugmentation = nil
            fixture.viewModel.runService.testBeforeCancellationCommit = nil
        }
        let local = localSteeringInstruction(fixture, draft: "typed local draft")
        fixture.session.pendingACPSteeringInstructions = [local]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let steering = Task { await self.steer(fixture, request: self.request("withdraw dequeued managed direction")) }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID) }
        await fulfillment(of: [withdrawn], timeout: 5)
        release.finish(())
        await stop.value
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "typed local draft")
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testUserStopDoesNotReplayACPBatchWrittenBeforeTurnCompletion() async throws {
        let fixture = try await makeFixture(holdPrompts: true)
        let local = localSteeringInstruction(fixture, draft: "already handed to provider")
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "still typing")
        fixture.session.pendingACPSteeringInstructions = [local]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let message = request("in-flight managed direction")
        let steering = Task { await self.steer(fixture, request: message) }
        try await XCTUnwrap(fixture.promptGate).waitUntilEntered()
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let managedRow = try XCTUnwrap(fixture.session.items.first { $0.text == message.message })
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID, completion: .terminalTeardownCompleted)
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerUnconfirmed))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "still typing")
        XCTAssertTrue(fixture.session.items.contains { $0.id == local.optimisticUserItemID })
        XCTAssertTrue(fixture.session.items.contains { $0.id == managedRow.id })
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
    }

    func testACPControllerTeardownWithdrawsManagedSteerBeforeDequeue() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeACPToolIdleWait = {
            entered.finish(())
            await release.value()
        }
        defer { fixture.viewModel.test_beforeACPToolIdleWait = nil }

        let message = request("queued before shutdown")
        let steering = Task { await self.steer(fixture, request: message) }
        await entered.value()
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.text == message.message }))
        XCTAssertNotNil(row.dispatchedProviderText)
        XCTAssertEqual(fixture.session.pendingACPSteeringInstructions.count, 1)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)

        await fixture.session.teardownACPControllerIfPresent()
        release.finish(())
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertFalse(fixture.session.items.contains(where: { $0.id == row.id }))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testControllerTeardownWithdrawsDequeuedManagedBatchDuringAugmentation() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_afterProviderInputAugmentation = {
            entered.finish(())
            await release.value()
        }
        defer { fixture.viewModel.test_afterProviderInputAugmentation = nil }
        let message = request("managed direction during teardown")
        let steering = Task { await self.steer(fixture, request: message) }
        await entered.value()
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let optimisticRow = try XCTUnwrap(fixture.session.items.first(where: { $0.text == message.message }))
        await fixture.session.teardownACPControllerIfPresent()
        release.finish(())
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertFalse(fixture.session.items.contains(where: { $0.id == optimisticRow.id }))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testACPDiscoveryCannotStageHandoffAfterControllerTeardown() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let catalog = fixture.viewModel.test_providerSwitchSkillCatalog
        catalog.markDirty()
        catalog.test_beforePublish = {
            entered.finish(())
            await release.value()
        }
        defer { release.finish(())
            catalog.test_beforePublish = nil
        }
        fixture.session.pendingHandoff = .init(payload: "<forked_session>Retained ACP continuity</forked_session>", createdAt: Date())
        fixture.session.pendingACPSteeringInstructions = [localSteeringInstruction(fixture, draft: "local discovery draft")]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let service = fixture.viewModel.test_initializeRunService()
        let accepted = await service.submitQueuedACPSteeringIfSupported(session: fixture.session)
        XCTAssertTrue(accepted)
        let flush = try XCTUnwrap(fixture.session.acpSteeringFlushTask)
        await entered.value()
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        await fixture.session.teardownACPControllerIfPresent()
        release.finish(())
        await flush.value
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        XCTAssertTrue(fixture.session.pendingHandoff.hasPayload)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "local discovery draft")
    }

    func testInterruptedAttributedReplayUsesExactStoredProviderBytes() async throws {
        let fixture = try await makeFixture()
        let attribution = request("x").attribution
        let exact = "  <cross_session_message delegation=\"user_delegated_management\">\n\u{00E9}&amp;\n</cross_session_message>  "
        let prior = AgentChatItem.user(
            "raw overseer words", sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: attribution, dispatchedProviderText: exact
        )
        fixture.session.appendItem(prior)
        let next = AgentChatItem.user("new steer", sequenceIndex: fixture.session.nextSequenceIndex)
        XCTAssertEqual(
            fixture.viewModel.interruptedACPProviderText(for: fixture.session, before: next), exact
        )
        let restored = AgentChatItemPersist(from: prior).toItem()
        XCTAssertEqual(restored.dispatchedProviderText, exact)
    }

    func testInterruptedManagedSteerRedispatchReplaysFullProviderEnvelope() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session

        // First managed message starts turn A via the real send transaction so A is genuinely
        // dispatched on wire with its full management envelope.
        var first = request("First overseer direction & keep <>\"' literal")
        first.framing = .management
        let firstOutcome = await vm.linkExecutionRuntime.agentSessionLinkPerformSend(
            to: fixture.candidate, request: first,
            liveness: { Self.liveness }, commitAuthorization: { .committed }
        )
        guard case let .delivered(firstDelivery) = firstOutcome else {
            return XCTFail("Expected first managed send delivery: \(firstOutcome)")
        }
        let promptFirst = try await fixture.scheduler.waitForPrompt(1)
        let firstEnvelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: first.observerSessionID, sourceName: first.observerDisplayName,
            linkID: first.linkID, linkGeneration: first.linkGeneration,
            message: first.message, framing: .management
        )
        XCTAssertTrue(promptFirst.text.contains(firstEnvelope))
        let firstRow = try XCTUnwrap(
            session.items.first(where: { $0.id == firstDelivery.targetItemID })
        )
        XCTAssertEqual(firstRow.text, first.message)
        XCTAssertEqual(firstRow.dispatchedProviderText, firstEnvelope)

        // Second managed steer interrupts the genuinely dispatched first managed turn A.
        // The replayed bytes must be the exact provider envelope, framing included.
        let second = request("Second overseer direction")
        let secondTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate, request: second,
                liveness: { Self.liveness }, commitAuthorization: { .committed }
            )
        }
        let promptSecond = try await fixture.scheduler.waitForPrompt(2)
        let secondEnvelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: second.observerSessionID, sourceName: second.observerDisplayName,
            linkID: second.linkID, linkGeneration: second.linkGeneration,
            message: second.message, framing: .management
        )
        XCTAssertTrue(promptSecond.text.contains("<interrupted_user_messages>"))
        XCTAssertTrue(promptSecond.text.contains(firstEnvelope))
        XCTAssertTrue(promptSecond.text.contains("delegation=\"user_delegated_management\""))
        XCTAssertTrue(promptSecond.text.contains("source_session_id=\"\(first.observerSessionID.uuidString)\""))
        XCTAssertTrue(promptSecond.text.contains("<steering_messages>"))
        XCTAssertTrue(promptSecond.text.contains(secondEnvelope))

        fixture.scheduler.complete(2, stopReason: "end_turn")
        let secondOutcome = await secondTask.value
        guard case let .delivered(secondDelivery) = secondOutcome else {
            return XCTFail("Expected second managed steer delivery: \(secondOutcome)")
        }
        XCTAssertEqual(secondDelivery.deliveryState, .steered)
        let secondRow = try XCTUnwrap(
            session.items.first(where: { $0.id == secondDelivery.targetItemID })
        )
        XCTAssertEqual(secondRow.text, second.message)
        XCTAssertEqual(secondRow.dispatchedProviderText, secondEnvelope)
        XCTAssertEqual(secondRow.crossSessionAttribution, second.attribution)
    }

    func testLegacyAttributedReplayDropsAndLocalReplayRemains() async throws {
        let fixture = try await makeFixture()
        let attribution = request("x").attribution
        fixture.session.appendItem(.user(
            "legacy overseer words", sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: attribution
        ))
        let next = AgentChatItem.user("new steer", sequenceIndex: fixture.session.nextSequenceIndex)
        XCTAssertNil(fixture.viewModel.interruptedACPProviderText(for: fixture.session, before: next))
        fixture.session.appendItem(.user("local message", sequenceIndex: fixture.session.nextSequenceIndex))
        let afterLocal = AgentChatItem.user("another steer", sequenceIndex: fixture.session.nextSequenceIndex)
        XCTAssertNotNil(fixture.viewModel.interruptedACPProviderText(for: fixture.session, before: afterLocal))
    }

    func testExternalSteeringWaiterReceivesFramedInputNotDisplayText() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let endpoint = fixture.candidate.domainEndpoint
        let command = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(endpoint: endpoint))
        let registration = await AgentRunSessionStore.register(sessionID: endpoint.sessionID)
        addTeardownBlock { @MainActor in
            session.mcpControlContext = nil
            await AgentRunSessionStore.cleanup(registration: registration)
        }
        let activationID = UUID()
        guard case let .accepted(epoch) = await AgentRunSessionStore.beginEpoch(registration: registration, activationID: activationID, expectedCurrentEpoch: nil, transitionKind: .initial) else {
            return XCTFail("Expected initial waiter epoch")
        }
        session.mcpControlContext = .init(sessionID: endpoint.sessionID, activationID: activationID, writerIdentity: command.writer.identity, registration: registration, currentEpoch: epoch, preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil, interactionTransport: .mcp(sessionID: endpoint.sessionID, originatingConnectionID: nil), suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: nil, autoEditOverride: nil)
        let cursor = AgentRunSessionStore.WaitCursor(registration: registration, epoch: epoch)
        let waiter = Task { await AgentRunSessionStore.waitUntilInteresting(cursor: cursor, timeoutSeconds: 5) }
        defer { waiter.cancel() }
        try await AsyncTestWait.waitUntil("MCP waiter parked") {
            await AgentRunSessionStore.shared.test_waiterCount(registration: registration) == 1
        }
        let message = "a < b"
        let metadata = AgentExternalInputMetadata(origin: .externalClient, context: "reference & data")
        let frame = AgentModeViewModel.externalClientMessageFrame(message, context: metadata.context)
        XCTAssertEqual(AgentModeViewModel.externalClientMessageFrame(message, context: ""), AgentModeViewModel.externalClientMessageFrame(message, context: nil))
        XCTAssertEqual(frame, """
        <client_message source="local_client" verified="false">
        <context>
        reference &amp; data
        </context>
        <message>
        a &lt; b
        </message>
        </client_message>
        """)
        let sink = AgentSessionLinkManagedSteerSink()
        let turn = AgentNoncomposerTurn(endpoint: endpoint, providerText: frame, externalInputMetadata: metadata, sink: sink)
        XCTAssertTrue(fixture.viewModel.submitNoncomposerSteer(tabID: session.tabID, session: session, displayText: message, turn: turn, route: .acpQueued))
        guard case let .noteworthySnapshot(wake) = await waiter.value else {
            return XCTFail("Expected a steering wake")
        }
        XCTAssertEqual(wake.reason, .steeringRequested)
        XCTAssertEqual(wake.steeringMessage, frame)
        XCTAssertEqual(session.items.last { $0.kind == .user }?.text, message)
        _ = await sink.awaitOutcome(timeoutSeconds: 5)
    }

    func testExternalInterruptedReplayUsesExactProviderTextOrDropsInBothRoutes() async throws {
        let fixture = try await makeFixture()
        let metadata = AgentExternalInputMetadata(origin: .externalClient, context: "<reference>")
        let exact = AgentModeViewModel.externalClientMessageFrame("raw input", context: metadata.context)
        for prepared in [nil, exact] as [String?] {
            fixture.session.appendItem(.user(
                "raw input",
                sequenceIndex: fixture.session.nextSequenceIndex,
                externalInputMetadata: metadata,
                dispatchedProviderText: prepared
            ))
            let next = AgentChatItem.user("next", sequenceIndex: fixture.session.nextSequenceIndex)
            XCTAssertEqual(fixture.viewModel.interruptedACPProviderText(for: fixture.session, before: next), prepared)
            XCTAssertEqual(AgentSessionLinkExecutionRuntime.interruptedACPProviderText(for: fixture.session, before: next), prepared)
        }
    }

    func testExistingRoutesAndUnavailableStateStayUnchanged() async throws {
        let fixture = try await makeFixture()
        XCTAssertEqual(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session), .acpQueued)
        fixture.session.acpController = nil
        XCTAssertNil(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session))
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkSteerAdmission(for: fixture.session, liveness: Self.liveness),
            .blocked(.steerUnavailable)
        )
        fixture.session.selectedAgent = .claudeCode
        XCTAssertEqual(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session), .claudeInterrupt)
        fixture.session.selectedAgent = .codexExec
        XCTAssertEqual(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session), .codex)
    }

    // MARK: - Real Producer Consecutive Steering & Rollover Tests (PR 1B)

    private struct RealFixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let controller: ACPAgentSessionController
        let provider: AgentSessionLinkCapturingACPProvider
        let scheduler: AgentSessionLinkACPPromptScheduler
        let directory: URL
        let rpcLogURL: URL
        let promptLogURL: URL
    }

    private func makeRealFixture(
        providerID: ACPProviderID = .openCode,
        extraEnv: [String: String] = [:]
    ) async throws -> RealFixture {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RealACPSteer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let scheduler = try AgentSessionLinkACPPromptScheduler(directory: directory)
        let rpcLogURL = directory.appendingPathComponent("rpc.jsonl")
        let promptLogURL = directory.appendingPathComponent("prompts.jsonl")

        var environment: [String: String] = [
            "ACP_DEFER_PROMPTS": "1",
            "ACP_CONTROL_FIFO": scheduler.fifoPath,
            "ACP_RPC_LOG": rpcLogURL.path,
            "ACP_PROMPT_LOG": promptLogURL.path
        ]
        if providerID == .antigravity {
            environment["ACP_TEST_ANTIGRAVITY_PROMPT"] = "1"
        }
        for (key, value) in extraEnv {
            environment[key] = value
        }

        let agentKind: AgentProviderKind = switch providerID {
        case .antigravity: .antigravity
        case .openCode: .openCode
        case .cursor: .cursor
        case .devin: .devin
        case .grokBuild: .grokBuild
        }
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: providerID, commandPath: script.path, environment: environment
        )
        provider.usesDefaultNormalizer = true
        let request = ACPRunRequest(
            agentKind: agentKind, modelString: nil, workspacePath: directory.path,
            resumeSessionID: nil, attachments: [], taskLabelKind: nil
        )
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: ACPAgentSessionAppHost(allowsModelCatalogPublication: false),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()

        let tabID = UUID()
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true }
        )
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        await prompt.awaitInitialModelRefreshCompletion()
        api.isOpenCodeConnected = true
        let manager = WorkspaceManagerViewModel(
            fileManager: files, promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Real ACP steer target", repoPaths: [directory.path], ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)], activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: directory.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: prompt,
            testWorkspaceManager: manager
        )
        viewModel.test_initializeRunService(
            mcpServerEnabler: { true },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            expectedPIDPolicyArmer: { _ in true }
        )
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            directory.appendingPathComponent("\(UUID().uuidString).json")
        }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = agentKind
        session.selectedModelRaw = "model-a"
        session.hasLoadedPersistedState = true
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "Real ACP steer target", isWindowClosing: false
        ))
        // Pre-attach the bootstrapped controller and process runID so the real runner reuses
        // this scripted ACP process without spawning an external CLI binary.
        session.providerSessionID = "monitor-acp-session"
        session.acpController = controller
        session.installRunID(UUID())

        let cleanupFixture = Fixture(
            viewModel: viewModel, manager: manager, session: session, candidate: candidate,
            controller: controller, provider: provider, directory: directory, promptGate: nil
        )
        fixtures.append(cleanupFixture)
        return RealFixture(
            viewModel: viewModel, manager: manager, session: session, candidate: candidate,
            controller: controller, provider: provider, scheduler: scheduler,
            directory: directory, rpcLogURL: rpcLogURL, promptLogURL: promptLogURL
        )
    }

    private func readRPCMethods(from url: URL) -> [String] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["direction"] as? String == "request",
                  let payload = obj["payload"] as? [String: Any],
                  let method = payload["method"] as? String else { return nil }
            return method
        }
    }

    func testRefusalAfterInterruptReleasesHeldTerminal() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A initial", tabID: tabID)
        let promptA = try await fixture.scheduler.waitForPrompt(1)
        XCTAssertTrue(promptA.text.contains("Prompt A initial"))

        // Inject a staged provider-switch handoff without proof while B waits at the idle gate,
        // so after session/cancel settles A, B is refused at physical dispatch proof/acquire.
        vm.test_beforeACPToolIdleWait = {
            session.pendingHandoff.providerSwitchDelivery = .sending
            session.pendingHandoff.isStagedForSend = true
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Steer B refused after cancel", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)

        // F1: Without controller-owned publication deferral, the early count mask swallowed A's
        // cancelled terminal and B's refusal leaves the run stuck in .running forever.
        try await AsyncTestWait.waitUntil("run to settle to terminal after B refusal", timeout: 4.0) {
            !session.runState.isActive
        }
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2), "Refused B must never be written to wire")
    }

    func testNaturalCompletionDuringIdleWaitThenRefusalCompletesRun() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A natural", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        let idleEntered = expectation(description: "idle gate entered")
        var releaseIdle: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            idleEntered.fulfill()
            await withCheckedContinuation { releaseIdle = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Steer B during natural completion", tabID: tabID)
        await fulfillment(of: [idleEntered], timeout: 3.0)

        // Complete A naturally while B is paused at the idle gate.
        fixture.scheduler.complete(1, stopReason: "end_turn")

        // F1/F4: With the early count mask, A's natural terminal was swallowed and the run
        // never transitions to .completed while idle gate is held.
        try await AsyncTestWait.waitUntil("A natural completion reaches terminal", timeout: 4.0) {
            !session.runState.isActive || fixture.scheduler.hasPrompt(2)
        }
        releaseIdle?.resume()

        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptB.text.contains("Steer B during natural completion"))
        XCTAssertFalse(
            promptB.text.contains("<interrupted_user_messages>"),
            "Naturally completed A must not be framed as interrupted"
        )
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("follow-up B settles to completed", timeout: 4.0) {
            session.runState == .completed
        }
    }

    private func makeWakeSnapshot(_ fixture: RealFixture, body: String) throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
        let vm = fixture.viewModel
        let session = fixture.session
        let runtime = vm.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
        let peer = Self.observer
        let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        runtime.agentSessionLinkPublishPromptInventory(.init(
            observerSessionID: endpoint.sessionID, linkSetRevision: 1,
            items: [.init(targetSessionID: peer.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "manage"], reference: ref)]
        ), to: endpoint)
        session.oversight.autoWakeOnUpdates = true
        session.oversight.autoWakeTargetSessionIDs = [peer.sessionID]
        session.oversight.routineWakeIntervalEnabled = false // The status must still admit after the first acquisition.
        var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
        reducer.setAutoWakeLanes([.init(reference: ref, targetEndpoint: peer, targetSessionID: peer.sessionID, isEffectivelySelected: true)])
        reducer.enable(
            samples: [.init(reference: ref, targetEndpoint: peer, targetSessionID: peer.sessionID, displayName: "Worker", status: .running, idleForSend: false)],
            linkSetRevision: 1
        )
        reducer.reconcile(
            samples: [.init(reference: ref, targetEndpoint: peer, targetSessionID: peer.sessionID, displayName: "Worker", status: .idle, idleForSend: true)],
            linkSetRevision: 1, deliverable: true
        )
        XCTAssertEqual(reducer.enqueueOverseerMessage(reference: ref, sourceEndpoint: peer, linkSetRevision: 1, body: body), .accepted)
        return reducer.snapshot
    }

    func testParkedNoteRefusalAfterAcquisitionDoesNotSuppressUnsentWakeMessage() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        let runtime = fixture.viewModel.linkExecutionRuntime
        let snapshot = try makeWakeSnapshot(fixture, body: "Still awaiting handoff")
        let endpoint = snapshot.observerEndpoint
        let message = try XCTUnwrap(snapshot.overseerMessages.first)
        let owner = try AgentSelfCompactOwner(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            runID: XCTUnwrap(session.runID), runAttemptID: UUID()
        )
        var state = AgentSelfCompactState()
        _ = state.reserve(note: "continue safely", idempotencyKey: "parked-wake", maximumNoteUTF8Bytes: 1024, owner: owner)
        state.active?.compactTurnSucceeded = true
        state.active?.phase = .parked
        session.selfCompactState = state
        session.selfCompactVerifiedWakeRequestID = try XCTUnwrap(state.active?.id)

        // Reject only this carry at the runner's final note-owner fence, not the wake itself.
        var refusedAfterAcquisition = false
        session.selfCompactNoteOwnerIsCurrent = { [weak session] in
            guard let session, session.oversight.pendingAutoWake?.phase == .dispatching, !refusedAfterAcquisition else { return true }
            refusedAfterAcquisition = true
            return false
        }
        runtime.test_agentSessionLinkOverseerMessageProof = { _ in true }
        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        let wakeID = try XCTUnwrap(session.oversight.pendingAutoWake?.wakeID)
        try await AsyncTestWait.waitUntil("parked wake settled") { session.oversight.pendingAutoWake?.wakeID != wakeID }
        XCTAssertTrue(refusedAfterAcquisition)
        XCTAssertFalse(fixture.scheduler.hasPrompt(1))
        XCTAssertEqual(session.oversight.suppressedWakeFingerprint?.overseerMessageOccurrences, [])
        XCTAssertFalse(session.oversight.suppressedOverseerMessageOccurrences.contains(message.occurrence))

        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        XCTAssertEqual(session.oversight.pendingAutoWake?.requiredOverseerMessageOccurrence, message.occurrence)
        runtime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
    }

    func testOverlappingAntigravitySteerCannotEraseReleasedWakeMessageOnFailure() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let runtime = vm.linkExecutionRuntime
        let body = "Released on first prompt only"
        let snapshot = try makeWakeSnapshot(fixture, body: body)
        let message = try XCTUnwrap(snapshot.overseerMessages.first)
        runtime.test_agentSessionLinkOverseerMessageProof = { _ in true }
        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: snapshot.observerEndpoint)
        let wakeID = try XCTUnwrap(session.oversight.pendingAutoWake?.wakeID)
        let first = try await fixture.scheduler.waitForPrompt(1)
        XCTAssertTrue(first.text.contains(body))
        XCTAssertEqual(session.oversight.pendingAutoWake?.wakeID, wakeID)

        runtime.test_agentSessionLinkOverseerMessageProof = { _ in false }
        vm.submitUserTurn(text: "Overlapping steer", tabID: session.tabID)
        let second = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(second.text.contains("Overlapping steer"))
        XCTAssertFalse(second.text.contains(body))
        let overlapping = try XCTUnwrap(session.oversight.pendingAutoWake)
        XCTAssertEqual(overlapping.wakeID, wakeID)
        XCTAssertEqual(overlapping.attemptedFingerprint?.overseerMessageOccurrences, [message.occurrence])
        fixture.scheduler.fail(2)
        fixture.scheduler.fail(1)
        try await AsyncTestWait.waitUntil("ambiguous wake settled") { session.oversight.pendingAutoWake == nil }
        XCTAssertTrue(session.oversight.suppressedOverseerMessageOccurrences.contains(message.occurrence))
    }

    func testConsecutiveComposerSteersRolloverWhileBOutstanding() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        try await AsyncTestWait.waitUntil("Antigravity prompt 1 or failure", timeout: 3.0) {
            fixture.scheduler.hasPrompt(1) || session.runState == .failed
        }
        if session.runState == .failed {
            let errorText = session.items.last(where: { $0.kind == .error })?.text ?? "unknown"
            XCTFail("Antigravity prompt A failed before wire: \(errorText)")
            return
        }
        let promptA = try await fixture.scheduler.waitForPrompt(1)
        XCTAssertTrue(promptA.text.contains("Antigravity Prompt A"))
        let originalRunID = try XCTUnwrap(session.runID)
        let attemptA = try XCTUnwrap(session.activeRunAttemptID)

        // B overlaps A without cancelling.
        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptB.text.contains("Antigravity Steer B"))

        // C arrives while B is still outstanding.
        vm.submitUserTurn(text: "Antigravity Follow-up C", tabID: tabID)

        // Complete A late (superseded), then complete B.
        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")

        // C must roll over cleanly into a new attempt on the same process.
        let promptC = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptC.text.contains("Antigravity Follow-up C"))
        XCTAssertEqual(session.runID, originalRunID, "Rollover must reuse healthy process runID")
        XCTAssertNotEqual(session.activeRunAttemptID, attemptA, "Rollover must start a distinct attempt")

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C completes cleanly", timeout: 4.0) {
            session.runState == .completed
        }

        let methods = readRPCMethods(from: fixture.rpcLogURL)
        XCTAssertFalse(methods.contains("session/cancel"), "Antigravity must never send session/cancel")
    }

    func testWithdrawnManagedPredecessorNeverFramedIntoSuccessor() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Real Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Pause flush before dequeue so managed B is appended as an optimistic user row,
        // then withdrawn/revoked before C is submitted.
        let gateEntered = expectation(description: "idle wait entered")
        var releaseGate: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            gateEntered.fulfill()
            await withCheckedContinuation { releaseGate = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        let managedB = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Withdrawn Managed B"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        await fulfillment(of: [gateEntered], timeout: 3.0)

        // Submit local C while B is still pending in queue (never written to wire).
        // Under F2, C captures B's optimistic row as `interruptedPromptProviderText`!
        vm.submitUserTurn(text: "Local Steer C", tabID: tabID)

        // Revoke/withdraw B before releasing the flush.
        if let managedBInstruction = session.pendingACPSteeringInstructions.first(where: { $0.managed != nil }) {
            vm.runService.withdrawQueuedManagedACPSteering(
                id: managedBInstruction.id,
                session: session,
                stopFence: AgentRunStartStopFence(session: session)
            )
        }
        releaseGate?.resume()

        let managedOutcome = await managedB.value
        if case .delivered = managedOutcome {
            XCTFail("Withdrawn managed B must not report delivered")
        }

        let promptC = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptC.text.contains("Local Steer C"))
        XCTAssertTrue(promptC.text.contains("Real Prompt A"), "A was actually interrupted and should be framed")
        XCTAssertFalse(
            promptC.text.contains("Withdrawn Managed B"),
            "F2: Withdrawn B must never be framed into successor C"
        )

        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testUncertainBRecoversQueuedCWithoutReplayingB() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Managed B is written to wire and held.
        let managedB = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Uncertain Managed B"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptB.text.contains("Uncertain Managed B"))

        // Managed C arrives while B is outstanding.
        let managedC = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Pending Managed C"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C is queued while B is outstanding", timeout: 3.0) {
            !session.pendingACPSteeringInstructions.isEmpty || !session.pendingInstructions.isEmpty
        }

        // B fails on transport (uncertain write B + failed terminal).
        fixture.scheduler.fail(2, message: "transport failure during B")

        let outcomeB = await managedB.value
        let outcomeC = await managedC.value
        if case .blocked(.steerUnconfirmed) = outcomeB {
            // Expected: B was written, completion unknown.
        } else {
            XCTFail("Expected B to resolve .blocked(.steerUnconfirmed), got \(outcomeB)")
        }
        if case .blocked(.steerNotAccepted) = outcomeC {
            // Expected: C was never written and failed terminal must withdraw C cleanly without waiting 30s.
        } else {
            XCTFail("Expected C to be withdrawn (.blocked(.steerNotAccepted)) on B failure, got \(outcomeC)")
        }
        XCTAssertFalse(fixture.scheduler.hasPrompt(3), "C must not auto-launch after failure and B must never replay")
    }

    func testConsecutiveComposerSteersCoalesceBeforeWrite() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        let idleEntered = expectation(description: "idle gate entered")
        var releaseIdle: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            idleEntered.fulfill()
            await withCheckedContinuation { releaseIdle = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Coalesced Steer B", tabID: tabID)
        await fulfillment(of: [idleEntered], timeout: 3.0)
        vm.submitUserTurn(text: "Coalesced Steer C", tabID: tabID)
        releaseIdle?.resume()

        let promptBC = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptBC.text.contains("Coalesced Steer B"))
        XCTAssertTrue(promptBC.text.contains("Coalesced Steer C"))
        XCTAssertFalse(promptBC.text.contains("<interrupted_user_messages>"))
        XCTAssertFalse(fixture.scheduler.hasPrompt(3))

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("coalesced B+C completes", timeout: 4.0) {
            session.runState == .completed
        }
        XCTAssertFalse(readRPCMethods(from: fixture.rpcLogURL).contains("session/cancel"))
    }

    func testIdenticalDeliberateSteersNotDeduplicatedByText() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "continue", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "continue", tabID: tabID)
        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(
            promptB.text.contains("<interrupted_user_messages>"),
            "Identical deliberate text must still frame interrupted A by distinct source identity"
        )
        XCTAssertTrue(promptB.text.contains("<steering_messages>"))

        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("identical steer completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testReplacementApprovalDoesNotWaitForPromptResponse() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A before approval", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Steer B requesting approval", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        // While B's prompt RPC response is held, B issues a session/request_permission.
        // Because replacement commit happens synchronously at frame write (no consumer suspension),
        // the approval must surface and settle without deadlocking.
        fixture.scheduler.requestPermission(2, requestID: 9001, title: "Run build check")
        try await AsyncTestWait.waitUntil("approval presented while B response held", timeout: 4.0) {
            session.pendingApproval != nil && session.runState == .waitingForApproval
        }
        let approval = try XCTUnwrap(session.pendingApproval)
        guard case let .acp(approvalID) = approval.requestID else {
            return XCTFail("Expected ACP approval request ID, got \(approval.requestID)")
        }
        await fixture.controller.respondToPermissionRequest(id: approvalID, decision: .accept)
        try await fixture.scheduler.waitForPermissionResponse(9001)

        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("B completes after approval", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testManagedCRetainedAcrossLongBResponse() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let originalRunID = try XCTUnwrap(session.runID)
        let attemptA = try XCTUnwrap(session.activeRunAttemptID)

        // Managed B is written and held.
        let managedB = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Long running B"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        _ = try await fixture.scheduler.waitForPrompt(2)

        // Managed C arrives while B is still outstanding.
        let managedC = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Managed C rollover"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C queued during B", timeout: 3.0) {
            !session.pendingACPSteeringInstructions.isEmpty || !session.pendingInstructions.isEmpty
        }

        // Complete A and B cleanly; C must roll over onto the same healthy process with a new attempt.
        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        let promptC = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptC.text.contains("Managed C rollover"))
        XCTAssertEqual(session.runID, originalRunID)
        XCTAssertNotEqual(session.activeRunAttemptID, attemptA)

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C completes", timeout: 4.0) {
            session.runState == .completed
        }
        let outcomeB = await managedB.value
        let outcomeC = await managedC.value
        guard case let .delivered(deliveryB) = outcomeB else {
            return XCTFail("Expected B delivered, got \(outcomeB)")
        }
        XCTAssertEqual(deliveryB.deliveryState, .steered)
        guard case let .delivered(deliveryC) = outcomeC else {
            return XCTFail("Expected C delivered as queuedFollowUp, got \(outcomeC)")
        }
        XCTAssertEqual(deliveryC.deliveryState, .queuedFollowUp)
    }

    // MARK: - Round-1 Review Remediation Tests (P1 + P2s)

    func testRevokingOneManagedRolloverSiblingPreservesHealthySiblings() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Hold B on wire so C1 (managed, later revoked) and C2 (managed, stays live) roll over together.
        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        var c1Live = true
        let c1Task = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Revoked Managed C1"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: c1Live,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C1 queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }
        let c2Task = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Healthy Managed C2"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C1 and C2 both queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 2
        }

        // Pause scheduled follow-up launch right before execution so we can revoke C1 after
        // both C1 and C2 have already rolled over into the coalesced continuation instruction.
        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Revoke ONLY C1 before releasing the scheduled follow-up launch.
        c1Live = false
        releaseFollowUp?.resume()

        // P2 #2: C2 must still be dispatched on wire without C1, and C1's attributed row must be withdrawn.
        let promptC2 = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptC2.text.contains("Healthy Managed C2"), "Healthy sibling C2 must survive C1 revocation")
        XCTAssertFalse(promptC2.text.contains("Revoked Managed C1"), "Revoked sibling C1 must not be sent")
        XCTAssertFalse(session.items.contains { $0.text == "Revoked Managed C1" }, "Revoked C1 row must be withdrawn")
        XCTAssertTrue(session.items.contains { $0.text == "Healthy Managed C2" }, "Healthy C2 row must remain")

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C2 completes", timeout: 4.0) {
            session.runState == .completed
        }
        _ = await c1Task.value
        _ = await c2Task.value
    }

    func testStopWithdrawsManagedEntriesOwnedByScheduledACPFollowUp() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        let managedC = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Scheduled Managed C"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }

        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Explicit Stop while C is owned by `session.scheduledACPFollowUp`.
        await vm.cancelAgentRun(tabID: tabID)
        releaseFollowUp?.resume()
        _ = await managedC.value

        // P2 #3: Stop must withdraw the scheduled managed row and leave no scheduled follow-up or wire prompt 3.
        XCTAssertFalse(
            session.items.contains { $0.text == "Scheduled Managed C" },
            "P2 #3: Stop must withdraw managed row owned by scheduledACPFollowUp"
        )
        XCTAssertNil(session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.scheduler.hasPrompt(3))
    }

    func testRefusalAfterActualCancelRestoresLocalAndWithdrawsManagedWithoutStranding() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A to be cancelled", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Stage an unproved provider-switch handoff during idle wait so B cancels A,
        // then is refused at physical dispatch acquire before writing B.
        vm.test_beforeACPToolIdleWait = {
            session.pendingHandoff.providerSwitchDelivery = .sending
            session.pendingHandoff.isStagedForSend = true
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Local replacement B refused after cancel", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)

        try await AsyncTestWait.waitUntil("run settles to cancelled", timeout: 4.0) {
            session.runState == .cancelled
        }

        // P2 #4: Local replacement B must be restored to composer draft, NOT stranded in pendingInstructions!
        XCTAssertTrue(
            session.pendingInstructions.isEmpty,
            "P2 #4: Refused post-cancel replacement must not be stranded in pendingInstructions"
        )
        XCTAssertTrue(
            vm.draftRuntime.text(for: tabID).contains("Local replacement B refused after cancel"),
            "P2 #4: Refused post-cancel local replacement must be restored to composer draft"
        )
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))
    }

    // MARK: - Round-2 Review Remediation Tests (A2 + B1/B3/B4/B7/B8)

    func testFullyRevokedManagedScheduledHeadAdvancesToHealthyNextInstruction() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        var headLive = true
        let headTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Fully Revoked Head"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: headLive,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("Head queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }

        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Append a healthy second instruction behind the scheduled managed head, then revoke the head.
        let healthyInstruction = AgentRunPendingInstruction(
            providerText: "Healthy FIFO Successor",
            localDraftText: "Healthy FIFO Successor",
            stopFence: AgentRunStartStopFence(session: session)
        )
        vm.runtimeSessionStore.continuation.scheduleTypedACPFollowUp(
            session: session,
            instruction: healthyInstruction,
            launch: nil
        )
        headLive = false
        releaseFollowUp?.resume()

        // A2: Revoking the entire head must withdraw the head and advance cleanly to the healthy FIFO successor.
        let promptSuccessor = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptSuccessor.text.contains("Healthy FIFO Successor"), "Healthy FIFO successor must launch when revoked head is skipped")
        XCTAssertFalse(promptSuccessor.text.contains("Fully Revoked Head"), "Revoked head must not be sent")
        XCTAssertFalse(session.items.contains { $0.text == "Fully Revoked Head" }, "Revoked head row must be withdrawn")

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Successor completes", timeout: 4.0) {
            session.runState == .completed
        }
        _ = await headTask.value
    }

    func testTypedRolloverPreservesManagedProvenanceForSubsequentInterrupt() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "OpenCode Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let attempt1 = try XCTUnwrap(session.activeRunAttemptID)

        // Hold active steering before MCP idle wait so Prompt A deterministically completes naturally
        // and Managed C rolls over into a successor typed ACP run attempt (not active steering).
        let steeringHeld = expectation(description: "active steering held before idle wait")
        var releaseSteering: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            vm.test_beforeACPToolIdleWait = nil
            steeringHeld.fulfill()
            await withCheckedContinuation { releaseSteering = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        var managedLive = true
        let managedTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Rolled-over Managed C"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: managedLive,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        await fulfillment(of: [steeringHeld], timeout: 4.0)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2), "Managed C must not active-steer Prompt A")

        // Complete prompt 1 naturally and wait until Managed C launches in a successor typed ACP
        // attempt BEFORE releasing the paused attempt-1 steering gate so active cancellation can
        // never race ahead of prompt 1's completion.
        fixture.scheduler.complete(1, stopReason: "end_turn")
        let prompt2 = try await fixture.scheduler.waitForPrompt(2)
        let attempt2 = try XCTUnwrap(session.activeRunAttemptID)
        XCTAssertNotEqual(attempt2, attempt1, "A4: Managed C must launch in a successor run attempt via typed rollover")
        releaseSteering?.resume()
        XCTAssertTrue(prompt2.text.contains("Rolled-over Managed C"))
        let outcomeC = await managedTask.value
        guard case let .delivered(deliveryC) = outcomeC else {
            return XCTFail("Expected Managed C delivered, got \(outcomeC)")
        }
        XCTAssertEqual(deliveryC.deliveryState, .queuedFollowUp)

        // Revoke the managed link BEFORE interrupting prompt 2 with local steer D.
        // B1: Prompt 2's ledger must have preserved Managed C's managed provenance so revoking its
        // link excludes Managed C from D's <interrupted_user_messages> replay!
        managedLive = false
        vm.submitUserTurn(text: "Local Steer D", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)
        let prompt3 = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(prompt3.text.contains("Local Steer D"))
        XCTAssertFalse(
            prompt3.text.contains("Rolled-over Managed C"),
            "B1: Typed rollover must preserve managed provenance so revoked managed turn is not replayed"
        )
        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("D completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testTypedRolloverPreservesLiveManagedProvenanceForSubsequentInterrupt() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "OpenCode Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let attempt1 = try XCTUnwrap(session.activeRunAttemptID)

        let steeringHeld = expectation(description: "active steering held before idle wait")
        var releaseSteering: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            vm.test_beforeACPToolIdleWait = nil
            steeringHeld.fulfill()
            await withCheckedContinuation { releaseSteering = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        let managedTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Live Rolled-over Managed C"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        await fulfillment(of: [steeringHeld], timeout: 4.0)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2), "Managed C must not active-steer Prompt A")

        fixture.scheduler.complete(1, stopReason: "end_turn")
        let prompt2 = try await fixture.scheduler.waitForPrompt(2)
        let attempt2 = try XCTUnwrap(session.activeRunAttemptID)
        XCTAssertNotEqual(attempt2, attempt1, "Managed C must launch in a successor run attempt via typed rollover")
        releaseSteering?.resume()
        XCTAssertTrue(prompt2.text.contains("Live Rolled-over Managed C"))
        let outcomeC = await managedTask.value
        guard case let .delivered(deliveryC) = outcomeC else {
            return XCTFail("Expected Managed C delivered, got \(outcomeC)")
        }
        XCTAssertEqual(deliveryC.deliveryState, .queuedFollowUp)

        // Positive control: when the rolled-over managed link remains live, interrupting prompt 2
        // with local steer D MUST replay Managed C in <interrupted_user_messages>.
        vm.submitUserTurn(text: "Local Steer D", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)
        let prompt3 = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(prompt3.text.contains("Local Steer D"))
        XCTAssertTrue(
            prompt3.text.contains("Live Rolled-over Managed C"),
            "Live rolled-over managed turn provenance must be replayed on subsequent interrupt"
        )
        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("D completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testMaterializedTimingObservationReversesOnCancelPreparedPhysicalWrite() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let userItem = AgentChatItem.user("Timing row", sequenceIndex: 1)
        session.appendItem(userItem)
        _ = session.beginRunAttempt(source: "test")
        let timing = fixture.viewModel.runtimeSessionStore.turnTiming

        let obs = try XCTUnwrap(timing.materializedDispatchObservation(for: session, userItemIDs: [userItem.id]))
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        obs.beginAttempt()
        XCTAssertEqual(session.pendingTurnRuntimeAnchors.count, 1)

        // B4: Nonsettling refusal calls cancelPreparedPhysicalWrite() after beginAttempt();
        // it must roll back the recorded turn timing anchor.
        obs.cancelPreparedPhysicalWrite()
        XCTAssertTrue(
            session.pendingTurnRuntimeAnchors.isEmpty,
            "B4: cancelPreparedPhysicalWrite must roll back materialized turn timing anchor"
        )
    }

    func testTokenQueueRemainsAlignedOnRejectedACPSteeringSettlement() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        session.runState = .running
        let s1 = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "Steer 1", attachments: [], taggedFileAttachments: [],
            draftText: "Steer 1", optimisticUserItemID: nil, createdAt: Date()
        )
        let s2 = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "Steer 2", attachments: [], taggedFileAttachments: [],
            draftText: "Steer 2", optimisticUserItemID: nil, createdAt: Date()
        )
        session.pendingACPSteeringInstructions = [s1, s2]
        session.pendingNonCodexUserInputTokenQueue = [11, 22]

        fixture.viewModel.runService.settleRejectedACPSteeringSubmission(
            id: s1.id, session: session, stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(session.pendingACPSteeringInstructions.map(\.id), [s2.id])
        XCTAssertEqual(
            session.pendingNonCodexUserInputTokenQueue, [22],
            "B7/B11: settleRejectedACPSteeringSubmission must remove aligned token queue entry"
        )
    }

    func testScheduledStopWithdrawalMarksSessionDirtyBeforeScheduleSave() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let tabID = session.tabID
        let attribution = request("Scheduled Managed Row").attribution
        let row = AgentChatItem.user(
            "Scheduled Managed Row",
            sequenceIndex: 1,
            crossSessionAttribution: attribution
        )
        session.appendItem(row)
        session.isDirty = false

        let managed = AgentTabSession.ACPSteeringManagedContext(
            sink: AgentSessionLinkManagedSteerSink(),
            attributedItemID: row.id,
            endpoint: fixture.candidate.domainEndpoint,
            attribution: attribution,
            liveness: { Self.liveness }
        )
        let instruction = AgentRunPendingInstruction(
            providerText: "Scheduled Managed Row",
            localDraftText: nil,
            stopFence: AgentRunStartStopFence(session: session),
            acpManagedContext: .init(
                segments: [.init(
                    id: UUID(), sourceID: row.id, providerText: "Scheduled Managed Row",
                    draftText: "", optimisticUserItemID: row.id, managed: managed, runtimeInputAdmission: nil
                )]
            )
        )
        session.scheduledACPFollowUp = .init(
            id: UUID(), instruction: instruction, stopFence: AgentRunStartStopFence(session: session)
        )

        final class DirtySaveScheduleRecorder: AgentModePerfRecording, @unchecked Sendable {
            private let fallback = NoopAgentModePerfRecorder()
            let expectedTabID: UUID
            var dirtyValuesOnScheduleSave: [String] = []
            init(expectedTabID: UUID) {
                self.expectedTabID = expectedTabID
            }

            var isEnabled: Bool {
                true
            }

            func timestampMSIfEnabled() -> Double? {
                1
            }

            func timestampMS() -> Double {
                fallback.timestampMS()
            }

            func elapsedMS(since startMS: Double) -> Double {
                fallback.elapsedMS(since: startMS)
            }

            func formatMS(_ value: Double) -> String {
                fallback.formatMS(value)
            }

            func formatElapsedMS(since startMS: Double) -> String {
                fallback.formatElapsedMS(since: startMS)
            }

            func shortID(_ id: UUID?) -> String {
                fallback.shortID(id)
            }

            func counterKey(_ base: String, source: String?) -> String {
                fallback.counterKey(base, source: source)
            }

            func increment(_: String, tabID _: UUID?, by _: Int) {}
            func event(_ name: String, tabID: UUID?, fields: [String: String]) {
                if name == "save.schedule", tabID == expectedTabID, let dirty = fields["dirty"] {
                    dirtyValuesOnScheduleSave.append(dirty)
                }
            }

            func durationEvent(_: String, startMS _: Double?, tabID _: UUID?, fields _: [String: String]) {}
            func recordStoreUpdate(_: String, published _: Bool, details _: [String: String]) {}
            func recordConversationReplay(_: AgentPerfConversationReplayEvent, startMS _: Double?) {}
            func beginSidebarDelete(_: AgentPerfSidebarDeleteBeginContext) -> UUID {
                UUID()
            }

            func markSidebarDeleteVisibleRemoved(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func markSidebarDeleteAgentCleanupComplete(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func markSidebarDeleteFullCleanupComplete(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func cancelSidebarDeleteTracking(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func recordSessionSnapshot(tabID _: UUID, fields _: [String: AgentPerfSnapshotValue]) {}
            func recordCodexLifecyclePhase(_: AgentPerfCodexLifecyclePhase, outcome _: AgentPerfCodexLifecycleOutcome, startMS _: Double?, tabID _: UUID, transportGeneration _: UInt64?) {}
        }
        let recorder = DirtySaveScheduleRecorder(expectedTabID: tabID)
        let previousRecorder = fixture.viewModel.runtimeSessionStore.persistence.perfRecorder
        fixture.viewModel.runtimeSessionStore.persistence.perfRecorder = recorder
        defer { fixture.viewModel.runtimeSessionStore.persistence.perfRecorder = previousRecorder }

        fixture.viewModel.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        XCTAssertFalse(recorder.dirtyValuesOnScheduleSave.isEmpty, "Expected scheduleSave to be called on managed row removal")
        XCTAssertTrue(
            recorder.dirtyValuesOnScheduleSave.allSatisfy { $0 == "true" },
            "B8: session.isDirty must be true BEFORE every scheduleSave during scheduled Stop withdrawal; got \(recorder.dirtyValuesOnScheduleSave)"
        )
    }

    // MARK: - Round-3 Review Remediation Tests (A1, A2, B1)

    func testFullyRevokedManagedScheduledHeadAdvancesToCanonicalPendingInstruction() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        var headLive = true
        let headTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Revoked Scheduled Head"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: headLive,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("Head queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }

        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Place a healthy successor in canonical `session.pendingInstructions` (NOT `scheduled.queuedInstructions`),
        // then revoke the scheduled head so zero segments survive.
        let canonicalSuccessor = AgentRunPendingInstruction(
            providerText: "Canonical Pending Successor",
            localDraftText: "Canonical Pending Successor",
            stopFence: AgentRunStartStopFence(session: session)
        )
        session.pendingInstructions.append(canonicalSuccessor)
        headLive = false
        releaseFollowUp?.resume()

        // A1: Revoked scheduled head must advance cleanly to the canonical `session.pendingInstructions` successor.
        let promptSuccessor = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptSuccessor.text.contains("Canonical Pending Successor"), "Canonical pending successor must not be stranded")
        XCTAssertFalse(promptSuccessor.text.contains("Revoked Scheduled Head"))
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Canonical successor completes", timeout: 4.0) {
            session.runState == .completed
        }
        _ = await headTask.value
    }

    func testFailBeforeProviderStartupSettlesQueuedACPSteeringAndClosesLedger() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let tabID = session.tabID
        let ownership = try XCTUnwrap(session.activeRunOwnership)
        let ledger = try XCTUnwrap(session.acpSteeringAttemptLedger)
        let controller = try XCTUnwrap(session.acpController)

        // Force workspace resolution to throw inside `submitActiveACPPromptIfSupported` -> `failBeforeProviderStartup`.
        session.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: UUID().uuidString,
                repositoryID: "repo",
                repoKey: "repo",
                logicalRootPath: fixture.directory.path,
                worktreeID: "missing",
                worktreeRootPath: "/var/empty/repoprompt-missing-worktree-\(UUID().uuidString)",
                source: "test"
            )
        ]
        let queuedLocal = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: ownership.attemptID,
            providerText: "Local steer stranded on startup failure",
            attachments: [], taggedFileAttachments: [],
            draftText: "Local steer stranded on startup failure",
            optimisticUserItemID: nil, createdAt: Date()
        )
        session.pendingACPSteeringInstructions = [queuedLocal]

        let sent = await fixture.viewModel.runService.submitActiveACPPromptIfSupported(
            session: session,
            messageForRun: "Trigger workspace error",
            attachments: [],
            targetRunID: session.runID,
            targetRunAttemptID: ownership.attemptID,
            targetController: controller
        )
        XCTAssertFalse(sent)
        XCTAssertEqual(session.runState, .failed)
        XCTAssertTrue(ledger.isClosed, "A2: failBeforeProviderStartup must close ACP steering attempt ledger")
        XCTAssertNil(session.acpSteeringAttemptLedger)
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty, "A2: failBeforeProviderStartup must settle queued ACP steering")
        XCTAssertTrue(
            fixture.viewModel.draftRuntime.text(for: tabID).contains("Local steer stranded on startup failure"),
            "A2: failBeforeProviderStartup must restore local queued steering draft"
        )
    }

    func testMultiGroupACPSteeringRolloverPreservesIntraBatchFIFOOrder() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let runID = try XCTUnwrap(session.runID)
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let stopFence = AgentRunStartStopFence(session: session)
        let deferredLocal = AgentRunPendingInstruction(
            id: UUID(),
            payload: .deferredLocalComposer(.init(
                rawDraftText: "Deferred Local Turn",
                displayText: "Deferred Local Turn",
                composedBaseText: "Deferred Local Turn",
                taggedFileAttachments: [],
                selectedWorkflow: nil,
                bubbleWorkflow: nil,
                workflowMutationGeneration: 0,
                repromptedText: nil,
                repromptAudit: nil,
                skipsSlashExpansion: false
            )),
            stopFence: stopFence
        )
        session.pendingInstructions = [deferredLocal]

        // Two distinct groups (different `skipsSlashExpansion`) rolled over in one batch must
        // preserve FIFO order ahead of existing deferred composer turns.
        let firstSteer = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: runID, targetRunAttemptID: attemptID,
            providerText: "Rollover 1", attachments: [], taggedFileAttachments: [],
            draftText: "Rollover 1", optimisticUserItemID: nil, createdAt: Date(),
            skipsSlashExpansion: false
        )
        let secondSteer = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: runID, targetRunAttemptID: attemptID,
            providerText: "Rollover 2", attachments: [], taggedFileAttachments: [],
            draftText: "Rollover 2", optimisticUserItemID: nil, createdAt: Date(),
            skipsSlashExpansion: true
        )
        session.pendingACPSteeringInstructions = [firstSteer, secondSteer]

        fixture.viewModel.test_resumeStaleACPFlush(
            session: session, runID: runID, runAttemptID: attemptID, stopFence: stopFence
        )

        XCTAssertEqual(
            session.pendingInstructions.map(\.providerText),
            ["Rollover 1", "Rollover 2", "Deferred Local Turn"],
            "Multi-group ACP steering rollover must preserve intra-batch FIFO order ahead of deferred local turns"
        )
    }
}
