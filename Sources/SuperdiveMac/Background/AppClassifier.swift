import AppKit
import Foundation
import SuperdiveCore

/// Reads what an app's bundle says about it, for `AppClass.classify` (docs/background-mode.md, "by app class").
public enum AppClassifier {
    /// Apps known to run on Electron, for those whose bundle doesn't show it: Discord's only holds an updater, which
    /// keeps the framework in Application Support.
    public static let electronBundleIDs: Set<String> = [
        "com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary", "com.tinyspeck.slackmacgap",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.todesktop.230313mzl4w4u92",
        "com.anthropic.claudefordesktop", "notion.id", "md.obsidian", "com.figma.Desktop", "com.linear",
        "org.whispersystems.signal-desktop", "com.postmanlabs.mac", "com.github.GitHubClient",
    ]

    static func isKnownElectron(_ bundleID: String?) -> Bool { bundleID.map(electronBundleIDs.contains) ?? false }

    /// The traits of the app bundle at `bundleURL`: its category, Catalyst or wrapped iOS app, Electron, Chromium (a
    /// listed browser, or any bundle that ships the Chromium engine: CEF apps like Spotify or OBS, and browsers the list
    /// doesn't know).
    public static func traits(bundleURL: URL?, bundleID: String?) -> AppTraits {
        var traits = AppTraits(bundleID: bundleID)
        if let bundleID { traits.isChromium = AXAccessibility.chromiumBundleIDs.contains(bundleID) }
        traits.isElectron = isKnownElectron(bundleID)
        guard let bundleURL else { return traits }
        let info = infoPlist(of: bundleURL)
        traits.category = info["LSApplicationCategoryType"] as? String
        traits.isCatalyst = info["UIDeviceFamily"] != nil || info["LSRequiresIPhoneOS"] as? Bool == true
            || isWrappedIOSApp(bundleURL)
        traits.isElectron = traits.isElectron || AXAccessibility.isElectron(bundleURL: bundleURL)
        // Electron ships the engine too; it keeps its own class.
        if !traits.isElectron, shipsChromium(bundleURL) { traits.isChromium = true }
        return traits
    }

    /// Whether a bundle ships the Chromium engine: the Chromium Embedded Framework, or Chromium's renderer helper app
    /// ("<Name> Helper (Renderer).app") in its Frameworks folder or in a framework's Helpers (Chrome, Edge, Brave). The
    /// framework's name alone says nothing ("Alfred Framework.framework" isn't Chromium).
    static func shipsChromium(_ bundleURL: URL) -> Bool {
        let manager = FileManager.default
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks")
        if manager.fileExists(atPath: frameworks.appendingPathComponent("Chromium Embedded Framework.framework").path) {
            return true
        }
        guard let items = try? manager.contentsOfDirectory(atPath: frameworks.path) else { return false }
        func hasRenderer(_ names: [String]) -> Bool { names.contains { $0.hasSuffix(" Helper (Renderer).app") } }
        if hasRenderer(items) { return true }
        return items.filter { $0.hasSuffix(".framework") }.contains { framework in
            let helpers = frameworks.appendingPathComponent(framework).appendingPathComponent("Helpers")
            return (try? manager.contentsOfDirectory(atPath: helpers.path)).map(hasRenderer) ?? false
        }
    }

    /// The class of a running app. `hasAXContent` is whether its target window's tree has anything under the window
    /// chrome, when read.
    public static func appClass(of app: AppInfo, sensitiveApps: [String], hasAXContent: Bool? = nil) -> AppClass {
        let running = NSRunningApplication(processIdentifier: app.pid)
        var traits = traits(bundleURL: running?.bundleURL, bundleID: app.bundleID ?? running?.bundleIdentifier)
        traits.hasAXContent = hasAXContent
        return AppClass.classify(traits, sensitiveApps: sensitiveApps)
    }

    static func infoPlist(of bundleURL: URL) -> [String: Any] {
        let url = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return [:]
        }
        return plist
    }

    /// An iOS app installed on a Mac: a thin wrapper whose real bundle sits in `Wrapper/` behind a `WrappedBundle` link.
    static func isWrappedIOSApp(_ bundleURL: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: bundleURL.appendingPathComponent("WrappedBundle").path)
            || manager.fileExists(atPath: bundleURL.appendingPathComponent("Wrapper").path)
    }
}
