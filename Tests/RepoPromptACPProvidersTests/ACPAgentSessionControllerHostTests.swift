import Darwin
import Foundation
@testable import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

private func collectACPEvents(
    _ stream: AsyncStream<NormalizedAgentRuntimeEvent>,
    firstEvent: XCTestExpectation,
    terminal: XCTestExpectation? = nil
) -> Task<[NormalizedAgentRuntimeEvent], Never> {
    Task {
        var events: [NormalizedAgentRuntimeEvent] = []
        for await event in stream {
            events.append(event)
            if events.count == 1 { firstEvent.fulfill() }
            if case .terminal = event { terminal?.fulfill() }
        }
        return events
    }
}

final class ACPAgentSessionControllerHostTests: XCTestCase {
    func testACPBootstrapRefusesDevinNewAndColdResumeWithoutFixtureOptIn() async throws {
        for resumeID in [nil, "persisted-devin-session"] as [String?] {
            let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ACPRefusal-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            let recordURL = workspace.appendingPathComponent("requests.jsonl")
            let script = workspace.appendingPathComponent("server.py")
            try "import os\nopen(os.environ['OBS_FILE'], 'w').write('launched')\n".write(to: script, atomically: true, encoding: .utf8)
            let provider = FixtureProvider(providerID: .devin, script: script.path, observations: recordURL.path)
            let request = ACPRunRequest(agentKind: .devin, modelString: nil, workspacePath: workspace.path, resumeSessionID: resumeID, attachments: [], taskLabelKind: nil)
            let host = RecordingHost()
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host)
            let expectedMode: ACPSessionConfiguration.Mode = resumeID.map { .load(existingSessionID: $0) } ?? .new
            XCTAssertEqual(host.initialSessionConfiguration()?.mode, expectedMode)
            XCTAssertEqual(host.initialSessionConfiguration()?.workingDirectory, workspace.path)
            do {
                _ = try await controller.bootstrap()
                XCTFail("Discovery and cold resume must fail closed without an explicit fixture permit")
            } catch {
                XCTAssertTrue(error is ProviderProcessLaunchPolicy.Refusal, "Unexpected refusal: \(error)")
            }
            let identity = await controller.currentProviderSessionIdentity()
            XCTAssertNil(identity.runtimeSessionID)
            XCTAssertEqual(identity.loadSessionID, resumeID)
            await controller.shutdown()
            XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path), "Refusal must precede ACP initialization")
        }
    }

    @MainActor
    func testAntigravityBootstrapRefusesYoloRevokedDuringEnvironmentResolution() async throws {
        try await assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: false)
    }

    @MainActor
    func testAntigravityBootstrapCannotSpawnAfterShutdownDuringEnvironmentResolution() async throws {
        try await assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: true)
    }

    @MainActor
    private func assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: Bool) async throws {
        let entered = expectation(description: "bootstrap is resolving the launch environment")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        let host = RecordingHost(beforeFilter: {
            entered.fulfill()
            for await _ in release {
                break
            }
        })
        let provider = FixtureProvider(providerID: .antigravity, script: "/dev/null", observations: "/dev/null")
        let request = ACPRunRequest(
            agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil,
            attachments: [], taskLabelKind: nil, autoApproveAllToolPermissions: true
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
        var yoloEnabled = true
        let bootstrap = Task {
            try await controller.bootstrap(permitsLaunch: { yoloEnabled == request.autoApproveAllToolPermissions })
        }
        await fulfillment(of: [entered], timeout: 5)
        if shutdown {
            await controller.shutdown()
        } else {
            yoloEnabled = false
        }
        continuation.finish()
        switch await bootstrap.result {
        case .success:
            XCTFail("Bootstrap must stop before launching the stale request")
        case let .failure(error):
            XCTAssertTrue(error is CancellationError, "Expected launch refusal, got \(error)")
        }
        XCTAssertFalse(host.events().contains("register"), "A refused launch must not spawn or register a process")
        await controller.shutdown()
    }

    func testAntigravityLoadReplayPreservesOnlyCertainEmptyInventoryAcrossPrompts() async throws {
        for variant in [
            "balanced", "unclosed", "malformed", "overflow", "foreign", "fallback", "missing-discriminator",
            "invalid-discriminator", "unknown-update", "missing-session-id", "invalid-session-id", "invalid-status", "malformed-envelope",
            "mode-update", "contradictory-mode-update", "running-aliases", "duplicate-at-cap", "cross-turn"
        ] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityReplay-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let script = directory.appendingPathComponent("server.py")
            try #"""
            import json, sys
            variant = "\#(variant)"
            turn = 0
            def send(**frame):
                print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
            def update(session, **fields):
                send(method="session/update", params={"sessionId": session, "update": fields})
            for line in sys.stdin:
                request = json.loads(line)
                method = request.get("method")
                if "id" not in request:
                    continue
                id = request["id"]
                if method == "initialize":
                    send(id=id, result={"agentCapabilities": {"loadSession": True}})
                elif method == "session/load":
                    session = "foreign" if variant == "foreign" else "restored"
                    count = 257 if variant == "overflow" else 256 if variant == "duplicate-at-cap" else 4 if variant == "running-aliases" else 1
                    for index in range(count):
                        status = ("in_progress", "inprogress", "in-progress", "running")[index] if variant == "running-aliases" else "in_progress"
                        update(session, sessionUpdate="tool_call", toolCallId=str(index), status=status)
                    if variant == "duplicate-at-cap":
                        update(session, sessionUpdate="tool_call_update", toolCallId="0", status="running")
                    if variant in ("mode-update", "contradictory-mode-update"):
                        fields = {"sessionUpdate": "current_mode_update", "currentModeId": "default"}
                        if variant == "contradictory-mode-update":
                            fields["toolCallId"] = "unexpected"
                        update(session, **fields)
                    if variant not in ("unclosed", "fallback"):
                        for index in range(count):
                            update(session, sessionUpdate="tool_call_update", toolCallId=str(index), status="completed")
                    if variant in ("malformed", "fallback"):
                        update(session, sessionUpdate="tool_call_update", status="completed")
                    if variant == "missing-discriminator":
                        update(session, status="in_progress")
                    if variant == "invalid-discriminator":
                        update(session, sessionUpdate=7, status="in_progress")
                    if variant == "unknown-update":
                        update(session, sessionUpdate="future_update", status="in_progress")
                    if variant in ("missing-session-id", "invalid-session-id"):
                        params = {"update": {"sessionUpdate": "tool_call_update", "toolCallId": "0", "status": "completed"}}
                        if variant == "invalid-session-id":
                            params["sessionId"] = 7
                        send(method="session/update", params=params)
                    if variant == "invalid-status":
                        update(session, sessionUpdate="tool_call_update", toolCallId="0", status=7)
                    if variant == "malformed-envelope":
                        send(method="session/update", params={"sessionId": session, "update": "malformed"})
                    if variant == "fallback":
                        send(id=id, error={"code": -32602, "message": "Session not found"})
                    else:
                        send(id=id, result={})
                elif method == "session/new":
                    send(id=id, result={"sessionId": "fresh"})
                elif method == "session/prompt":
                    turn += 1
                    if variant == "cross-turn":
                        if turn == 1:
                            update("restored", sessionUpdate="tool_call", toolCallId="live", status="running")
                        elif turn == 2:
                            update("restored", sessionUpdate="tool_call_update", toolCallId="live", status="completed")
                        update("restored", sessionUpdate="agent_message_chunk", content={"type": "text", "text": "[rp:noop]"})
                    send(id=id, result={"stopReason": "end_turn"})
                else:
                    send(id=id, result={})
            """#.write(to: script, atomically: true, encoding: .utf8)
            let provider = FixtureProvider(providerID: .antigravity, script: script.path, observations: directory.path)
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
            do {
                let bootstrap = try await controller.bootstrap()
                XCTAssertEqual(bootstrap.didFallbackToNewSessionAfterLoadFailure, variant == "fallback", variant)
                let expectedUncertain = !["balanced", "unclosed", "fallback", "mode-update", "running-aliases", "duplicate-at-cap", "cross-turn"].contains(variant)
                XCTAssertEqual(controller.isAntigravityToolInventoryUncertain, expectedUncertain, "\(variant) after bootstrap")
                for turn in 1 ... (variant == "cross-turn" ? 3 : 2) {
                    if turn > 1 {
                        let prepared = await controller.prepareForNextTurn()
                        XCTAssertTrue(prepared, variant)
                    }
                    let stream = await controller.currentEventsStream()
                    try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Routine wake"))
                    var evidence: [AIStreamResult.AntigravityQuietEvidence] = []
                    for await event in stream {
                        if case let .stream(result) = event, let quiet = result.antigravityQuietEvidence {
                            evidence.append(quiet)
                        }
                        if case .terminal = event { break }
                    }
                    let expectedIdle = ["balanced", "fallback", "mode-update", "running-aliases", "duplicate-at-cap"].contains(variant)
                        || (variant == "cross-turn" && turn == 3)
                    XCTAssertEqual(evidence.contains(.idleStartEndTurn), expectedIdle, "\(variant), turn \(turn)")
                    XCTAssertEqual(controller.isAntigravityToolInventoryUncertain, expectedUncertain, "\(variant), turn \(turn)")
                }
                await controller.shutdown()
            } catch {
                await controller.shutdown()
                throw error
            }
        }
    }

    func testAntigravitySteeringKeepsTheSuccessorRunningAcrossTheEarlierPromptResponse() async throws {
        try await exerciseAntigravitySteering(stop: false)
    }

    func testAntigravityStopCancelsAfterOverlappingSteering() async throws {
        try await exerciseAntigravitySteering(stop: true)
    }

    func testAntigravitySuccessorSettlesWhenTheEarlierPromptNeverReplies() async throws {
        try await exerciseAntigravitySteering(stop: false, omitEarlierResponse: true)
    }

    func testAntigravityTransportExitDuringAcknowledgmentDoesNotEmitSuccess() async throws {
        try await exerciseAntigravitySteering(stop: false, exitDuringAcknowledgment: true)
    }

    func testOpenCodeTransportExitDuringAcknowledgmentLeavesControllerFailed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPResponseExit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("provider.py")
        let signal = directory.appendingPathComponent("exit")
        try #"""
        import json, sys, time
        from pathlib import Path
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            result = {"sessionId": "fixture"} if method == "session/new" else {}
            if method == "session/prompt":
                result = {"stopReason": "end_turn"}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
            if method == "session/prompt":
                deadline = time.monotonic() + 15
                while not Path(__file__).with_name("exit").exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                sys.exit(3)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let provider = FixtureProvider(providerID: .openCode, script: script.path, observations: signal.path)
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let terminal = XCTestExpectation(description: "Transport failed during acknowledgment")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: XCTestExpectation(description: "First event"), terminal: terminal)
            let message = AgentMessage(systemPrompt: "", userMessage: "Reply once")
            try await controller.prompt(message, acknowledgeBeforeTerminal: {
                do { try Data().write(to: signal) } catch { XCTFail("Could not request fixture exit: \(error)") }
                let outcome = await XCTWaiter.fulfillment(of: [terminal], timeout: 10)
                XCTAssertEqual(outcome, .completed)
            })
            do {
                try await controller.prompt(message)
                XCTFail("A dead provider must not admit a successor prompt")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("was failed"), error.localizedDescription)
            }
            await controller.shutdown()
            let terminalStates = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminalStates, [.failed])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func exerciseAntigravitySteering(stop: Bool, omitEarlierResponse: Bool = false, exitDuringAcknowledgment: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravitySteering-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-acp-fixture")
        let exitSignal = directory.appendingPathComponent("exit-after-response")
        try #"""
        #!/usr/bin/python3
        import json, sys, time
        from pathlib import Path
        exit_during_ack = \#(exitDuringAcknowledgment ? "True" : "False")
        exit_signal = Path(__file__).with_name("exit-after-response")
        stop = \#(stop ? "True" : "False")
        omit_earlier_response = \#(omitEarlierResponse ? "True" : "False")
        first = second = None
        def send(**frame):
            print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
        def settle(request_id, reason):
            send(id=request_id, result={"stopReason": reason})
        def update(kind, **fields):
            send(method="session/update", params={"sessionId": "fixture", "update": {"sessionUpdate": kind, **fields}})
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "session/new":
                send(id=request_id, result={"sessionId": "fixture"})
            elif method == "session/prompt" and first is None:
                first = request_id
                update("tool_call", toolCallId="timer", name="schedule", title="Timer", status="in_progress")
            elif method == "session/prompt" and second is None:
                second = request_id
                if not omit_earlier_response:
                    settle(first, "end_turn")
                update("agent_message_chunk", content={"type": "text", "text": "ACK"})
                update("tool_call_update", toolCallId="timer", name="schedule", status="completed", rawOutput="TIMER")
                if not stop:
                    update("agent_message_chunk", content={"type": "text", "text": "TIMER"})
                    settle(second, "end_turn")
                    if exit_during_ack:
                        deadline = time.monotonic() + 15
                        while not exit_signal.exists() and time.monotonic() < deadline:
                            time.sleep(0.01)
                        sys.exit(3)
            elif method == "session/cancel":
                assert stop and second is not None, "steering must send prompt before any cancel"
                settle(second, "cancelled")
            elif request_id is not None:
                send(id=request_id, result={})
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let provider = AntigravityACPAgentProvider(
            executablePath: script.path, harnessPath: nil, installedRuntime: { nil }, prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ), includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Earlier prompt started streaming")
            let terminal = XCTestExpectation(description: "Owning prompt terminal")
            let acknowledgment = XCTestExpectation(description: "Owning prompt acknowledged before terminal")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent, terminal: terminal)
            let firstReturned = XCTestExpectation(description: "Earlier prompt returned")
            let first = Task {
                defer { firstReturned.fulfill() }
                try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Start timer"), acknowledgeBeforeTerminal: {
                    if omitEarlierResponse { XCTFail("A retired request must not acknowledge a missing response") }
                })
            }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start a tool")
                await controller.shutdown()
                return
            }
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            let secondReturned = XCTestExpectation(description: "Successor prompt returned")
            let second = Task {
                defer { secondReturned.fulfill() }
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Reply ACK"),
                    writeReceipt: receipt, steeringActivePrompt: true, acknowledgeBeforeTerminal: {
                        acknowledgment.fulfill()
                        if exitDuringAcknowledgment {
                            do { try Data().write(to: exitSignal) } catch { XCTFail("Could not signal fixture exit: \(error)") }
                            let failedDuringAck = await XCTWaiter.fulfillment(of: [terminal], timeout: 10)
                            XCTAssertEqual(failedDuringAck, .completed)
                        }
                    }
                )
            }
            if stop {
                guard await XCTWaiter.fulfillment(of: [firstReturned], timeout: 15) == .completed else {
                    XCTFail("The earlier prompt did not settle before Stop")
                    await controller.shutdown()
                    return
                }
                await controller.cancelPrompt()
            }
            if !exitDuringAcknowledgment {
                let acknowledgedInOrder = await XCTWaiter.fulfillment(of: [acknowledgment, terminal], timeout: 15, enforceOrder: true)
                XCTAssertEqual(acknowledgedInOrder, .completed)
            }
            let remaining = stop ? [secondReturned] : [firstReturned, secondReturned]
            guard await XCTWaiter.fulfillment(of: remaining, timeout: 15) == .completed else {
                XCTFail("The overlapping prompts did not settle")
                await controller.shutdown()
                return
            }
            try await second.value
            if omitEarlierResponse {
                do {
                    try await first.value
                    XCTFail("No response was sent for the earlier prompt")
                } catch is ACPAgentSessionController.SupersededPromptFailure {}
            } else {
                try await first.value
            }
            XCTAssertTrue(receipt.wasWritten)
            let lateReceipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Too late to steer"),
                    writeReceipt: lateReceipt, steeringActivePrompt: true,
                    acknowledgeBeforeTerminal: { XCTFail("Pre-write refusal must not acknowledge input") }
                )
                XCTFail("A settled prompt cannot be steered")
            } catch {
                XCTAssertFalse(lateReceipt.mayHaveBeenWritten)
            }
            await controller.shutdown()
            let captured = await events.value
            let timerID = ACPRuntimeEventParsing.stableInvocationUUID(rawValue: "timer")
            guard case let .stream(start)? = captured.first else { return XCTFail("Expected the timer start") }
            XCTAssertEqual(start.type, "tool_call")
            XCTAssertEqual(start.toolInvocationID, timerID)
            var observed: [String] = []
            for event in captured.dropFirst() {
                switch event {
                case let .stream(result):
                    if result.type == "tool_result", result.toolInvocationID == timerID {
                        observed.append("timer completed")
                    }
                    if let text = result.text, result.type == "content" {
                        observed.append(text)
                    }
                    if result.type == "message_stop" {
                        observed.append("message_stop")
                    }
                case let .terminal(state, _):
                    XCTAssertEqual(state, exitDuringAcknowledgment ? .failed : stop ? .cancelled : .completed)
                    observed.append("terminal")
                default: break
                }
            }
            XCTAssertEqual(
                observed,
                exitDuringAcknowledgment ? ["ACK", "timer completed", "TIMER", "terminal"]
                    : stop ? ["ACK", "timer completed", "message_stop", "terminal"] : ["ACK", "timer completed", "TIMER", "message_stop", "terminal"]
            )
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityVerifiesCompoundSelectionAndMapsTheAdvertisedEditMode() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravitySelection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-acp-fixture")
        try #"""
        #!/usr/bin/python3
        import json, sys
        base, level, mode = "gemini-pro", "high", "default"
        def selector(key, current, allowed):
            return {"id": key, "category": key, "type": "select", "currentValue": current,
                    "options": [{"value": value, "name": value} for value in allowed]}
        def configuration():
            return {"configOptions": [
                selector("model", base, ["gemini-pro", "gemini-flash"]),
                selector("thought_level", level, ["low", "high", "xhigh"]),
                selector("mode", mode, ["default", "accept-edits", "auto", "plan"])]}
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if "id" not in request: continue
            if method == "session/new":
                result = {"sessionId": "antigravity-fixture", **configuration(),
                          "models": {"availableModels": [
                              {"modelId": "gemini-pro-high", "name": "Pro (High)"},
                              {"modelId": "gemini-flash-low", "name": "Flash (Low)"},
                              {"modelId": "gemini-flash-xhigh", "name": "Flash (XHigh)"}]}}
            elif method == "session/set_config_option":
                params = request["params"]
                if params["configId"] == "model":
                    base, level = "gemini-flash", "low"
                elif params["configId"] == "mode":
                    assert params["value"] == "accept-edits"
                    mode = params["value"]
                result = configuration()
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let provider = AntigravityACPAgentProvider(
            executablePath: script.path,
            harnessPath: nil,
            installedRuntime: { nil },
            prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let initial = await controller.currentDiscoveredSessionModels()
            XCTAssertEqual(initial?.currentModelRaw, "gemini-pro-high")
            XCTAssertEqual(initial?.options.map(\.rawValue), ["gemini-pro-high", "gemini-flash-low", "gemini-flash-xhigh"])
            try await controller.setSessionModel("gemini-flash-low")
            try await controller.setSessionMode("auto_edit")
            let selected = await controller.currentDiscoveredSessionModels()
            XCTAssertEqual(selected?.currentModelRaw, "gemini-flash-low")

            do {
                try await controller.setSessionModel("gemini-flash-xhigh")
                XCTFail("The base model alone must not confirm a reasoning-variant selection.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("did not confirm"), error.localizedDescription)
            }
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityBootstrapKeepsRawFramesOutOfTimeoutDiagnostics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("agy-acp-fixture")
        let warning = "W0906 123 local_connection.py:42] Retrying connection"
        let marker = "raw-websocket-fixture-payload"
        try #"""
        #!/bin/sh
        printf '%s\n' '\#(warning)' 'I0906 123 local_connection.py:42] RAW WS MSG: {"content":"\#(marker)"}' >&2
        while IFS= read -r line; do :; done
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let provider = AntigravityACPAgentProvider(
            executablePath: script.path,
            harnessPath: nil,
            installedRuntime: { nil },
            prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: request,
            host: RecordingHost(),
            diagnosticSink: { event in
                if case let .stderrLine(line) = event {
                    XCTAssertFalse(line.contains(marker))
                }
            },
            requestTimeouts: .init(bootstrapSeconds: 2),
            allowsProviderProcessLaunchForTesting: true
        )
        do {
            _ = try await controller.bootstrap()
            XCTFail("The fixture never responds to initialize.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(warning), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains(marker))
        }
        await controller.shutdown()
    }

    func testRequiredHostRoutesLaunchAndReadsRegistryAtSelectionTime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPHost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        let observations = directory.appendingPathComponent("observations")
        try #"""
        import json, os, sys
        with open(os.environ['OBS_FILE'], 'w') as output:
            output.write(os.environ.get('FIXTURE_ROUTE', 'missing'))
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get('method')
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'session-one'}
            elif method == 'session/set_model':
                result = {'_meta': {'model': {'Ok': request['params']['modelId']}}}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let clearing = expectation(description: "original shutdown entered host cleanup")
        let joined = expectation(description: "second shutdown joined original producer")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let host = RecordingHost(beforeClear: {
            clearing.fulfill()
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        })
        host.setSnapshot("old")
        let provider = FixtureProvider(providerID: .grokBuild, script: script.path, observations: observations.path)
        let request = ACPRunRequest(agentKind: .grokBuild, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: host,
            diagnosticSink: { event in
                if case .info("Joining ACP controller shutdown") = event { joined.fulfill() }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        XCTAssertEqual(host.events(), ["configuration", "preflight-init"])
        do {
            _ = try await controller.bootstrap()
            XCTAssertEqual(try String(contentsOf: observations, encoding: .utf8), "carrier")
            XCTAssertEqual(Array(host.events().prefix(6)), ["configuration", "preflight-init", "filter", "carrier", "preflight-launch", "register"])
            do {
                try await controller.setSessionModel("new")
                XCTFail("A model absent from the current registry must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("not in the discovered model set"))
            }
            host.setSnapshot("new")
            try await controller.setSessionModel("new")
            XCTAssertGreaterThanOrEqual(host.events().count(where: { $0 == "registry" }), 2)
            let original = Task { await controller.shutdown() }
            await fulfillment(of: [clearing], timeout: 10)
            let repeated = Task { await controller.shutdown() }
            repeated.cancel()
            await fulfillment(of: [joined], timeout: 10)
            XCTAssertFalse(host.events().contains("clear"), "The original host cleanup is still suspended")
            release.continuation.yield(())
            await repeated.value
            XCTAssertTrue(host.events().contains("clear"), "A cancelled waiter must still join actual shutdown completion")
            await original.value
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        } catch {
            release.continuation.finish()
            await controller.shutdown()
            throw error
        }
    }
}

private struct FixtureProvider: ACPAgentProvider, ACPDirectSessionModelProvider {
    let providerID: ACPProviderID
    let script: String
    let observations: String
    var emitsFixtureText = false
    var responseText: String?

    func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for _: ACPRunRequest) throws -> ACPLaunchConfiguration {
        var environment = ["OBS_FILE": observations]
        if let responseText {
            environment["FIXTURE_RESPONSE"] = responseText
        }
        return ACPLaunchConfiguration(providerID: providerID, command: "/usr/bin/python3", arguments: ["-u", script], environment: environment, workingDirectory: nil, additionalPathHints: [], enableDebugLogging: false)
    }

    func makeSessionConfiguration(for request: ACPRunRequest, mcpServer: RepoPromptMCPServerConfiguration) throws -> ACPSessionConfiguration {
        XCTAssertEqual(mcpServer.name, "fixture-host")
        let workingDirectory = request.workspacePath ?? FileManager.default.temporaryDirectory.path
        let mode: ACPSessionConfiguration.Mode = if let resume = request.resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            .load(existingSessionID: resume)
        } else {
            .new
        }
        return ACPSessionConfiguration(mode: mode, workingDirectory: workingDirectory, mcpServers: [])
    }

    func buildPromptBlocks(for message: AgentMessage, request _: ACPRunRequest) throws -> [[String: Any]] {
        message.userMessage.isEmpty ? [] : [["type": "text", "text": message.userMessage]]
    }

    func normalizeSessionUpdate(_ update: [String: Any], sessionID _: String) -> [NormalizedAgentRuntimeEvent] {
        guard emitsFixtureText, let text = update["fixtureText"] as? String else { return [] }
        return [.stream(AIStreamResult(type: "content", text: text))]
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }

    func parseDirectSessionModelSnapshot(from _: [String: Any]) -> ACPProviderModelSnapshotResult {
        .absent
    }

    func parseDirectSessionEffortReport(from _: [[String: Any]], sessionID _: String, options _: [AgentModelOption]) -> ACPDirectSessionEffortReport? {
        nil
    }

    func makeDirectModelSelectionRequest(sessionID: String, baseModelRaw: String, reasoningEffortRaw _: String?) -> ACPDirectModelSelectionRequest {
        ACPDirectModelSelectionRequest(method: "session/set_model", params: ["sessionId": sessionID, "modelId": baseModelRaw], expectedConfirmationModelRaw: baseModelRaw)
    }
}

