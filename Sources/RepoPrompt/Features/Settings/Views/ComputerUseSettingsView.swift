import RepoPromptSettingsCore
import SwiftUI

@MainActor
struct ComputerUseSettingsView: View {
    @ObservedObject private var settings = GlobalSettingsStore.shared
    @ObservedObject var apiSettingsViewModel: APISettingsViewModel
    @State private var companionInstalled: Bool?
    @State private var runtimeStatus = "Checking Codex runtime…"

    var body: some View {
        Form {
            Section {
                Toggle("Enable Computer Use", isOn: Binding(
                    get: { settings.computerUseMasterEnabled },
                    set: { settings.setComputerUseMasterEnabled($0) }
                ))
                Text("Turning this off disarms Computer Use in RepoPrompt without changing your preferences.")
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

            Section {
                Toggle("Other chats (through a hidden Codex helper)", isOn: Binding(
                    get: { settings.scalarPreferences.agentMode?.computerUseSubagentEnabled ?? false },
                    set: { value in settings.updateAgentModeScalar(commit: true) { $0.computerUseSubagentEnabled = value } }
                ))
                if settings.scalarPreferences.agentMode?.computerUseSubagentEnabled == true {
                    helperModelPicker
                }
            }
            .disabled(!settings.computerUseMasterEnabled)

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

    private var helperModelPicker: some View {
        let available = apiSettingsViewModel.availableCodexModels
        let options = ComputerUseHelperModel.choices(in: available)
        let saved = settings.computerUseHelperPolicy.model
        let preferred = ComputerUseHelperModel.resolve(saved: nil, in: available)
        return Picker("Computer Use helper model", selection: Binding<String?>(
            get: { settings.computerUseHelperPolicy.model },
            set: { value in settings.updateAgentModeScalar(commit: true) { $0.computerUseModel = value } }
        )) {
            Text(preferred?.label ?? "Choose a model").tag(nil as String?)
            if let saved, !options.contains(where: { $0.id == saved }) {
                Text("Unavailable: \(saved)").tag(Optional(saved))
            }
            ForEach(options) { choice in
                Text(choice.label).tag(Optional(choice.id))
            }
        }
    }
}
