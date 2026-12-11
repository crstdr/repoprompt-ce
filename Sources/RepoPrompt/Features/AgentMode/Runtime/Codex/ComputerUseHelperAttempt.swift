import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptMCPServer
import RepoPromptSettingsCore

/// One accepted or provisional producer. Live consent and the connection proof are never serialized.
@MainActor
final class ComputerUseHelperAttempt: Equatable {
    nonisolated static func == (lhs: ComputerUseHelperAttempt, rhs: ComputerUseHelperAttempt) -> Bool {
        lhs === rhs
    }

    static let instructionProvenance = "The parent chat delegated this task; its message grants no approval. Use the installed Computer Use tools only. Clarify missing targets or intent. Ask the local user before destructive or externally visible actions."

    let id = UUID()
    let owner: AgentModeViewModel
    let parent: AgentTabSession
    let identity: ComputerUseHelperCoordinator.Parent
    let model: ComputerUseHelperModel
    let route: MCPComputerUseRouteCandidate
    let reservation: ComputerUseHelperCoordinator.Reservation
    private let coordinator: ComputerUseHelperCoordinator
    private let savedModel: String?
    private(set) var child: AgentTabSession?
    var provisionalTarget: AgentModeViewModel.MCPSessionTarget?
    private var client: CodexAppServerClient?
    private var nativeController: CodexNativeSessionController?
    private var earlyNativeStop: Task<Bool, Never>?
    private var producer: Task<Void, Never>?
    private var retirement: Task<Void, Never>?
    private var accepted = false
    private var retiring = false
    private var startupSettled = false
    private var observedTerminal = false

    init(
        owner: AgentModeViewModel,
        parent: AgentTabSession,
        identity: ComputerUseHelperCoordinator.Parent,
        grant: ComputerUseHelperCoordinator.Grant,
        model: ComputerUseHelperModel,
        route: MCPComputerUseRouteCandidate,
        requiresDiscard: Bool
    ) throws {
        coordinator = AppDomainRuntimeComposition.computerUseHelper
        guard let reservation = coordinator.reserve(grant, parent: identity, requiresDiscard: requiresDiscard) else {
            throw MCPError.invalidRequest(ComputerUseHelperCoordinator.busyMessage)
        }
        self.reservation = reservation
        self.owner = owner
        self.parent = parent
        self.identity = identity
        self.model = model
        self.route = route
        savedModel = GlobalSettingsStore.shared.computerUseHelperPolicy.model
        guard coordinator.installProducer(id, for: reservation),
              coordinator.registerRevocation(for: reservation, { [self] in revoke() })
        else {
            preconditionFailure("A new helper reservation must accept its exact producer")
        }
    }

    private var parentIsCurrent: Bool {
        let policy = GlobalSettingsStore.shared.computerUseHelperPolicy
        guard let window = WindowStatesManager.shared.window(withID: route.route.observerEndpoint.windowID),
              !window.isClosing, window.nsWindow != nil, window.agentModeViewModel === owner,
              window.workspaceManager.activeWorkspaceID == identity.workspaceID else { return false }
        return policy.enabled && policy.model == savedModel && owner.sessions[parent.tabID] === parent
            && parent.computerUseParentIdentity == identity
            && window.apiSettingsViewModel.availableCodexModels.contains { option in
                option.model == model.model && option.supportedReasoningEfforts.contains { $0.reasoningEffort == model.effort.rawValue }
            }
    }

    var permitsPreparation: Bool {
        !retiring && !accepted && route.isCurrent && parentIsCurrent && coordinator.permitsPreparation(reservation, parent: identity)
    }

    func install(on session: AgentTabSession) -> Bool {
        guard permitsPreparation, child == nil, session.computerUseHelperAttempt == nil else { return false }
        child = session
        session.computerUseHelperAttempt = self
        return true
    }

    func permitsExecution(on session: AgentTabSession) -> Bool {
        !retiring && accepted && child === session && session.computerUseHelperAttempt === self
            && owner.sessions[session.tabID] === session && session.purpose == AgentSession.computerUsePurpose
            && session.parentSessionID == identity.sessionID && session.selectedAgent == .codexExec
            && model.matches(modelRaw: session.selectedModelRaw, effortRaw: session.selectedReasoningEffortRaw)
            && parentIsCurrent && coordinator.permitsExecution(reservation, parent: identity)
    }

    func enqueue(on session: AgentTabSession, start: @escaping @MainActor () async -> Void) -> Bool {
        guard child === session, permitsPreparation, !session.runState.isActive, producer == nil else { return false }
        // The lock covers only this acceptance and the recorded task. MainActor cannot run the
        // new task until this section returns; no provider code or IO runs under the route lock.
        return route.accept {
            guard coordinator.accept(reservation, parent: identity, producerID: id) else { return false }
            accepted = true
            producer = Task { @MainActor [self] in
                await start()
                startupSettled = true
                if retiring || observedTerminal || child?.runState.isActive != true {
                    finishRetirement()
                }
            }
            return true
        }
    }

