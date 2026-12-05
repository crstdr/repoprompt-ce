import Foundation
import RepoPromptDomainRuntime
import SwiftUI

/// Descriptive transcript data only. Never resolve opaque cursors through the execution runtime.
struct AgentSessionLinkCardPresentation: Equatable {
    let operation: String
    let firstSessionID: UUID?
    let targetCount: Int
    let laneName: String?

    var jumpSessionID: UUID? {
        targetCount == 1 ? firstSessionID : nil
    }

    func subtitle(displayName: String? = nil) -> String {
        if let firstSessionID {
            let name = Self.nonempty(displayName) ?? laneName ?? AgentMonitorSessionIDFormatter.short(firstSessionID)
            return targetCount > 1 ? "\(operation) · \(name) (+\(targetCount - 1))" : "\(operation) · \(name)"
        }
        if targetCount > 1 {
            return "\(operation) · \(targetCount) lanes"
        }
        if let laneName {
            return "\(operation) · \(laneName)"
        }
        return operation
    }

    static func build(argsJSON: String?, resultJSON: String? = nil, toolIsError: Bool? = nil) -> Self? {
        guard let args = ToolJSON.rawObject(from: argsJSON),
              let operation = nonempty(args["op"] as? String)
        else { return nil }

        let targetOps: Set = [
            "wait", "send", "steer", "poll", "read", "respond", "stop", "compact",
            "snooze_auto_wake", "retire_lane", "set_model", "cancel_pending_send"
        ]
        let isCreate = operation == "create_lane"
        let isTargetOp = targetOps.contains(operation)
        var firstID: UUID?
        var count = 0
        var laneName: String?
        if operation == "request_attention" {
            firstID = uuid(args["observer_session_id"])
            count = firstID == nil ? 0 : 1
        } else if isCreate {
            laneName = nonempty(args["session_name"] as? String)
        } else if isTargetOp {
            if let single = args["session_id"], !(single is NSNull) {
                firstID = uuid(single)
                count = 1
                if let many = args["session_ids"] as? [Any], !many.isEmpty {
                    // Conflicting explicit selectors cannot identify a single target.
                    count += many.count
                }
            } else if let many = args["session_ids"] as? [Any] {
                firstID = many.first.flatMap(uuid)
                count = many.count
            } else if let cursors = args["cursors"] as? [Any] {
                firstID = (cursors.first as? [String: Any]).flatMap { uuid($0["session_id"]) }
                count = cursors.count
            }
        }

        // Only a top-level receipt may supply a missing target; nested transcript text or
        // a multi-lane result is not evidence of a single destination.
        if isCreate || isTargetOp, firstID == nil, count <= 1,
           toolIsError != true, resultJSON != nil,
           ToolResultStatusResolver.resolve(toolIsError: toolIsError, raw: resultJSON, fallback: .neutral) != .failure,
           let result = ToolJSON.structuredResultObject(from: resultJSON),
           let resultID = uuid(result["session_id"])
        {
            firstID = resultID
            count = 1
            if isCreate {
                laneName = nonempty(result["session_name"] as? String) ?? laneName
            }
        }

        return Self(operation: operation, firstSessionID: firstID, targetCount: count, laneName: laneName)
    }

    private static func uuid(_ value: Any?) -> UUID? {
        nonempty(value as? String).flatMap(UUID.init(uuidString:))
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension EnvironmentValues {
    @Entry var agentSessionLinkPresentationVM: AgentModeViewModel? = nil
}

struct AgentSessionLinkToolCard: View {
    let item: AgentChatItem
    var showRunScopedToolCancel = false
    var cancelActiveToolsAction: (() -> Void)?

    @Environment(\.agentSessionLinkPresentationVM) private var viewModel
    @AgentTranscriptDisclosure("UnknownToolResultCard") private var isExpanded = false
    @State private var nameSnapshot: NameSnapshot?

    private struct NameSnapshot: Equatable {
        let sessionID: UUID
        let name: String?
    }

    var body: some View {
        let presentation = AgentSessionLinkCardPresentation.build(
            argsJSON: item.toolArgsJSON,
            resultJSON: item.toolResultJSON,
            toolIsError: item.toolIsError
        )
        let firstID = presentation?.firstSessionID
        let name = nameSnapshot?.sessionID == firstID ? nameSnapshot?.name : lookupName(firstID)
        let subtitle = presentation?.subtitle(displayName: name)
        let target = presentation?.jumpSessionID
        let title = toolDisplayName(for: normalizedToolCardName(item.toolName) ?? item.toolName)

        Group {
            if item.kind == .toolCall {
                ToolCallCard(
                    item: item,
                    title: title,
                    subtitle: subtitle,
                    oracleOpenContext: nil,
                    showRunScopedToolCancel: showRunScopedToolCancel,
                    cancelActiveToolsAction: cancelActiveToolsAction,
                    sessionLinkTarget: target
                )
            } else if let presentation {
                ToolCardContainer(
                    iconName: toolIcon(for: item.toolName),
                    iconColor: ToolCardAccentResolver.color(for: item.toolName),
                    title: title,
                    subtitle: presentation.subtitle(displayName: name),
                    status: ToolResultStatusResolver.resolve(toolIsError: item.toolIsError, raw: item.toolResultJSON, fallback: .neutral),
                    item: item,
                    headerTrailingView: target.map { target in
                        AnyView(HStack(spacing: 6) {
                            AgentSessionLinkJumpButton(sessionID: target)
                            MessageTimestampText(date: item.timestamp)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary.opacity(0.7))
                        })
                    },
                    isExpanded: $isExpanded
                )
            } else {
                UnknownToolResultCard(item: item, title: title)
            }
        }
        .onChange(of: firstID, initial: true) { _, id in
            refreshName(id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange, object: viewModel)) { _ in
            refreshName(firstID)
        }
    }

    private func lookupName(_ id: UUID?) -> String? {
        guard let id else { return nil }
        return viewModel?.sidebarCreatorDisplayNames[id]
    }

    private func refreshName(_ id: UUID?) {
        let updated = id.map { NameSnapshot(sessionID: $0, name: lookupName($0)) }
        if nameSnapshot != updated {
            nameSnapshot = updated
        }
    }
}

struct AgentSessionLinkJumpButton: View {
    let sessionID: UUID
    @Environment(\.navigateToLoadedAgentSession) private var navigateToLoadedAgentSession
    @State private var isOpening = false

    var body: some View {
        Button {
            guard !isOpening else { return }
            isOpening = true
            Task {
                defer { isOpening = false }
                await navigateToLoadedAgentSession(sessionID)
            }
        } label: {
            Label("Open", systemImage: "arrow.up.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .fixedSize()
        }
        .buttonStyle(.plain)
        .hoverTooltip("Open session \(sessionID.uuidString)")
        .accessibilityLabel("Open linked agent session")
        .disabled(isOpening)
    }
}
