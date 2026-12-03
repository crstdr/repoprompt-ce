import RepoPromptSettingsCore
import SwiftUI

@MainActor
struct ComputerUseSettingsView: View {
    @ObservedObject private var settings = GlobalSettingsStore.shared
    @State private var companionInstalled: Bool?
    @State private var runtimeStatus = "Checking Codex runtime…"

    var body: some View {
        Form {
            Section {
                Toggle("Enable Computer Use", isOn: Binding(
                    get: { settings.computerUseMasterEnabled },
                    set: { settings.setComputerUseMasterEnabled($0) }
                ))
                Text("Turning this off disarms Computer Use in RepoPrompt without changing your Codex preference.")
                    .foregroundStyle(.secondary)
            }

            Section("Direct Codex") {
                Toggle("Codex chats (native)", isOn: Binding(
                    get: { settings.codexComputerUsePreferenceEnabled },
                    set: { settings.setCodexComputerUseEnabled($0) }
                ))
                .disabled(!settings.computerUseMasterEnabled)
                if settings.computerUseMasterEnabled, !settings.codexComputerUsePreferenceEnabled, settings.codexComputerUseEnabled() {
                    Text("A runtime override enables Computer Use for Codex chats.")
                        .foregroundStyle(.secondary)
                }
                Text("Use /computer-use in a Codex chat to let it control apps on your Mac. Grant Screen Recording and Accessibility permissions in macOS when prompted.")
                    .foregroundStyle(.secondary)
            }

            Section("Requirements") {
                LabeledContent("Computer Use companion", value: companionInstalled.map { $0 ? "Installed" : "Not installed" } ?? "Checking…")
                LabeledContent("Codex runtime") {
                    Text(runtimeStatus)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            let installed = await Task.detached(priority: .utility) {
                CodexNativeSessionController.computerUseClientPath() != nil
            }.value
            guard !Task.isCancelled else { return }
            companionInstalled = installed
            let message = await CodexComputerUseWorkflow.checkConfiguredRuntimeRequirement()
            guard !Task.isCancelled else { return }
            runtimeStatus = message ?? "OpenAI-signed Codex runtime"
        }
    }
}
