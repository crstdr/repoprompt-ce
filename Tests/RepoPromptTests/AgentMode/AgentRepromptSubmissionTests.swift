import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import KeyboardShortcuts
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentRepromptSubmissionTests: XCTestCase {
    func testHiddenRepromptPublishesConfigurationAndKeepsEnabledUnavailableIntentReachable() async throws {
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        await prompt.awaitInitialModelRefreshCompletion()
        let fixture = try await AgentRepromptTestFixture(promptManager: prompt)
        defer { fixture.cleanUp() }
        let viewModel = fixture.viewModel
        let button = OptionalToolbarButton.reprompt
        func isVisible() -> Bool {
            AgentStatusPillsRow.showsRepromptButton(viewModel.ui.statusPills.snapshot.reprompt, in: fixture.store.shownOptionalToolbarButtons)
        }
        XCTAssertFalse(isVisible())

        var modelAvailable = false
        viewModel.repromptAvailability = { modelAvailable && $0 == .gpt61SolLow }
        viewModel.setRepromptModelRaw(AIModel.gpt61SolLow.rawValue)
        XCTAssertNil(viewModel.ui.statusPills.snapshot.reprompt.resolvedModel)
        modelAvailable = true
        prompt.refreshModelSelectionState()
        try await AsyncTestWait.waitUntil("hidden Re-prompt resolves updated catalog", timeout: 5) {
            viewModel.ui.statusPills.snapshot.reprompt.resolvedModel == .gpt61SolLow
        }
        fixture.store.setOptionalToolbarButton(button, shown: true)
        XCTAssertTrue(isVisible())
        XCTAssertTrue(viewModel.validateRepromptPillDisclosure(viewModel.ui.statusPills.snapshot.reprompt))
        let receiptKey = AgentRepromptDisclosure.key + viewModel.repromptAutomaticRecipient(for: .gpt61SolLow)
        let previousReceipt = UserDefaults.standard.object(forKey: receiptKey)
        defer { UserDefaults.standard.set(previousReceipt, forKey: receiptKey) }
        viewModel.setRepromptEnabled(true)

        fixture.store.setOptionalToolbarButton(button, shown: false)
        modelAvailable = false
        prompt.refreshModelSelectionState()
        try await AsyncTestWait.waitUntil("enabled Re-prompt observes lost model", timeout: 5) {
            !viewModel.ui.statusPills.snapshot.reprompt.isAvailable
        }
        let unavailable = viewModel.ui.statusPills.snapshot.reprompt
        XCTAssertTrue(unavailable.enabledIntent)
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertFalse(viewModel.validateRepromptPillDisclosure(unavailable))
        XCTAssertTrue(isVisible())
        viewModel.setRepromptEnabled(false)
        XCTAssertFalse(viewModel.ui.statusPills.snapshot.reprompt.enabledIntent)
        XCTAssertFalse(isVisible())
    }

    func testNextReturnUsesPreparedDraftWithoutATimingWindowAndOnlyInItsTab() {
        let store = AgentRepromptUIStore()
        let tabID = UUID(), otherTabID = UUID()
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "rewrite"))
        store.presentation = .init(id: UUID(), sourceTabID: tabID, original: "original", modelName: "model")
        store.presentation?.startedAt = .distantPast
        for phase in [AgentRepromptUIStore.Phase.generating, .refining, .clarifying, .completed, .failed] {
            store.presentation?.phase = phase
            XCTAssertTrue(store.hasPreparedDraft(tabID: tabID, text: "rewrite"), "The next Return must send even after a long wait")
            XCTAssertFalse(store.hasPreparedDraft(tabID: otherTabID, text: "rewrite"))
        }
        store.presentation = nil
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "rewrite"))
        store.recover(tabID: tabID, text: "rewrite", originalDraft: "original", reason: "changed", currentDraft: "rewrite", requiresDecision: true)
        XCTAssertTrue(store.hasPreparedDraft(tabID: tabID, text: "rewrite"))
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "An unrelated new request"))
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "/compact"))
        XCTAssertFalse(store.hasPreparedDraft(tabID: otherTabID, text: "rewrite"))
    }

    func testCurrentDraftOverrideFencesLateStreamAndRetainsFreshClaimBoundary() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Visible partial rewrite")
            _ = await gate.wait()
            try await publish("Late replacement must not win")
        })
        XCTAssertTrue(try fixture.begin(text: "Original in box"))
        try await AsyncTestWait.waitUntil("visible partial rewrite", timeout: 5) { fixture.session.draftText == "Visible partial rewrite" }
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        operation.useCurrentDraft("Visible partial rewrite")
        XCTAssertEqual(operation.phase, .completed)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        await gate.release()
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        XCTAssertEqual(fixture.session.draftText, "Visible partial rewrite")
        XCTAssertEqual(operation.phase, .completed)
        let claim = try fixture.claim(text: "Visible partial rewrite", local: true)
        XCTAssertEqual(fixture.viewModel.repromptDispatchTexts[claim.attempt.id], "Visible partial rewrite")
        XCTAssertNil(fixture.viewModel.repromptOperation)
    }

    func testImmediateSendHandoffClearsDraftBeforeAsyncWorkAndRestoresOnRejection() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.storeDraftText(for: tabID, "Ready to send")
        vm.repromptUIStore.recover(tabID: tabID, text: "Ready to send", originalDraft: "Original typed request", reason: "test", currentDraft: "Ready to send")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Ready to send")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted local send")
        }
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "", "Clear synchronously, before routing or session preparation")
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.text, "Ready to send")
        XCTAssertNil(vm.repromptUIStore.recoveries[tabID], "Recovery moves into the pending send, not a stale composer banner")
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.repromptDraft.recovery?.originalDraft, "Original typed request")
        XCTAssertTrue(fixture.session.items.isEmpty, "Pending UI must not change routing eligibility")
        vm.storeDraftText(for: tabID, "New typing")
        vm.releaseComposerSubmitClaim(claim)
        let result = await vm.executePresentedComposerSubmitAttempt(text: "Ready to send", claim: claim)
        guard case .blocked = result else { return XCTFail("Released claim must reject") }
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Ready to send\nNew typing")
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.originalDraft, "Original typed request")
        vm.finishPresentedComposerSubmitAttempt(claim, result: result)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Ready to send\nNew typing", "Recovery must be exactly once")
    }

    func testCancelledPreparedSendRetainsOriginalAndCleansTransferredWorkBeforeExecution() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original typed request"))
        try await ready(fixture)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let rewritten = fixture.session.draftText
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rewritten)
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted rewritten send")
        }
        XCTAssertEqual(vm.repromptDispatchOriginals[attempt.id], "Original typed request")
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertNil(vm.repromptDispatchOriginals[attempt.id])
        XCTAssertNil(vm.repromptDispatchTexts[attempt.id])
        XCTAssertNil(vm.repromptAudits[attempt.id])
        XCTAssertNil(vm.repromptSpeculations[attempt.id])
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.originalDraft, "Original typed request")
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.draftAtInvalidation, vm.draftRuntime.text(for: tabID))
        XCTAssertTrue(vm.repromptUIStore.hasPreparedDraft(tabID: tabID, text: rewritten))
        vm.repromptUIStore.recover(tabID: tabID, text: "New rewrite", originalDraft: "New original", reason: "new", currentDraft: "New draft")
        let newer = vm.repromptUIStore.recoveries[tabID]
        _ = await vm.executePresentedComposerSubmitAttempt(text: rewritten, claim: claim)
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID], newer, "Late cancelled executor must not replace newer recovery")
    }

    func testCancelPendingSendFencesDispatchAndRestoresOnlyOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.storeDraftText(for: tabID, "Pending message")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Pending message")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted local send")
        }
        XCTAssertTrue(vm.ui.composer.hasPendingSubmission(tabID: tabID))
        vm.storeDraftText(for: tabID, "Next draft")
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertFalse(vm.composerSubmitRuntime.isCurrent(claim))
        XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tabID))
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Pending message\nNext draft")
        // Loading the restored text acknowledges its ledger fragment, as the real editor does
        // before retrying that visible draft. Without this, the ledger deliberately retains it.
        let restoredSnapshot = vm.draftRuntime.loadSnapshot(tabID: tabID)
        XCTAssertEqual(restoredSnapshot.text, "Pending message\nNext draft")
        let retryTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let retryAttempt = AgentComposerSubmitAttempt(id: UUID(), target: retryTarget, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Pending message\nNext draft")
        guard case let .claimed(retryClaim) = vm.claimComposerSubmitForImmediatePresentation(retryAttempt) else {
            return XCTFail("Cancel must allow a fresh send before the previous executor settles")
        }
        defer { vm.finishPresentedComposerSubmitAttempt(retryClaim, result: .blocked(message: "test cleanup")) }
        let result = await vm.executePresentedComposerSubmitAttempt(text: "Pending message", claim: claim)
        guard case .blocked = result else { return XCTFail("Cancelled claim must not dispatch") }
        XCTAssertTrue(vm.composerSubmitRuntime.isCurrent(retryClaim), "Late cleanup must not release the retry's claim")
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "")
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[retryAttempt.id]?.text, "Pending message\nNext draft")
        XCTAssertTrue(fixture.session.items.isEmpty)
        fixture.store.setAutoEffortEnabled(false)
        let staleFallback = await vm.submitUserTurnAfterAutoEffort(text: "Pending message", claim: claim, session: fixture.session, destinationTabID: tabID)
        guard case .blocked = staleFallback else { return XCTFail("Disabled Auto Effort fast path must still fence a cancelled claim") }
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testImmediateSendCompletionNeverClearsNewDraftAndPreviewFollowsDestination() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.storeDraftText(for: tabID, "Submitted text")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Submitted text")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted local send")
        }
        let destination = UUID()
        vm.movePendingComposerSubmission(claim, to: destination)
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.destinationTabID, destination)
        XCTAssertTrue(vm.ui.composer.hasPendingSubmission(tabID: destination))
        let destinationSession = vm.session(for: destination)
        destinationSession.selectedAgent = .claudeCode
        vm.test_setCurrentTabIDOverride(destination)
        let destinationTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: destination, session: destinationSession))
        let secondAttempt = AgentComposerSubmitAttempt(id: UUID(), target: destinationTarget, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Second send")
        guard case .rejected(.activeAttemptExists) = vm.claimComposerSubmitForImmediatePresentation(secondAttempt) else {
            return XCTFail("A first-send destination must not accept another send while its source claim is preparing")
        }
        vm.storeDraftText(for: tabID, "Next message")
        // This UI-only test stands in for the executor's real completion. Presentation cleanup
        // cannot itself acknowledge a producer that might still be suspended.
        vm.releaseComposerSubmitClaim(claim)
        vm.finishPresentedComposerSubmitAttempt(claim, result: .submitted)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Next message")
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
    }

    func testSubmittedDraftClearsOnlyItsRecoveryAndPublication() {
        let store = AgentRepromptUIStore()
        let tab = UUID(), other = UUID()
        store.recover(tabID: tab, text: "rewrite", originalDraft: "original", reason: "test", currentDraft: "rewrite")
        store.recover(tabID: other, text: "other rewrite", originalDraft: "other original", reason: "test", currentDraft: "other rewrite")
        store.draftUpdate = .init(operationID: UUID(), tabID: tab, revision: 1, text: "rewrite")
        let snapshot = store.submittedDraftSnapshot(tabID: tab)
        store.clearSubmittedDraft(snapshot)
        XCTAssertNil(store.recoveries[tab])
        XCTAssertNil(store.draftUpdate)
        XCTAssertNotNil(store.recoveries[other])
        store.recover(tabID: tab, text: "new rewrite", originalDraft: "new original", reason: "new preparation", currentDraft: "new rewrite")
        store.draftUpdate = .init(operationID: UUID(), tabID: tab, revision: 1, text: "new rewrite")
        store.clearSubmittedDraft(snapshot)
        XCTAssertEqual(store.recoveries[tab]?.text, "new rewrite", "Old submission must not erase newer recovery")
        XCTAssertEqual(store.draftUpdate?.text, "new rewrite")
    }

    func testRepeatUsesEditedTextOrFirstOriginalWithoutHoldingAClaim() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let probe = AgentRepromptStreamProbe()
        fixture.viewModel.repromptService = .init(transport: { message, _, publish in
            await probe.append(message.conversationMessages[0].content)
            try await publish("Generated brief")
        })
        XCTAssertTrue(try fixture.begin(text: "First original"))
        try await ready(fixture)
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: fixture.session.draftText))
        try await ready(fixture)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "Edited rewrite")
        XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "Edited rewrite"))
        try await ready(fixture)
        let values = await probe.values
        let sources = try values.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])["originalText"] as? String }
        XCTAssertEqual(sources, ["First original", "First original", "Edited rewrite"])
        XCTAssertEqual(fixture.viewModel.repromptUIStore.presentation?.original, "First original")
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        fixture.viewModel.cancelReprompt()
        XCTAssertEqual(fixture.session.draftText, "First original")
    }

    func testKeptRecoveryRequiresExactDraftAndTransfersOriginalClassificationOnlyOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        let tabID = fixture.session.tabID
        fixture.viewModel.storeDraftText(for: tabID, "/compact rewrite")
        fixture.viewModel.repromptUIStore.recoveries[tabID] = .init(text: "/compact rewrite", originalDraft: "First original", reason: "Context changed", draftAtInvalidation: "/compact rewrite", requiresDecision: true)
        fixture.viewModel.keepRepromptRewrite(tabID: tabID)
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Only the exact explicitly kept rewrite bypasses preparation")
        XCTAssertNil(fixture.viewModel.repromptOperation)
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        XCTAssertEqual(fixture.viewModel.repromptDispatchOriginals[claim.attempt.id], "First original")
        let result = await fixture.viewModel.executeComposerSubmitAttempt(text: claim.attempt.rawDraftSnapshot, claim: claim, createAndActivateSessionTab: { nil })
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, "/compact rewrite")
        XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.last?.skipsSlashExpansion == true)
        XCTAssertFalse(fixture.viewModel.repromptUIStore.recoveries[tabID]?.requiresDecision == true)
        XCTAssertFalse(fixture.viewModel.repromptUIStore.recoveries[tabID]?.bypassesPreparation == true)
    }

    func testNewDraftNeverBorrowsAnUnrelatedRecoveryOriginal() async throws {
        for text in ["A different task", "/compact"] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let tabID = fixture.session.tabID
            fixture.viewModel.repromptUIStore.recoveries[tabID] = .init(text: "Old rewrite", originalDraft: "Old original", reason: "Original restored", draftAtInvalidation: "Old original", requiresDecision: true, bypassesPreparation: true)
            fixture.viewModel.storeDraftText(for: tabID, text)
            XCTAssertFalse(fixture.viewModel.repromptUIStore.hasPreparedDraft(tabID: tabID, text: text))
            fixture.viewModel.keepRepromptRewrite(tabID: tabID)
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[tabID]?.draftAtInvalidation, "Old original", "Keep must not re-stamp a historical recovery onto new text")
            let prepares = try fixture.begin(text: text)
            XCTAssertEqual(prepares, !text.hasPrefix("/"))
            if prepares {
                try await ready(fixture)
                XCTAssertEqual(fixture.viewModel.repromptOperation?.rawDraft, text)
            }
            let claim = try fixture.claim(text: fixture.session.draftText, local: true)
            defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
            XCTAssertEqual(fixture.viewModel.repromptDispatchOriginals[claim.attempt.id], prepares ? text : nil)
            XCTAssertFalse(fixture.viewModel.repromptUIStore.recoveries[tabID]?.bypassesPreparation == true)
        }
    }

    func testNewPreparationSupersedesOldRecoveryDecisionAndBypassAuthority() async throws {
        for unresolved in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.storeDraftText(for: fixture.session.tabID, "Current rewrite")
            fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID] = .init(text: "Current rewrite", originalDraft: "Old original", reason: "Context changed", draftAtInvalidation: "Current rewrite", requiresDecision: unresolved, bypassesPreparation: !unresolved)
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                _ = await gate.wait()
                try await publish("New complete brief")
            })
            let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
            XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "Current rewrite"))
            XCTAssertTrue(fixture.viewModel.beginComposerReprompt(target: target, text: "Current rewrite"), "Old bypass must not admit Send during a newer preparation")
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            await gate.release()
            try await ready(fixture)
            XCTAssertFalse(fixture.viewModel.beginComposerReprompt(target: target, text: fixture.session.draftText), "Old decisions must not block a newer completed review")
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "Current rewrite")
        }
    }

    func testRepeatOfGeneratedSlashTextRemainsLocalData() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let probe = AgentRepromptStreamProbe()
        fixture.viewModel.repromptService = .init(transport: { message, _, publish in
            await probe.append(message.conversationMessages[0].content)
            try await publish("/compact Generated literal text")
        })
        XCTAssertTrue(try fixture.begin(text: "Original request"))
        try await ready(fixture)
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: fixture.session.draftText))
        try await ready(fixture)
        let values = await probe.values
        XCTAssertEqual(values.count, 2)
        XCTAssertFalse(values[1].contains("Generated literal text"), "Unedited generated slash text repeats the first original")
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        fixture.viewModel.cancelReprompt()
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "/compact")
        XCTAssertFalse(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "/compact"), "Unowned slash commands still bypass")
    }

    func testPillDoesNotChangeAdmissionOfUnpreparedExistingSessionSends() async throws {
        for text in ["Ordinary follow-up", "/compact", ""] {
            var baseline: AgentModeViewModel.UserTurnSubmissionResult?
            for enabled in [false, true] {
                let fixture = try await AgentRepromptTestFixture()
                defer { fixture.cleanUp() }
                try fixture.installPersistentWriter()
                fixture.session.installRunID(UUID())
                fixture.session.runState = .running
                fixture.session.isMCPInstructionDispatchInProgress = true
                fixture.session.hasLoadedPersistedState = true
                fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
                fixture.viewModel.repromptEnabled = enabled
                fixture.viewModel.repromptService = .init(transport: { _, _, _ in XCTFail("Bypassed submission must not rewrite") })
                if text.isEmpty { fixture.session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/parity.png"))] }
                let claim = try fixture.claim(text: text, local: true)
                let result = await fixture.viewModel.executeComposerSubmitAttempt(text: text, claim: claim, createAndActivateSessionTab: { XCTFail("Existing session must not be replaced")
                    return nil
                })
                if enabled { XCTAssertEqual(result, baseline, "Pill parity: \(text)") }
                else { baseline = result }
                XCTAssertNil(fixture.viewModel.repromptOperation)
                XCTAssertTrue(fixture.viewModel.repromptDispatchTexts.isEmpty)
            }
        }
    }

    func testAutoSendWaitsForCommittedPublicationAndClaimsTheFinalDraftOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let generated = "# Ready\n\n" + String(repeating: "Final rewrite. ", count: 80) + "Done."
        vm.repromptService = .init(transport: { _, _, publish in try await publish(generated) })
        var sawPublication = false
        let observation = vm.repromptUIStore.$autoSendRequests.sink { requests in
            guard let request = requests[tabID] else { return }
            sawPublication = true
            XCTAssertFalse(
                vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: false),
                "Combine delivers in willSet; dispatch must wait for committed state"
            )
        }
        defer { observation.cancel() }
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let request = try XCTUnwrap(vm.repromptUIStore.autoSendRequest)
        XCTAssertTrue(sawPublication)
        XCTAssertEqual(request.text, generated)
        // A lagging native streaming chunk is not the autosend authority. The canonical
        // final draft is installed already, and native edits/marked text fence consumption.
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: "Previous chunk", hasMarkedText: false))
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: true))
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: UUID(), visibleDraft: generated, hasMarkedText: false))
        XCTAssertTrue(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: false))
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: false))
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: generated)
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Completed automatic rewrite must claim without another Return")
        }
        defer { vm.finishPresentedComposerSubmitAttempt(claim, result: .blocked(message: "test cleanup")) }
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.text, generated)
        XCTAssertNil(vm.repromptUIStore.autoSendRequest, "A committed request must clear, not be resurrected by willSet")
        XCTAssertNil(vm.repromptOperation)
        XCTAssertEqual(fixture.session.draftText, "")
    }

    func testDisablingRepromptFencesAPendingAutomaticSend() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let vm = fixture.viewModel
        let request = try XCTUnwrap(vm.repromptUIStore.autoSendRequest)
        // Simulates a shared setting changing outside the local pill action.
        vm.repromptEnabled = false
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: fixture.session.tabID, visibleDraft: request.text, hasMarkedText: false))
        vm.invalidateRepromptIfNeeded()
        XCTAssertNil(vm.repromptOperation)
        XCTAssertNil(vm.repromptUIStore.autoSendRequest)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testAutoSendPublishesOnlyAtSuccessAndUsesFreshDispatchClaimOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Prepared")
            _ = await gate.wait()
            try await publish(" brief")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Prepared" }
        XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        await gate.release()
        try await ready(fixture)
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        let request = try XCTUnwrap(fixture.viewModel.repromptUIStore.autoSendRequest)
        XCTAssertTrue(operation.consumeAutoSend(request))
        XCTAssertFalse(operation.consumeAutoSend(request))
        let claim = try fixture.claim(text: request.text, local: true)
        let result = await fixture.viewModel.executeComposerSubmitAttempt(text: request.text, claim: claim, createAndActivateSessionTab: { nil })
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(fixture.session.items.last(where: { $0.kind == .user })?.text, "Prepared brief")
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, "Prepared brief")
    }

    func testConnectedClaudeCanRepromptExplicitlyWithoutEnablingOrdinarySend() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false
        )
        api.isClaudeCodeConnected = true
        await api.updateAvailableModels()
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(), apiSettingsViewModel: api,
            windowID: -696, settingsManager: WindowSettingsManager(windowID: -696), refreshAvailableModelsOnInit: false
        )
        let vm = fixture.viewModel
        vm.promptManager = prompt
        vm.setRepromptIncludesRecentChat(false)
        let model = try XCTUnwrap(vm.resolvedRepromptModel())
        XCTAssertEqual(model.providerType, .claudeCode)
        vm.repromptService = .init(transport: { _, _, publish in try await publish("One-draft rewrite") })

        let receipt = AgentRepromptDisclosure.key + "claudeCode.no-chat"
        let oldReceipt = UserDefaults.standard.object(forKey: receipt)
        UserDefaults.standard.removeObject(forKey: receipt)
        defer { UserDefaults.standard.set(oldReceipt, forKey: receipt) }

        vm.repromptEnabled = true
        XCTAssertFalse(try fixture.begin(text: "Keep this draft local"), "Ordinary Send needs authorization for this payload")
        vm.repromptEnabled = false
        XCTAssertFalse(try fixture.begin(text: "Rewrite this only when asked"))
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        XCTAssertTrue(vm.requestComposerRepromptAgain(target: target, text: fixture.session.draftText))
        try await ready(fixture)
        XCTAssertEqual(fixture.session.draftText, "One-draft rewrite")
        XCTAssertFalse(vm.repromptEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: receipt))
        XCTAssertNil(vm.repromptUIStore.autoSendRequest)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testQuestionsAndOneShotFallBackToReviewEvenInAutoMode() async throws {
        for oneShot in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.setRepromptMode(.sendAutomatically)
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish(oneShot ? "One-shot brief" : "Body" + AgentRepromptStreamParser.delimiter + AgentRepromptServiceTests.questions + AgentRepromptStreamParser.endDelimiter)
            })
            if oneShot {
                fixture.viewModel.setRepromptEnabled(false)
                XCTAssertFalse(try fixture.begin(text: "Original"), "Pill-off Return is ordinary send")
                let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
                XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "Original"))
            } else {
                XCTAssertTrue(try fixture.begin(text: "Original"))
                try await AsyncTestWait.waitUntil("questions", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .clarifying }
                fixture.viewModel.repromptOperation?.completeQuestions(skipAll: true)
            }
            try await ready(fixture)
            XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Prepared Return sends, not rewrites")
            if oneShot { XCTAssertFalse(fixture.viewModel.repromptEnabled) }
        }
    }

    func testAutoIntentRejectsEditsAndCancel() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        let request = try XCTUnwrap(fixture.viewModel.repromptUIStore.autoSendRequest)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "User edit wins")
        XCTAssertFalse(operation.consumeAutoSend(request))
        fixture.viewModel.cancelReprompt()
        XCTAssertFalse(operation.consumeAutoSend(request))
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testFirstSendPreparesWithoutClaimAndSecondSendAdoptsEditedDraft() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("A streamed ")
            _ = await gate.wait()
            try await publish("brief.")
        })
        defer { Task { await gate.release() } }
        fixture.session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/kept-image.png"))]
        let images = fixture.session.pendingFileAttachments
        let token = fixture.session.composerSubmissionToken
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("incremental draft", timeout: 5) { fixture.session.draftText == "A streamed " }
        XCTAssertEqual(fixture.session.composerSubmissionToken, token)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertEqual(fixture.session.pendingFileAttachments, images)
        let requests = await fixture.backend.requests
        XCTAssertTrue(requests.isEmpty, "Never route partial tokens")
        await gate.release()
        try await ready(fixture)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "/review Edited as ordinary data")
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Second Send must not re-prompt even after edits")
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(fixture.viewModel.repromptDispatchTexts[claim.attempt.id], "/review Edited as ordinary data")
        XCTAssertNil(fixture.viewModel.repromptOperation)
        XCTAssertTrue(fixture.session.items.isEmpty, "Only executeSubmit can dispatch, not preparation")
    }

    func testCancelRestoresOriginalAndLateChunksCannotChangeIt() async throws {
        for hasPartial in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                if hasPartial { try await publish("Partial") }
                _ = await gate.wait()
                try await publish(" late result")
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            if hasPartial {
                try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
            }
            let oldID = try XCTUnwrap(fixture.viewModel.repromptOperation?.id)
            fixture.viewModel.cancelReprompt()
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertFalse(try fixture.begin(text: "Original"), "Cancelling always lets the next Send use the original, even before the first token")
            await gate.release()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertNil(fixture.viewModel.repromptOperation)
            XCTAssertNil(fixture.viewModel.repromptSpeculations[oldID])
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, hasPartial ? "Partial" : nil)
        }
    }

    func testUserEditingTakesOverBeforeAndDuringStreamingWithoutAnotherDecision() async throws {
        for hasPartial in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                if hasPartial { try await publish("Partial") }
                _ = await gate.wait()
                try await publish(" late")
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            if hasPartial {
                try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
            }
            let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
            let publication = fixture.viewModel.repromptUIStore.draftUpdate
            XCTAssertTrue(operation.beginUserEditing())
            XCTAssertEqual(operation.phase, .completed)
            XCTAssertTrue(operation.hasUserEdits)
            XCTAssertEqual(fixture.viewModel.repromptUIStore.draftUpdate, publication, "Taking focus for a keystroke or IME must not replace native text")
            await gate.release()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(fixture.session.draftText, hasPartial ? "Partial" : "Original", "Fence the provider before the editor commits its first character")
            fixture.viewModel.storeDraftText(for: fixture.session.tabID, "User wins")
            XCTAssertEqual(fixture.session.draftText, "User wins")
            XCTAssertEqual(operation.expectedDraft, "User wins")
            XCTAssertEqual(operation.expectedDraftGeneration, fixture.session.draftMutationGeneration)
            XCTAssertFalse(try fixture.begin(text: "User wins"), "The next Send must not rewrite again or require Keep rewrite")
            XCTAssertNil(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID])
            fixture.viewModel.undoReprompt()
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "User wins")
        }
    }

    func testCancellingOriginalSendPreservesAlternativeRewriteAndCancellationChoice() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial rewrite")
            _ = await gate.wait()
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { fixture.session.draftText == "Partial rewrite" }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.cancelReprompt()
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        XCTAssertFalse(vm.prepareRepromptForComposerSend(target: target, text: "Original"))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Original")
        guard case .claimed = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected an admitted original send")
        }
        XCTAssertTrue(vm.draftRuntime.text(for: tabID).isEmpty)
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Original")
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.text, "Partial rewrite")
        XCTAssertTrue(vm.repromptUIStore.hasCancelledDraft(tabID: tabID, text: "Original"))
        let retryTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        XCTAssertFalse(vm.prepareRepromptForComposerSend(target: retryTarget, text: "Original"))
        XCTAssertNil(vm.repromptOperation, "Retrying the restored original must not start another rewrite")
    }

    func testEditingClarificationOrFailureKeepsDraftSendableAndFencesAutoSend() async throws {
        for phase in [AgentRepromptUIStore.Phase.clarifying, .failed, .completed] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.setRepromptMode(.sendAutomatically)
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish("Rewrite")
                if phase == .clarifying {
                    try await publish(AgentRepromptStreamParser.delimiter + AgentRepromptServiceTests.questions + AgentRepromptStreamParser.endDelimiter)
                } else if phase == .failed { throw AgentRepromptError.incomplete }
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await AsyncTestWait.waitUntil("requested phase", timeout: 5) { fixture.viewModel.repromptOperation?.phase == phase }
            let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
            let intent = fixture.viewModel.repromptUIStore.autoSendRequest
            XCTAssertTrue(operation.beginUserEditing())
            if let intent { XCTAssertFalse(operation.consumeAutoSend(intent), "Beginning marked text fences an already queued auto-send before commit") }
            XCTAssertNil(fixture.viewModel.repromptUIStore.pendingQuestions)
            XCTAssertNil(fixture.viewModel.repromptUIStore.presentation?.error)
            XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
            fixture.viewModel.storeDraftText(for: fixture.session.tabID, "My edited request")
            XCTAssertEqual(operation.phase, .completed)
            XCTAssertFalse(try fixture.begin(text: "My edited request"))
            XCTAssertTrue(fixture.session.items.isEmpty)
        }
    }

    func testMetadataOnlyChunksDoNotRepublishComposer() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        let publisher = AgentRepromptCapturedPublisher()
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            await publisher.save(publish)
            try await publish("Body")
            _ = await gate.wait()
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("body visible", timeout: 5) { fixture.session.draftText == "Body" }
        let publication = fixture.viewModel.repromptUIStore.draftUpdate
        try await publisher.emit(AgentRepromptStreamParser.delimiter + AgentRepromptServiceTests.questions)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(fixture.viewModel.repromptUIStore.draftUpdate, publication)
        try await publisher.emit(AgentRepromptStreamParser.endDelimiter)
        await gate.release()
        try await AsyncTestWait.waitUntil("clarification", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .clarifying }
        XCTAssertEqual(fixture.session.draftText, "Body")
    }

    func testSessionReplacementRejectsLateChunksAndDoesNotOverwriteReplacementDraft() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" stale")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
        let replacement = AgentTabSession(tabID: fixture.session.tabID)
        replacement.draftText = "Replacement draft"
        fixture.viewModel.test_installLiveSession(replacement)
        fixture.viewModel.invalidateRepromptIfNeeded()
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(fixture.viewModel.repromptOperation)
        XCTAssertEqual(replacement.draftText, "Replacement draft")
        XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.originalDraft, "Original", "The detached session's original stays explicitly recoverable")
    }

    func testUndoKeepsEditedVersionRecoverableAndBypassPreservesIt() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "My edited brief")
        fixture.viewModel.undoReprompt()
        XCTAssertEqual(fixture.session.draftText, "Original")
        XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "My edited brief")
        XCTAssertFalse(try fixture.begin(text: "/review"))
        XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "My edited brief")
        XCTAssertFalse(fixture.viewModel.restoreRepromptRecovery(tabID: fixture.session.tabID))
        XCTAssertTrue(fixture.viewModel.restoreRepromptRecovery(tabID: fixture.session.tabID, confirmedReplacement: true))
        XCTAssertEqual(fixture.session.draftText, "My edited brief")
    }

    func testInvalidationRestoresOriginalOrRequiresExplicitEditedDraftChoice() async throws {
        for change in ["claim-review", "stop-stream", "managed-review", "edited-review"] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            fixture.session.hasLoadedPersistedState = true
            fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            fixture.session.installRunID(UUID())
            fixture.session.runState = .running
            fixture.session.isMCPInstructionDispatchInProgress = true
            fixture.enableReprompt()
            let gate = AgentRepromptStartGate()
            let streaming = change.hasSuffix("stream")
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish("Rewrite")
                if streaming { _ = await gate.wait() }
            })
            defer { Task { await gate.release() } }
            XCTAssertTrue(try fixture.begin(text: "First original"), change)
            try await AsyncTestWait.waitUntil("rewrite visible", timeout: 5) { fixture.session.draftText == "Rewrite" }
            if !streaming { try await ready(fixture) }
            if change == "edited-review" {
                fixture.viewModel.storeDraftText(for: fixture.session.tabID, "User's edited rewrite")
            }
            if change == "stop-stream" { await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID) }
            else if change == "managed-review" { fixture.session.installRunID(UUID()) }
            else { fixture.session.composerSubmissionToken = UUID() }
            fixture.viewModel.invalidateRepromptIfNeeded()
            XCTAssertNil(fixture.viewModel.repromptOperation, change)
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertTrue(fixture.session.items.allSatisfy { $0.kind != .user }, change)
            let recovery = try XCTUnwrap(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID], change)
            XCTAssertEqual(recovery.originalDraft, "First original", change)
            XCTAssertEqual(fixture.session.draftText, change == "edited-review" ? "User's edited rewrite" : "First original", change)
            if change == "edited-review" {
                XCTAssertTrue(recovery.requiresDecision)
                XCTAssertTrue(try fixture.begin(text: fixture.session.draftText), "Return must wait for a decision, not rewrite edited output")
                XCTAssertNil(fixture.viewModel.repromptOperation)
                fixture.viewModel.keepRepromptRewrite(tabID: fixture.session.tabID)
                XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Keep rewrite permits ordinary Send without another rewrite")
                XCTAssertTrue(fixture.viewModel.restoreRepromptOriginal(tabID: fixture.session.tabID))
                XCTAssertEqual(fixture.session.draftText, "First original")
                XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "User's edited rewrite")
            } else {
                XCTAssertEqual(recovery.text, "Rewrite", change)
                XCTAssertTrue(fixture.viewModel.restoreRepromptRecovery(tabID: fixture.session.tabID))
                XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "A recovered rewrite sends directly rather than compounding rewrites")
            }
            await gate.release()
        }
    }

    func testSwitchingSessionsDoesNotInterruptARewrite() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" rewrite")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { fixture.session.draftText == "Partial" }
        let operation = try XCTUnwrap(vm.repromptOperation)

        let other = UUID()
        _ = vm.session(for: other)
        vm.test_setCurrentTabIDOverride(other)
        vm.invalidateRepromptIfNeeded()
        operation.scheduleValidation()
        await Task.yield()
        XCTAssertTrue(vm.repromptOperations[tabID] === operation, "A switch must not invalidate the rewrite")
        XCTAssertEqual(operation.phase, .generating)
        XCTAssertNil(vm.repromptUIStore.recoveries[tabID])
        XCTAssertNil(vm.repromptOperation, "The visible composer does not own the other session's rewrite")
        XCTAssertFalse(vm.repromptUIStore.hasPreparedDraft(tabID: other, text: "Unrelated"))
        XCTAssertFalse(vm.repromptUIStore.allowsAttachmentMutation(tabID: tabID, currentTabID: tabID), "Its attachments stay locked while it runs")
        XCTAssertTrue(vm.repromptUIStore.allowsAttachmentMutation(tabID: other, currentTabID: other))
        vm.ui.statusPills.update(vm.makeStatusPillsSnapshot())
        XCTAssertFalse(vm.ui.statusPills.snapshot.reprompt.isPreparing, "The other session's pill must not spin")

        await gate.release()
        try await AsyncTestWait.waitUntil("background completion", timeout: 5) { operation.phase == .completed }
        XCTAssertEqual(fixture.session.draftText, "Partial rewrite", "The rewrite streams into its own session")
        XCTAssertEqual(vm.draftRuntime.text(for: other), "")

        vm.test_setCurrentTabIDOverride(tabID)
        XCTAssertTrue(vm.repromptOperation === operation)
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Return sends the finished rewrite rather than rewriting it again")
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        defer { vm.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(vm.repromptDispatchTexts[claim.attempt.id], "Partial rewrite")
        XCTAssertEqual(vm.repromptDispatchOriginals[claim.attempt.id], "Original")
    }

    func testBusyRunTransitionsDoNotInvalidateStreamingOrCompletedPreparation() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" done")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        fixture.session.runState = .completed
        fixture.viewModel.invalidateRepromptIfNeeded()
        XCTAssertTrue(operation.validate(), "Busy-to-idle is not a composer mutation")
        await gate.release()
        try await ready(fixture)
        fixture.session.runState = .running
        fixture.viewModel.invalidateRepromptIfNeeded()
        XCTAssertTrue(operation.validate(), "Run-state diagnostics must not invalidate the same run target")
        XCTAssertEqual(fixture.session.draftText, "Partial done")
        XCTAssertNil(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID])
        let claim = try fixture.claim(text: "Partial done", local: true)
        defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(fixture.viewModel.repromptDispatchTexts[claim.attempt.id], "Partial done")
        XCTAssertEqual(fixture.viewModel.repromptDispatchOriginals[claim.attempt.id], "Original")
    }

    func testSessionsPrepareRewritesIndependently() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let firstGate = AgentRepromptStartGate(), secondGate = AgentRepromptStartGate()
        defer { Task {
            await firstGate.release()
            await secondGate.release()
        } }
        vm.repromptService = .init(transport: { message, _, publish in
            let isFirst = message.conversationMessages[0].content.contains("Draft A")
            try await publish(isFirst ? "Partial A" : "Partial B")
            _ = await (isFirst ? firstGate : secondGate).wait()
            try await publish(" done")
        })
        XCTAssertTrue(try fixture.begin(text: "Draft A"))
        try await AsyncTestWait.waitUntil("first partial", timeout: 5) { fixture.session.draftText == "Partial A" }

        let other = UUID()
        let second = vm.session(for: other)
        second.selectedAgent = .claudeCode
        vm.test_setCurrentTabIDOverride(other)
        vm.storeDraftText(for: other, "Draft B")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: other, session: second))
        XCTAssertTrue(vm.beginComposerReprompt(target: target, text: "Draft B"), "Another session's rewrite must not block this one")
        try await AsyncTestWait.waitUntil("second partial", timeout: 5) { second.draftText == "Partial B" }
        XCTAssertEqual(vm.repromptOperations.count, 2, "Starting a second rewrite must not cancel the first")
        XCTAssertNil(vm.repromptUIStore.recoveries[tabID])
        XCTAssertEqual(fixture.session.draftText, "Partial A")

        await secondGate.release()
        try await AsyncTestWait.waitUntil("second completion", timeout: 5) { vm.repromptOperations[other]?.phase == .completed }
        XCTAssertEqual(second.draftText, "Partial B done")
        XCTAssertEqual(vm.repromptOperations[tabID]?.phase, .generating, "Each session has its own phase")

        await firstGate.release()
        try await AsyncTestWait.waitUntil("first completion", timeout: 5) { vm.repromptOperations[tabID]?.phase == .completed }
        XCTAssertEqual(fixture.session.draftText, "Partial A done")
        XCTAssertEqual(second.draftText, "Partial B done")
    }

    func testAutomaticModeSendsInBackgroundWithoutReturningToItsSession() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            _ = await gate.wait()
            try await publish("Finished brief")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        let other = UUID()
        _ = vm.session(for: other)
        vm.test_setCurrentTabIDOverride(other)
        await gate.release()
        try await AsyncTestWait.waitUntil("background queued turn", timeout: 5) { !fixture.session.pendingClaudeSteeringInstructions.isEmpty }
        XCTAssertEqual(vm.currentTabID, other, "Sending must not steal focus")
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.count, 1)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.first?.providerText, "Finished brief")
        XCTAssertNil(vm.repromptOperations[tabID])
        XCTAssertNil(vm.repromptUIStore.autoSendRequests[tabID])
        XCTAssertEqual(fixture.session.draftText, "")
        vm.invalidateRepromptIfNeeded()
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.count, 1, "Exactly once")
    }

    func testAutoSendIsNotSpentUntilItCanDispatch() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let store = vm.repromptUIStore
        let tabID = fixture.session.tabID
        vm.repromptService = .init(transport: { _, _, publish in try await publish("Finished brief") })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("parked send", timeout: 5) { store.autoSendRequests[tabID] != nil }
        let request = try XCTUnwrap(store.autoSendRequests[tabID])

        XCTAssertNil(store.autoSendReadyID(tabID: tabID, visibleDraft: request.text, canSubmit: false), "A stale or missing target must not trigger consumption")
        XCTAssertNil(store.autoSendReadyID(tabID: tabID, visibleDraft: "Previous chunk", canSubmit: true))
        XCTAssertNil(store.autoSendReadyID(tabID: UUID(), visibleDraft: request.text, canSubmit: true))
        XCTAssertNil(store.autoSendReadyID(tabID: nil, visibleDraft: request.text, canSubmit: true))
        XCTAssertEqual(store.autoSendReadyID(tabID: tabID, visibleDraft: request.text, canSubmit: true), request.operationID, "Becoming dispatchable fires it")

        // The request survives the wait, and consuming it leads to a real claim of the rewrite.
        XCTAssertTrue(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: request.text, hasMarkedText: false))
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: request.text)
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("A consumed request must be able to dispatch")
        }
        defer { vm.finishPresentedComposerSubmitAttempt(claim, result: .blocked(message: "test cleanup")) }
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.text, "Finished brief")
    }

    func testBackgroundRewriteStillStopsForStopSettingsAndTurningOff() async throws {
        for change in ["stop", "settings", "off"] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let vm = fixture.viewModel
            let tabID = fixture.session.tabID
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            vm.repromptService = .init(transport: { _, _, publish in
                try await publish("Partial")
                _ = await gate.wait()
            })
            XCTAssertTrue(try fixture.begin(text: "Original"), change)
            try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
            let other = UUID()
            _ = vm.session(for: other)
            vm.test_setCurrentTabIDOverride(other)
            switch change {
            case "stop": await vm.cancelAgentRun(tabID: tabID)
            case "settings": vm.setRepromptMode(.sendAutomatically)
            default: vm.setRepromptEnabled(false)
            }
            XCTAssertNil(vm.repromptOperations[tabID], change)
            XCTAssertNil(vm.repromptUIStore.presentations[tabID], change)
            XCTAssertEqual(fixture.session.draftText, "Original", change)
        }
    }

    func testAutoModeSlashLeadingOutputForcesReviewAndEditedSlashCannotConsumeIntent() async throws {
        for generatedSlash in [true, false] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.setRepromptMode(.sendAutomatically)
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish(generatedSlash ? " \n /compact generated" : "Normal brief")
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await ready(fixture)
            if generatedSlash {
                XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
                XCTAssertTrue(fixture.viewModel.repromptUIStore.presentation?.startsWithProviderCommand == true)
            } else {
                let intent = try XCTUnwrap(fixture.viewModel.repromptUIStore.autoSendRequest)
                fixture.viewModel.storeDraftText(for: fixture.session.tabID, "\t /compact edited")
                XCTAssertFalse(fixture.viewModel.repromptOperation?.consumeAutoSend(intent) == true)
                XCTAssertTrue(fixture.viewModel.repromptUIStore.presentation?.startsWithProviderCommand == true)
            }
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Only a deliberate Review Send can dispatch a provider command")
        }
    }

    func testClaimOrSettingsChangeInvalidatesWithoutDispatch() async throws {
        for changeSettings in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await ready(fixture)
            if changeSettings {
                var profile = fixture.store.globalAgentModelsProfile()
                profile.agentRepromptGuidance = "New guidance"
                fixture.store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
            } else { fixture.session.composerSubmissionToken = UUID() }
            fixture.viewModel.invalidateRepromptIfNeeded()
            XCTAssertNil(fixture.viewModel.repromptOperation)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, AgentRepromptServiceTests.valid)
        }
    }

    func testLatePublisherAfterSuccessOrFailureCannotMutateComposer() async throws {
        for fails in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let publisher = AgentRepromptCapturedPublisher()
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                await publisher.save(publish)
                try await publish("Complete body")
                if fails { throw AgentRepromptError.incomplete }
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await AsyncTestWait.waitUntil("settled", timeout: 5) {
                fixture.viewModel.repromptOperation?.phase == (fails ? .failed : .completed)
            }
            do { try await publisher.emit(" late bytes")
                XCTFail("Late publication was accepted")
            } catch { XCTAssertTrue(error is CancellationError) }
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(fixture.session.draftText, "Complete body")
        }
    }

    func testRealSecondSendTreatsGeneratedNativeSlashAsText() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        let approved = "/compact This line is literal approved text"
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in try await publish(approved) })
        XCTAssertTrue(try fixture.begin(text: "Original request"))
        try await ready(fixture)
        XCTAssertFalse(try fixture.begin(text: approved))
        let claim = try fixture.claim(text: approved, local: true)
        let result = await fixture.viewModel.executeComposerSubmitAttempt(text: approved, claim: claim, createAndActivateSessionTab: {
            XCTFail("An existing session must not be replaced")
            return nil
        })
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(fixture.session.items.last(where: { $0.kind == .user })?.text, approved)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, approved)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.skipsSlashExpansion, true)
    }

    func testSafetyCeilingIncludesCancellationIgnoringEffortJudgment() async throws {
        let store = AgentRepromptUIStore()
        let gate = AgentRepromptStartGate()
        let service = AgentRepromptService(transport: { _, _, _ in XCTFail("Timed-out judgment must not start the provider") }, timeoutOverride: 0.02)
        let operation = AgentRepromptOperation(
            sourceTabID: UUID(), rawDraft: "Original", draftGeneration: 0,
            request: .init(originalText: "Original"), model: .gpt61SolLow, service: service, store: store,
            currentDraft: { "Original" }, applyDraft: { _ in XCTFail("No tokens should publish")
                return 0
            },
            chooseEffort: { model in _ = await gate.wait()
                return model
            }, isCurrent: { true }
        )
        operation.start()
        try await AsyncTestWait.waitUntil("whole-call safety ceiling", timeout: 3) { store.presentation?.phase == .failed }
        XCTAssertEqual(store.presentation?.error, AgentRepromptError.timeout.errorDescription)
        operation.cancel(restoreOriginal: false)
        await gate.release()
    }

    func testSendOriginalCompletesPreparationButDoesNotDispatch() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original"))
        fixture.viewModel.useRepromptOriginal()
        XCTAssertEqual(fixture.session.draftText, "Original")
        XCTAssertEqual(fixture.viewModel.repromptOperation?.phase, .completed)
        XCTAssertFalse(try fixture.begin(text: "Original"))
        let claim = try fixture.claim(text: "Original", local: true)
        defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(fixture.viewModel.repromptAudits[claim.attempt.id]?.outcome, .sentOriginal)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testRejectedACPSteeringPreservesApprovedSlashText() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.session.runState = .running
        let queued = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID, targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "/review approved brief",
            attachments: [], taggedFileAttachments: [], draftText: "Original words",
            optimisticUserItemID: nil, createdAt: Date(), skipsSlashExpansion: true
        )
        fixture.session.pendingACPSteeringInstructions.append(queued)
        fixture.viewModel.test_settleRejectedACPSteeringSubmission(id: queued.id, session: fixture.session, stopFence: AgentRunStartStopFence(session: fixture.session))
        let pending = try XCTUnwrap(fixture.session.pendingInstructions.first)
        XCTAssertEqual(pending.providerText, queued.providerText)
        XCTAssertEqual(pending.localDraftText, queued.draftText)
        XCTAssertTrue(pending.skipsSlashExpansion)
    }

    func testEligibilityAndReplacementCarryAcrossAutomationAndHydrationWrappers() async throws {
        XCTAssertFalse(AgentModeViewModel.isRepromptEligible(text: " \n /unknown"))
        XCTAssertFalse(AgentModeViewModel.isRepromptEligible(text: " \n\t"))
        XCTAssertFalse(AgentModeViewModel.isRepromptEligible(text: "text", hasStagedCommand: true))
        for wrapper in 0 ..< 4 {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            fixture.session.installRunID(UUID())
            fixture.session.runState = .running
            fixture.session.isMCPInstructionDispatchInProgress = true
            fixture.session.hasLoadedPersistedState = true
            fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let raw = "  Source words  "
            let approved = "/review This is approved text, not a new command"
            let claim = try fixture.claim(text: raw)
            defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
            switch wrapper {
            case 0:
                let result = await fixture.viewModel.submitUserTurnAfterFreshTaskRouting(text: "Source words", claim: claim, session: fixture.session, destinationTabID: fixture.session.tabID, repromptedText: approved)
                XCTAssertEqual(result, .submitted)
            case 1:
                let result = await fixture.viewModel.submitUserTurnAfterUsageBalancing(text: "Source words", claim: claim, session: fixture.session, destinationTabID: fixture.session.tabID, repromptedText: approved)
                XCTAssertEqual(result, .submitted)
            case 2:
                let result = await fixture.viewModel.submitUserTurnAfterAutoEffort(text: "Source words", claim: claim, session: fixture.session, destinationTabID: fixture.session.tabID, repromptedText: approved)
                XCTAssertEqual(result, .submitted)
            default:
                try await fixture.viewModel.submitUserTurnAfterHydration(tabID: fixture.session.tabID, originalWriter: XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: XCTUnwrap(fixture.session.activeAgentSessionID))).writer, trimmedText: "Source words", attachmentsToSend: [], taggedFilesToSend: [], activeWorkflow: nil, rawDraftText: raw, composerOrigin: .localComposer, repromptedText: approved, stopFence: AgentRunStartStopFence(session: fixture.session))
            }
            XCTAssertEqual(fixture.session.items.last(where: { $0.kind == .user })?.text, approved)
            XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, approved)
            XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.draftText, raw)
            XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.skipsSlashExpansion, true)
        }
    }

    private func ready(_ fixture: AgentRepromptTestFixture) async throws {
        try await AsyncTestWait.waitUntil("completed preparation", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .completed }
    }
}

