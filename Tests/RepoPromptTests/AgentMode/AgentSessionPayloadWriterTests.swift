import Foundation
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AgentSessionPayloadWriterTests: XCTestCase {
    func testComputerUseIntentRoundTripsAndUnknownValuesAreDropped() throws {
        struct LegacyReader: Decodable {
            enum LegacyIntent: String, Decodable {
                case codexPromptingOnly
                case helperPromptingOnly
            }

            let computerUseIntent: LegacyIntent?

            enum CodingKeys: String, CodingKey { case computerUseIntent }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                computerUseIntent = try? container.decodeIfPresent(LegacyIntent.self, forKey: .computerUseIntent)
            }
        }

        let payload = AgentSession(id: UUID(), workspaceID: UUID(), composeTabID: UUID(), name: "Computer Use")
        let legacy = try JSONEncoder().encode(payload)
        let legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        XCTAssertNil(legacyObject["computerUseIntent"])
        let known = ["codexPromptingOnly", "codexFullAccess", "helperPromptingOnly"]
        for value in ["codexPromptingOnly", "codexFullAccess", "helperPromptingOnly", "futureValue", NSNull(), true] as [Any] {
            var object = legacyObject
            object["computerUseIntent"] = value
            let input = try JSONSerialization.data(withJSONObject: object)
            let decoded = try JSONDecoder().decode(AgentSession.self, from: input)
            let encoded = try JSONEncoder().encode(decoded)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            let expected = (value as? String).flatMap { known.contains($0) ? $0 : nil }
            XCTAssertEqual(output["computerUseIntent"] as? String, expected)
            if (value as? String) == "codexFullAccess" {
                let olderBuild = try JSONDecoder().decode(LegacyReader.self, from: encoded)
                XCTAssertNil(olderBuild.computerUseIntent)
            }
        }
    }

    func testCanonicalDirectIntentRequiresOriginalSandboxClass() throws {
        let fixture = try Fixture()
        let settings = GlobalSettingsStore.shared
        let originalSettings = settings.scalarPreferences
        defer {
            fixture.cleanUp()
            CodexComputerUseWorkflow.setEnabledForTesting(nil)
            settings.scalarPreferences = originalSettings
        }
        settings.setComputerUseMasterEnabled(true, commit: false)
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        let session = fixture.session
        session.selectedAgent = .codexExec
        session.permissionProfile = .providerOverride(.codex(.autoReview))
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date(), rememberableIntent: .codexPromptingOnly)
        func intent() -> AgentSession.ComputerUseIntent? {
            var payload = fixture.payload
            AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: payload.name, payload: &payload)
            return payload.computerUseIntent
        }
        XCTAssertEqual(intent(), .codexPromptingOnly)
        session.permissionProfile = .providerOverride(.codex(.fullAccess))
        XCTAssertNil(intent(), "A sandbox change cannot turn prompting arming into Full Access intent")
        session.permissionProfile = .providerOverride(.codex(.autoReview))
        XCTAssertEqual(intent(), .codexPromptingOnly)

        session.restoredComputerUseScope = fixture.scope
        session.pendingCodexComputerUseActivation = .init(
            id: UUID(), createdAt: Date(), rememberableIntent: .codexPromptingOnly, restoredWriter: fixture.writer.identity,
            restoredPreferenceRevision: settings.computerUsePreferenceRevision
        )
        XCTAssertEqual(intent(), .codexPromptingOnly)
        session.permissionProfile = .providerOverride(.codex(.fullAccess))
        XCTAssertNil(intent())

        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date(), rememberableIntent: .codexFullAccess)
        XCTAssertEqual(intent(), .codexFullAccess)
        session.permissionProfile = .providerOverride(.codex(.autoReview))
        XCTAssertNil(intent(), "Full Access arming cannot persist as a live-restorable prompting intent")
        for intentClass in [AgentSession.ComputerUseIntent.codexPromptingOnly, .codexFullAccess] {
            session.permissionProfile = .providerOverride(.codex(intentClass == .codexFullAccess ? .fullAccess : .autoReview))
            session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date(), rememberableIntent: intentClass)
            XCTAssertEqual(intent(), intentClass)
            session.purpose = "restricted-child"
            XCTAssertNil(intent())
            session.purpose = nil
            session.isMCPOriginated = true
            XCTAssertNil(intent())
            session.isMCPOriginated = false
            settings.setComputerUseMasterEnabled(false, commit: false)
            XCTAssertNil(intent())
            settings.setComputerUseMasterEnabled(true, commit: false)
        }
    }

    func testRememberedComputerUseRestorationQualifiesTheNewWriterAndCurrentPolicy() async throws {
        enum Scenario: CaseIterable {
            case promptingCodex, fullAccessCodex, fullAccessIntentFullAccess, fullAccessIntentPrompting
            case fullAccessIntentRevisionDrift, fullAccessIntentWriterLost, fullAccessIntentCompetingWriter
            case helper, helperDisabled, masterDisabled, restrictedChild, providerChanged
            case helperDisabledThenReenabled, masterDisabledThenReenabled
        }
        let settings = GlobalSettingsStore.shared
        let original = settings.scalarPreferences
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer {
            CodexComputerUseWorkflow.setEnabledForTesting(nil)
            settings.scalarPreferences = original
        }
        let codex = CodexAgentModeCoordinator(
            windowID: 1, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { _, _, _, _, _, _, _, _, _ in fatalError("Restoring intent must not launch Codex") },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            shouldManageCodexTooling: false, computerUseRuntimeUnavailableMessage: { nil },
            computerUseHelperRuntimePreflight: { nil },
            computerUseCompanionReady: { true }, computerUseReservedEntryExists: { false }, codexHookApprovalSettings: settings
        )
        for scenario in Scenario.allCases {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            settings.updateAgentModeScalar(commit: false) {
                $0.computerUseMasterEnabled = scenario != .masterDisabled
                $0.computerUseSubagentEnabled = scenario != .helperDisabled
            }
            let session = fixture.session
            let usesHelper = [.helper, .helperDisabled, .helperDisabledThenReenabled, .masterDisabledThenReenabled].contains(scenario)
            let fullAccessIntent = [
                .fullAccessIntentFullAccess, .fullAccessIntentRevisionDrift, .fullAccessIntentWriterLost, .fullAccessIntentCompetingWriter
            ].contains(scenario)
            let isFullAccessSandbox = scenario == .fullAccessCodex || fullAccessIntent
            session.selectedAgent = usesHelper ? .claudeCode : .codexExec
            session.runState = .idle
            session.permissionProfile = .providerOverride(.codex(isFullAccessSandbox ? .fullAccess : .autoReview))
            if scenario == .restrictedChild { session.purpose = "restricted-child" }
            var saved = fixture.payload
            saved.agentKind = scenario == .providerChanged ? AgentProviderKind.claudeCode.rawValue : session.selectedAgent.rawValue
            saved.agentModel = session.selectedModelRaw
            if usesHelper || scenario == .providerChanged {
                saved.computerUseIntent = .helperPromptingOnly
            } else if fullAccessIntent || scenario == .fullAccessIntentPrompting {
                saved.computerUseIntent = .codexFullAccess
            } else {
                saved.computerUseIntent = .codexPromptingOnly
            }
            if usesHelper, scenario != .helperDisabled {
                let parent = try XCTUnwrap(session.computerUseParentIdentity)
                session.computerUseParentGrant = AppDomainRuntimeComposition.computerUseHelper.issueGrant(for: parent)
                AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: saved.name, payload: &saved)
                session.invalidateComputerUseParent()
            }
            var history = AgentTranscriptIO.importLegacyItems([.user("Earlier request"), .error("Earlier failure", sequenceIndex: 1)], terminalState: .failed)
            history.turns[0].retentionTier = .summary
            saved.transcript = AgentTranscriptCompactor.compact(history)
            let service = AgentSessionDataService()
            let url = try await service.saveAgentSession(saved, for: fixture.workspace)
            let loaded = try await service.loadAgentSession(from: url)
            XCTAssertEqual(loaded.transcript?.turns.first?.retentionTier, .summary)
            if scenario == .helperDisabledThenReenabled {
                settings.updateAgentModeScalar(commit: false) { $0.computerUseSubagentEnabled = false }
                settings.updateAgentModeScalar(commit: false) { $0.computerUseSubagentEnabled = true }
            } else if scenario == .masterDisabledThenReenabled {
                settings.setComputerUseMasterEnabled(false, commit: false)
                settings.setComputerUseMasterEnabled(true, commit: false)
            }
            if scenario == .helperDisabledThenReenabled || scenario == .masterDisabledThenReenabled {
                let encoded = try JSONEncoder().encode(settings.scalarPreferences)
                settings.scalarPreferences = try JSONDecoder().decode(GlobalScalarPreferences.self, from: encoded)
                XCTAssertNotEqual(loaded.computerUseHelperConsentID, settings.computerUseHelperConsentID)
            }
            let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
                session, in: fixture.scope, transition: session.persistentBindingTransitionToken()
            ))
            let preflight = await AgentSessionHydrationRuntime.preflightComputerUseRestore(for: loaded, workspace: fixture.workspace, codex: codex)
            XCTAssertTrue(attempt.isCurrent)
            AgentSessionHydrationRuntime.restoreComputerUse(from: loaded, preflight: preflight, attempt: attempt, workspace: fixture.workspace, codex: codex)
            XCTAssertEqual(session.isCodexComputerUseArmed, scenario == .promptingCodex, "\(scenario)")
            XCTAssertEqual(session.computerUseParentGrant != nil, scenario == .helper, "\(scenario)")
            XCTAssertNil(session.codexController)
            if scenario == .fullAccessCodex || scenario == .fullAccessIntentPrompting {
                XCTAssertNil(session.rememberedComputerUseIntent, "A persisted intent must not cross sandbox classes")
            }
            if scenario == .promptingCodex {
                XCTAssertEqual(session.pendingCodexComputerUseActivation?.restoredWriter, fixture.writer.identity)
                XCTAssertTrue(session.restoredDirectComputerUseIsCurrent)
                fixture.scope.beginRetirement()
                XCTAssertFalse(session.restoredDirectComputerUseIsCurrent, "A writer retained for final saves cannot admit desktop actions")
                XCTAssertEqual(session.rememberedComputerUseIntent, .codexPromptingOnly, "Fallback close must keep eligible intent for its final save")
                session.permissionProfile = .providerOverride(.codex(.fullAccess))
                XCTAssertNil(session.rememberedComputerUseIntent)
                XCTAssertFalse(session.restoredDirectComputerUseIsCurrent)
            }
            if fullAccessIntent {
                XCTAssertNil(session.pendingCodexComputerUseActivation, "Saved Full Access intent cannot confer live authority")
                XCTAssertNotEqual(session.codexControllerFeatureState?.computerUseEnabled, true)
                XCTAssertEqual(session.rememberedComputerUseIntent, .codexFullAccess)
                let admitted = await codex.test_computerUseForNextTurn(session: session)
                XCTAssertFalse(admitted, "Restoration must not enable Computer Use on a subsequent turn")
                switch scenario {
                case .fullAccessIntentRevisionDrift:
                    settings.setComputerUseMasterEnabled(false, commit: false)
                    settings.setComputerUseMasterEnabled(true, commit: false)
                    XCTAssertNil(session.rememberedComputerUseIntent)
                case .fullAccessIntentWriterLost:
                    fixture.scope.replaceSessions([:])
                    fixture.scope.replaceSessions([session.tabID: session])
                    XCTAssertFalse(fixture.writer.isCurrent)
                    XCTAssertNil(session.rememberedComputerUseIntent)
                case .fullAccessIntentCompetingWriter:
                    let otherScope = fixture.store.makeScope()
                    let otherSession = AgentTabSession(tabID: UUID())
                    otherSession.installPersistentSessionBinding(.init(tabID: otherSession.tabID, sessionID: saved.id, workspaceID: fixture.workspace.id))
                    otherScope.replaceSessions([otherSession.tabID: otherSession])
                    XCTAssertNil(session.rememberedComputerUseIntent, "Conflicting windows cannot persist the inert intent")
                    XCTAssertNil(otherSession.pendingCodexComputerUseActivation)
                    otherScope.replaceSessions([:])
                    XCTAssertEqual(session.rememberedComputerUseIntent, .codexFullAccess)
                default:
                    fixture.scope.beginRetirement()
                    XCTAssertEqual(session.rememberedComputerUseIntent, .codexFullAccess, "Fallback close must keep eligible Full Access intent for its final save")
                    session.permissionProfile = .providerOverride(.codex(.autoReview))
                    XCTAssertNil(session.rememberedComputerUseIntent)
                }
                XCTAssertNil(session.pendingCodexComputerUseActivation)
            }
            if scenario == .helper {
                let grant = try XCTUnwrap(session.computerUseParentGrant)
                let parent = try XCTUnwrap(session.computerUseParentIdentity)
                XCTAssertTrue(AppDomainRuntimeComposition.computerUseHelper.allows(grant, parent: parent))
                fixture.scope.beginRetirement()
                XCTAssertFalse(AppDomainRuntimeComposition.computerUseHelper.allows(grant, parent: parent))
                XCTAssertEqual(session.rememberedComputerUseIntent, .helperPromptingOnly)
                session.invalidateComputerUseParent()
                AgentSessionHydrationRuntime.restoreComputerUse(from: loaded, preflight: preflight, attempt: attempt, workspace: fixture.workspace, codex: codex)
                XCTAssertNil(session.computerUseParentGrant, "Readiness cannot replay a consumed intent")
            }
            session.saveDebounceTask?.cancel()
        }
    }

    func testRememberedComputerUseRestorePreflightRoutesDirectAndHelperChecksIndependently() async throws {
        let settings = GlobalSettingsStore.shared
        let original = settings.scalarPreferences
        defer { settings.scalarPreferences = original }
        settings.updateAgentModeScalar(commit: false) {
            $0.computerUseMasterEnabled = true
            $0.codexComputerUseEnabled = true
            $0.computerUseSubagentEnabled = true
            $0.computerUseHelperConsentID = UUID()
        }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let directMessages: [String?] = [nil, "direct runtime unavailable"]
        let helperMessages: [String?] = [nil, "helper runtime unavailable"]

        for intent in [AgentSession.ComputerUseIntent.codexPromptingOnly, .codexFullAccess, .helperPromptingOnly] {
            for directMessage in directMessages {
                for helperMessage in helperMessages {
                    var persisted = fixture.payload
                    persisted.computerUseIntent = intent
                    persisted.computerUseHelperConsentID = intent == .helperPromptingOnly ? settings.computerUseHelperConsentID : nil
                    var directCalls = 0
                    var helperCalls = 0
                    let codex = CodexAgentModeCoordinator(
                        windowID: 1,
                        runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
                        codexControllerFactory: { _, _, _, _, _, _, _, _, _ in
                            fatalError("Restore preflight must not launch Codex")
                        },
                        connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                        shouldManageCodexTooling: false,
                        computerUseRuntimeUnavailableMessage: { nil },
                        computerUseRuntimePreflight: {
                            directCalls += 1
                            return directMessage
                        },
                        computerUseHelperRuntimePreflight: {
                            helperCalls += 1
                            return helperMessage
                        },
                        computerUseCompanionReady: { true },
                        computerUseReservedEntryExists: { false },
                        codexHookApprovalSettings: settings
                    )

                    let preflight = await AgentSessionHydrationRuntime.preflightComputerUseRestore(
                        for: persisted,
                        workspace: fixture.workspace,
                        codex: codex
                    )

                    let isDirect = intent != .helperPromptingOnly
                    let expectedDirectCalls = isDirect ? 1 : 0
                    let expectedHelperCalls = intent == .helperPromptingOnly ? 1 : 0
                    let expectedPassed = isDirect ? directMessage == nil : helperMessage == nil
                    XCTAssertEqual(preflight?.passed, expectedPassed, "intent=\(intent), direct=\(String(describing: directMessage)), helper=\(String(describing: helperMessage))")
                    XCTAssertEqual(directCalls, expectedDirectCalls, "intent=\(intent) must use only its owning runtime preflight")
                    XCTAssertEqual(helperCalls, expectedHelperCalls, "intent=\(intent) must use only its owning runtime preflight")
                }
            }
        }
    }

    func testPayloadPersistsWithoutPresentationAndDoesNotInventAcknowledgment() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let service = AgentSessionDataService()
        var phases: [AgentSessionRequiredSavePhase] = []
        let outcome = try await fixture.write(observingPhase: { phases.append($0) }) { payload, workspace, count in
            try await service.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        guard case let .written(url) = outcome else { return XCTFail("Exact writer must persist") }
        let loaded = try await service.loadAgentSession(from: url)
        XCTAssertEqual(loaded.id, fixture.payload.id)
        XCTAssertEqual(loaded.workspaceID, fixture.workspace.id)
        XCTAssertEqual(loaded.composeTabID, fixture.session.tabID)
        XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned])
        XCTAssertTrue(fixture.session.isDirty, "Payload IO cannot acknowledge first-save or terminal settlement on behalf of their owners")
    }

    func testMismatchedPayloadAndStaleCapabilitiesNeverReachSaver() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var calls = 0
        let saver: AgentSessionPayloadWriter.Saver = { _, _, _ in
            calls += 1
            return fixture.root.appendingPathComponent("unexpected.json")
        }
        var wrong = fixture.payload
        wrong.workspaceID = UUID()
        let wrongID = AgentSession(id: UUID(), workspaceID: fixture.workspace.id, composeTabID: fixture.session.tabID, name: "Wrong ID")
        let wrongTab = AgentSession(id: fixture.payload.id, workspaceID: fixture.workspace.id, composeTabID: UUID(), name: "Wrong tab")
        for payload in [wrong, wrongID, wrongTab] {
            let misplaced = try await fixture.write(payload: payload, saver: saver)
            guard case .rejectedBeforeWrite = misplaced else { return XCTFail("Payload placement must be checked") }
        }
        fixture.session.installPersistentSessionBinding(.init(
            tabID: fixture.session.tabID, sessionID: fixture.payload.id, workspaceID: fixture.workspace.id
        ))
        let stale = try await fixture.write(saver: saver)
        guard case .rejectedBeforeWrite = stale else { return XCTFail("Same UUID does not revive an old capability") }
        XCTAssertEqual(calls, 0)
    }

    func testSuspendedWritePreservesEffectEvidenceAcrossOwnershipAndPlacementChanges() async throws {
        enum Change: CaseIterable { case rebind, mutation, storageMove, competingWriter }
        for change in Change.allCases {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            let service = AgentSessionDataService()
            let entered = expectation(description: "Payload committed before \(change)")
            var release: CheckedContinuation<Void, Never>?
            var storageCurrent = true
            var phases: [AgentSessionRequiredSavePhase] = []
            let task = Task { @MainActor in
                try await fixture.write(storageIsCurrent: { storageCurrent }, observingPhase: { phases.append($0) }) { payload, workspace, count in
                    let url = try await service.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                    await withCheckedContinuation { release = $0
                        entered.fulfill()
                    }
                    return url
                }
            }
            await fulfillment(of: [entered], timeout: 5)
            var competingScope: AgentSessionRuntimeStore.Scope?
            switch change {
            case .rebind:
                fixture.session.installPersistentSessionBinding(.init(
                    tabID: fixture.session.tabID, sessionID: fixture.payload.id, workspaceID: fixture.workspace.id
                ))
            case .mutation:
                fixture.session.saveRequestGeneration &+= 1
            case .storageMove:
                storageCurrent = false
            case .competingWriter:
                competingScope = fixture.store.makeScope()
                let competitor = AgentTabSession(tabID: fixture.session.tabID)
                competitor.installPersistentSessionBinding(.init(
                    tabID: competitor.tabID, sessionID: fixture.payload.id, workspaceID: fixture.workspace.id
                ))
                competingScope?.replaceSessions([competitor.tabID: competitor])
            }
            release?.resume()
            let outcome = try await task.value
            withExtendedLifetime(competingScope) {}
            guard case let .supersededAfterWrite(url) = outcome else { return XCTFail("\(change) must not acknowledge a stale write") }
            let loaded = try await service.loadAgentSession(from: url)
            XCTAssertEqual(loaded.id, fixture.payload.id, "The durable effect exists even when acknowledgment is rejected")
            XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned])
            XCTAssertTrue(fixture.session.isDirty)
        }
    }

    func testAsyncStorageCheckCannotAdoptReacquiredWriterBeforeOrAfterIO() async throws {
        for heldCheck in 1 ... 2 {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            let entered = expectation(description: "Storage authority check \(heldCheck)")
            var release: CheckedContinuation<Void, Never>?
            var checks = 0
            var writes = 0
            var phases: [AgentSessionRequiredSavePhase] = []
            let task = Task { @MainActor in
                try await fixture.write(storageIsCurrent: {
                    checks += 1
                    if checks == heldCheck {
                        await withCheckedContinuation { release = $0
                            entered.fulfill()
                        }
                    }
                    return true
                }, observingPhase: { phases.append($0) }) { payload, workspace, count in
                    writes += 1
                    return try await AgentSessionDataService.shared.saveAgentSession(
                        payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                    )
                }
            }
            await fulfillment(of: [entered], timeout: 5)
            fixture.scope.replaceSessions([:])
            fixture.scope.replaceSessions([fixture.session.tabID: fixture.session])
            release?.resume()
            let outcome = try await task.value
            if heldCheck == 1 {
                guard case .rejectedBeforeWrite = outcome else { return XCTFail("Currency cannot adopt a new writer incarnation") }
                XCTAssertEqual(writes, 0)
                XCTAssertTrue(phases.isEmpty)
            } else {
                guard case let .supersededAfterWrite(url) = outcome else { return XCTFail("A completed write is not successor authority") }
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(from: url)
                XCTAssertEqual(loaded.id, fixture.payload.id)
                XCTAssertEqual(writes, 1, "Do not replay a completed write after an authority check")
                XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned])
            }
            XCTAssertTrue(fixture.session.isDirty)
        }
    }

    func testSaverFailureAfterDurableEffectDoesNotClaimNoWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let service = AgentSessionDataService()
        var phases: [AgentSessionRequiredSavePhase] = []
        var committedURL: URL?
        do {
            _ = try await fixture.write(observingPhase: { phases.append($0) }) { payload, workspace, count in
                committedURL = try await service.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                throw CancellationError()
            }
            XCTFail("Saver cancellation must propagate")
        } catch is CancellationError {} catch { throw error }
        let loaded = try await service.loadAgentSession(from: XCTUnwrap(committedURL))
        XCTAssertEqual(loaded.id, fixture.payload.id)
        XCTAssertEqual(phases, [.writeMayHaveCommitted])
        XCTAssertTrue(fixture.session.isDirty)
    }

    @MainActor
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9PayloadWriter-\(UUID().uuidString)")
        let store = AgentSessionRuntimeStore()
        let scope: AgentSessionRuntimeStore.Scope
        let session = AgentTabSession(tabID: UUID())
        let workspace: WorkspaceModel
        let payload: AgentSession
        let writer: AgentSessionRuntimeStore.Writer
        let token: AgentSessionSaveCommitToken

        init() throws {
            workspace = WorkspaceModel(name: "Runtime writer", repoPaths: [], customStoragePath: root)
            scope = store.makeScope()
            let sessionID = UUID()
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspace.id))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true
            session.isDirty = true
            scope.replaceSessions([session.tabID: session])
            guard case let .unique(resolved) = store.resolveWriter(workspaceID: workspace.id, sessionID: sessionID) else {
                throw XCTUnwrapError()
            }
            writer = resolved
            payload = AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: session.tabID, name: "Runtime writer")
            token = AgentSessionSaveCommitToken(
                tabID: session.tabID, sessionIdentity: ObjectIdentifier(session), workspaceID: workspace.id,
                workspaceDirectoryPath: root.standardizedFileURL.path, binding: resolved.binding,
                bindingTransitionGeneration: session.bindingTransitionGeneration, sourceItemsRevision: session.sourceItemsRevision,
                persistenceMutationGeneration: session.persistenceMutationGeneration, saveRequestGeneration: session.saveRequestGeneration
            )
        }

        func write(
            payload: AgentSession? = nil,
            storageIsCurrent: () async -> Bool = { true },
            observingPhase: ((AgentSessionRequiredSavePhase) -> Void)? = nil,
            saver: AgentSessionPayloadWriter.Saver
        ) async throws -> AgentSessionPayloadWriter.Outcome {
            try await AgentSessionPayloadWriter.write(
                payload ?? self.payload, workspace: workspace, canonicalItemCount: 0, writer: writer, token: token,
                storageIsCurrent: storageIsCurrent, observingPhase: observingPhase, saver: saver
            )
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }

        private struct XCTUnwrapError: Error {}
    }
}
