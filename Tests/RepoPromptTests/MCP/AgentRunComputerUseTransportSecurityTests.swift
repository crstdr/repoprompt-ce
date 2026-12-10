import Darwin
import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class AgentRunComputerUseTransportSecurityTests: XCTestCase {
        override func setUp() {
            super.setUp()
            GlobalSettingsStore.installApplicationModelIdentityPolicy()
        }

        func testComputerUseStartUsesVerifiedSecurityContextAndReachesHelperPath() async throws {
            try await withFixture { fixture in
                let setup = try await self.installSession(
                    fixture,
                    allowsAgentExternalControlTools: true,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                    clientPid: nil
                )
                let manager = fixture.networkManager
                let transport = setup.transport
                let window = setup.window
                let runID = setup.runID
                defer {
                    setup.observer.saveDebounceTask?.cancel()
                }

                let installed = try XCTUnwrap(window.mcpServer.runRouteBindings.tabContextByConnectionID[transport.connectionID])
                let securityProbe = SecurityContextProbe()
                await manager.debugSetObservedPeerPIDForTesting(Int(getpid()), connectionID: transport.connectionID)
                await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting { _, tool, _ in
                    if tool == MCPWindowToolName.agentRun {
                        await securityProbe.record(MCPDomainInvocationSecurityContext.current)
                    }
                }

                let args: [String: Any] = [
                    "op": "start",
                    "computer_use": true,
                    "message": "Read the window title.",
                    "_rawJSON": true
                ]

                let response = try await transport.callTool(name: MCPWindowToolName.agentRun, arguments: args)
                XCTAssertFalse(
                    response.rawJSON.contains(DomainMutationPolicyError.principalUnverified.localizedDescription),
                    "Verified Computer Use start must not fail with principalUnverified: \(response.rawJSON)"
                )
                XCTAssertTrue(
                    response.rawJSON.contains(ComputerUseHelperCoordinator.exactParentMessage),
                    "Verified start should pass authorization and stop at the helper path fake/window gate: \(response.rawJSON)"
                )

                let capturedSecurity = await securityProbe.context
                let security = try XCTUnwrap(capturedSecurity)
                XCTAssertEqual(security.connectionID, transport.connectionID)
                XCTAssertEqual(security.principal.runID, runID)
                XCTAssertEqual(security.principal.assurance, .verifiedProcess)
                XCTAssertEqual(security.principal.processID, Int32(getpid()))
                XCTAssertNotNil(security.principal.verifiedIdentityFingerprint)
                XCTAssertTrue(security.hasAuthoritativeRoutingContext)
                XCTAssertTrue(security.ephemeralGrantedToolNames.contains(MCPWindowToolName.agentRun))

                // Missing or mismatched routing must still fail without repairing cold routing.
                await securityProbe.reset()
                var mismatchedWindow = args
                mismatchedWindow["_windowID"] = fixture.contextB.window.windowID
                let wrongWindow = try await transport.callTool(name: MCPWindowToolName.agentRun, arguments: mismatchedWindow)
                XCTAssertTrue(wrongWindow.rawJSON.contains(ComputerUseHelperCoordinator.exactParentMessage), wrongWindow.rawJSON)
                let mismatchedContext = await securityProbe.context
                XCTAssertNil(mismatchedContext, "Mismatched window routing must fail before provider activation")

                window.mcpServer.runRouteBindings.tabContextByConnectionID.removeValue(forKey: transport.connectionID)
                let cold = try await transport.callTool(name: MCPWindowToolName.agentRun, arguments: args)
                XCTAssertTrue(cold.rawJSON.contains(ComputerUseHelperCoordinator.exactParentMessage), cold.rawJSON)
                XCTAssertNil(
                    window.mcpServer.runRouteBindings.tabContextByConnectionID[transport.connectionID],
                    "Computer Use start must not repair cold routing"
                )
                window.mcpServer.runRouteBindings.tabContextByConnectionID[transport.connectionID] = installed

                await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
            }
        }

        func testComputerUseStartRefusesUnverifiedPeerEvenWithDisplayNameAndClaimedPID() async throws {
            try await withFixture { fixture in
                let setup = try await self.installSession(
                    fixture,
                    allowsAgentExternalControlTools: true,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                    clientPid: Int(getpid())
                )
                let manager = fixture.networkManager
                let transport = setup.transport
                let window = setup.window
                let runID = setup.runID
                defer {
                    setup.observer.saveDebounceTask?.cancel()
                }

                let securityProbe = SecurityContextProbe()
                await manager.debugSetDomainPeerIdentityForTesting(
                    connectionID: transport.connectionID,
                    identity: .unverified
                )
                await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting { _, tool, _ in
                    if tool == MCPWindowToolName.agentRun {
                        await securityProbe.record(MCPDomainInvocationSecurityContext.current)
                    }
                }

                let args: [String: Any] = [
                    "op": "start",
                    "computer_use": true,
                    "message": "Read the window title.",
                    "_rawJSON": true
                ]

                let response = try await transport.callTool(name: MCPWindowToolName.agentRun, arguments: args)
                XCTAssertTrue(
                    response.rawJSON.contains(DomainMutationPolicyError.principalUnverified.localizedDescription),
                    "Unverified peer must be refused even with display name and claimed PID: \(response.rawJSON)"
                )

                let capturedSecurity = await securityProbe.context
                let security = try XCTUnwrap(capturedSecurity)
                XCTAssertEqual(security.principal.assurance, .displayNameOnly)
                XCTAssertNil(security.principal.processID)
                XCTAssertNil(security.principal.verifiedIdentityFingerprint)
                XCTAssertEqual(security.principal.claimedProcessID, Int32(getpid()))

                await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
            }
        }

        func testComputerUseStartRefusesWhenAgentRunGrantIsMissing() async throws {
            try await withFixture { fixture in
                var restricted = AgentModeMCPToolPolicy.restrictedTools
                restricted.insert(MCPWindowToolName.agentRun)
                let setup = try await self.installSession(
                    fixture,
                    allowsAgentExternalControlTools: true,
                    restrictedTools: restricted,
                    clientPid: nil
                )
                let manager = fixture.networkManager
                let transport = setup.transport
                let window = setup.window
                let runID = setup.runID
                defer {
                    setup.observer.saveDebounceTask?.cancel()
                }

                await manager.debugSetObservedPeerPIDForTesting(Int(getpid()), connectionID: transport.connectionID)

                // On the direct-socket transport path, pre-admission policy rejects restricted
                // agent_run before provider activation or the Computer Use helper path is reached.
                let providerActivations = InvocationCounter()
                await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting { _, tool, _ in
                    if tool == MCPWindowToolName.agentRun {
                        await providerActivations.increment()
                    }
                }
                let args: [String: Any] = [
                    "op": "start",
                    "computer_use": true,
                    "message": "Read the window title.",
                    "_rawJSON": true
                ]
                let response = try await transport.callTool(name: MCPWindowToolName.agentRun, arguments: args)
                XCTAssertTrue(
                    response.rawJSON.contains("Tool 'agent_run' is disabled for this connection."),
                    "Direct-socket pre-admission must reject restricted agent_run: \(response.rawJSON)"
                )
                let transportActivations = await providerActivations.count
                XCTAssertEqual(transportActivations, 0, "Pre-admission denial must not reach provider activation")

                // Isolate the domain-level protected-mutation authorization gate using the real
                // verified, authoritatively routed security context that has no agent_run grant.
                await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting(nil)
                let security = await manager.debugDomainInvocationSecurityContextForTesting(
                    connectionID: transport.connectionID,
                    toolName: MCPWindowToolName.agentRun
                )
                XCTAssertEqual(security.principal.assurance, .verifiedProcess)
                XCTAssertEqual(security.principal.processID, Int32(getpid()))
                XCTAssertNotNil(security.principal.verifiedIdentityFingerprint)
                XCTAssertTrue(security.hasAuthoritativeRoutingContext)
                XCTAssertTrue(security.ephemeralGrantedToolNames.isEmpty)

                let runtime = AppDomainRuntimeComposition.shared.runtime
                let computerUseArgs: [String: Value] = [
                    "op": .string("start"),
                    "computer_use": .bool(true),
                    "message": .string("Read the window title.")
                ]
                let resolution = try await runtime.domainHost.resolve(
                    toolName: MCPWindowToolName.agentRun,
                    scope: .window(id: window.windowID)
                )
                do {
                    _ = try await runtime.domainHost.invoke(
                        MCPDomainHostInvocation(
                            invocationID: security.invocationID,
                            connectionID: transport.connectionID,
                            resolution: resolution,
                            arguments: computerUseArgs,
                            securityContext: security
                        )
                    )
                    XCTFail("Expected DomainMutationPolicyError.grantMissing from registered agent_run binding")
                } catch let error as DomainMutationPolicyError {
                    XCTAssertEqual(error, .grantMissing)
                    XCTAssertEqual(error.localizedDescription, DomainMutationPolicyError.grantMissing.localizedDescription)
                }

                // Confirm MCPDomainLongRunningToolProvider refuses with grantMissing before
                // invoking the underlying provider / Computer Use helper binding.
                let helperCalls = InvocationCounter()
                let provider = MCPDomainLongRunningToolProvider(
                    identity: runtime.identity,
                    policyStore: runtime.mutationPolicyStore,
                    interactionBroker: runtime.interactionBroker,
                    activityCenter: runtime.activityCenter
                )
                let wrapped = provider.wrapping(
                    MCPDomainToolBinding(definition: resolution.definition) { _ in
                        await helperCalls.increment()
                        return .object([:])
                    }
                )
                do {
                    _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(security) {
                        try await wrapped(computerUseArgs)
                    }
                    XCTFail("Expected DomainMutationPolicyError.grantMissing from long-running provider")
                } catch let error as DomainMutationPolicyError {
                    XCTAssertEqual(error, .grantMissing)
                    XCTAssertEqual(error.localizedDescription, DomainMutationPolicyError.grantMissing.localizedDescription)
                }
                let executedHelperCalls = await helperCalls.count
                XCTAssertEqual(executedHelperCalls, 0, "grantMissing must refuse before the Computer Use helper binding runs")

                await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
            }
        }

        func testComputerUseStartRefusesWhenDomainRoutingIsMissing() async throws {
            try await withFixture { fixture in
                let setup = try await self.installSession(
                    fixture,
                    allowsAgentExternalControlTools: true,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                    clientPid: nil,
                    bindDomainRouting: false
                )
                let manager = fixture.networkManager
                let transport = setup.transport
                let window = setup.window
                let runID = setup.runID
                defer {
                    setup.observer.saveDebounceTask?.cancel()
                }

                let securityProbe = SecurityContextProbe()
                await manager.debugSetObservedPeerPIDForTesting(Int(getpid()), connectionID: transport.connectionID)
                await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting { _, tool, _ in
                    if tool == MCPWindowToolName.agentRun {
                        await securityProbe.record(MCPDomainInvocationSecurityContext.current)
                    }
                }

                let args: [String: Any] = [
                    "op": "start",
                    "computer_use": true,
                    "message": "Read the window title.",
                    "_rawJSON": true
                ]

                let response = try await transport.callTool(name: MCPWindowToolName.agentRun, arguments: args)
                XCTAssertTrue(
                    response.rawJSON.contains(DomainMutationPolicyError.routingBindingUnavailable.localizedDescription),
                    "Missing domain routing must fail with routingBindingUnavailable: \(response.rawJSON)"
                )

                let capturedSecurity = await securityProbe.context
                let security = try XCTUnwrap(capturedSecurity)
                XCTAssertEqual(security.principal.assurance, .verifiedProcess)
                XCTAssertFalse(security.hasAuthoritativeRoutingContext)

                await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
            }
        }

        private struct InstalledSession {
            let transport: PersistentMCPTestEndpoint
            let window: WindowState
            let observer: AgentTabSession
            let runID: UUID
        }

        private func installSession(
            _ fixture: PersistentMCPTestFixture,
            allowsAgentExternalControlTools: Bool,
            restrictedTools: Set<String>,
            clientPid: Int?,
            bindDomainRouting: Bool = true
        ) async throws -> InstalledSession {
            let transport = try fixture.endpointA()
            let manager = fixture.networkManager
            let context = fixture.contextA
            let window = context.window
            let workspace = try XCTUnwrap(window.workspaceManager.workspaces.first { $0.id == context.workspaceID })
            _ = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
            if bindDomainRouting {
                try await fixture.registerDomainWorkspace(context)
            }
            let vm = window.agentModeViewModel
            let observer = vm.session(for: context.tabID)
            observer.selectedAgent = .claudeCode
            observer.hasLoadedPersistedState = true
            observer.oversight.autoWakeOnUpdates = false
            let runID = UUID()
            observer.installRunID(runID)
            _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: UUID(), on: observer, updateWorkspaceMetadata: true))
            observer.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(observer.qualifiedRestorationReadiness.isAuthoritative)
            WindowStatesManager.shared.attachAgentSessionLinkBridge()

            await manager.installClientConnectionPolicy(
                for: transport.clientName,
                windowID: window.windowID,
                restrictedTools: restrictedTools,
                oneShot: true,
                reason: "Computer Use start security transport regression",
                ttl: 60,
                tabID: context.tabID,
                runID: runID,
                additionalTools: nil,
                purpose: .agentModeRun,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools
            )
            let applied = await manager.debugApplyPendingPolicy(
                clientName: transport.clientName,
                connectionID: transport.connectionID,
                clientPid: clientPid,
                bootstrapClientName: "repoprompt_ce_cli_debug",
                sessionKey: "computer-use-transport-\(runID)",
                pidGateTimeout: 0.25,
                requireRunRouting: true
            )
            XCTAssertEqual(applied.outcome, "applied")
            _ = try await manager.debugListToolNames(for: transport.connectionID)
            if bindDomainRouting {
                let runtime = AppDomainRuntimeComposition.shared.runtime
                let registration = try await runtime.routingCoordinator.currentRegistration(connectionID: transport.connectionID)
                let outcome = await runtime.routingCoordinator.bind(
                    connection: registration,
                    binding: .runScoped(
                        runID: runID,
                        context: DomainContextIdentity(workspaceID: context.workspaceID, contextID: context.tabID)
                    ),
                    operationID: UUID()
                )
                XCTAssertTrue(
                    outcome.disposition == .applied || outcome.disposition == .unchanged,
                    outcome.diagnostic ?? "Domain run routing was not established"
                )
            }
            return InstalledSession(transport: transport, window: window, observer: observer, runID: runID)
        }

        private func withFixture(_ operation: (PersistentMCPTestFixture) async throws -> Void) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                do {
                    try await operation(fixture)
                    await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting(nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await AppDomainRuntimeComposition.shared.runtime.domainHost.debugSetBeforeProviderActivationForTesting(nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }
    }

    private actor SecurityContextProbe {
        var context: DomainToolInvocationSecurityContext?

        func record(_ context: DomainToolInvocationSecurityContext?) {
            self.context = context
        }

        func reset() {
            context = nil
        }
    }

    private actor InvocationCounter {
        private(set) var count = 0

        func increment() {
            count += 1
        }
    }
#endif