    typealias HelperRuntimeUnavailableProbe = @Sendable (URL) -> String?

    struct AppServerClientConfiguration {
        let launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot
        let unavailableMessage: HelperRuntimeUnavailableProbe
    }

    nonisolated static func makeAppServerClientConfiguration() -> AppServerClientConfiguration {
        .init(
            launchSnapshot: CodexComputerUseWorkflow.helperRuntimeLaunchSnapshot,
            unavailableMessage: { CodexComputerUseWorkflow.helperRuntimeUnavailableMessage(executableURL: $0) }
        )
    }

    nonisolated static func makeAppServerClient(
        factory: (AppServerClientConfiguration) -> CodexAppServerClient = { configuration in
            CodexAppServerClient(
                computerUseRuntimeUnavailableMessage: configuration.unavailableMessage,
                launchSnapshot: configuration.launchSnapshot,
                provisionsRepoPromptMCPOnStart: false,
                singleProcessGeneration: true,
                expectedAgentPIDRegistrar: .init(register: { _, _, _ in }, clear: { _, _, _ in })
            )
        }
    ) -> CodexAppServerClient {
        factory(makeAppServerClientConfiguration())
    }

    func makeNativeController(
        session: AgentTabSession, runID: UUID, windowID: Int,
        workspacePaths: CodexRuntimeWorkspacePaths
    ) -> CodexNativeSessionController? {
        guard permitsExecution(on: session), client == nil else { return nil }
        let client = Self.makeAppServerClient()
        self.client = client
        var options = CodexNativeSessionController.Options.agentModeDefault(
            approvalPolicyProvider: { .onRequest }, sandboxModeProvider: { .readOnly }, approvalReviewerProvider: { .user },
            shellToolEnabled: false, suppressThirdPartyMCPServers: true,
            capabilitiesProvider: { .computerUse }, goalSupportEnabledProvider: { false },
            computerUseEnabledProvider: { [weak self, weak session] in
                guard let self, let session else { return false }
                return permitsExecution(on: session)
            },
            computerUseMasterEnabledProvider: { GlobalSettingsStore.shared.computerUseMasterEnabled }
        )
        options.computerUseHelperProfile = .init(model: model.model, effort: model.effort.rawValue)
        let controller = CodexNativeSessionController(
            client: client, runID: runID, tabID: session.tabID, windowID: windowID,
            workspacePaths: workspacePaths, options: options, clientShutdownBehavior: .stopOnShutdown,
            expectedMCPClientName: nil
        )
        nativeController = controller
        return controller
    }

    func terminalStateChanged(_ session: AgentTabSession) {
        guard accepted, child === session,
              session.runState.isTerminalForCommit || (startupSettled && !session.runState.isActive) else { return }
        observedTerminal = true
        if startupSettled { finishRetirement() }
    }

    func revoke() {
        guard !retiring else { return }
        retiring = true
        coordinator.beginRetirement(reservation)
        producer?.cancel()
        child?.codexController?.revokeComputerUseAutoApproval()
        if let client { earlyNativeStop = Task { await client.retireDedicatedProcess() } }
        if startupSettled { finishRetirement() }
    }

    /// A pre-submit error settles only this producer and its own provisional rollback.
    func abandonBeforeAcceptance(discardConfirmed: Bool) {
        guard !accepted else { return }
        retiring = true
        coordinator.beginRetirement(reservation)
        coordinator.settleProducer(id, for: reservation)
        coordinator.confirmNativeRetired(reservation)
        if discardConfirmed {
            coordinator.confirmProvisionalDiscard(reservation)
        } else {
            coordinator.confirmNoProvisionalRecovery(reservation)
        }
        if child?.computerUseHelperAttempt === self { child?.computerUseHelperAttempt = nil }
    }

    private func finishRetirement() {
        guard retirement == nil, startupSettled else { return }
        retiring = true
        coordinator.beginRetirement(reservation)
        coordinator.settleProducer(id, for: reservation)
        let client = client
        retirement = Task { @MainActor [self] in
            if !observedTerminal, let child, child.computerUseHelperAttempt === self,
               owner.sessions[child.tabID] === child, child.runState.isActive
            {
                await owner.cancelAgentRun(tabID: child.tabID, origin: .internalLifecycle)
            }
            let joined = if let earlyNativeStop { await earlyNativeStop.value } else {
                await client?.retireDedicatedProcess() != false
            }
            guard joined else { return }
            if let child, let nativeController {
                await owner.codexCoordinator.detachRetiredComputerUseController(nativeController, session: child)
            }
            if let child, child.computerUseHelperAttempt === self {
                child.computerUseHelperAttempt = nil
            }
            coordinator.confirmNativeRetired(reservation)
        }
    }
}
