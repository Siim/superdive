import struct SuperdiveCore.HiddenApp
import struct SuperdiveCore.PilotSettings

/// Settings › Hidden apps: one list of apps, each with "Never show" (`AppPreferences.hiddenApps`) and "Always ask"
/// (`PilotSettings.sensitiveApps`).
enum HiddenAppsList {
    struct Row: Identifiable, Equatable {
        var app: HiddenApp
        var neverShow: Bool
        var alwaysAsk: Bool
        /// Superdive asks in this app whatever the settings say (`PilotSettings.builtInSensitiveApps`).
        var asksAnyway: Bool
        var id: String { app.id }
    }

    /// The password managers Superdive offers to hide when they are on this Mac.
    static let passwordManagers = PilotSettings.passwordManagers

    /// What the list shows, by name: every app with a switch on, those that are always asked about when they are on this
    /// Mac, and `added`, apps whose switches were all turned off since Settings opened (a row doesn't vanish under the
    /// pointer). `installed` says what an app on this Mac is called, by its bundle ID.
    static func rows(hidden: [HiddenApp], sensitive: [String], added: [HiddenApp], installed: [String: String],
                     builtIn: [String] = PilotSettings.builtInSensitiveApps) -> [Row] {
        var apps: [String: HiddenApp] = [:]
        func add(_ app: HiddenApp) { if apps[app.id] == nil { apps[app.id] = app } }
        hidden.forEach(add)
        added.forEach(add)
        for bundleID in sensitive + builtIn {
            if let name = installed[bundleID] {
                add(HiddenApp(bundleID: bundleID, name: name))
            } else if !builtIn.contains(bundleID) {
                add(HiddenApp(bundleID: bundleID, name: bundleID))
            }
        }
        return apps.values.map { app in
            let asksAnyway = asks(app, in: builtIn)
            return Row(app: app, neverShow: hidden.contains { $0.covers(app.bundleID) },
                       alwaysAsk: asksAnyway || asks(app, in: sensitive), asksAnyway: asksAnyway)
        }
        .sorted { ($0.app.name.lowercased(), $0.id) < ($1.app.name.lowercased(), $1.id) }
    }

    /// The password managers on this Mac that Superdive can still see.
    static func suggestions(hidden: [HiddenApp], installed: [String: String]) -> [HiddenApp] {
        passwordManagers.compactMap { bundleID in
            guard let name = installed[bundleID], !hidden.contains(where: { $0.covers(bundleID) }) else { return nil }
            return HiddenApp(bundleID: bundleID, name: name)
        }
    }

    /// The bundle IDs whose names the section needs.
    static func toLookUp(sensitive: [String]) -> [String] {
        sensitive + PilotSettings.builtInSensitiveApps
    }

    static func hiding(_ app: HiddenApp, _ on: Bool, in hidden: [HiddenApp]) -> [HiddenApp] {
        if on { return hidden.contains { $0.covers(app.bundleID) } ? hidden : hidden + [app] }
        return hidden.filter { !$0.covers(app.bundleID) }
    }

    static func asking(_ app: HiddenApp, _ on: Bool, in sensitive: [String]) -> [String] {
        if on { return asks(app, in: sensitive) ? sensitive : sensitive + [app.bundleID] }
        return sensitive.filter { !HiddenApp(bundleID: $0, name: "").covers(app.bundleID) }
    }

    private static func asks(_ app: HiddenApp, in list: [String]) -> Bool {
        list.contains { HiddenApp(bundleID: $0, name: "").covers(app.bundleID) }
    }

    static let footer = """
        Never show: Superdive doesn't see the app's windows, text or name, and never clicks or types in it. A task that \
        needs it asks you first. You can also say "Hide Signal from Superdive".
        Always ask: every click, scroll, key press and typed text there waits for your OK. With Never ask (fully \
        automatic), your own tasks don't wait.
        A website can't be hidden, only the whole browser. A hidden app's notifications, and its icons in the Dock and the \
        menu bar, may still show.
        """
}
