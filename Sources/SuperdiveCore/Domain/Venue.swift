import CoreGraphics
import Foundation

// Background mode (docs/background-mode.md): a task runs either in front, as always, or in one window of one other app
// that may be covered or inactive, through Accessibility and events posted to that app's process.

/// One window of one app that a background task acts in.
public struct TargetWindow: Sendable, Equatable {
    public var app: AppInfo
    /// CGWindowID: also SCWindow.windowID, NSEvent.windowNumber and CGEvent field 51. Never match by title: TextEdit's
    /// autosave renamed "Untitled 9" to "Untitled 9.rtf" (measured).
    public var windowID: UInt32

    public init(app: AppInfo, windowID: UInt32) {
        self.app = app
        self.windowID = windowID
    }
}

/// Where a task runs. A task has one venue at a time.
public enum Venue: Sendable, Equatable {
    case foreground
    /// Never an app the user is in (frontmost, or holding the system-wide AX focus).
    case background(TargetWindow)

    public var target: TargetWindow? {
        if case .background(let target) = self { return target }
        return nil
    }
}

/// What kind of app a target is, from its bundle (and, for `opaque`, its Accessibility tree). Decides what background
/// mode may try in it (`BackgroundPolicy`).
public enum AppClass: String, Codable, Sendable, Equatable, CaseIterable {
    /// AppKit, or SwiftUI on AppKit (Calculator, TextEdit). Measured.
    case appKit
    /// Safari and other WebKit browsers. Web content takes AXPress and focused keys, never posted mouse events.
    case webKit
    /// Chrome, Edge, Brave and the other Chromium browsers. Not measured.
    case chromium
    /// Slack, Discord, VS Code. Not measured.
    case electron
    /// Catalyst, or an iOS app on the Mac. Not measured.
    case catalyst
    /// A game: front only, by design.
    case game
    /// Nothing under the window chrome Superdive can read (Metal or canvas apps, VMs, Screen Sharing): front only.
    case opaque
    /// One of `PilotSettings.sensitiveApps`: front only, by policy (the user watches every action there).
    case sensitive

    /// Classes whose background behaviour no probe has measured. They run in front.
    public static let unmeasured: Set<AppClass> = [.chromium, .electron, .catalyst]

    /// Classes that never run in the background, whatever else holds.
    public static let frontOnly: Set<AppClass> = [.game, .opaque, .sensitive]
}

/// What the bundle of an app says about it, read by SuperdiveMac (`AppClassifier`).
public struct AppTraits: Sendable, Equatable {
    public var bundleID: String?
    /// `LSApplicationCategoryType`, e.g. "public.app-category.games".
    public var category: String?
    /// A Chromium browser (the bundle IDs whose Accessibility tree Superdive switches on).
    public var isChromium: Bool
    /// Ships `Electron Framework.framework`, or is known to run on it (Discord's app fetches the framework later).
    public var isElectron: Bool
    /// Has `UIDeviceFamily` in its Info.plist, or is an iOS app wrapped for the Mac (`WrappedBundle`).
    public var isCatalyst: Bool
    /// Whether the target window's Accessibility tree has anything under its window chrome; nil when not read yet.
    public var hasAXContent: Bool?

    public init(bundleID: String? = nil, category: String? = nil, isChromium: Bool = false, isElectron: Bool = false,
                isCatalyst: Bool = false, hasAXContent: Bool? = nil) {
        self.bundleID = bundleID
        self.category = category
        self.isChromium = isChromium
        self.isElectron = isElectron
        self.isCatalyst = isCatalyst
        self.hasAXContent = hasAXContent
    }
}

extension AppClass {
    /// Safari and its preview, whose web content is WebKit (measured: AXPress and focused keys work, posted mouse
    /// events never reach the page).
    public static let webKitBundleIDs: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]

    /// Apps that show another computer's screen or a virtual machine: their windows are pixels from elsewhere, with no
    /// controls to read. Front only, like games.
    public static let remoteDisplayBundleIDs: Set<String> = [
        "com.apple.ScreenSharing", "com.parallels.desktop.console", "com.vmware.fusion", "com.utmapp.UTM",
        "org.virtualbox.app.VirtualBox", "com.microsoft.rdc.macos", "com.microsoft.rdc.osx.beta",
    ]

    /// Whether `category` is games or one of the game subcategories ("public.app-category.action-games", …).
    public static func isGameCategory(_ category: String?) -> Bool {
        guard let category = category?.lowercased() else { return false }
        if category == "public.app-category.games" { return true }
        return category.hasPrefix("public.app-category.") && category.hasSuffix("-games")
    }

    /// Whether `bundleID` is one of `sensitiveApps`, or an app shipped inside one.
    public static func isSensitive(_ bundleID: String?, in sensitiveApps: [String]) -> Bool {
        guard let bundleID else { return false }
        return sensitiveApps.contains { isBundleID(bundleID, within: $0) }
    }

    /// The one rule for the user's lists of apps: `bundleID` is `entry`, or an app shipped inside it
    /// ("com.apple.Passwords.MenuBarExtra" under "com.apple.Passwords"). In any case, as macOS has it, and with the spaces
    /// around what somebody typed left out.
    static func isBundleID(_ bundleID: String, within entry: String) -> Bool {
        func lowered(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }
        let id = bundleID.utf8, entry = entry.trimmingCharacters(in: .whitespacesAndNewlines).utf8, dot = UInt8(ascii: ".")
        guard !entry.isEmpty, entry.count <= id.count, zip(id, entry).allSatisfy({ lowered($0) == lowered($1) }) else { return false }
        return entry.count == id.count || id.dropFirst(entry.count).first == dot || entry.last == dot
    }

    /// The class of an app, strictest first: sensitive (settings), game (category), remote displays and apps with no
    /// readable controls (opaque), then catalyst, chromium, electron, webKit and appKit.
    public static func classify(_ traits: AppTraits, sensitiveApps: [String]) -> AppClass {
        if isSensitive(traits.bundleID, in: sensitiveApps) { return .sensitive }
        if isGameCategory(traits.category) { return .game }
        if let bundleID = traits.bundleID, remoteDisplayBundleIDs.contains(bundleID) { return .opaque }
        if traits.hasAXContent == false { return .opaque }
        if traits.isCatalyst { return .catalyst }
        if traits.isChromium { return .chromium }
        if traits.isElectron { return .electron }
        if let bundleID = traits.bundleID, webKitBundleIDs.contains(bundleID) { return .webKit }
        return .appKit
    }
}