private final class RecordingHost: ACPAgentSessionHost, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var snapshot: ACPDiscoveredSessionModels?
    private var initialConfiguration: ACPSessionConfiguration?
    private let clearedExpectation: XCTestExpectation?
    private let allowsDiagnostics: Bool
    private let beforeClear: (@Sendable () async -> Void)?

    private let beforeFilter: (@Sendable () async -> Void)?

    init(
        clearedExpectation: XCTestExpectation? = nil,
        allowsDiagnostics: Bool = false,
        beforeClear: (@Sendable () async -> Void)? = nil,
        beforeFilter: (@Sendable () async -> Void)? = nil
    ) {
        self.beforeFilter = beforeFilter
        self.clearedExpectation = clearedExpectation
        self.allowsDiagnostics = allowsDiagnostics
        self.beforeClear = beforeClear
    }

    private func record(_ event: String) {
        lock.withLock { recorded.append(event) }
    }

    func events() -> [String] {
        lock.withLock { recorded }
    }

    func initialSessionConfiguration() -> ACPSessionConfiguration? {
        lock.withLock { initialConfiguration }
    }

    func setSnapshot(_ raw: String) {
        let option = AgentModelOption(rawValue: raw, displayName: raw, description: nil, isPlaceholderDefault: false, isProviderDefault: false)
        lock.withLock { snapshot = ACPDiscoveredSessionModels(options: [option], currentModelRaw: nil) }
    }

    var applicationVersion: String {
        "fixture"
    }

    var repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration {
        record("configuration")
        return RepoPromptMCPServerConfiguration(name: "fixture-host", command: "/usr/bin/true")
    }

    var cursorAutoModelRaw: String {
        "auto"
    }

    func preflightInjectedMCPServers(in configuration: ACPSessionConfiguration) throws {
        lock.withLock {
            initialConfiguration = configuration
            recorded.append("preflight-init")
        }
    }

    func preflightInjectedMCPServers(in _: ACPSessionConfiguration, environment: [String: String]) throws {
        XCTAssertEqual(environment["FIXTURE_ROUTE"], "carrier")
        record("preflight-launch")
    }

    func mcpClientNameHint(for _: AgentProviderKind) -> String? {
        "fixture-client"
    }

    func displayName(for _: AgentProviderKind) -> String {
        "Fixture"
    }

    func normalizedModelParameterSelections(_ selections: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
        selections
    }

    func canonicalParameterModelRaw(_ raw: String, providerID _: ACPProviderID) -> String {
        raw
    }

    func parameterIdentityMatches(_: ACPModelParameterSelection, providerID _: ACPProviderID, baseModelRaw _: String, kind _: ACPModelParameterKind) -> Bool {
        XCTFail("Unexpected identity lookup")
        return false
    }

    func recognizedDevinPermissionMode(_: String?) -> Bool {
        XCTFail("Unexpected Devin policy")
        return false
    }

    func normalizedDevinPermissionMode(_ mode: String?) -> String? {
        mode
    }

    func devinThinkingSelection(for _: String) -> ACPDevinThinkingSelection? {
        XCTFail("Unexpected Devin lookup")
        return nil
    }

    func grokDecomposition(raw: String, options: [AgentModelOption]) -> ACPGrokModelDecomposition? {
        options.first(where: { $0.rawValue == raw }).map { ACPGrokModelDecomposition(base: $0, explicitEffort: nil) }
    }

    func grokCompoundRaw(base: String, effort _: CodexReasoningEffort?) -> String {
        base
    }

    func resolvedModelSnapshot(for _: ACPProviderID) -> ACPDiscoveredSessionModels? {
        record("registry")
        return lock.withLock { snapshot }
    }

    func publishDiscoveredModels(_: ACPDiscoveredSessionModels, for _: ACPProviderID) {
        record("publish")
    }

    func filterEnvironment(_ environment: [String: String], launchConfiguration _: ACPLaunchConfiguration, kind _: AgentProviderKind) async -> [String: String] {
        record("filter")
        await beforeFilter?()
        var result = environment
        result["FIXTURE_ROUTE"] = "filtered"
        return result
    }

    func mergingCurrentCarrier(into environment: [String: String]) -> [String: String] {
        record("carrier")
        var result = environment
        result["FIXTURE_ROUTE"] = "carrier"
        return result
    }

    func registerExpectedAgentPID(_: pid_t, clientName: String, runID _: UUID?) async {
        XCTAssertEqual(clientName, "fixture-client")
        record("register")
    }

    func clearExpectedAgentPID(_: pid_t, clientName: String, runID _: UUID?) async {
        XCTAssertEqual(clientName, "fixture-client")
        await beforeClear?()
        record("clear")
        clearedExpectation?.fulfill()
    }

    func permissionIsAutoSelectable(optionID _: String?, providerID _: ACPProviderID) -> Bool {
        XCTFail("Unexpected permission policy")
        return false
    }

    func permissionOneTimeAllow(options _: [(optionID: String, kind: String)], providerID _: ACPProviderID) -> String? {
        XCTFail("Unexpected permission policy")
        return nil
    }

    func permissionOneTimeReject(options _: [(optionID: String, kind: String)]) -> String? {
        XCTFail("Unexpected permission policy")
        return nil
    }

    #if DEBUG
        func diagnosticErrorKind(_: Error) -> String {
            "fixture"
        }

        func recordRunRoutingEvent(runID _: UUID, event: String, fields _: [String: String]) async {
            if allowsDiagnostics {
                record("routing:\(event)")
            } else {
                XCTFail("Unexpected diagnostics")
            }
        }
    #endif
}

