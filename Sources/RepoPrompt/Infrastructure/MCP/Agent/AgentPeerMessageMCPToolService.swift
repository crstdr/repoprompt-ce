import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@MainActor
struct AgentPeerMessageMCPToolService {
    nonisolated static let unavailable = "Tool 'agent_message' is not available for this session."

    @MainActor
    private struct Peer {
        let window: WindowState
        let session: AgentTabSession
        let endpoint: DomainAgentSessionLinkEndpointIdentity

        var name: String {
            window.agentModeViewModel.resolvedSessionDisplayName(for: session.tabID)
        }
    }

    private static var visualWindows: [WindowState] {
        guard !WindowStatesManager.shared.isTerminating else { return [] }
        return WindowStatesManager.shared.allWindows.filter {
            !$0.isClosing && !$0.isPreparedSessionOwner && $0.nsWindow != nil
                && $0.workspaceManager.isInitialized && $0.workspaceManager.activeWorkspaceID != nil
        }
    }

    private static func eligible(window: WindowState, session: AgentTabSession, id: UUID) -> Peer? {
        guard session.purpose == nil, !session.isExcludedFromOverseerMessages, !session.isAwaitingWorkspaceAdoption,
              session.codexControllerTaskLabelKind != .explore,
              window.agentModeViewModel.linkExecutionRuntime.scope?.isRetiring == false,
              WindowStatesManager.shared.agentsMapVisualWindow(withID: window.windowID) === window,
              let target = try? window.agentModeViewModel.mcpResidentTarget(sessionID: id, requiringLoadedState: true, exactVisualWindow: window, knownSession: session)
        else { return nil }
        // Stashing can remove the compose tab before its live writer retires.
        guard target.endpoint.windowID == window.windowID,
              window.workspaceManager.modelRoutingTab(workspaceID: target.endpoint.workspaceID, tabID: session.tabID) != nil
        else { return nil }
        return Peer(window: window, session: session, endpoint: target.endpoint)
    }

    private static func resolve(_ id: UUID) -> Peer? {
        var match: (WindowState, AgentTabSession)?
        for window in visualWindows {
            do {
                guard let session = try window.agentModeViewModel.authoritativeLiveSession(for: id) else { continue }
                guard match == nil else { return nil }
                match = (window, session)
            } catch { return nil }
        }
        guard let (window, session) = match else { return nil }
        return eligible(window: window, session: session, id: id)
    }

    static func endpointIsEligible(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        resolve(endpoint.sessionID)?.endpoint == endpoint
    }

    static func pruneLiveQueues() {
        for window in visualWindows {
            window.agentModeViewModel.linkExecutionRuntime.prunePeerMessages()
        }
    }

    static func setEnabled(_ enabled: Bool) {
        let settings = GlobalSettingsStore.shared
        guard settings.agentMessagingEnabled() != enabled else { return }
        ServerNetworkManager.catalogAdvertisementDidChange()
        settings.setAgentMessagingEnabled(enabled)
        Task { await ServerNetworkManager.shared.broadcastToolListChanged() }
    }

    static func computerUseExclusionDidChange() {
        pruneLiveQueues()
        ServerNetworkManager.catalogAdvertisementDidChange()
        Task { await ServerNetworkManager.shared.broadcastToolListChanged() }
    }

    /// One census per window; establish ambiguity before considering peer eligibility.
    static func uniqueLiveCandidates<Window, Session>(
        in windows: [Window], census: (Window) -> [UUID: Result<Session?, Error>]
    ) -> [UUID: (Window, Session)] {
        var matches: [UUID: (Window, Session)] = [:]
        var ambiguous = Set<UUID>()
        for window in windows {
            for (id, result) in census(window) {
                switch result {
                case .failure: ambiguous.insert(id)
                case let .success(session?):
                    if matches.updateValue((window, session), forKey: id) != nil { ambiguous.insert(id) }
                case .success(nil): break
                }
            }
        }
        for id in ambiguous {
            matches.removeValue(forKey: id)
        }
        return matches
    }