/// How one action is carried out in the background.
public enum Technique: String, Sendable, Equatable, CaseIterable {
    /// AXPress on an element of the target window. Never on a menu-bar item, pop-up button or menu button.
    case axPress
    /// AXPress on an enabled menu item found by its path or its command character, without opening its menu.
    case axMenuItem
    /// AXFocused = true on the element that should take keys, checked again until the app's own focus is there.
    case axFocus
    /// AXValue, or AXSelectedTextRange for Select All, set on a field (not a document).
    case axSetValue
    /// AXSelectedText set at the caret of a field (not a document).
    case axInsertText
    /// Select All, Copy, Cut or Paste done with Accessibility on the task's own clipboard, since the menu commands are
    /// disabled in the background. Never reads into or writes the user's clipboard.
    case axEditCommand
    /// Key events posted to the app's process with the target window in field 51. They reach the app's key window
    /// whatever field 51 says (measured), so only a target that is its app's key and main window gets them.
    case postedKeys
    /// A mouse click posted to the app's process with field 51 and the window location set (private). Native views that
    /// accept first mouse only, and only once the launch self-test passed.
    case postedClick
}

/// Thrown before anything happened: the step can't be done in the background. It is safe to do it in front instead.
public struct NeedsForeground: Error, Sendable, Equatable, CustomStringConvertible {
    /// A short clause for "This step needs <App> in front: <reason>."
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public var description: String { "Needs the app in front: \(reason)" }
}

/// Thrown after acting, when the effect can't be confirmed (an asynchronous menu press with nothing to show within
/// 1 s). The step is never fired again. It re-plans with "fired, outcome unknown", as typing does today.
public struct OutcomeUnknown: Error, Sendable, Equatable, CustomStringConvertible {
    public var technique: Technique

    public init(technique: Technique) {
        self.technique = technique
    }

    public var description: String { "Fired with \(technique.rawValue); the outcome is unknown." }
}

/// Thrown when an action has to end the task there and then, for a reason the user should read as it is (a background app
/// took the keyboard: `FocusStolen`). It may have happened, so the step is never tried again.
public protocol TaskEnding: Error {
    /// Whole sentences for the user, naming the app.
    var endingMessage: String { get }
}

/// What the drawn agent cursor shows at its point before a background action.
public enum AgentGesture: String, Sendable, Equatable, CaseIterable {
    case move, press, type, menu
}

/// Eyes, Accessibility and Hands for one venue.
public struct VenuePorts: Sendable {
    public var eyes: any Eyes
    public var accessibility: any Accessibility
    public var hands: any Hands

    public init(eyes: any Eyes, accessibility: any Accessibility, hands: any Hands) {
        self.eyes = eyes
        self.accessibility = accessibility
        self.hands = hands
    }
}

/// Where tasks run, and the ports for each place. Implemented in SuperdiveMac.
public protocol Stage: Sendable {
    /// A usable window of `app`: its main window if that isn't minimized, else nil.
    func target(in app: AppInfo) async -> TargetWindow?
    /// The NSWorkspace frontmost pid and the system-wide AXFocusedApplication pid.
    func userPIDs() async -> Set<Int32>
    func appClass(of app: AppInfo) async -> AppClass
    /// The same, knowing the window: `.opaque` when it shows nothing Superdive can read. Defaults to the app's class.
    func appClass(in target: TargetWindow) async -> AppClass
    /// Eyes, Accessibility and Hands for a venue. `.foreground` returns today's adapters unchanged.
    func ports(for venue: Venue) -> VenuePorts
    /// After the user's OK: activates the target (NSRunningApplication.activate, then AX frontmost, as openApp does).
    func bringForward(_ target: TargetWindow) async -> Bool
}

extension Stage {
    public func appClass(in target: TargetWindow) async -> AppClass { await appClass(of: target.app) }
}