final class ACPCLIProviderExecutionTests: XCTestCase {
    func testInjectedConfigurationIsResolvedPerRequestAndTerminalStreamsReleaseEachProcess() async throws {
        for consumer in Consumer.allCases {
            let fixture = try makeFixture(consumer: consumer, holdPrompt: false)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let cleared = expectation(description: "\(consumer) terminal processes released")
            cleared.expectedFulfillmentCount = 2
            let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
            var configuredModels: [AIModel] = []
            let cli = makeCLI(consumer: consumer, fixture: fixture.provider, host: host) { model in
                configuredModels.append(model)
                return model == consumer.model("second") ? "second" : "first"
            }
            XCTAssertTrue(configuredModels.isEmpty, "Construction must not eagerly snapshot request policy")
            for name in ["first", "second"] {
                let result = try await cli.completeMessage(AIMessage(systemPrompt: "", userMessage: "Execute"), model: consumer.model(name), maxTokens: nil)
                XCTAssertEqual(result.text, name, "Injected config must reach the actual provider process for this request")
            }
            await fulfillment(of: [cleared], timeout: 10)
            await cli.dispose()
            await cli.dispose()
            XCTAssertEqual(configuredModels, [consumer.model("first"), consumer.model("second")])
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 2)
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 2)
            let methods = try recordedMethods(at: fixture.observations)
            XCTAssertEqual(methods.count(where: { $0 == "session/new" }), 2)
            XCTAssertEqual(methods.count(where: { $0 == "session/prompt" }), 2)
            XCTAssertFalse(methods.contains("session/load"), "CLI requests must not resume an earlier conversation")
        }
    }

    func testCancellingCLIConsumptionDisposesTheExistingHeadlessController() async throws {
        for consumer in Consumer.allCases {
            let fixture = try makeFixture(consumer: consumer, holdPrompt: true)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let cleared = expectation(description: "\(consumer) cancelled process released")
            let content = expectation(description: "\(consumer) partial content received")
            let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
            let cli = makeCLI(consumer: consumer, fixture: fixture.provider, host: host) { _ in "partial" }
            let stream = try await cli.streamMessage(AIMessage(systemPrompt: "", userMessage: "Wait for cancellation"), model: consumer.model("partial"), maxTokens: nil)
            let execution = Task {
                do {
                    for try await result in stream {
                        if result.type == "content", result.text == "partial" {
                            content.fulfill()
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        XCTFail("Unexpected stream failure: \(error)")
                    }
                }
            }
            await fulfillment(of: [content], timeout: 10)
            execution.cancel()
            _ = await execution.result
            await fulfillment(of: [cleared], timeout: 10)
            await cli.dispose()
            await cli.dispose()
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 1)
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        }
    }

    func testOpenCodeStaleTerminationCannotRemoveTheReplacementProvider() {
        final class Provider {}
        let first = Provider()
        let second = Provider()
        let third = Provider()
        let store = ActiveOpenCodeCLIProviderStore<Provider>()
        XCTAssertNil(store.replace(first))
        XCTAssertTrue(store.replace(second) === first)
        XCTAssertTrue(store.remove(first))
        XCTAssertTrue(store.contains(second))
        XCTAssertTrue(store.replace(third) === second)
        XCTAssertTrue(store.remove(second))
        XCTAssertTrue(store.contains(third))
        let remaining = store.removeAll()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertTrue(remaining.first === third)
        XCTAssertFalse(store.contains(third))
        XCTAssertNil(store.replace(first), "Draining must retire the current-provider identity too")
    }

    private enum Consumer: CaseIterable {
        case cursor
        case openCode

        var providerID: ACPProviderID {
            switch self {
            case .cursor: .cursor
            case .openCode: .openCode
            }
        }

        var sessionMode: String {
            switch self {
            case .cursor: CursorAgentConfig.promptOnlySessionModeID
            case .openCode: OpenCodeAgentConfig.managedNoToolsSessionModeID
            }
        }

        func model(_ name: String) -> AIModel {
            switch self {
            case .cursor: .cursorCustom(name: name)
            case .openCode: .openCodeCustom(name: name)
            }
        }
    }

    private func makeCLI(
        consumer: Consumer,
        fixture: FixtureProvider,
        host: RecordingHost,
        resolveConfiguration: @escaping (AIModel) -> String
    ) -> any AIProvider {
        switch consumer {
        case .cursor:
            CursorCLIProvider(
                configurationFactory: { model in
                    let name = resolveConfiguration(model)
                    return CursorAgentConfig(enableDebugLogging: name == "second", modelString: name, includeRepoPromptMCPServer: false, sessionModeID: CursorAgentConfig.promptOnlySessionModeID)
                },
                headlessProviderFactory: { config, workspacePath in
                    XCTAssertNil(workspacePath)
                    var configured = fixture
                    configured.responseText = config.modelString
                    let provider = configured
                    return CursorACPHeadlessAgentProvider(
                        config: config, workspacePath: workspacePath, baseModel: nil,
                        providerFactory: { _ in provider },
                        controllerFactory: { provider, request, diagnosticSink in
                            try ACPAgentSessionController(provider: provider, runRequest: request, host: host, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true)
                        },
                        applySelectedModel: { _, _ in }
                    )
                }
            )
        case .openCode:
            OpenCodeCLIProvider(
                configurationFactory: { model in
                    let name = resolveConfiguration(model)
                    return OpenCodeAgentConfig(modelString: name, enableDebugLogging: name == "second", includeRepoPromptMCPServer: false, toolProfile: .noTools)
                },
                headlessProviderFactory: { config, workspacePath in
                    XCTAssertNil(workspacePath)
                    var configured = fixture
                    configured.responseText = config.modelString
                    let provider = configured
                    return OpenCodeACPHeadlessAgentProvider(
                        config: config, workspacePath: workspacePath,
                        providerFactory: { _ in provider },
                        controllerFactory: { provider, request, diagnosticSink in
                            try ACPAgentSessionController(provider: provider, runRequest: request, host: host, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true)
                        },
                        selectedModel: { _ in nil }
                    )
                }
            )
        }
    }

    func testOpenCodeSteeringStillCancelsTheActivePromptBeforeWritingItsSuccessor() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let message = AgentMessage(systemPrompt: "", userMessage: "First")
            let first = Task { try await controller.prompt(message) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            XCTAssertFalse(controller.steersWithoutCancellingPrompt)
            try await controller.interruptActivePromptForSteering()
            try await first.value
            try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Second"))
            let methods = try recordedMethods(at: fixture.observations).filter { $0 == "session/prompt" || $0 == "session/cancel" }
            XCTAssertEqual(methods, ["session/prompt", "session/cancel", "session/prompt"])
            await controller.shutdown()
            guard case .stream? = await events.value.first else { return XCTFail("Expected the original prompt's update") }
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testCancelFirstAbandonSteeringReplacementPublishesHeldTerminalOnce() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            let batchID = UUID()
            let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: batchID)
            try await first.value
            guard case let .interrupted(token) = disposition else {
                XCTFail("Expected .interrupted(token), got \(disposition)")
                await controller.shutdown()
                return
            }
            XCTAssertEqual(token.replacementBatchID, batchID)

            // Abandoning the token before replacement write must publish the held .cancelled terminal once.
            await controller.abandonSteeringReplacement(token: token)
            await controller.abandonSteeringReplacement(token: token) // idempotent
            await controller.shutdown()

            let terminals = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminals, [.cancelled])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testCancelFirstPrewriteFailureOverridesHeldTerminalWithSingleFailure() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: UUID())
            try await first.value
            guard case let .interrupted(token) = disposition else {
                XCTFail("Expected .interrupted(token), got \(disposition)")
                await controller.shutdown()
                return
            }

            // A non-emitting prewrite refusal (budget exceeded) must release the held .cancelled terminal.
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "oversized replacement"),
                    maximumTextBytes: 4,
                    replacementToken: token
                )
                XCTFail("Expected PromptTextBudgetExceeded")
            } catch is ACPAgentSessionController.PromptTextBudgetExceeded {}

            await controller.shutdown()
            let terminals = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminals, [.cancelled])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testRevokedPromptWriteReceiptFailsClosedBeforeSendingWireBytes() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "Should not run"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            XCTAssertTrue(receipt.tryRevokeBeforeWrite())
            XCTAssertTrue(receipt.isRevokedBeforeWrite)

            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Revoked before wire"),
                    writeReceipt: receipt
                )
                XCTFail("Expected controller.prompt to refuse revoked receipt before write")
            } catch {}

            XCTAssertFalse(receipt.mayHaveBeenWritten)
            XCTAssertFalse(receipt.wasWritten)
            let methods = try recordedMethods(at: fixture.observations)
            XCTAssertFalse(methods.contains("session/prompt"), "Revoked receipt must never write session/prompt to wire")
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityOverlapZeroByteBrokenPipeRemainsDefinitivelyUnwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPCLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let observations = directory.appendingPathComponent("antigravity-epipe.jsonl")
        let script = directory.appendingPathComponent("server.py")
        try #"""
        import json, os, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.environ['OBS_FILE'], 'a') as output:
                output.write(json.dumps(request) + '\n')
            method = request.get('method')
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'fixture-session', 'configOptions': [{'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': 'default', 'options': [{'value': 'default', 'name': 'Fixture'}]}]}
            elif method == 'session/prompt':
                # Close stdin FD before emitting chunk so any overlap write hits immediate zero-byte EPIPE
                # while the first prompt remains active and the process stays alive.
                os.close(0)
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'fixtureText': 'Antigravity started'}}}), flush=True)
                time.sleep(30)
                break
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)

        let provider = FixtureProvider(
            providerID: .antigravity,
            script: script.path,
            observations: observations.path,
            emitsFixtureText: true,
            responseText: "Antigravity started"
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "First Antigravity prompt started and closed stdin")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                first.cancel()
                await controller.shutdown()
                return
            }

            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Overlap zero-byte EPIPE"),
                    writeReceipt: receipt,
                    steeringActivePrompt: true
                )
                XCTFail("Expected overlap prompt to throw on closed stdin pipe")
            } catch {}

            XCTAssertFalse(receipt.mayHaveBeenWritten, "Zero-byte EPIPE on Antigravity overlap must remain definitively unwritten")
            XCTAssertFalse(receipt.wasWritten)
            first.cancel()
            await controller.shutdown()
            _ = await events.value
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func makeFixture(consumer: Consumer, holdPrompt: Bool) throws -> (directory: URL, observations: URL, provider: FixtureProvider) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPCLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let observations = directory.appendingPathComponent(holdPrompt ? "hold.jsonl" : "terminal.jsonl")
        let script = directory.appendingPathComponent("server.py")
        try #"""
        import json, os, sys
        first_prompt = True
        held_prompt = None
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.environ['OBS_FILE'], 'a') as output:
                output.write(json.dumps(request) + '\n')
            method = request.get('method')
            if method == 'session/cancel' and held_prompt is not None:
                print(json.dumps({'jsonrpc': '2.0', 'id': held_prompt, 'result': {'stopReason': 'cancelled'}}), flush=True)
                held_prompt = None
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'fixture-session', 'configOptions': [{'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': '\#(consumer.sessionMode)', 'options': [{'value': '\#(consumer.sessionMode)', 'name': 'Fixture'}]}]}
            elif method == 'session/prompt':
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'fixtureText': os.environ['FIXTURE_RESPONSE']}}}), flush=True)
                if first_prompt and os.environ['OBS_FILE'].endswith('hold.jsonl'):
                    first_prompt = False
                    held_prompt = request['id']
                    continue
                result = {'stopReason': 'end_turn'}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        return (directory, observations, FixtureProvider(providerID: consumer.providerID, script: script.path, observations: observations.path, emitsFixtureText: true))
    }

    private func recordedMethods(at url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
            let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return request?["method"] as? String
        }
    }
}