actor AgentRepromptCapturedPublisher {
    private var publication: AgentRepromptService.Publication?
    func save(_ publication: @escaping AgentRepromptService.Publication) {
        self.publication = publication
    }

    func emit(_ text: String) async throws {
        try await publication?(text)
    }
}

@MainActor
final class AgentComposerQueueTests: XCTestCase {
    private func makeTestVM() -> AgentModeViewModel {
        let vm = AgentModeViewModel(
            testWindowID: 1,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            }
        )
        let tabID = UUID()
        _ = vm.session(for: tabID)
        vm.test_setCurrentTabIDOverride(tabID)
        return vm
    }

    private func makeDeferredTurn(
        _ text: String,
        taggedFiles: [AgentTaggedFileAttachment] = [],
        selectedWorkflow: AgentWorkflowDefinition? = nil,
        bubbleWorkflow: AgentWorkflowDefinition? = nil,
        workflowMutationGeneration: UInt64? = nil
    ) -> AgentQueuedComposerTurn {
        AgentQueuedComposerTurn(
            rawDraftText: text,
            displayText: text,
            composedBaseText: text,
            taggedFileAttachments: taggedFiles,
            selectedWorkflow: selectedWorkflow,
            bubbleWorkflow: bubbleWorkflow ?? selectedWorkflow,
            workflowMutationGeneration: workflowMutationGeneration,
            repromptedText: nil,
            repromptAudit: nil,
            skipsSlashExpansion: selectedWorkflow != nil
        )
    }

    private func makeTaggedFile(_ path: String) -> AgentTaggedFileAttachment {
        AgentTaggedFileAttachment(
            relativePath: path,
            displayName: (path as NSString).lastPathComponent
        )
    }

    private func makeScopeWithSession(
        agent: AgentProviderKind = .claudeCode,
        runState: AgentSessionRunState = .running
    ) -> (AgentModeViewModel, AgentSessionRuntimeStore.Scope, AgentTabSession) {
        let vm = makeTestVM()
        let scope = vm.runtimeSessionStore
        let session = vm.session(for: UUID())
        session.selectedAgent = agent
        session.runState = runState
        session.hasLoadedPersistedState = true
        return (vm, scope, session)
    }

    private func makeTerminalHooks(
        scope: AgentSessionRuntimeStore.Scope,
        publish: @escaping @MainActor (AgentTabSession, AgentRunTerminalCommitRevision, AgentRunEpochTransitionKind?) async -> AgentRunTerminalPublicationResult,
        startFollowUp: @escaping @MainActor (AgentTabSession, AgentTabSession.PendingInstruction) -> Void
    ) -> AgentModeRunService.Hooks {
        AgentModeRunService.Hooks(
            usage: .init(
                estimateRuntimeTokens: { _ in 1 },
                addUserInputTokensToActiveNonCodexTurn: { _, _ in },
                startNonCodexTurnAccountingIfNeeded: { _, _ in },
                finalizeNonCodexTurnUsage: { _, _, _, _ in }
            ),
            attachments: .init(
                reserveAttachmentsForTurn: { _, _ in nil },
                markAttachmentsConsumed: { _, _ in },
                stageConsumedAttachmentFilesForDeferredCleanup: { _, _ in },
                consumeDeferredAttachmentCleanup: { _, _ in },
                finalizeAttachmentsForTurn: { _, _, _ in }
            ),
            presentation: .init(
                setAgentRunActive: { _, _ in },
                requestUIRefresh: { _, _ in },
                notifyAgentTurnComplete: { _ in }
            ),
            bindingObservation: .init(updateBindings: { _ in }),
            queuedWorkRecovery: scope.drafts.makeRunHooks(),
            persistence: .init(scheduleSave: { _ in }),
            transcript: .init(
                handleHeadlessStreamResult: { _, _, _, _ in },
                finalizeStreamingItems: { _ in },
                finalizePendingToolCalls: { _, _ in },
                finalizePendingToolCallsWithUpperBound: { _, _, _ in },
                flushPendingAssistantDelta: { _ in },
                beginClaudeProviderOutputSegment: { _ in },
                clearPendingAssistantDelta: { _ in }
            ),
            providerInput: .init(
                buildHeadlessAgentMessage: { _, text, _, _ in AgentMessage(userMessage: text) },
                augmentUserMessageForProviderSend: { text, _, _, _, _, _ in .init(text: text) },
                stageResumeRecoveryHandoffIfNeeded: { _ in true },
                prependPendingHandoffIfNeeded: { text, _ in text },
                recordPendingHandoffSendOutcome: { _, _ in },
                claimAgentSessionLinkPrompt: { _, _ in .nothingOwed },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
                acceptAgentSessionLinkPrompt: { _, _, _ in }
            ),
            interactions: .init(
                cancelPendingQuestion: { _ in },
                cancelPendingApproval: { _ in },
                cancelPendingApplyEditsReview: { _, _ in },
                cancelPendingWorktreeMergeReview: { _, _ in }
            ),
            terminalSettlement: .init(
                prepareTerminalPublication: { _ in },
                makeTerminalPublicationEnvelope: { _, _, _, _, _ in nil },
                publishTerminalCommit: publish
            ),
            continuation: .init(
                startFollowUpRun: startFollowUp,
                startTypedACPFollowUpRun: startFollowUp,
                signalMCPInstructionDelivered: { _ in }
            )
        )
    }

    // MARK: - 1. Exact Reservation & Retryable Rejection

    func testTerminalBarrierExactReservationPreventsDuplicateConsumptionAndProtectsReservedHead() async {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .running)
        defer { _ = vm }
        let ownership = session.beginRunAttempt(source: "test")
        let itemA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("First follow-up"), stopFence: AgentRunStartStopFence(session: session))
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Second follow-up"), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [itemA, itemB]

        var started: [AgentRunPendingInstruction] = []
        var publicationGate: CheckedContinuation<AgentRunTerminalPublicationResult, Never>?
        let hooks = makeTerminalHooks(
            scope: scope,
            publish: { _, _, _ in
                await withCheckedContinuation { continuation in
                    publicationGate = continuation
                }
            },
            startFollowUp: { _, instruction in
                started.append(instruction)
            }
        )
        let barrier = AgentRunTerminalCommitBarrier()
        let binding = hooks.bindTerminalSession(session)
        let request = AgentRunTerminalCommitBarrier.Request(
            binding: binding,
            ownership: ownership,
            expectedRunID: nil,
            terminalState: .completed,
            source: "test",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        )

        let commitTask = Task { @MainActor in
            await barrier.commit(request)
        }
        while publicationGate == nil {
            await Task.yield()
        }

        // Head A is reserved; tail B can still be cancelled while reserved A cannot.
        XCTAssertEqual(session.reservedPendingInstructionID, itemA.id)
        let projected = session.userQueuedComposerMessages(canPromoteUnreserved: true)
        XCTAssertEqual(projected.map(\.id), [itemA.id, itemB.id])
        XCTAssertEqual(projected[0].isReserved, true)
        XCTAssertEqual(projected[0].canPromoteNow, false)
        XCTAssertEqual(projected[1].isReserved, false)
        XCTAssertEqual(projected[1].canPromoteNow, true)

        // Removing tail B leaves reserved A intact.
        session.pendingInstructions.removeAll { $0.id == itemB.id }

        publicationGate?.resume(returning: .accepted(successorEpoch: nil))
        let revision = await commitTask.value
        XCTAssertEqual(revision?.followUpReservation?.instructionID, itemA.id)
        XCTAssertNotNil(revision?.followUpSuccessorID)
        XCTAssertEqual(started.map(\.id), [itemA.id])
        XCTAssertNil(session.reservedPendingInstructionID)
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        // Duplicate commit must NOT consume a second time or touch newly queued work.
        let itemC = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Third follow-up"), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [itemC]
        _ = await barrier.commit(request)
        XCTAssertEqual(started.map(\.id), [itemA.id])
        XCTAssertEqual(session.pendingInstructions.map(\.id), [itemC.id])
    }

    func testTerminalBarrierRetryableRejectionSettlesAfterRetryExhaustionAndRestoresFIFO() async {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .running)
        defer { _ = vm }
        let ownership = session.beginRunAttempt(source: "test")
        let itemA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Alpha"), stopFence: AgentRunStartStopFence(session: session))
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Beta"), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [itemA, itemB]
        scope.drafts.write(tabID: session.tabID, text: "Newer draft")

        var publishAttempts = 0
        let hooks = makeTerminalHooks(
            scope: scope,
            publish: { _, _, _ in
                publishAttempts += 1
                return .rejected(reason: "transient_busy")
            },
            startFollowUp: { _, _ in
                XCTFail("Follow-up must not start when publication stays rejected")
            }
        )
        let barrier = AgentRunTerminalCommitBarrier(
            maxFollowUpPublicationRetries: 2,
            initialFollowUpRetryDelayNanos: 1_000_000
        )
        let binding = hooks.bindTerminalSession(session)
        let request = AgentRunTerminalCommitBarrier.Request(
            binding: binding,
            ownership: ownership,
            expectedRunID: nil,
            terminalState: .completed,
            source: "test",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        )

        _ = await barrier.commit(request)
        for _ in 0 ..< 80 {
            if !session.mcpFollowUpRunPending, session.reservedPendingInstructionID == nil { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(publishAttempts, 3, "Initial commit + 2 bounded retries")
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertNil(session.reservedPendingInstructionID)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "Alpha\nBeta\nNewer draft")
    }

    func testTerminalBarrierFailedTurnAbandonsAndRestoresQueuedItemsInFIFOOrder() async {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .running)
        defer { _ = vm }
        let ownership = session.beginRunAttempt(source: "test")
        let tagA = makeTaggedFile("Sources/A.swift")
        let tagB = makeTaggedFile("Sources/B.swift")
        let itemA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("First", taggedFiles: [tagA]), stopFence: AgentRunStartStopFence(session: session))
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Second", taggedFiles: [tagB]), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [itemA, itemB]
        scope.drafts.write(tabID: session.tabID, text: "Third")

        let hooks = makeTerminalHooks(
            scope: scope,
            publish: { _, _, _ in .accepted(successorEpoch: nil) },
            startFollowUp: { _, _ in XCTFail("Failed turn must not start follow-up") }
        )
        let barrier = AgentRunTerminalCommitBarrier()
        _ = await barrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: nil,
            terminalState: .failed,
            source: "test",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        ))

        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "First\nSecond\nThird")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/A.swift", "Sources/B.swift"])
    }

    // MARK: - 2. Lossless Ownership, Rollback & Binding Fences

    func testContinuationPreWriteFailureRollsBackRowAndRestoresFIFOAndUncertainWriteDoesNotReplay() async {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .completed)
        defer { _ = vm }
        let fence = AgentRunStartStopFence(session: session)
        let tagA = makeTaggedFile("Sources/Alpha.swift")
        let itemA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Alpha", taggedFiles: [tagA]), stopFence: fence)
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Beta"), stopFence: fence)
        session.pendingInstructions = [itemB]
        scope.drafts.write(tabID: session.tabID, text: "Gamma")

        let bindingFence = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
        let notAttemptedLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            let accepted = scope.queuedComposer.acceptTurn(
                session: original,
                mode: .deferredQueueMaterialization(turn: turn)
            )
            XCTAssertEqual(original.items.last?.id, accepted.userItem.id)
            _ = scope.queuedComposer.rollbackExactMaterializedTurn(
                session: original,
                accepted: accepted,
                expectedBinding: bindingFence
            )
            outcome.deferredTurnHandledByLauncher = true
            outcome.deferredTurnRestorationEntry = AgentSessionQueuedComposerRuntime.RestorableEntry.from(instruction)
            outcome.recordStartFailure(message: "not attempted")
        }

        await scope.continuation.startFollowUp(session: session, instruction: itemA, launch: notAttemptedLaunch)

        XCTAssertTrue(session.items.isEmpty, "Exact materialized row must be rolled back on .notAttempted")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "Alpha\nBeta\nGamma")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/Alpha.swift"])

        // Now test uncertain write (.unconfirmed): row MUST remain and MUST NOT restore/replay.
        scope.drafts.write(tabID: session.tabID, text: "Existing")
        let uncertainA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("UncertainA"), stopFence: AgentRunStartStopFence(session: session))
        let tailB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("TailB"), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [tailB]

        let unconfirmedLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            let accepted = scope.queuedComposer.acceptTurn(
                session: original,
                mode: .deferredQueueMaterialization(turn: turn)
            )
            original.settleLocalComposerOrigin(accepted.localComposerCandidate, disposition: .retained)
            outcome.deferredTurnHandledByLauncher = true
            outcome.deferredTurnRestorationEntry = nil
            outcome.recordStartFailure(message: "unconfirmed")
        }

        await scope.continuation.startFollowUp(session: session, instruction: uncertainA, launch: unconfirmedLaunch)

        XCTAssertEqual(session.items.map(\.text), ["UncertainA"], "Uncertain write must keep its materialized row")
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "TailB\nExisting", "Uncertain head must not be restored; unsent tail restores FIFO")
    }

    func testBindingReplacementPreventsCrossSessionRestore() {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .completed)
        defer { _ = vm }
        let originalFence = AgentSessionQueuedComposerRuntime.BindingFence(session: session)
        scope.drafts.write(tabID: session.tabID, text: "New session draft")

        // Simulate in-place rebind onto a new persistent session.
        _ = session.beginPersistentBindingTransition()

        scope.queuedComposer.restoreQueuedTurnsFIFO(
            [.init(rawDraftText: "Old session queued text")],
            to: session,
            expectedBinding: originalFence,
            message: "Should be blocked"
        )

        XCTAssertEqual(scope.drafts.text(for: session.tabID), "New session draft")
    }

    // MARK: - 3. Restart Persistence & Hydration Recovery

    func testRestartPersistenceHydrationPreservesRecoveryAcrossSecondRestartAndDischargesOnExplicitClearOrSend() {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .running)
        defer { _ = vm }
        let tag = makeTaggedFile("Sources/Recovery.swift")
        let persistedEntries = [
            AgentPersistedQueuedComposerTurn(id: UUID(), rawDraftText: "First queued", taggedFileAttachments: [tag], workflowID: nil),
            AgentPersistedQueuedComposerTurn(id: UUID(), rawDraftText: "Second queued", taggedFileAttachments: [], workflowID: nil)
        ]

        // Pre-hydration metadata save must preserve pending recovery instead of wiping it.
        session.pendingHydratedComposerQueueRecovery = persistedEntries
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery, persistedEntries)

        // Hydration adopts recovery without making it auto-executable, then restores into draft.
        session.adoptPersistedComposerQueueRecovery(persistedEntries)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)

        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "First queued\nSecond queued")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/Recovery.swift"])
        // Second restart before explicit user consumption still keeps recovery payload!
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery, persistedEntries)

        // Explicit user clear to empty (text + tagged file) discharges persisted recovery.
        let restoredSnapshot = scope.drafts.loadSnapshot(tabID: session.tabID)
        XCTAssertEqual(restoredSnapshot.text, "First queued\nSecond queued")
        scope.drafts.store(
            tabID: session.tabID,
            text: "",
            acknowledgingThrough: restoredSnapshot.restorationSequence
        )
        XCTAssertEqual(
            session.unattemptedPersistedComposerQueueRecovery,
            persistedEntries,
            "Persisted recovery stays intact while recovered tagged files remain in composer"
        )
        vm.removePendingTaggedFile(tabID: session.tabID, attachmentID: tag.id)
        XCTAssertTrue(session.unattemptedPersistedComposerQueueRecovery.isEmpty)

        // Re-adopt and verify explicit user send also discharges persisted recovery.
        session.adoptPersistedComposerQueueRecovery(persistedEntries)
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery, persistedEntries)
        let userItem = AgentChatItem.user("Sent now", sequenceIndex: session.nextSequenceIndex)
        _ = scope.queuedComposer.acceptTurn(
            session: session,
            mode: .ordinarySubmission(
                userItem: userItem,
                rawDraftText: "Sent now",
                hasSubstantiveUserText: true,
                isLocalComposerInput: true,
                managedTurn: nil,
                codexAttemptID: nil,
                composerOrigin: .localComposer,
                restorationSelectedWorkflow: nil,
                canonicalPublication: nil,
                canonicalHost: nil,
                routerAudit: nil,
                autoEffortAudit: nil,
                repromptAudit: nil,
                cancelsPendingWake: false
            )
        )
        XCTAssertTrue(session.unattemptedPersistedComposerQueueRecovery.isEmpty)
    }

    func testAgentSessionCodableRoundTripIsAdditiveForPendingComposerQueueRecovery() throws {
        let entry = AgentPersistedQueuedComposerTurn(
            id: UUID(),
            rawDraftText: "Follow up after restart",
            taggedFileAttachments: [makeTaggedFile("Sources/App.swift")],
            workflowID: "wf-1"
        )
        let session = AgentSession(
            workspaceID: UUID(),
            name: "Test",
            agentKind: AgentProviderKind.claudeCode.rawValue,
            agentModel: "claude-sonnet",
            pendingComposerQueueRecovery: [entry]
        )
        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(AgentSession.self, from: data)
        XCTAssertEqual(decoded.pendingComposerQueueRecovery, [entry])
    }

    // MARK: - 4. Compatibility Dispatch Observation

    func testCompatibilityLaunchWiresDispatchObservationWithoutExternalInputFence() async throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.selectedAgent = .claudeCode
        session.runState = .completed
        session.hasLoadedPersistedState = true

        let instruction = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Compatibility queued item"),
            stopFence: AgentRunStartStopFence(session: session)
        )
        let outcome = AgentRunStartOutcomeRecorder()
        let environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { nil },
            prepareSession: { _ in },
            availabilityFailure: { _ in "Refused before write" },
            bindSession: { _ in nil },
            providerSwitchRefusal: { _ in "blocked" },
            input: vm.providerInputRuntime,
            workspacePaths: { [] },
            inputWorkspace: { _ in nil },
            initialThreadInput: { _ in nil },
            composition: { preconditionFailure("Composition must not be reached on pre-write refusal") }
        )
        let observation = AgentRunDispatchObservation()
        outcome.dispatchObservation = observation

        _ = await vm.runtimeSessionStore.startup.start(
            session: session,
            initialMessage: instruction.providerText,
            directStartOptions: .init(stopFence: instruction.stopFence, defersCandidateSettlementToCaller: true),
            startOutcome: outcome,
            claudeCoordinator: vm.claudeCoordinator,
            links: vm.linkExecutionRuntime,
            environment: environment
        )

        let physical = await observation.outcome()
        XCTAssertEqual(physical, .notAttempted)
    }

    // MARK: - 5. Send Now Contention & Active Draft Preservation

    func testSendNowBlockedByContentionAndProviderSwitchAndLeavesActiveDraftUntouched() throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.selectedAgent = .claudeCode
        session.runState = .running
        session.hasLoadedPersistedState = true

        let itemA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Queued A"), stopFence: AgentRunStartStopFence(session: session))
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Queued B"), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [itemA, itemB]
        vm.storeDraftText(for: tabID, "In-progress composer draft")

        // Blocked while another queued item is reserved.
        session.reservedPendingInstruction = .init(transferID: UUID(), instructionID: itemA.id)
        XCTAssertFalse(vm.canPromoteQueuedComposerMessage(for: session))
        let blockedByReserved = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: itemB.id)
        if case .blocked = blockedByReserved {} else {
            XCTFail("Expected Send now to be blocked while another item is reserved")
        }
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "In-progress composer draft")
        XCTAssertEqual(session.pendingInstructions.map(\.id), [itemA.id, itemB.id])

        // Blocked while provider-switch delivery is unaccepted.
        session.reservedPendingInstruction = nil
        session.pendingHandoff.providerSwitchDelivery = .ready
        XCTAssertFalse(vm.canPromoteQueuedComposerMessage(for: session))
        let blockedBySwitch = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: itemA.id)
        if case .blocked = blockedBySwitch {} else {
            XCTFail("Expected Send now to respect provider-switch refusal")
        }
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "In-progress composer draft")
    }

    // MARK: - 6. Self-Compact Successors & Oversight Wake

    func testSelfCompactCompletingIntoBothMCPAndNonMCPSuccessorsParksNoteCleanly() {
        let mcpEpoch = DomainAgentRunTurnEpoch(
            runtimeID: UUID(),
            runtimeGeneration: 1,
            sessionID: UUID(),
            activationID: UUID(),
            registrationGeneration: 1,
            id: UUID(),
            ordinal: 2,
            continuityGeneration: 1,
            transitionKind: .relatedFollowUp
        )
        for successorEpoch: DomainAgentRunTurnEpoch? in [nil, mcpEpoch] {
            var state = AgentSelfCompactState()
            let owner = AgentSelfCompactOwner(
                windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1,
                runID: UUID(), runAttemptID: UUID()
            )
            let compactRunID = UUID()
            let compactAttemptID = UUID()
            _ = state.reserve(
                note: "Continue after compact",
                idempotencyKey: "k-\(successorEpoch?.ordinal ?? 0)",
                maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes,
                owner: owner
            )
            state.active?.admittedSupport = .claudeCode
            state.active?.phase = .dispatchingCompact
            state.active?.compactRunID = compactRunID
            state.active?.compactRunAttemptID = compactAttemptID

            let coordinator = AgentSelfCompactNativeCompletionCoordinator(
                load: { state },
                store: { state = $0 },
                isCurrentOwner: { _ in true },
                dispatchNote: { _, _ in true },
                sleep: { _ in },
                now: { ContinuousClock.now },
                verifyOverflow: { _ in true }
            )
            let revision = AgentRunTerminalCommitRevision(
                commitID: UUID(),
                ownership: AgentRunOwnership(
                    attemptID: compactAttemptID,
                    binding: AgentRunBindingIdentity(tabID: owner.tabID, persistentSessionID: owner.sessionID)
                ),
                terminalState: .completed,
                failureReason: nil,
                expectedRunID: compactRunID,
                sourceItemsRevision: 0,
                assistantDeltaFlushGeneration: 0,
                providerDrainGeneration: 0,
                mcpPublicationEnvelope: nil,
                successorKind: .relatedFollowUp,
                providerSuccessorID: nil
            )

            coordinator.compactTurnSettled(
                revision: revision,
                publication: .accepted(successorEpoch: successorEpoch),
                teardownSettled: { true }
            )

            XCTAssertEqual(
                state.active?.phase,
                .parked,
                "Compaction completing into successor (epoch=\(String(describing: successorEpoch))) must park its note instead of settling unverified"
            )
        }
    }

    func testEnqueueNeverRetractsPreparingOrDispatchingAutoWake() throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.selectedAgent = .claudeCode
        session.runState = .running
        session.hasLoadedPersistedState = true
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: tabID,
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
        let wakeID = UUID()
        session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: wakeID,
            observerEndpoint: endpoint,
            queueEpoch: nil,
            queueRevision: 0,
            wakeFingerprint: nil,
            admissionBasis: .periodic,
            attemptedFingerprint: nil,
            physicalOutcome: .notAttempted,
            phase: .preparingDispatch,
            task: nil
        )

        let result = vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "Queued follow-up")
        XCTAssertEqual(result, .queued)
        XCTAssertEqual(
            session.oversight.pendingAutoWake?.wakeID,
            wakeID,
            "Enqueue must never retract a wake already in .preparingDispatch"
        )
        XCTAssertEqual(session.oversight.pendingAutoWake?.phase, .preparingDispatch)
    }

    // MARK: - 7. Codex Deferred Admission & Refusal Fencing

    func testCodexDeferredEnqueueRefusesComputerUseAndMissingBlockerBeforeClearingDraft() throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.selectedAgent = .codexExec
        session.runState = .running
        session.hasLoadedPersistedState = true
        vm.storeDraftText(for: tabID, "Do not clear me")

        // Missing controller / blocking turn -> notEligible, draft untouched.
        XCTAssertFalse(vm.canQueueComposerMessage(for: session))
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .notEligible)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Do not clear me")

        // Computer Use enabled -> exact verbatim refusal, draft untouched.
        session.codexControllerFeatureState = .init(
            computerUseEnabled: true,
            goalSupportEnabled: false,
            reasoningSummariesEnabled: false,
            memoriesEnabled: false
        )
        XCTAssertEqual(
            vm.enqueueComposerMessage(tabID: tabID),
            .refused(message: "Computer Use sessions cannot queue follow-up turns; steer the active operation instead.")
        )
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Do not clear me")
    }

    func testCodexUserQueuedSkipsWakeAndMonitoringRefusesNativeSlashAndNeverSelfBlocks() throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.selectedAgent = .codexExec
        session.runState = .running
        session.hasLoadedPersistedState = true
        let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
        let runID = UUID()
        let ownership = session.beginRunAttempt(source: "codex-test")
        session.codexController = controller
        session.codexConversationID = "thread-1"
        session.installRunID(runID)
        session.codexAuthoritativeActiveTurn = AgentTabSession.CodexAuthoritativeTurnIdentity(
            threadID: "thread-1",
            turnID: "turn-1",
            turnKind: .user,
            controllerInstanceID: ObjectIdentifier(controller),
            controllerGeneration: session.codexControllerGeneration,
            runID: runID,
            runAttemptID: ownership.attemptID
        )

        // Native /compact and /goal refused with exact verbatim copy without clearing draft.
        vm.storeDraftText(for: tabID, "/compact")
        XCTAssertEqual(
            vm.enqueueComposerMessage(tabID: tabID),
            .refused(message: "Run /compact after the current turn finishes.")
        )
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "/compact")

        vm.storeDraftText(for: tabID, "/goal finish PR")
        XCTAssertEqual(
            vm.enqueueComposerMessage(tabID: tabID),
            .refused(message: "Run /goal after the current turn finishes.")
        )
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "/goal finish PR")

        // Enqueue A and B while turn-1 is running.
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: tabID,
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
        let wakeID = UUID()
        session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: wakeID,
            observerEndpoint: endpoint,
            queueEpoch: nil,
            queueRevision: 0,
            wakeFingerprint: nil,
            admissionBasis: .periodic,
            attemptedFingerprint: nil,
            physicalOutcome: .notAttempted,
            phase: .dispatching,
            task: nil
        )
        vm.storeDraftText(for: tabID, "Codex A")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        vm.storeDraftText(for: tabID, "Codex B")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)

        XCTAssertEqual(session.codexFallbackQueue.count, 2)
        XCTAssertEqual(session.codexFallbackQueue[0].fallbackReason, .userQueued)
        XCTAssertNil(session.codexFallbackQueue[0].monitoringDispatchContext)
        XCTAssertEqual(session.oversight.pendingAutoWake?.wakeID, wakeID, "Codex enqueue must not mutate dispatching wake")
        XCTAssertTrue(session.items.isEmpty, "Codex deferred queue must not materialize .user rows at enqueue time")
        XCTAssertEqual(session.codexFallbackQueue[0].blockingTurn, session.codexFallbackQueue[1].blockingTurn)

        // While A is draining in flight with B still queued, Codex queue admission does not self-block.
        var drainingA = session.codexFallbackQueue.removeFirst()
        drainingA.state = .dispatching
        session.codexFallbackDispatchInFlight = drainingA
        session.codexAuthoritativeActiveTurn = nil
        XCTAssertTrue(vm.codexCoordinator.canAcceptUserQueuedTurn(session: session))
        XCTAssertFalse(vm.canPromoteQueuedComposerMessage(for: session), "Send now must stay blocked while A is dispatching in flight")

        // Reserved (.eligibleForSuccessor) entry cannot be cancelled.
        session.codexFallbackDispatchInFlight = nil
        session.codexFallbackQueue[0].state = .eligibleForSuccessor(completedTurnID: "turn-1")
        let reservedID = session.codexFallbackQueue[0].id
        XCTAssertFalse(vm.cancelQueuedComposerMessage(tabID: tabID, id: reservedID))
    }

    // MARK: - 8. Shortcuts, Attachments, Native Slash & UI Projection

    func testQueueShortcutDefaultMasterSwitchAndConflictPrecedence() throws {
        let original = KeyboardShortcuts.getShortcut(for: .queueMessage)
        let originalMaster = GlobalSettingsStore.shared.enableKeyboardShortcuts()
        defer {
            KeyboardShortcuts.setShortcut(original, for: .queueMessage)
            GlobalSettingsStore.shared.setEnableKeyboardShortcuts(originalMaster)
        }
        GlobalSettingsStore.shared.setEnableKeyboardShortcuts(true)
        KeyboardShortcuts.reset(.queueMessage)

        XCTAssertTrue(LocalKeyboardShortcut.names.contains(.queueMessage))
        XCTAssertEqual(
            KeyboardShortcuts.Name.queueMessage.defaultShortcut,
            .init(.return, modifiers: [.option])
        )

        let optionReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .option,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: UInt16(kVK_Return)
        ))
        XCTAssertTrue(LocalKeyboardShortcut.matches(optionReturn, .queueMessage))

        GlobalSettingsStore.shared.setEnableKeyboardShortcuts(false)
        XCTAssertFalse(LocalKeyboardShortcut.matches(optionReturn, .queueMessage))
    }

    func testHeadlessOrUnbackedACPHidesQueueAndAttachmentsRefusedWithVerbatimCopy() throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.hasLoadedPersistedState = true
        session.runState = .running

        // ACP provider without live controller (or headless fallback) hides Queue.
        session.selectedAgent = .openCode
        session.acpController = nil
        XCTAssertFalse(vm.canQueueComposerMessage(for: session))
        let unbackedProps = AgentComposerProjection.props(vm: vm, subject: .currentTab)
        XCTAssertFalse(unbackedProps.canQueueWhileRunning)

        // Claude native shows Queue.
        session.selectedAgent = .claudeCode
        XCTAssertTrue(vm.canQueueComposerMessage(for: session))

        // Binary attachment refusal with exact copy and draft preserved.
        session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/screenshot.png"))]
        vm.storeDraftText(for: tabID, "Look at this")
        XCTAssertEqual(
            vm.enqueueComposerMessage(tabID: tabID),
            .refused(message: "Queued messages can't include file attachments yet. Send them after this turn finishes.")
        )
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Look at this")
        session.pendingFileAttachments.removeAll()

        // Enqueue valid message, verify strip stays visible and cancellable during waits.
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "")
        XCTAssertTrue(session.items.isEmpty, "Queued message must NOT materialize a .user row at enqueue time")

        for waitState: AgentSessionRunState in [.waitingForUser, .waitingForApproval, .waitingForQuestion] {
            session.runState = waitState
            let props = AgentComposerProjection.props(vm: vm, subject: .currentTab)
            XCTAssertEqual(props.queuedMessages.count, 1, "Queued strip must remain visible during \(waitState)")
            XCTAssertEqual(props.queuedMessages[0].isReserved, false)
        }

        // Cancel restores draft cleanly during wait state.
        let queuedID = try XCTUnwrap(session.pendingInstructions.first?.id)
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tabID, id: queuedID))
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Look at this")
    }

    func testStopDuringReservedHeadAndScopeRetirementRestoreFIFO() async throws {
        let vm = makeTestVM()
        let tabID = try XCTUnwrap(vm.currentTabID)
        let session = try XCTUnwrap(vm.sessions[tabID])
        session.selectedAgent = .claudeCode
        session.runState = .running
        session.hasLoadedPersistedState = true

        let fence = AgentRunStartStopFence(session: session)
        let itemA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Reserved A"), stopFence: fence)
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Tail B"), stopFence: fence)
        session.pendingInstructions = [itemA, itemB]
        session.reservedPendingInstruction = .init(transferID: UUID(), instructionID: itemA.id)
        vm.storeDraftText(for: tabID, "Draft C")

        vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)

        XCTAssertNil(session.reservedPendingInstructionID)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Reserved A\nTail B\nDraft C")

        // Scope retirement restores queued follow-up without dropping it.
        let (retiringVM, scope, retiringSession) = makeScopeWithSession(agent: .claudeCode, runState: .completed)
        defer { _ = retiringVM }
        let retiringItem = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Retiring item"),
            stopFence: AgentRunStartStopFence(session: retiringSession)
        )
        scope.beginRetirement()
        await scope.continuation.startFollowUp(session: retiringSession, instruction: retiringItem, launch: nil)
        XCTAssertTrue(retiringSession.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertEqual(scope.drafts.text(for: retiringSession.tabID), "Retiring item")
    }

    // MARK: - 9. Real-Producer Regression Tests (Areas 1–7)

    private final class RecordingCodexQueueController: CodexSessionControllerTurnDispatchTestDefaults {
        struct StartedTurn {
            let text: String
            let attachments: [AgentFileAttachment]
        }

        private(set) var startedTurns: [StartedTurn] = []
        private(set) var hasActiveThread = false
        var failStartTurnError: Error?
        var failSteerTurnError: Error?
        var beforeStartTurn: (() -> Void)?
        var beforeReadThreadSnapshot: (() async -> Void)?
        private(set) var steerAttempts = 0

        var events: AsyncStream<CodexNativeSessionController.Event> {
            AsyncStream { _ in }
        }

        func ensureEventsStreamReady() {}

        func startOrResume(
            existing _: CodexNativeSessionController.SessionRef?,
            baseInstructions _: String
        ) async throws -> CodexNativeSessionController.SessionRef {
            hasActiveThread = true
            return .init(conversationID: "thread-recording", rolloutPath: nil)
        }

        func startOrResume(
            existing _: CodexNativeSessionController.SessionRef?,
            baseInstructions _: String,
            model _: String?,
            reasoningEffort _: String?,
            serviceTier _: String?
        ) async throws -> CodexNativeSessionController.SessionRef {
            hasActiveThread = true
            return .init(conversationID: "thread-recording", rolloutPath: nil)
        }

        func readThreadSnapshot(
            includeTurns _: Bool,
            timeout _: TimeInterval?
        ) async throws -> CodexNativeSessionController.ThreadSnapshot {
            await beforeReadThreadSnapshot?()
            return CodexNativeSessionController.ThreadSnapshot(
                conversationID: "thread-recording",
                rolloutPath: nil,
                model: nil,
                reasoningEffort: nil,
                runtimeStatus: .idle,
                currentTurnID: nil,
                activeTurnIDs: [],
                latestTurnStatus: nil
            )
        }

        func setThreadName(_: String, threadID _: String?) async throws {}

        func startUserTurn(
            text: String,
            attachments: [AgentFileAttachment],
            model _: String?,
            reasoningEffort _: String?,
            serviceTier _: String?
        ) async throws -> CodexTurnStartReceipt {
            beforeStartTurn?()
            if let failStartTurnError {
                throw failStartTurnError
            }
            startedTurns.append(.init(text: text, attachments: attachments))
            return CodexTurnStartReceipt(provisionalSubmissionID: "rec-sub-\(startedTurns.count)")
        }

        func steerUserTurn(
            text _: String,
            attachments _: [AgentFileAttachment],
            expectedTurnID: String
        ) async throws -> CodexTurnSteerReceipt {
            steerAttempts += 1
            if let failSteerTurnError { throw failSteerTurnError }
            return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
        }

        func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt {
            CodexTurnInterruptReceipt(interruptedTurnID: expectedTurnID)
        }

        func compactThread() async throws {}

        func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal? {
            nil
        }

        func setThreadGoalObjective(_: String) async throws -> CodexNativeSessionController.ThreadGoal {
            throw CancellationError()
        }

        func setThreadGoalStatus(_: CodexNativeSessionController.ThreadGoalStatus) async throws -> CodexNativeSessionController.ThreadGoal {
            throw CancellationError()
        }

        func clearThreadGoal() async throws -> Bool {
            false
        }

        func cancelCurrentTurn() async {}

        func shutdown() async {}

        func respondToServerRequest(
            receipt _: CodexServerRequestReceipt,
            result _: [String: Any]
        ) async -> CodexServerResponseDelivery {
            .written
        }
    }

    private func makeWorkspaceFixture(
        files: [String: String] = [:],
        codexController: RecordingCodexQueueController? = nil
    ) async throws -> (root: URL, vm: AgentModeViewModel, tabID: UUID, session: AgentTabSession) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ComposerQueueTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (relativePath, content) in files {
            let url = root.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        let vm = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                if let codexController {
                    return codexController
                }
                return LifecycleNoopCodexController(recorder: LifecycleRecorder())
            }
        )
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(),
            apiSettingsViewModel: api,
            windowID: -697,
            settingsManager: WindowSettingsManager(windowID: -697),
            refreshAvailableModelsOnInit: false
        )
        _ = try await prompt.workspaceFileContextStore.loadRoot(path: root.path)
        vm.promptManager = prompt
        if codexController != nil { api.isCodexConnected = true }
        addTeardownBlock {
            _ = prompt
            _ = api
        }
        let tabID = UUID()
        let session = vm.session(for: tabID)
        vm.test_setCurrentTabIDOverride(tabID)
        let sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: UUID()))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        return (root, vm, tabID, session)
    }

    /// Area 1: Real canonical & compatibility launch settlement, externalInputFence preservation, pre-write rollback vs post-write uncertainty.
    func testRealDeferredLaunchSettlementPreservesExternalFenceAndHandlesRollbackVsUncertainty() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.runState = .completed

        // (a) Real shared runDeferredLaunch + real AgentSessionRunStartRuntime pre-write refusal rolls back exact row and restores FIFO.
        let fence = AgentRunStartStopFence(session: session)
        let tag = makeTaggedFile("Sources/Roll.swift")
        let itemA = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Launch Alpha", taggedFiles: [tag]),
            stopFence: fence
        )
        let itemB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Launch Beta"), stopFence: fence)
        session.pendingInstructions = [itemB]
        scope.drafts.write(tabID: tabID, text: "Newer draft")

        let refusalEnv = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { nil },
            prepareSession: { _ in },
            availabilityFailure: { _ in "Provider unavailable before write" },
            bindSession: { _ in nil },
            providerSwitchRefusal: { _ in "blocked" },
            input: vm.providerInputRuntime,
            workspacePaths: { [root.path] },
            inputWorkspace: { _ in nil },
            initialThreadInput: { _ in nil },
            composition: { preconditionFailure("Composition must not run when availability fails") }
        )
        let realCompatibilityLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            await scope.queuedComposer.runDeferredLaunch(
                session: original,
                instruction: instruction,
                turn: turn,
                outcome: outcome,
                start: { options in
                    await scope.startup.start(
                        session: original,
                        initialMessage: turn.composedBaseText,
                        taggedFileAttachments: turn.taggedFileAttachments,
                        directStartOptions: options,
                        startOutcome: outcome,
                        claudeCoordinator: vm.claudeCoordinator,
                        links: vm.linkExecutionRuntime,
                        environment: refusalEnv
                    )
                }
            )
        }

        await scope.continuation.startFollowUp(session: session, instruction: itemA, launch: realCompatibilityLaunch)
        XCTAssertTrue(session.items.isEmpty, "Pre-write refusal through real runDeferredLaunch must roll back materialized row")
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
        XCTAssertFalse(session.isQueuedComposerWriteAttempted(id: itemA.id))
        XCTAssertEqual(scope.drafts.text(for: tabID), "Launch Alpha\nLaunch Beta\nNewer draft")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/Roll.swift"])

        // (b) Post-write uncertainty via real runDeferredLaunch retains materialized row and never replays head, while restoring tail.
        scope.drafts.write(tabID: tabID, text: "Existing")
        let uncertainA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Uncertain Head"), stopFence: AgentRunStartStopFence(session: session))
        let tailB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Unsent Tail"), stopFence: AgentRunStartStopFence(session: session))
        session.pendingInstructions = [tailB]
        let uncertainLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            await scope.queuedComposer.runDeferredLaunch(
                session: original,
                instruction: instruction,
                turn: turn,
                outcome: outcome,
                start: { _ in
                    // Simulate transport entering physical write and failing without confirmation.
                    _ = await outcome.dispatchObservation?.preparePhysicalWrite()
                    outcome.dispatchObservation?.beginAttempt()
                    outcome.recordStartFailure(message: "transport dropped mid-write")
                    return nil
                }
            )
        }
        await scope.continuation.startFollowUp(session: session, instruction: uncertainA, launch: uncertainLaunch)
        XCTAssertTrue(session.isQueuedComposerWriteAttempted(id: uncertainA.id))
        XCTAssertEqual(session.items.map(\.text), ["Uncertain Head"], "Post-write uncertainty must retain materialized row")
        XCTAssertEqual(scope.drafts.text(for: tabID), "Unsent Tail\nExisting", "Attempted head must never restore; unsent tail restores FIFO")

        // (c) Verify externalInputFence is preserved when AgentSessionRunStartRuntime rebuilds codexFallbackContext.
        var fenceAlive = true
        let externalFence = AgentProviderLaunchInput.DispatchFence { fenceAlive }
        var capturedFallbackFenceCurrent: Bool?
        let codexSession = vm.session(for: UUID())
        codexSession.selectedAgent = .codexExec
        codexSession.runState = .running
        let codexSessionID = UUID()
        codexSession.installPersistentSessionBinding(.init(tabID: codexSession.tabID, sessionID: codexSessionID, workspaceID: UUID()))
        codexSession.hasLoadedPersistedState = true
        codexSession.recordRestorationAuthoritative(.persistedPayloadApplied)
        let codexContext = AgentTabSession.CodexFallbackSubmissionContext(
            queueID: UUID(),
            providerText: "Original",
            attachments: [],
            taggedFileAttachments: [],
            draftText: "Original",
            optimisticUserItemID: nil,
            origin: .manual,
            dispatchTicket: nil,
            stopFence: AgentRunStartStopFence(session: codexSession),
            isLocalUserInput: false,
            externalInputFence: externalFence
        )
        let fenceEnv = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { nil },
            prepareSession: { _ in },
            availabilityFailure: { _ in nil },
            bindSession: { _ in .init(sessionID: codexSessionID, creation: nil) },
            providerSwitchRefusal: { _ in "blocked" },
            input: vm.providerInputRuntime,
            workspacePaths: { [root.path] },
            inputWorkspace: { _ in nil },
            initialThreadInput: { _ in nil },
            composition: { preconditionFailure("test_startOverride intercepts before composition") },
            captureVisualProviderLaunchInput: { command in
                try AgentProviderLaunchInput(
                    origin: command,
                    workspace: AgentRunWorkspaceInput(fallbackWorkspacePath: root.path),
                    bindings: [],
                    resourcesAreCurrent: { true }
                )
            },
            test_startOverride: { _, _, _ in true }
        )
        // Verify direct Codable/value rebuild preserves externalInputFence even when fence transitions.
        let rebuiltOutcome = AgentRunStartOutcomeRecorder()
        let rebuiltObservation = AgentRunDispatchObservation()
        rebuiltOutcome.dispatchObservation = rebuiltObservation
        _ = await scope.startup.start(
            session: codexSession,
            initialMessage: "Check fence",
            codexFallbackContext: codexContext,
            directStartOptions: .init(externalInputFence: externalFence),
            startOutcome: rebuiltOutcome,
            claudeCoordinator: vm.claudeCoordinator,
            links: vm.linkExecutionRuntime,
            environment: fenceEnv
        )
        let fencePhysical = await rebuiltObservation.outcome()
        XCTAssertEqual(fencePhysical, .dispatched)
        // Now verify rebuilding with invalidated externalInputFence refuses pre-write.
        fenceAlive = false
        let refusedOutcome = AgentRunStartOutcomeRecorder()
        let refusedObservation = AgentRunDispatchObservation()
        refusedOutcome.dispatchObservation = refusedObservation
        _ = await scope.startup.start(
            session: codexSession,
            initialMessage: "Stale fence",
            codexFallbackContext: codexContext,
            directStartOptions: .init(externalInputFence: externalFence),
            startOutcome: refusedOutcome,
            claudeCoordinator: vm.claudeCoordinator,
            links: vm.linkExecutionRuntime,
            environment: fenceEnv
        )
        let refusedPhysical = await refusedObservation.outcome()
        XCTAssertEqual(refusedPhysical, .notAttempted)
        capturedFallbackFenceCurrent = codexContext.externalInputFence?.isCurrent()
        XCTAssertEqual(capturedFallbackFenceCurrent, false)
    }

    /// Area 2: Send now with tagged files — async success, async failure, Stop during preparation, recovery isolation.
    func testSendNowWithTaggedFilesAsyncSuccessFailureStopAndRecoveryIsolation() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(files: [
            "Sources/Guide.swift": "let guideMarker = 42\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running

        // (a) Successful async tagged-file promotion preserves newer draft + workflow and keeps claim alive.
        let validTag = makeTaggedFile("Sources/Guide.swift")
        session.pendingTaggedFileAttachments = [validTag]
        vm.storeDraftText(for: tabID, "Inspect @Sources/Guide.swift")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let promotedID = try XCTUnwrap(session.pendingInstructions.first?.id)

        // Plant an unrelated restart-recovery record after enqueue; Send now must NEVER discharge it.
        let unrelatedRecovery = AgentPersistedQueuedComposerTurn(
            id: UUID(),
            rawDraftText: "Unrelated recovered draft",
            taggedFileAttachments: [],
            workflowID: nil
        )
        session.persistedQueuedComposerRecovery = [unrelatedRecovery]

        // User starts typing a newer draft + selects a workflow while item is queued.
        let newerWorkflow = AgentWorkflow.review.definition
        vm.storeDraftText(for: tabID, "Keep my newer draft")
        vm.selectWorkflow(newerWorkflow, tabID: tabID)

        let promoteResult = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: promotedID)
        XCTAssertEqual(promoteResult, .submitted)
        await vm.runtimeSessionStore.continuation.drainPendingStarts(for: session)

        XCTAssertFalse(session.isComposerSubmissionInFlight, "Submit claim must release after async promotion settles")
        XCTAssertFalse(session.isQueuedComposerWriteAttempted(id: promotedID), "Submission acceptance alone must NOT mark a promoted turn as physically attempted")
        XCTAssertNotNil(session.pendingPreDispatchMaterializedUserItemIDs[promotedID], "Promoted .user row must remain excluded from persistence until physical write")
        XCTAssertEqual(session.continuationOwnedQueuedTurns.map(\.id), [promotedID])
        XCTAssertEqual(session.items.last(where: { $0.kind == .user })?.taggedFileAttachments.map(\.relativePath), ["Sources/Guide.swift"])
        let promotedSteering = try XCTUnwrap(session.pendingClaudeSteeringInstructions.last)
        XCTAssertTrue(
            promotedSteering.providerText.contains("let guideMarker = 42"),
            "Promoted tagged message must reach provider with expanded file contents"
        )
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Keep my newer draft", "Async tagged promotion must leave newer draft untouched")
        XCTAssertEqual(session.selectedWorkflow, newerWorkflow, "Async tagged promotion must leave newer selected workflow untouched")
        XCTAssertEqual(session.persistedQueuedComposerRecovery, [unrelatedRecovery], "Promoting a live queued turn must not discharge unrelated restart recovery")
        // Simulate the physical steering write completing so disposition transitions cleanly to `.attempted`.
        promotedSteering.dispatchObservation?.beginAttempt()
        promotedSteering.dispatchObservation?.confirmDispatch()
        session.pendingClaudeSteeringInstructions.removeAll()
        XCTAssertTrue(session.isQueuedComposerWriteAttempted(id: promotedID))
        XCTAssertNil(session.pendingPreDispatchMaterializedUserItemIDs[promotedID])
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)

        // (b) Failed async tagged-file preparation restores promoted turn without touching newer draft.
        let missingTag = makeTaggedFile("Sources/DoesNotExist.swift")
        session.pendingTaggedFileAttachments = [missingTag]
        session.selectedWorkflow = nil
        vm.storeDraftText(for: tabID, "Read @Sources/DoesNotExist.swift")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let missingID = try XCTUnwrap(session.pendingInstructions.first?.id)
        let userItemCountBeforeMissing = session.items.count
        vm.storeDraftText(for: tabID, "Still editing")

        _ = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: missingID)
        await vm.runtimeSessionStore.continuation.drainPendingStarts(for: session)

        XCTAssertFalse(session.isComposerSubmissionInFlight)
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertEqual(session.items.count, userItemCountBeforeMissing, "Failed async tagged promotion must not leave a .user row")
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Read @Sources/DoesNotExist.swift\nStill editing")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/DoesNotExist.swift"])
        _ = vm.draftRuntime.loadSnapshot(tabID: tabID)
        session.pendingTaggedFileAttachments.removeAll()

        // (c) Stop during async tagged-file preparation aborts pre-write and restores promoted turn cleanly.
        session.pendingTaggedFileAttachments = [validTag]
        vm.storeDraftText(for: tabID, "Stop mid prep @Sources/Guide.swift")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let stopPromoID = try XCTUnwrap(session.pendingInstructions.first?.id)
        let userItemCountBeforeStop = session.items.count
        vm.storeDraftText(for: tabID, "Draft during stop")
        vm.test_afterExplicitTaggedFilePreparation = { targetSession in
            targetSession.stopState.invalidateScheduledStarts()
        }
        defer { vm.test_afterExplicitTaggedFilePreparation = nil }

        _ = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: stopPromoID)
        await vm.runtimeSessionStore.continuation.drainPendingStarts(for: session)

        XCTAssertFalse(session.isComposerSubmissionInFlight)
        XCTAssertEqual(session.items.count, userItemCountBeforeStop, "Stop during async tagged prep must not append a .user row")
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Stop mid prep @Sources/Guide.swift\nDraft during stop")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/Guide.swift"])
    }

    func testOrdinarySteeringStopPreservesDetachedDraftWithoutTouchingReplacementTab() {
        let (vm, scope, session) = makeScopeWithSession()
        let service = vm.runService
        func queue(_ text: String) {
            session.pendingClaudeSteeringInstructions = [.init(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil,
                providerText: text, attachments: [], taggedFileAttachments: [], draftText: text,
                optimisticUserItemID: nil, createdAt: Date(), supersedingProtectedTurnIDs: []
            )]
        }
        queue("Detached local steer")
        scope.replaceSessions([:])
        service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(scope.drafts.pendingTabDrafts[session.tabID], "Detached local steer")

        let replacement = AgentTabSession(tabID: session.tabID)
        replacement.draftText = "Replacement draft"
        scope.replaceSessions([replacement.tabID: replacement])
        let existingPendingDraft = scope.drafts.pendingTabDrafts[session.tabID]
        queue("Stale local steer")
        service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(replacement.draftText, "Replacement draft")
        XCTAssertEqual(scope.drafts.pendingTabDrafts[session.tabID], existingPendingDraft)
    }

    func testPromotedStructuredClaudeSteeringStopRestoresTagsAndWorkflowWithoutOrphanRow() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(files: ["Sources/Guide.swift": "let guideMarker = 42\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.beginRunAttempt(source: "promoted-steering-stop")
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true
        let tag = makeTaggedFile("Sources/Guide.swift")
        let workflow = AgentWorkflow.review.definition

        for inputKind in ["tag", "workflow"] {
            session.pendingTaggedFileAttachments = inputKind == "tag" ? [tag] : []
            vm.selectWorkflow(inputKind == "workflow" ? workflow : nil, tabID: tabID)
            vm.storeDraftText(for: tabID, "")
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
            let id = try XCTUnwrap(session.pendingInstructions.first?.id)
            vm.storeDraftText(for: tabID, "Newer draft")
            XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id), .submitted)
            await vm.runtimeSessionStore.continuation.drainPendingStarts(for: session)
            let rowID = try XCTUnwrap(session.pendingPreDispatchMaterializedUserItemIDs[id])
            XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery.map(\.id), [id])
            let output = AgentChatItem.assistant("Trailing output", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(output)

            vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
            XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
            XCTAssertFalse(session.items.contains { $0.id == rowID })
            XCTAssertTrue(session.items.contains { $0.id == output.id })
            XCTAssertFalse(session.automationTurnAudit.contains { $0.turnID == rowID })
            XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Newer draft")
            XCTAssertEqual(session.pendingTaggedFileAttachments, inputKind == "tag" ? [tag] : [])
            XCTAssertEqual(session.selectedWorkflow, inputKind == "workflow" ? workflow : nil)
            XCTAssertTrue(vm.canPromoteQueuedComposerMessage(for: session))
        }
    }

    func testPromotedClaudeSteeringLeadingStaleAttemptSettlesAndRestoresOriginalInput() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.beginRunAttempt(source: "old-steering-attempt")
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true
        let workflow = AgentWorkflow.review.definition
        vm.selectWorkflow(workflow, tabID: tabID)
        vm.storeDraftText(for: tabID, "Old queued input")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let id = try XCTUnwrap(session.pendingInstructions.first?.id)
        XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id), .submitted)
        let rowID = try XCTUnwrap(session.pendingPreDispatchMaterializedUserItemIDs[id])
        vm.storeDraftText(for: tabID, "New input")
        session.beginRunAttempt(source: "successor-steering-attempt")
        session.isMCPInstructionDispatchInProgress = false
        let accepted = await vm.runService.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await session.claudeSteeringFlushTask?.task.value
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
        XCTAssertFalse(session.items.contains { $0.id == rowID })
        XCTAssertTrue(session.unattemptedPersistedComposerQueueRecovery.isEmpty)
        XCTAssertEqual(session.selectedWorkflow, workflow)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Old queued input\nNew input")
        XCTAssertTrue(vm.canPromoteQueuedComposerMessage(for: session))
    }

    func testPromotedClaudeSteeringAttemptRetiredWhileWaitingForMCPIdleSettlesProducer() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.beginRunAttempt(source: "steering-before-MCP-idle")
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        vm.test_beforeACPToolIdleWait = {
            entered.finish(())
            await release.value()
        }
        defer { vm.test_beforeACPToolIdleWait = nil
            release.finish(())
        }
        vm.storeDraftText(for: tabID, "Queued input")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let id = try XCTUnwrap(session.pendingInstructions.first?.id)
        XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id), .submitted)
        let rowID = try XCTUnwrap(session.pendingPreDispatchMaterializedUserItemIDs[id])
        let accepted = await vm.runService.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await entered.value()
        let flush = try XCTUnwrap(session.claudeSteeringFlushTask?.task)
        session.beginRunAttempt(source: "steering-replacement")
        vm.storeDraftText(for: tabID, "Newer draft")
        release.finish(())
        await flush.value
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
        XCTAssertFalse(session.items.contains { $0.id == rowID })
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Queued input\nNewer draft")
        XCTAssertTrue(vm.canPromoteQueuedComposerMessage(for: session))
    }

    /// Area 3: Crash/restart recovery lifecycle, durable pre-write retirement, phantom-row exclusion, workflow-only recovery & slash separation.
    func testCrashRestartRecoveryDurablePreWriteRetirementPhantomExclusionAndWorkflowSeparation() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.runState = .running

        // Configure a real persistence composition that records committed payloads on disk in memory.
        var savedPayloads: [AgentSession] = []
        let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
        let fakeWorkspace = WorkspaceModel(id: workspaceID, name: "TestWS", repoPaths: [root.path])
        scope.persistence.composition = .init(
            workspace: { fakeWorkspace },
            workspaceWithID: { $0 == workspaceID ? fakeWorkspace : nil },
            displayName: { _ in "Test Session" },
            isSuppressed: { false },
            bypassesSuppression: { true },
            isPreparedSavedHost: { true },
            saveAdmission: { _ in nil },
            creationIsCurrent: { _ in true },
            admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
        )
        scope.persistence.saver = { agentSession, _, _ in
            savedPayloads.append(agentSession)
            return root.appendingPathComponent("\(agentSession.id.uuidString).json")
        }

        // 1. Enqueue and persist -> disk payload has recovery entry.
        vm.storeDraftText(for: tabID, "Crash-safe queued message")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let queuedID = try XCTUnwrap(session.pendingInstructions.first?.id)
        let queuedTurn = try XCTUnwrap(session.pendingInstructions.first?.deferredComposerTurn)
        await scope.persistence.flushSave(for: tabID)
        XCTAssertEqual(savedPayloads.last?.pendingComposerQueueRecovery?.map(\.id), [queuedID])
        XCTAssertTrue(session.persistedComposerQueueRecoveryIDsOnDisk.contains(queuedID))

        // 2. Materialize pre-dispatch .user row -> prepareSave MUST exclude phantom row while unattempted!
        let accepted = scope.queuedComposer.acceptTurn(
            session: session,
            mode: .deferredQueueMaterialization(turn: queuedTurn, preDispatchQueueID: queuedID)
        )
        XCTAssertEqual(session.items.last?.id, accepted.userItem.id)
        let preWriteSnapshot = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session,
            isActiveOwnedForSave: true,
            perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: "test"
        )
        XCTAssertFalse(
            AgentTranscriptIO.workingSourceItems(from: preWriteSnapshot.snapshot.transcript)
                .contains(where: { $0.id == accepted.userItem.id }),
            "Pre-dispatch save must never persist a phantom .user row alongside an unattempted recovery record"
        )

        // 3. Durable pre-write retirement flushes disk payload WITHOUT queuedID BEFORE physical write.
        let retired = await scope.queuedComposer.retireQueuedComposerRecoveryBeforeWrite(id: queuedID, session: session)
        XCTAssertTrue(retired)
        XCTAssertFalse(session.persistedComposerQueueRecoveryIDsOnDisk.contains(queuedID))
        XCTAssertNil(savedPayloads.last?.pendingComposerQueueRecovery, "Disk payload must retire queuedID before physical write")

        // 4. After physical write attempt, reload from latest persisted payload must NOT resurrect queuedID.
        session.markQueuedComposerWriteAttempted(id: queuedID)
        let reloaded = vm.session(for: UUID())
        if let recovered = savedPayloads.last?.pendingComposerQueueRecovery {
            reloaded.adoptPersistedComposerQueueRecovery(recovered)
        }
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: reloaded, scope: scope)
        XCTAssertEqual(scope.drafts.text(for: reloaded.tabID), "")

        // 5. Workflow-only persisted recovery restores selectedWorkflow cleanly even with empty draft text,
        //    and clearing that workflow discharges persisted recovery.
        let workflowOnlySession = vm.session(for: UUID())
        let reviewWorkflow = AgentWorkflow.review.definition
        let workflowRecovery = AgentPersistedQueuedComposerTurn(
            id: UUID(),
            rawDraftText: "",
            taggedFileAttachments: [],
            workflowID: reviewWorkflow.id
        )
        workflowOnlySession.adoptPersistedComposerQueueRecovery([workflowRecovery])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: workflowOnlySession, scope: scope)
        XCTAssertEqual(workflowOnlySession.selectedWorkflow, reviewWorkflow)
        XCTAssertEqual(workflowOnlySession.unattemptedPersistedComposerQueueRecovery, [workflowRecovery])
        vm.test_setCurrentTabIDOverride(workflowOnlySession.tabID)
        vm.selectWorkflow(nil, tabID: workflowOnlySession.tabID)
        vm.test_setCurrentTabIDOverride(tabID)
        XCTAssertTrue(workflowOnlySession.unattemptedPersistedComposerQueueRecovery.isEmpty)

        // 6. Slash-skill display workflow vs explicitly selected workflow separation.
        let slashBubble = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "/explain",
            iconName: "sparkles",
            template: ""
        )
        let slashTurn = makeDeferredTurn(
            "/explain architecture",
            selectedWorkflow: nil,
            bubbleWorkflow: slashBubble
        )
        let slashInstruction = AgentRunPendingInstruction(deferredTurn: slashTurn, stopFence: AgentRunStartStopFence(session: session))
        XCTAssertNil(slashTurn.persistedRecoveryRepresentation(id: slashInstruction.id).workflowID, "Display-only slash pill must not persist as selected workflowID")
        session.pendingInstructions = [slashInstruction]
        session.selectedWorkflow = nil
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tabID, id: slashInstruction.id))
        XCTAssertNil(session.selectedWorkflow, "Cancelling a typed slash invocation must not populate selectedWorkflow")

        // 7. Original substantive-text rule: attachment-only synthetic label never registers as localComposerCandidate.
        let attachmentOnlyItem = AgentChatItem.user(
            "Sent 1 attachment",
            attachments: [.init(source: .localFile(path: "/tmp/img.png"))],
            sequenceIndex: session.nextSequenceIndex
        )
        let attachmentAccepted = scope.queuedComposer.acceptTurn(
            session: session,
            mode: .ordinarySubmission(
                userItem: attachmentOnlyItem,
                rawDraftText: "",
                hasSubstantiveUserText: false,
                isLocalComposerInput: true,
                managedTurn: nil,
                codexAttemptID: nil,
                composerOrigin: .localComposer,
                restorationSelectedWorkflow: nil,
                canonicalPublication: nil,
                canonicalHost: nil,
                routerAudit: nil,
                autoEffortAudit: nil,
                repromptAudit: nil,
                cancelsPendingWake: false
            )
        )
        XCTAssertNil(attachmentAccepted.localComposerCandidate, "Attachment-only synthetic bubble labels must not qualify as localComposerCandidate")
    }

    /// Area 4: ACP Stop during attempted scheduledACPFollowUp does NOT resurrect attempted head;
    ///         refused ACP scheduled head settles remaining local FIFO siblings; Stop preserves steering/queued relative order.
    func testACPStopDuringAttemptedScheduledFollowUpAndRefusedHeadSettlingFIFOSiblings() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .openCode
        session.runState = .running

        // (a) Stop during an attempted scheduledACPFollowUp dispatch must NOT resurrect attempted head A,
        //     but MUST restore unattempted sibling B.
        let fence = AgentRunStartStopFence(session: session)
        let headA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Attempted ACP Head A"), stopFence: fence)
        let siblingB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Unattempted ACP Sibling B"), stopFence: fence)
        var promptEntered = false
        var releasePrompt: CheckedContinuation<Void, Never>?

        let inFlightACPLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            await scope.queuedComposer.runDeferredLaunch(
                session: original,
                instruction: instruction,
                turn: turn,
                outcome: outcome,
                start: { _ in
                    outcome.dispatchObservation?.beginAttempt()
                    promptEntered = true
                    await withCheckedContinuation { continuation in
                        releasePrompt = continuation
                    }
                    outcome.recordStartFailure(message: "cancelled while prompt in flight")
                    return nil
                }
            )
        }
        scope.continuation.scheduleTypedACPFollowUp(session: session, instruction: headA, capturedStopFence: fence, launch: inFlightACPLaunch)
        scope.continuation.scheduleTypedACPFollowUp(session: session, instruction: siblingB, capturedStopFence: fence, launch: inFlightACPLaunch)
        try await AsyncTestWait.waitUntil("ACP launch entered physical prompt", timeout: 5) { promptEntered }

        // While headA is in flight (writeAttempted == true), recovery MUST NOT reintroduce headA from scheduledACPFollowUp!
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery.map(\.id), [siblingB.id])

        // Trigger Stop while prompt is in flight.
        vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        XCTAssertEqual(scope.drafts.text(for: tabID), "Unattempted ACP Sibling B", "Stop must restore unattempted sibling B and NEVER resurrect attempted head A")

        releasePrompt?.resume()
        await scope.continuation.drainPendingStarts(for: session)
        XCTAssertEqual(scope.drafts.text(for: tabID), "Unattempted ACP Sibling B", "Post-Stop prompt failure must never resurrect attempted head A")

        // (b) Refused ACP scheduled head restores both itself and stranded local FIFO sibling while preserving materialized MCP instruction.
        scope.drafts.write(tabID: tabID, text: "")
        session.runState = .completed
        let refusedFence = AgentRunStartStopFence(session: session)
        let headH = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("ACP Head H"), stopFence: refusedFence)
        let localSiblingS = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Pending Sibling S"), stopFence: refusedFence)
        let mcpManagedM = AgentRunPendingInstruction.providerOnly("MCP managed direction")
        session.pendingInstructions = [localSiblingS, mcpManagedM]

        let preWriteRefusalLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            await scope.queuedComposer.runDeferredLaunch(
                session: original,
                instruction: instruction,
                turn: turn,
                outcome: outcome,
                start: { _ in
                    outcome.dispatchObservation?.confirmNotAttempted()
                    outcome.recordStartFailure(message: "pre-write refusal")
                    return nil
                }
            )
        }
        scope.continuation.scheduleTypedACPFollowUp(session: session, instruction: headH, capturedStopFence: refusedFence, launch: preWriteRefusalLaunch)
        await scope.continuation.drainPendingStarts(for: session)

        XCTAssertEqual(scope.drafts.text(for: tabID), "ACP Head H\nPending Sibling S")
        XCTAssertEqual(session.pendingInstructions.map(\.id), [mcpManagedM.id], "Materialized MCP instruction must remain untouched")

        // (c) Stop preserves prior relative restoration order: queued follow-ups prepended above steering drafts.
        scope.drafts.write(tabID: tabID, text: "Existing")
        session.pendingInstructions = [AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Queued FollowUp"), stopFence: AgentRunStartStopFence(session: session))]
        session.pendingACPSteeringInstructions = [
            .init(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil,
                providerText: "ACP Steer",
                attachments: [], taggedFileAttachments: [], draftText: "ACP Steer",
                optimisticUserItemID: nil, createdAt: Date()
            )
        ]
        vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        XCTAssertEqual(scope.drafts.text(for: tabID), "Queued FollowUp\nACP Steer\nExisting")
    }

    func testPromotedCodexSteerFallbackKeepsDeferredRecoveryUntilPhysicalStart() async throws {
        let controller = RecordingCodexQueueController()
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(codexController: controller)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .codexExec
        session.runState = .running
        _ = try await controller.startOrResume(existing: nil, baseInstructions: "test")
        session.codexController = controller
        session.codexControllerPermissionProfile = session.permissionProfile
        session.codexControllerTaskLabelKind = session.mcpControlContext?.taskLabelKind
        session.codexControllerWorkspacePaths = .uniform(root.path)
        session.codexControllerFeatureState = .init(
            computerUseEnabled: false, goalSupportEnabled: CodexGoalSupport.isEnabled,
            reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled, memoriesEnabled: CodexMemories.isEnabled
        )
        session.codexConversationID = "thread-recording"
        let runID = UUID()
        session.installRunID(runID)
        let ownership = session.beginRunAttempt(source: "promoted-codex-fallback")
        session.codexAuthoritativeActiveTurn = .init(
            threadID: "thread-recording", turnID: "turn-1", turnKind: .user,
            controllerInstanceID: ObjectIdentifier(controller), controllerGeneration: session.codexControllerGeneration,
            runID: runID, runAttemptID: ownership.attemptID
        )
        controller.failSteerTurnError = CodexTurnSteerError.noActiveTurn(
            .init(method: "turn/steer", code: nil, message: "no active turn", data: nil)
        )
        let releaseSnapshot = AgentSessionLinkStopSignal<Void>()
        var snapshotEntered = false
        controller.beforeReadThreadSnapshot = { [weak controller] in
            guard controller?.steerAttempts == 1 else { return }
            snapshotEntered = true
            await releaseSnapshot.value()
        }
        defer { controller.beforeReadThreadSnapshot = nil
            releaseSnapshot.finish(())
        }
        let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
        let workspace = WorkspaceModel(id: workspaceID, name: "Promoted Codex", repoPaths: [root.path])
        var saved: [AgentSession] = []
        scope.persistence.composition = .init(
            workspace: { workspace }, workspaceWithID: { $0 == workspaceID ? workspace : nil },
            displayName: { _ in "Promoted Codex" }, isSuppressed: { false }, bypassesSuppression: { true },
            isPreparedSavedHost: { true }, saveAdmission: { _ in nil }, creationIsCurrent: { _ in true },
            admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
        )
        scope.persistence.saver = { payload, _, _ in
            saved.append(payload)
            return root.appendingPathComponent("\(payload.id)-\(saved.count).json")
        }
        vm.storeDraftText(for: tabID, "Promoted input")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let entry = try XCTUnwrap(session.codexFallbackQueue.first)
        await scope.persistence.flushSave(for: tabID)
        XCTAssertTrue(session.persistedComposerQueueRecoveryIDsOnDisk.contains(entry.id))
        XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: entry.id), .submitted)
        try await AsyncTestWait.waitUntil("promoted Codex fallback", timeout: 5) {
            controller.steerAttempts == 1 && session.codexFallbackQueue.first?.id == entry.id
                && session.continuationOwnedQueuedTurns.isEmpty && snapshotEntered
        }
        XCTAssertEqual(session.codexFallbackQueue.first?.deferredComposerTurn, entry.deferredComposerTurn)
        XCTAssertFalse(session.items.contains { $0.kind == .user })
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
        await scope.persistence.flushSave(for: tabID)
        XCTAssertEqual(saved.last?.pendingComposerQueueRecovery?.map(\.id), [entry.id])
        let persistedTranscript = try XCTUnwrap(saved.last?.transcript)
        XCTAssertFalse(AgentTranscriptIO.workingSourceItems(from: persistedTranscript).contains { $0.kind == .user })
        controller.beforeStartTurn = {
            XCTAssertFalse(session.persistedComposerQueueRecoveryIDsOnDisk.contains(entry.id))
            XCTAssertFalse(saved.last?.pendingComposerQueueRecovery?.contains { $0.id == entry.id } == true)
        }
        defer { controller.beforeStartTurn = nil }
        releaseSnapshot.finish(())
        try await AsyncTestWait.waitUntil("fallback physically started", timeout: 5) {
            controller.startedTurns.count == 1
        }
        XCTAssertEqual(controller.startedTurns.count, 1)
        XCTAssertEqual(session.items.count(where: { $0.kind == .user }), 1)
        XCTAssertTrue(session.isQueuedComposerWriteAttempted(id: entry.id))
    }

    /// Area 5: Production-composed (non-test-override!) Codex deferred augmentation + physical dispatch + hook-gate admission.
    func testProductionComposedCodexDeferredAugmentationPhysicalDispatchAndHookGateAdmission() async throws {
        let controller = RecordingCodexQueueController()
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(
            files: ["Sources/Feature.swift": "let codexFeatureMarker = 99\n"],
            codexController: controller
        )
        defer { try? FileManager.default.removeItem(at: root) }

        // Verify the REAL production WindowState / AgentModeViewModel(windowID:...) composition wires BOTH callbacks.
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let prodWindow = WindowState(automaticProviderModelDiscoveryEnabled: false)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        let prodVM = prodWindow.agentModeViewModel
        XCTAssertNotNil(prodVM.codexCoordinator.augmentDeferredCodexProviderText, "Production init must wire Codex deferred augmentation")
        XCTAssertNotNil(prodVM.runtimeSessionStore.queuedComposer.autoSelectTaggedFiles, "Production init must wire tagged-file auto-selection")
        prodWindow.beginClose()
        await prodWindow.tearDown()

        // Verify production composition wired BOTH callbacks (no test-only override!).
        XCTAssertNotNil(vm.codexCoordinator.augmentDeferredCodexProviderText)
        XCTAssertNotNil(vm.runtimeSessionStore.queuedComposer.autoSelectTaggedFiles)

        session.selectedAgent = .codexExec
        session.runState = .running
        let runID = UUID()
        let ownership = session.beginRunAttempt(source: "codex-prod-test")
        session.codexController = controller
        session.codexConversationID = "thread-recording"
        session.installRunID(runID)

        // (a) Hook-gate admission without initial blocking turn (`blockingTurn == nil && codexHookGateDispatchOwnerToken != nil`).
        let hookToken = UUID()
        session.codexHookGateDispatchOwnerToken = hookToken
        XCTAssertTrue(vm.codexCoordinator.canAcceptUserQueuedTurn(session: session))
        let featureTag = makeTaggedFile("Sources/Feature.swift")
        session.pendingTaggedFileAttachments = [featureTag]
        vm.storeDraftText(for: tabID, "Use @Sources/Feature.swift")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let queuedID = try XCTUnwrap(session.codexFallbackQueue.first?.id)
        XCTAssertNil(session.codexFallbackQueue.first?.blockingTurn)
        session.codexHookGateDispatchOwnerToken = nil

        // (b) Physical dispatch runs REAL production augmentation and delivers expanded file contents to Codex controller.
        let dispatched = await vm.codexCoordinator.test_dispatchCodexFallbackHead(
            session: session,
            expectedQueueID: queuedID,
            beginsSuccessorAttempt: false
        )
        XCTAssertTrue(dispatched)
        XCTAssertEqual(controller.startedTurns.count, 1)
        let firstTurn = try XCTUnwrap(controller.startedTurns.first)
        XCTAssertTrue(
            firstTurn.text.contains("let codexFeatureMarker = 99"),
            "Production-composed Codex deferred dispatch must inject tagged-file contents"
        )
        XCTAssertTrue(session.isQueuedComposerWriteAttempted(id: queuedID))
        XCTAssertEqual(session.items.last(where: { $0.kind == .user })?.taggedFileAttachments.map(\.relativePath), ["Sources/Feature.swift"])

        // (c) Missing augmentation callback fails explicitly before write with lossless draft restoration.
        session.codexFallbackDispatchInFlight = nil
        session.codexHookGateDispatchOwnerToken = UUID()
        vm.storeDraftText(for: tabID, "Must fail explicitly when augmentation missing")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let missingAugmentID = try XCTUnwrap(session.codexFallbackQueue.first?.id)
        session.codexHookGateDispatchOwnerToken = nil
        let savedAugment = vm.codexCoordinator.augmentDeferredCodexProviderText
        vm.codexCoordinator.augmentDeferredCodexProviderText = nil
        defer { vm.codexCoordinator.augmentDeferredCodexProviderText = savedAugment }

        _ = await vm.codexCoordinator.test_dispatchCodexFallbackHead(
            session: session,
            expectedQueueID: missingAugmentID,
            beginsSuccessorAttempt: false
        )
        XCTAssertEqual(controller.startedTurns.count, 1, "Missing augmentation must NOT physically dispatch incomplete input")
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Must fail explicitly when augmentation missing")
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        _ = ownership
    }

    /// Area 6: Terminal reservation allows requeued Claude successor on next terminal revision
    ///         and preserves materialized MCP managed follow-ups across terminal failure & retry exhaustion.
    func testTerminalReservationAllowsRequeuedClaudeSuccessorAndPreservesMaterializedMCPFollowUps() async {
        let (vm, scope, session) = makeScopeWithSession(agent: .claudeCode, runState: .running)
        defer { _ = vm }

        // (a) Returned Claude successor reinserted with original UUID is re-reserved & consumed on next terminal revision.
        let ownership1 = session.beginRunAttempt(source: "claude-turn-1")
        let claudeItem = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Requeued Claude follow-up"),
            stopFence: AgentRunStartStopFence(session: session)
        )
        session.pendingInstructions = [claudeItem]

        var startedIDs: [UUID] = []
        let hooks = makeTerminalHooks(
            scope: scope,
            publish: { _, _, _ in .accepted(successorEpoch: nil) },
            startFollowUp: { _, instruction in
                startedIDs.append(instruction.id)
            }
        )
        let barrier = AgentRunTerminalCommitBarrier()
        let rev1 = await barrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership1,
            expectedRunID: nil,
            terminalState: .completed,
            source: "claude-1",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        ))
        XCTAssertEqual(startedIDs, [claudeItem.id])
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        // Simulate Claude refusing start and reinserting the exact same instruction (same UUID) for the next turn.
        session.releaseContinuationOwnedQueuedTurn(id: claudeItem.id)
        session.pendingInstructions.insert(claudeItem, at: 0)
        session.runState = .running
        let ownership2 = session.beginRunAttempt(source: "claude-turn-2")
        let rev2 = await barrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership2,
            expectedRunID: nil,
            terminalState: .completed,
            source: "claude-2",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        ))
        XCTAssertNotEqual(rev1?.followUpSuccessorID, rev2?.followUpSuccessorID, "Each terminal commit must mint a distinct transferID")
        XCTAssertEqual(startedIDs, [claudeItem.id, claudeItem.id], "Requeued Claude successor must be consumed on subsequent terminal revision")
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        // (b) Materialized MCP managed follow-ups survive terminal .failed AND publication retry exhaustion untouched.
        let mcpManaged = AgentRunPendingInstruction.providerOnly("MCP managed instruction")
        let localDeferred = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Local queued draft"),
            stopFence: AgentRunStartStopFence(session: session)
        )
        session.pendingInstructions = [mcpManaged, localDeferred]
        session.runState = .running
        let failedOwnership = session.beginRunAttempt(source: "failed-turn")
        _ = await barrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: failedOwnership,
            expectedRunID: nil,
            terminalState: .failed,
            source: "failed",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        ))
        XCTAssertEqual(session.pendingInstructions.map(\.id), [mcpManaged.id], "Materialized MCP follow-up must survive terminal failure")
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "Local queued draft")

        // Now test retry exhaustion: localDeferred restores, mcpManaged survives untouched and delivers on duplicate commit acceptance.
        scope.drafts.write(tabID: session.tabID, text: "")
        let localDeferred2 = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Local queued 2"),
            stopFence: AgentRunStartStopFence(session: session)
        )
        session.pendingInstructions = [mcpManaged, localDeferred2]
        session.runState = .running
        let retryOwnership = session.beginRunAttempt(source: "retry-turn")
        var allowAccept = false
        var deliveredAfterRetry: [UUID] = []
        let retryHooks = makeTerminalHooks(
            scope: scope,
            publish: { _, _, _ in
                allowAccept ? .accepted(successorEpoch: nil) : .rejected(reason: "transient_busy")
            },
            startFollowUp: { _, instruction in
                deliveredAfterRetry.append(instruction.id)
            }
        )
        let retryBarrier = AgentRunTerminalCommitBarrier(
            maxFollowUpPublicationRetries: 1,
            initialFollowUpRetryDelayNanos: 1_000_000
        )
        let retryRequest = AgentRunTerminalCommitBarrier.Request(
            binding: retryHooks.bindTerminalSession(session),
            ownership: retryOwnership,
            expectedRunID: nil,
            terminalState: .completed,
            source: "retry",
            attachmentDisposition: .keepFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: true,
            notifyTurnComplete: false
        )
        _ = await retryBarrier.commit(retryRequest)
        for _ in 0 ..< 80 {
            if !session.mcpFollowUpRunPending, session.reservedPendingInstruction == nil { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(session.pendingInstructions.map(\.id), [mcpManaged.id], "Materialized MCP follow-up must survive publication retry exhaustion")
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "Local queued 2")

        // Later duplicate commit with publication accepted still delivers the untouched materialized MCP follow-up.
        allowAccept = true
        _ = await retryBarrier.commit(retryRequest)
        XCTAssertEqual(deliveredAfterRetry, [mcpManaged.id])
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    /// Area 7: Real wait_for_instruction deferred delivery + Queue admission mutual exclusion during active composer claim.
    func testRealWaitForNextUserInstructionAndQueueAdmissionMutualExclusionDuringComposerClaim() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(files: [
            "Sources/WaitNote.swift": "let waitMarker = 77\n"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running

        // (a) Mutual exclusion: active composer submit claim blocks Queue admission without clearing draft.
        vm.storeDraftText(for: tabID, "Draft held by claim")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Draft held by claim")
        guard case let .claimed(claim) = vm.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
            return XCTFail("Expected composer claim")
        }
        XCTAssertFalse(vm.canQueueComposerMessage(for: session), "Active composer claim must disallow Queue admission")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .notEligible)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Draft held by claim")
        vm.releaseComposerSubmitClaim(claim)
        XCTAssertTrue(vm.canQueueComposerMessage(for: session))

        // (b) Real wait_for_instruction deferred delivery through production path.
        let waitTag = makeTaggedFile("Sources/WaitNote.swift")
        session.pendingTaggedFileAttachments = [waitTag]
        vm.storeDraftText(for: tabID, "Check @Sources/WaitNote.swift")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let queuedID = try XCTUnwrap(session.pendingInstructions.first?.id)
        XCTAssertTrue(session.items.isEmpty, "Row must not materialize before wait_for_instruction delivery")

        let response = try await vm.waitForNextUserInstruction(tabID: tabID)
        XCTAssertFalse(response.timedOut)
        XCTAssertTrue(response.text?.contains("let waitMarker = 77") == true, "Real wait_for_instruction must deliver augmented deferred turn")
        XCTAssertTrue(session.isQueuedComposerWriteAttempted(id: queuedID))
        XCTAssertFalse(session.unattemptedPersistedComposerQueueRecovery.contains(where: { $0.id == queuedID }))
        XCTAssertEqual(session.items.last(where: { $0.kind == .user })?.taggedFileAttachments.map(\.relativePath), ["Sources/WaitNote.swift"])
    }

    /// Blocker 1: Proven zero-write refusal after `beginAttempt()` reconciles disposition back to `.queued`
    /// and recovers draft + tags, while genuinely uncertain post-write failure retains the row and never restores.
    func testProvenZeroWriteRefusalAfterBeginAttemptRecoversDraftWhileUncertainFailureDoesNot() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.runState = .completed

        // (a) Transport enters `beginAttempt()` and then proves zero writes via `confirmNotAttempted()`
        //     (matching Claude `cancelledBeforeWrite` and ACP `PromptTextBudgetExceeded`).
        let zeroWriteTag = makeTaggedFile("Sources/ZeroWrite.swift")
        let zeroWriteItem = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Zero-write turn", taggedFiles: [zeroWriteTag]),
            stopFence: AgentRunStartStopFence(session: session)
        )
        let zeroWriteLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            await scope.queuedComposer.runDeferredLaunch(
                session: original,
                instruction: instruction,
                turn: turn,
                outcome: outcome,
                start: { _ in
                    outcome.dispatchObservation?.beginAttempt()
                    XCTAssertTrue(original.isQueuedComposerWriteAttempted(id: instruction.id))
                    outcome.dispatchObservation?.confirmNotAttempted()
                    outcome.recordStartFailure(message: "cancelledBeforeWrite")
                    return nil
                }
            )
        }
        await scope.continuation.startFollowUp(session: session, instruction: zeroWriteItem, launch: zeroWriteLaunch)
        XCTAssertEqual(session.queuedComposerDisposition(for: zeroWriteItem.id), .queued)
        XCTAssertFalse(session.isQueuedComposerWriteAttempted(id: zeroWriteItem.id))
        XCTAssertTrue(session.items.isEmpty, "Proven zero-write refusal must roll back materialized .user row")
        XCTAssertEqual(scope.drafts.text(for: tabID), "Zero-write turn", "Proven zero-write refusal must recover draft")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/ZeroWrite.swift"])

        // (b) Uncertain post-write failure (`beginAttempt()` without `confirmNotAttempted()`) must NOT restore.
        _ = scope.drafts.loadSnapshot(tabID: tabID)
        scope.drafts.write(tabID: tabID, text: "")
        session.pendingTaggedFileAttachments.removeAll()
        let uncertainItem = AgentRunPendingInstruction(
            deferredTurn: makeDeferredTurn("Uncertain write turn"),
            stopFence: AgentRunStartStopFence(session: session)
        )
        let uncertainLaunch = AgentSessionRunContinuationRuntime.Launch { original, instruction, outcome in
            guard case let .deferredLocalComposer(turn) = instruction.payload else { return }
            await scope.queuedComposer.runDeferredLaunch(
                session: original,
                instruction: instruction,
                turn: turn,
                outcome: outcome,
                start: { _ in
                    outcome.dispatchObservation?.beginAttempt()
                    outcome.recordStartFailure(message: "transport dropped after write")
                    return nil
                }
            )
        }
        await scope.continuation.startFollowUp(session: session, instruction: uncertainItem, launch: uncertainLaunch)
        XCTAssertEqual(session.queuedComposerDisposition(for: uncertainItem.id), .attempted)
        XCTAssertEqual(session.items.map(\.text), ["Uncertain write turn"], "Uncertain post-write failure must retain row")
        XCTAssertEqual(scope.drafts.text(for: tabID), "", "Uncertain post-write failure must NEVER restore draft")
    }

    /// Blocker 2: Stop while a claimed Codex deferred head is suspended inside pre-write augmentation
    /// recovers the claimed head + remaining FIFO siblings exactly once without double restoration.
    func testCodexStopDuringPreWriteAugmentationRecoversClaimedHeadAndSiblingsOnce() async throws {
        let controller = RecordingCodexQueueController()
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(codexController: controller)
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .codexExec
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "codex-stop-mid-augment")
        session.codexController = controller
        session.codexConversationID = "thread-stop-augment"
        session.installRunID(UUID())

        session.codexHookGateDispatchOwnerToken = UUID()
        vm.storeDraftText(for: tabID, "Codex Head One")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        vm.storeDraftText(for: tabID, "Codex Sibling Two")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let headID = try XCTUnwrap(session.codexFallbackQueue.first?.id)
        session.codexHookGateDispatchOwnerToken = nil

        var augmentationEntered = false
        var releaseAugmentation: CheckedContinuation<String?, Never>?
        let originalAugment = vm.codexCoordinator.augmentDeferredCodexProviderText
        vm.codexCoordinator.augmentDeferredCodexProviderText = { _, _, _ in
            augmentationEntered = true
            return await withCheckedContinuation { continuation in
                releaseAugmentation = continuation
            }
        }
        defer { vm.codexCoordinator.augmentDeferredCodexProviderText = originalAugment }

        let dispatchTask = Task { @MainActor in
            await vm.codexCoordinator.test_dispatchCodexFallbackHead(
                session: session,
                expectedQueueID: headID,
                beginsSuccessorAttempt: false
            )
        }
        try await AsyncTestWait.waitUntil("Codex deferred head entered augmentation", timeout: 5) { augmentationEntered }
        XCTAssertEqual(session.codexFallbackDispatchInFlight?.id, headID)
        XCTAssertEqual(session.codexFallbackDispatchInFlight?.writeAttempted, false)

        // Trigger real Codex cancellation/Stop while head is claimed and suspended in augmentation.
        vm.codexCoordinator.drainCodexTerminalBuffersForCancellation(session)
        XCTAssertNil(session.codexFallbackDispatchInFlight)
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Codex Head One\nCodex Sibling Two", "Stop must recover BOTH the unattempted claimed head and queued siblings in FIFO order")
        XCTAssertEqual(session.queuedComposerDisposition(for: headID), .queued)

        // Release suspended augmentation; producer must exit without double-restoring or dispatching.
        releaseAugmentation?.resume(returning: "Codex Head One")
        _ = await dispatchTask.value
        XCTAssertEqual(controller.startedTurns.count, 0)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Codex Head One\nCodex Sibling Two", "Suspended producer resume must never double-restore claimed head")
        _ = ownership
    }

    /// Blocker 3: Durable pre-write retirement succeeds on an already-clean saved session AND
    /// when an intervening in-flight save commits the recovery ID and clears `isDirty`.
    func testDurableRetirementSucceedsOnAlreadyCleanSavedSessionAndWithInterveningInFlightSave() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.runState = .running

        var savedPayloads: [AgentSession] = []
        let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
        let fakeWorkspace = WorkspaceModel(id: workspaceID, name: "CleanSaveWS", repoPaths: [root.path])
        scope.persistence.composition = .init(
            workspace: { fakeWorkspace },
            workspaceWithID: { $0 == workspaceID ? fakeWorkspace : nil },
            displayName: { _ in "Clean Save Session" },
            isSuppressed: { false },
            bypassesSuppression: { true },
            isPreparedSavedHost: { true },
            saveAdmission: { _ in nil },
            creationIsCurrent: { _ in true },
            admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
        )
        scope.persistence.saver = { agentSession, _, _ in
            savedPayloads.append(agentSession)
            return root.appendingPathComponent("\(agentSession.id.uuidString).json")
        }

        // (a) Clean already-saved session (`isDirty == false`, `queuedID` persisted on disk).
        vm.storeDraftText(for: tabID, "Clean saved queued turn")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let queuedID = try XCTUnwrap(session.pendingInstructions.first?.id)
        await scope.persistence.flushSave(for: tabID)
        XCTAssertFalse(session.isDirty, "Precondition: session must be clean after committed save")
        XCTAssertTrue(session.persistedComposerQueueRecoveryIDsOnDisk.contains(queuedID))

        let retiredClean = await scope.queuedComposer.retireQueuedComposerRecoveryBeforeWrite(id: queuedID, session: session)
        XCTAssertTrue(retiredClean, "Durable retirement must succeed on an already-clean saved session")
        XCTAssertFalse(session.persistedComposerQueueRecoveryIDsOnDisk.contains(queuedID))
        XCTAssertNil(savedPayloads.last?.pendingComposerQueueRecovery)

        // (b) Intervening in-flight save that commits a second queued ID and clears `isDirty` while retirement waits.
        vm.storeDraftText(for: tabID, "Intervening save queued turn")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let queuedID2 = try XCTUnwrap(session.pendingInstructions.last?.id)
        var saveEntered = false
        var releaseFirstSave: CheckedContinuation<Void, Never>?
        var saveCount = 0
        scope.persistence.saver = { agentSession, _, _ in
            saveCount += 1
            if saveCount == 1 {
                saveEntered = true
                await withCheckedContinuation { continuation in
                    releaseFirstSave = continuation
                }
            }
            savedPayloads.append(agentSession)
            return root.appendingPathComponent("\(agentSession.id.uuidString)-\(saveCount).json")
        }

        let inFlightSaveTask = Task { @MainActor in
            await scope.persistence.flushSave(for: tabID)
        }
        try await AsyncTestWait.waitUntil("first in-flight save entered", timeout: 5) { saveEntered }

        let retireTask = Task { @MainActor in
            await scope.queuedComposer.retireQueuedComposerRecoveryBeforeWrite(id: queuedID2, session: session)
        }
        await Task.yield()
        releaseFirstSave?.resume()
        await inFlightSaveTask.value
        let retiredAfterInFlight = await retireTask.value

        XCTAssertTrue(retiredAfterInFlight, "Retirement must force a follow-up dirty save after an intervening in-flight save commits the ID")
        XCTAssertFalse(session.persistedComposerQueueRecoveryIDsOnDisk.contains(queuedID2))
        XCTAssertFalse(savedPayloads.last?.pendingComposerQueueRecovery?.contains(where: { $0.id == queuedID2 }) == true)
    }

    /// Canonical refusal must recover independently queued and typed identical text, even when
    /// concurrent transcript publication invalidates the ordinary optimistic rollback receipt.
    func testSendNowCanonicalSynchronousRefusalRestoresDraftExactlyOnceAndReleasesOwnership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CanonicalSendNow-\(UUID().uuidString)")
        let workspaceDirectory = root.appendingPathComponent("saved", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let vm = AgentModeViewModel(
            testWindowID: -791,
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            }
        )
        let domain = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "canonical-sendnow-\(UUID())",
            storageDirectory: root,
            workspaceStorageDirectory: root.appendingPathComponent("workspaces"),
            eventDirectory: root.appendingPathComponent("events"),
            temporaryDirectory: root.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await domain.start()
        addTeardownBlock { _ = await domain.shutdown() }
        let workspace = WorkspaceModel(name: "Canonical SendNow", repoPaths: [root.path], customStoragePath: workspaceDirectory)
        let documentURL = workspaceDirectory.appendingPathComponent("workspace.json")
        let authority = DomainWorkspaceAuthorityClient(store: domain.workspaceStore, windowID: vm.runtimeHost.routeID)
        _ = try await authority.create(workspace, fileURL: documentURL)
        let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false
        )
        let settingsLease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: apiSettings))
        defer { settingsLease.release() }
        let activations = AgentWorkspaceSessionIndexStore()
        activations.receiveWorkspaceSwitchNotification(workspace)
        vm.runtimeSessionStore.attachments.configuration = nil
        try await vm.runtimeHost.installWorkspaceActivation(
            .init(
                windowID: vm.runtimeHost.routeID,
                authority: authority,
                activations: activations,
                resources: .init(files: files, contexts: domain.contextStore),
                settings: settingsLease
            ),
            attachmentWorkspaceDirectory: workspaceDirectory,
            suppressesAttachmentPersistence: true
        )

        let tabID = UUID()
        let session = vm.session(for: tabID)
        vm.test_setCurrentTabIDOverride(tabID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: UUID(), workspaceID: workspace.id))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.selectedAgent = .claudeCode
        session.runState = .running

        for appendConcurrentOutput in [false, true] {
            _ = vm.draftRuntime.loadSnapshot(tabID: tabID)
            session.runState = .running
            vm.storeDraftText(for: tabID, "A")
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
            let promotedID = try XCTUnwrap(session.pendingInstructions.first?.id)
            vm.storeDraftText(for: tabID, "A")
            session.runState = .completed

            let previousObserver = session.onSourceItemsChanged
            var revokedOnce = false
            var concurrentOutputID: UUID?
            session.onSourceItemsChanged = { targetSession, mutation in
                previousObserver?(targetSession, mutation)
                if !revokedOnce {
                    revokedOnce = true
                    targetSession.activeComposerSubmitAttempt = nil
                    if appendConcurrentOutput {
                        let output = AgentChatItem.assistant("Concurrent output", sequenceIndex: targetSession.nextSequenceIndex)
                        concurrentOutputID = output.id
                        targetSession.appendItem(output)
                    }
                }
            }
            let result = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: promotedID)
            session.onSourceItemsChanged = previousObserver
            guard case .blocked = result else {
                return XCTFail("Expected synchronous canonical refusal on revoked publication claim, got \(result)")
            }
            XCTAssertTrue(revokedOnce)
            XCTAssertFalse(session.isComposerSubmissionInFlight)
            XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
            XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
            XCTAssertEqual(session.queuedComposerDisposition(for: promotedID), .queued)
            XCTAssertEqual(session.items.map(\.id), concurrentOutputID.map { [$0] } ?? [])
            XCTAssertTrue(session.automationTurnAudit.isEmpty)
            let snapshot = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: session, isActiveOwnedForSave: true, perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "canonical-refusal"
            )
            XCTAssertFalse(AgentTranscriptIO.workingSourceItems(from: snapshot.snapshot.transcript).contains { $0.kind == .user })
            XCTAssertEqual(vm.draftRuntime.text(for: tabID), "A\nA", "Both independent inputs must survive exactly once")
        }
    }

    func testCodexPromotedWaitingInstructionRefusalRestoresVisibleComposer() async throws {
        let controller = RecordingCodexQueueController()
        let (root, vm, tabID, session) = try await makeWorkspaceFixture(codexController: controller)
        defer { try? FileManager.default.removeItem(at: root) }
        session.selectedAgent = .codexExec
        session.runState = .running
        session.installRunID(UUID())
        session.beginRunAttempt(source: "codex-wait-refusal")
        session.codexController = controller
        session.codexConversationID = "thread-wait-refusal"
        session.codexHookGateDispatchOwnerToken = UUID()
        let workflow = AgentWorkflow.review.definition
        vm.selectWorkflow(workflow, tabID: tabID)
        vm.storeDraftText(for: tabID, "Queued waiting input")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let id = try XCTUnwrap(session.codexFallbackQueue.first?.id)
        let command = try XCTUnwrap(vm.linkExecutionRuntime.instructionCommand(for: session))
        let wait = Task { @MainActor in
            try await vm.linkExecutionRuntime.waitForInstruction(command: command, waitID: UUID(), prompt: nil, timeoutSeconds: nil)
        }
        defer { AgentSessionInteractionRuntime.cancelPendingInstruction(for: session) }
        try await AsyncTestWait.waitUntil("Codex waiting instruction installed") { session.runState == .waitingForUser }
        let ticket = session.codexDispatchSerialGate.issueTicket()
        let acquired = await session.codexDispatchSerialGate.awaitTurn(ticket)
        defer { session.codexDispatchSerialGate.finish(ticket) }
        XCTAssertTrue(acquired)
        vm.storeDraftText(for: tabID, "Newer draft")
        XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id), .submitted)
        let rowID = try XCTUnwrap(session.pendingPreDispatchMaterializedUserItemIDs[id])
        try vm.linkExecutionRuntime.replacePriorInstructionWait(command: command)
        _ = await wait.result
        session.runState = .running
        session.codexDispatchSerialGate.finish(ticket)
        try await AsyncTestWait.waitUntil("refused promotion settled") { session.continuationOwnedQueuedTurns.isEmpty }
        XCTAssertTrue(session.pendingInstructions.isEmpty, "Codex cannot display or drain this queue")
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Queued waiting input\nNewer draft")
        XCTAssertEqual(session.selectedWorkflow, workflow)
        XCTAssertFalse(session.items.contains { $0.id == rowID })
        XCTAssertTrue(session.pendingPreDispatchMaterializedUserItemIDs.isEmpty)
    }

    /// Blocker 5: Refused `wait_for_instruction` delivery AFTER durable retirement succeeds
    /// cancels `.retiringBeforeWrite` disposition so the requeued entry reappears on the next save.
    func testWaitForInstructionPostRetirementRefusalCancelsRetirementAndRestoresRecoveryPayload() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running

        var savedPayloads: [AgentSession] = []
        let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
        let fakeWorkspace = WorkspaceModel(id: workspaceID, name: "WaitRefusalWS", repoPaths: [root.path])
        scope.persistence.composition = .init(
            workspace: { fakeWorkspace },
            workspaceWithID: { $0 == workspaceID ? fakeWorkspace : nil },
            displayName: { _ in "Wait Refusal Session" },
            isSuppressed: { false },
            bypassesSuppression: { true },
            isPreparedSavedHost: { true },
            saveAdmission: { _ in nil },
            creationIsCurrent: { _ in true },
            admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
        )
        var invalidateOnSecondSave = false
        scope.persistence.saver = { agentSession, _, _ in
            savedPayloads.append(agentSession)
            if invalidateOnSecondSave {
                // Advance bindingTransitionGeneration right after retirement commits so
                // `waitForNextUserInstruction` aborts its post-retirement currentness guard
                // while `inputFence.permitsStart` remains true (requeue path).
                _ = session.beginPersistentBindingTransition()
            }
            return root.appendingPathComponent("\(agentSession.id.uuidString)-\(savedPayloads.count).json")
        }

        vm.storeDraftText(for: tabID, "Wait refusal queued turn")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        let queuedID = try XCTUnwrap(session.pendingInstructions.first?.id)
        await scope.persistence.flushSave(for: tabID)
        XCTAssertTrue(session.persistedComposerQueueRecoveryIDsOnDisk.contains(queuedID))

        invalidateOnSecondSave = true
        do {
            _ = try await vm.waitForNextUserInstruction(tabID: tabID)
            XCTFail("Expected waitForNextUserInstruction to throw after post-retirement binding transition")
        } catch {
            // Expected cancellation/refusal.
        }
        invalidateOnSecondSave = false
        // Re-authoritative restoration for the bumped transition generation so the follow-up flush can persist.
        session.installPersistentSessionBinding(session.persistentSessionBindingIdentity)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)

        XCTAssertEqual(session.queuedComposerDisposition(for: queuedID), .queued, "Post-retirement refusal must revert disposition back to .queued")
        XCTAssertEqual(session.pendingInstructions.map(\.id), [queuedID], "Refused instruction must be reinserted")
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery.map(\.id), [queuedID], "Requeued entry must reappear in recovery payload")
        await scope.persistence.flushSave(for: tabID)
        XCTAssertEqual(savedPayloads.last?.pendingComposerQueueRecovery?.map(\.id), [queuedID], "Next disk save must persist the requeued recovery record again")
    }

    /// Blocker 7 + Unresolved 2: Requeueing recovered tagged-file-only or workflow-only input consumes
    /// the original recovery record; same-session second hydration is idempotent; in-place session
    /// rebind isolates prior recovery/disposition state.
    func testRequeueingRecoveredTagOrWorkflowConsumesRecoveryAndInPlaceRebindIsolates() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.runState = .running

        // (a) Tagged-file-only recovered turn requeued consumes original recovery ID (no duplicate).
        let tag = makeTaggedFile("Sources/RecoveredOnly.swift")
        let tagRecovery = AgentPersistedQueuedComposerTurn(
            id: UUID(),
            rawDraftText: "",
            taggedFileAttachments: [tag],
            workflowID: nil
        )
        session.adoptPersistedComposerQueueRecovery([tagRecovery])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["Sources/RecoveredOnly.swift"])
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        XCTAssertTrue(session.persistedQueuedComposerRecovery.isEmpty, "Requeueing recovered tagged-file-only input must consume prior recovery record")
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery.count, 1)
        XCTAssertNotEqual(session.unattemptedPersistedComposerQueueRecovery.first?.id, tagRecovery.id)

        // (b) Workflow-only recovered turn requeued consumes original recovery ID (no duplicate).
        session.pendingInstructions.removeAll()
        let reviewWorkflow = AgentWorkflow.review.definition
        let workflowRecovery = AgentPersistedQueuedComposerTurn(
            id: UUID(),
            rawDraftText: "",
            taggedFileAttachments: [],
            workflowID: reviewWorkflow.id
        )
        session.adoptPersistedComposerQueueRecovery([workflowRecovery])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        XCTAssertEqual(session.selectedWorkflow, reviewWorkflow)
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        XCTAssertTrue(session.persistedQueuedComposerRecovery.isEmpty, "Requeueing recovered workflow-only input must consume prior recovery record")
        XCTAssertEqual(session.unattemptedPersistedComposerQueueRecovery.count, 1)
        XCTAssertNotEqual(session.unattemptedPersistedComposerQueueRecovery.first?.id, workflowRecovery.id)

        // (c) Same-session second hydration is idempotent (never duplicates already-restored draft).
        session.pendingInstructions.removeAll()
        let repeatRecovery = AgentPersistedQueuedComposerTurn(
            id: UUID(),
            rawDraftText: "Idempotent recovered text",
            taggedFileAttachments: [],
            workflowID: nil
        )
        session.adoptPersistedComposerQueueRecovery([repeatRecovery])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Idempotent recovered text")
        session.adoptPersistedComposerQueueRecovery([repeatRecovery])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: session, scope: scope)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Idempotent recovered text", "Second hydration of the same session must not duplicate the draft")

        // (d) In-place persistent-session rebind clears prior recovery & disposition state cleanly.
        let attemptedPriorID = UUID()
        session.markQueuedComposerWriteAttempted(id: attemptedPriorID)
        let priorOwnerID = UUID()
        session.registerContinuationOwnedQueuedTurn(id: priorOwnerID, turn: makeDeferredTurn("Previous binding"))
        session.installPersistentSessionBinding(session.persistentSessionBindingIdentity)
        XCTAssertEqual(session.continuationOwnedQueuedTurns.map(\.id), [priorOwnerID])
        let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: UUID(), workspaceID: workspaceID))
        XCTAssertTrue(session.persistedQueuedComposerRecovery.isEmpty, "In-place session rebind must clear prior session recovery state")
        XCTAssertTrue(session.persistedComposerQueueRecoveryIDsOnDisk.isEmpty)
        XCTAssertTrue(session.continuationOwnedQueuedTurns.isEmpty)
        XCTAssertEqual(session.queuedComposerDisposition(for: attemptedPriorID), .queued, "In-place session rebind must clear prior session dispositions")
    }

    func testConflictingTextBearingWorkflowRecoveryPreservesIntentLiveAndAfterRestart() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let review = AgentWorkflow.review.definition
        let deepPlan = AgentWorkflow.deepPlan.definition
        session.selectedAgent = .claudeCode
        session.runState = .running
        vm.selectWorkflow(review, tabID: tabID)
        vm.storeDraftText(for: tabID, "Review queued change")
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        vm.selectWorkflow(deepPlan, tabID: tabID)
        vm.storeDraftText(for: tabID, "Newer draft")
        vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        let expected = "Run workflow: \(review.displayName)\nReview queued change\nNewer draft"
        XCTAssertEqual(session.selectedWorkflow, deepPlan)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), expected)

        let hydrated = vm.session(for: UUID())
        hydrated.selectedWorkflow = deepPlan
        vm.draftRuntime.write(tabID: hydrated.tabID, text: "Newer draft")
        hydrated.adoptPersistedComposerQueueRecovery([
            .init(id: UUID(), rawDraftText: "Review queued change", workflowID: review.id)
        ])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: hydrated, scope: vm.runtimeSessionStore)
        XCTAssertEqual(hydrated.selectedWorkflow, deepPlan)
        XCTAssertEqual(vm.draftRuntime.text(for: hydrated.tabID), expected)
    }

    /// Blocker 8 + Unresolved 3 + P3: Queueing two workflow-only requests and pressing Stop preserves
    /// both requests' intent; competing transfer mismatch cannot steal a reserved materialized instruction;
    /// deferred instruction equality distinguishes identical drafts by ID.
    func testTwoWorkflowOnlyQueuedRequestsPreservedOnStopAndCompetingTransferCannotStealReservedInstruction() async throws {
        let (root, vm, tabID, session) = try await makeWorkspaceFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = vm.runtimeSessionStore
        session.selectedAgent = .claudeCode
        session.runState = .running

        // (a) Queue workflow-only Review (A), then workflow-only Deep Plan (B), then Stop -> preserve BOTH.
        let workflowA = AgentWorkflow.review.definition
        let workflowB = AgentWorkflow.deepPlan.definition
        vm.selectWorkflow(workflowA, tabID: tabID)
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        vm.selectWorkflow(workflowB, tabID: tabID)
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID), .queued)
        XCTAssertEqual(session.pendingInstructions.count, 2)

        vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.selectedWorkflow, workflowB, "Latest matching workflow-only request restores into selectedWorkflow pill")
        XCTAssertEqual(
            vm.draftRuntime.text(for: tabID),
            AgentSessionQueuedComposerRuntime.workflowOnlyFallbackDraftLine(for: workflowA),
            "Earlier withdrawn workflow-only request must be preserved in draft rather than dropped"
        )

        let hydrated = vm.session(for: UUID())
        hydrated.adoptPersistedComposerQueueRecovery([
            .init(id: UUID(), rawDraftText: "", workflowID: workflowA.id),
            .init(id: UUID(), rawDraftText: "", workflowID: workflowB.id)
        ])
        AgentSessionHydrationRuntime.restoreAdoptedComposerQueueRecoveryIfNeeded(for: hydrated, scope: scope)
        XCTAssertEqual(hydrated.selectedWorkflow, session.selectedWorkflow)
        XCTAssertEqual(scope.drafts.text(for: hydrated.tabID), vm.draftRuntime.text(for: tabID))

        // (b) Competing transfer mismatch cannot steal a materialized instruction reserved by another active transfer.
        let mcpInstruction = AgentRunPendingInstruction.providerOnly("Reserved MCP direction")
        session.pendingInstructions = [mcpInstruction]
        let activeTransferID = UUID()
        let competingTransferID = UUID()
        session.reservedPendingInstruction = .init(transferID: activeTransferID, instructionID: mcpInstruction.id)
        let hooks = makeTerminalHooks(
            scope: scope,
            publish: { _, _, _ in .accepted(successorEpoch: nil) },
            startFollowUp: { _, _ in }
        )
        let binding = hooks.bindTerminalSession(session)
        let stolen = binding.takeReservedQueuedFollowUp(.init(
            transferID: competingTransferID,
            instructionID: mcpInstruction.id
        ))
        XCTAssertNil(stolen, "A competing transferID must NEVER steal a materialized instruction reserved by another active transfer")
        XCTAssertEqual(session.pendingInstructions.map(\.id), [mcpInstruction.id])
        let legitimate = binding.takeReservedQueuedFollowUp(.init(
            transferID: activeTransferID,
            instructionID: mcpInstruction.id
        ))
        XCTAssertEqual(legitimate?.id, mcpInstruction.id)
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        // (c) Deferred local-composer instruction equality compares unique ID (never conflating identical text).
        let identicalA = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Same draft"), stopFence: nil)
        let identicalB = AgentRunPendingInstruction(deferredTurn: makeDeferredTurn("Same draft"), stopFence: nil)
        XCTAssertNotEqual(identicalA, identicalB)
        XCTAssertEqual(identicalA, identicalA)
    }
}
