import AppKit
import SuperdiveCore
import SuperdiveMac
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Hidden apps: which apps Superdive never sees, and in which it asks before each step (`HiddenAppsList`).
struct HiddenAppsSection: View {
    @Bindable var settings: SettingsStore
    /// What the apps on this Mac are called, by bundle ID. Read once, off the main thread, when the section appears.
    @State private var installed: [String: String] = [:]
    /// Apps shown since Settings opened: a row stays when both its switches go off.
    @State private var added: [HiddenApp] = []
    @State private var running: [HiddenApp] = []
    @State private var choosing = false

    private var rows: [HiddenAppsList.Row] {
        HiddenAppsList.rows(hidden: settings.app.hiddenApps, sensitive: settings.pilot.sensitiveApps, added: added,
                            installed: installed)
    }

    var body: some View {
        Section {
            let suggested = HiddenAppsList.suggestions(hidden: settings.app.hiddenApps, installed: installed)
            if !suggested.isEmpty {
                LabeledContent("Password managers on this Mac: \(suggested.map(\.name).formatted(.list(type: .and)))") {
                    Button("Hide from Superdive") { suggested.forEach { setHidden($0, true) } }
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("App")
                    Text("Never show").gridColumnAlignment(.center)
                    Text("Always ask").gridColumnAlignment(.center)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
                ForEach(rows) { row in
                    GridRow {
                        Text(row.app.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Toggle("Never show \(row.app.name) to Superdive", isOn: Binding(
                            get: { row.neverShow }, set: { setHidden(row.app, $0) }))
                        Toggle("Always ask before acting in \(row.app.name)", isOn: Binding(
                            get: { row.alwaysAsk }, set: { setAsks(row.app, $0) }))
                            .disabled(row.asksAnyway)
                            .help(row.asksAnyway ? "\(row.app.name) is always on this list." : "")
                    }
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                }
            }
            Menu("Hide an App…") {
                ForEach(running.filter { app in !settings.app.hiddenApps.contains { $0.covers(app.bundleID) } }) { app in
                    Button(app.name) { setHidden(app, true) }
                }
                Divider()
                Button("Choose…") { choosing = true }
            }
            .fixedSize()
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.application], allowsMultipleSelection: true) { result in
                for url in (try? result.get()) ?? [] {
                    if let app = InstalledApps.app(at: url) { setHidden(app, true) }
                }
            }
            .fileDialogDefaultDirectory(URL(fileURLWithPath: "/Applications"))
        } header: {
            Text("Hidden apps")
        } footer: {
            Text(HiddenAppsList.footer)
        }
        .task {
            let wanted = HiddenAppsList.toLookUp(sensitive: settings.pilot.sensitiveApps)
            installed = await Task.detached { InstalledApps.names(ofApps: wanted) }.value
            running = await Task.detached { InstalledApps.runningNow() }.value
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            running = InstalledApps.runningNow()
        }
    }

    private func keep(_ app: HiddenApp) {
        if !added.contains(where: { $0.id == app.id }) { added.append(app) }
    }

    private func setHidden(_ app: HiddenApp, _ on: Bool) {
        keep(app)
        settings.app.hiddenApps = HiddenAppsList.hiding(app, on, in: settings.app.hiddenApps)
    }

    private func setAsks(_ app: HiddenApp, _ on: Bool) {
        keep(app)
        settings.pilot.sensitiveApps = HiddenAppsList.asking(app, on, in: settings.pilot.sensitiveApps)
    }
}