    private static func directory(excluding sender: DomainAgentSessionLinkEndpointIdentity) -> [Value] {
        let matches = uniqueLiveCandidates(in: visualWindows) { window in
            // Candidate enumeration only; the authoritative census qualifies every match.
            let ids = Set(window.agentModeViewModel.sessions.values.compactMap(\.activeAgentSessionID))
            return window.agentModeViewModel.authoritativeLiveSessions(for: ids)
        }
        return matches.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
            guard id != sender.sessionID, let (window, session) = matches[id],
                  let peer = eligible(window: window, session: session, id: id) else { return nil }
            return .object([
                "session_id": .string(id.uuidString),
                "name": .string(peer.name),
                "workspace_name": .string(window.workspaceManager.activeWorkspace?.name ?? "Workspace"),
                "same_workspace": .bool(peer.endpoint.workspaceID == sender.workspaceID)
            ])
        }
    }

    static func execute(_ arguments: [String: Value], sender: DomainAgentSessionLinkEndpointIdentity?) async throws -> Value {
        guard !WindowStatesManager.shared.isTerminating else { throw MCPError.internalError("RepoPrompt is shutting down.") }
        guard GlobalSettingsStore.shared.agentMessagingEnabled(), let sender,
              let source = resolve(sender.sessionID), source.endpoint == sender
        else {
            throw MCPError.invalidParams(unavailable)
        }
        switch arguments["op"] {
        case .string("list"):
            guard Set(arguments.keys) == ["op"] else { throw MCPError.invalidParams("agent_message list accepts only op.") }
            return .object(["peers": .array(directory(excluding: sender))])
        case .string("send"):
            guard Set(arguments.keys).isSubset(of: ["op", "session_id", "message"]),
                  case let .string(rawID)? = arguments["session_id"], let id = UUID(uuidString: rawID),
                  case let .string(raw)? = arguments["message"]
            else {
                throw MCPError.invalidParams("agent_message send requires session_id and message strings.")
            }
            guard raw.utf8.count <= DomainAgentSessionLinkTextBudget.messageMaxBytes else {
                throw MCPError.invalidParams("agent_message message must be at most 16000 UTF-8 bytes.")
            }
            let body = AgentSessionLinkMessageEnvelope.sanitizedBody(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { throw MCPError.invalidParams("agent_message message must not be empty.") }
            guard id != sender.sessionID, let peer = resolve(id) else { throw MCPError.invalidParams(unavailable) }
            let metadata = AgentExternalInputMetadata(origin: .peerAgent, clientLabel: AgentPeerMessageEnvelope.sanitizedName(source.name), sourceSessionID: sender.sessionID)
            guard let rendered = AgentPeerMessageEnvelope.render(metadata: metadata, timestamp: Date(), body: body), rendered.utf8.count <= AgentSessionLinkMessageEnvelope.renderedMaxBytes else {
                throw MCPError.invalidParams("agent_message message is too large once escaped for delivery.")
            }
            let outcome = await peer.window.agentModeViewModel.linkExecutionRuntime.submitPeerMessage(.init(sender: sender, recipient: peer.endpoint, metadata: metadata, body: body))
            return try result(outcome)
        default: throw MCPError.invalidParams("agent_message op must be list or send.")
        }
    }

    private static func result(_ outcome: AgentPeerMessageOutcome) throws -> Value {
        switch outcome {
        case .sent: .object(["result": .string("sent")])
        case .queued(false): .object(["result": .string("queued")])
        case .queued(true): .object(["result": .string("queued"), "paused": .bool(true)])
        case let .refused(reason): .object(["result": .string("refused"), "reason": .string(reason.rawValue)])
        case .unavailable: throw MCPError.invalidParams(unavailable)
        case .notConfirmed: throw MCPError.internalError("agent_message: delivery not confirmed; the message may be recorded. Do not resend.")
        case .recordedNotStarted: throw MCPError.internalError("agent_message: message recorded, but the recipient did not start a turn. Do not resend.")
        case .notDelivered: throw MCPError.internalError("agent_message: not delivered; nothing was recorded.")
        }
    }
}
