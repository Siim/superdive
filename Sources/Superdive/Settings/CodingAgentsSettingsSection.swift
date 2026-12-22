import AppKit
import Observation
import SwiftUI
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.CodingAgentSettings
import enum SuperdiveCore.CodingAgentSetup

/// Who is connected through `superdive mcp`, for Settings.
@MainActor
@Observable
final class CodingAgentsState {
    /// Names as the clients give them, cleaned, one for each connection.
    var clients: [String] = []
    /// Why agents can't connect although the setting is on.
    var problem: String?

    /// "Claude Code, Codex (2)".
    var connected: String {
        Dictionary(grouping: clients, by: { $0 }).sorted { $0.key < $1.key }
            .map { $0.value.count > 1 ? "\($0.key) (\($0.value.count))" : $0.key }.joined(separator: ", ")
    }
}

/// Settings > Coding agents: whether they may use Superdive, how to set each one up, and who is here now.
struct CodingAgentsSettingsSection: View {
    @Binding var settings: CodingAgentSettings
    let state: CodingAgentsState
    /// Superdive's own program, which the agent starts with `mcp`.
    var program = Bundle.main.executableURL?.path ?? "/Applications/Superdive.app/Contents/MacOS/Superdive"
    @State private var copied: CodingAgentSetup?
    @State private var copiedTask: Task<Void, Never>?

    var body: some View {
        Section {
            Toggle("Let coding agents use Superdive", isOn: $settings.enabled)
                .help("Claude Code, Codex and others can then test the apps they build: click, type and check what a window shows.")
            if settings.enabled {
                LabeledContent("Connected") {
                    Text(state.clients.isEmpty ? "None now" : state.connected).foregroundStyle(.secondary)
                }
                if let problem = state.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if CodingAgentSetup.isTemporary(program: program) {
                    Label("Move Superdive to your Applications folder and open it from there first.",
                          systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    LabeledContent("Set up") {
                        HStack {
                            ForEach(CodingAgentSetup.allCases, id: \.self) { setup in
                                Button(copied == setup ? "Copied" : setup.title) { copy(setup) }.help(setup.help)
                            }
                        }
                    }
                    if let copied { Text(copied.help).font(.callout).foregroundStyle(.secondary) }
                }
            }
        } header: {
            Text("Coding agents")
        } footer: {
            Text("An agent's task shows on the HUD with its name. Sending, deleting, paying and posting wait for your click, "
                 + "Stop and Escape twice work as always, and what you ask for goes first. Agents never see terminals, "
                 + "password managers or System Settings. A picture of a window goes only to the agent that asked for it.")
        }
        .onDisappear { copiedTask?.cancel() }
    }

    private func copy(_ setup: CodingAgentSetup) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(setup.text(program: program), forType: .string)
        copied = setup
        Announcer.announce("Copied")
        copiedTask?.cancel()
        copiedTask = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            copied = nil
        }
    }
}
