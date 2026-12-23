import Foundation

/// The one place that says whether a coding agent may look at an app, or have Superdive work in it: `see`, `check`,
/// `steps` and `do` all ask here, before the first look and again wherever a task finds itself.
public enum AgentAccess {
    /// Why not, in words for the agent; nil when it may. `owners`: the bundle IDs of the apps that own what is looked at
    /// or acted on, when they may differ from `app` (a menu-bar item, a panel on top).
    public static func refusal(for app: AppInfo?, owners: [String?] = [], sensitiveApps: [String]) -> String? {
        if app?.isHiddenApp == true { return hiddenRefusal }
        let ids = ([app?.bundleID, app?.ownerBundleID] + owners).compactMap { $0 }
        if ids.contains(where: { isSuperdive($0) }) {
            return "Superdive doesn't show or use its own windows for coding agents."
        }
        let sensitive = sensitiveApps + PilotSettings.builtInSensitiveApps
        guard ids.contains(where: { AppClass.isSensitive($0, in: sensitive) }) else { return nil }
        let kinds = "(terminals, password managers and system settings are)"
        // Not the app itself: "Safari is a private app" would be wrong with a password manager's panel over it.
        guard [app?.bundleID, app?.ownerBundleID].contains(where: { AppClass.isSensitive($0 ?? "", in: sensitive) }) else {
            return "A private app \(kinds) is on top or has the keyboard. "
                + "Superdive never looks at it or works in it for a coding agent."
        }
        let name = app.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? "That app"
        return "\(name) is a private app \(kinds). Superdive never looks at it or works in it for a coding agent."
    }

    /// For an app the user hides from Superdive (`HiddenApps`). Without its name: the agent isn't told what is hidden.
    public static let hiddenRefusal = "The user hides an app from Superdive that this needs, or that is in the way. "
        + "Superdive never looks at it or works in it for a coding agent."

    static func isSuperdive(_ bundleID: String) -> Bool {
        bundleID == superdiveBundleID || bundleID.hasPrefix(superdiveBundleID + ".")
    }

    public static let superdiveBundleID = "com.haugas.superdive"
}
