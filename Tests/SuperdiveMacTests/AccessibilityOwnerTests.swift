import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import SuperdiveMac

/// Which app owns an element. No Accessibility messages: the pid comes from the element reference itself, and no
/// element of another app is ever read.
@Suite struct AccessibilityOwnerTests {
    /// A running app with a bundle ID that isn't this test process (whose runner has none): the Dock when it runs.
    private static func otherApp() throws -> NSRunningApplication {
        let running = NSWorkspace.shared.runningApplications
        return try #require(running.first { $0.bundleIdentifier == "com.apple.dock" }
            ?? running.first { $0.bundleIdentifier != nil && $0.processIdentifier != getpid() })
    }

    @Test func anElementsOwnerIsTheAppOfItsProcess() throws {
        let app = try Self.otherApp()
        let expected = AXAccessibility.owningAppBundleID(bundleURL: app.bundleURL, bundleID: app.bundleIdentifier)
        // A nil on both sides would prove nothing.
        try #require(expected != nil)
        let ax = AXAccessibility()
        let element = AXUIElementCreateApplication(app.processIdentifier)
        #expect(ax.queue.sync { ax.ownerBundleID(of: element) } == expected)
        // Asked again, from the per-pid cache.
        #expect(ax.queue.sync { ax.ownerBundleID(of: element) } == expected)
    }

    @Test func everyElementHandedOutCarriesItsOwner() throws {
        // Hit-tests, the focused element, walks and label lookups all make their elements in `makeElement`. Label and
        // actions are given and the node info is made up, so nothing here messages the other app.
        let app = try Self.otherApp()
        let expected = AXAccessibility.owningAppBundleID(bundleURL: app.bundleURL, bundleID: app.bundleIdentifier)
        try #require(expected != nil)
        let ax = AXAccessibility()
        var values = [AnyObject?](repeating: nil, count: AX.elementAttributes.count)
        values[0] = "AXButton" as NSString
        let info = AXNodeInfo(values: values)
        let element = ax.queue.sync {
            ax.makeElement(AXUIElementCreateApplication(app.processIdentifier), info: info, snapshot: 1, id: 0,
                           inWebArea: false, actions: [], label: .some("Copy"))
        }
        #expect(element.ownerBundleID == expected)
        #expect(element.role == "AXButton")
    }

    /// A window-list entry as `CGWindowListCopyWindowInfo` gives it.
    private static func window(pid: pid_t, _ frame: CGRect, alpha: Double = 1) -> [String: Any] {
        [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowAlpha as String: NSNumber(value: alpha),
         kCGWindowBounds as String: frame.dictionaryRepresentation as NSDictionary]
    }

    @Test func theWindowOnTopAtAPointOwnsWhatAClickThereLandsOn() {
        let point = CGPoint(x: 500, y: 500)
        let me: pid_t = 10
        let windows = [
            Self.window(pid: me, CGRect(x: 0, y: 0, width: 1000, height: 1000)),           // Superdive's overlay
            Self.window(pid: 20, CGRect(x: 0, y: 0, width: 1000, height: 1000), alpha: 0),  // invisible
            Self.window(pid: 30, CGRect(x: 0, y: 0, width: 100, height: 100)),             // elsewhere
            Self.window(pid: 40, CGRect(x: 400, y: 400, width: 300, height: 200)),         // 1Password's panel
            Self.window(pid: 50, CGRect(x: 0, y: 0, width: 1000, height: 1000)),           // Safari, behind it
        ]
        #expect(AXAccessibility.windowOwnerPID(at: point, in: windows, excluding: me) == 40)
        #expect(AXAccessibility.windowOwnerPID(at: CGPoint(x: 900, y: 900), in: windows, excluding: me) == 50)
        #expect(AXAccessibility.windowOwnerPID(at: CGPoint(x: 1500, y: 10), in: windows, excluding: me) == nil)
        #expect(AXAccessibility.windowOwnerPID(at: point, in: [], excluding: me) == nil)
        // An entry without a pid or bounds is skipped.
        let partial: [[String: Any]] = [[kCGWindowOwnerPID as String: NSNumber(value: 60)], [:]] + windows
        #expect(AXAccessibility.windowOwnerPID(at: point, in: partial, excluding: me) == 40)
    }

    /// The Dock's window covers the whole screen at the Dock's level (live, macOS 27: first at every point), and clicks
    /// pass through it but on its icons: the window under it is on top. Else every drag counted as the Dock's and asked
    /// first, and every card named "com.apple.dock".
    @Test func theDocksScreenWideWindowIsNeverOnTop() {
        var dock = Self.window(pid: 70, CGRect(x: 0, y: 0, width: 1728, height: 1117))
        dock[kCGWindowOwnerName as String] = "Dock"
        dock[kCGWindowLayer as String] = NSNumber(value: CGWindowLevelForKey(.dockWindow))
        let chrome = Self.window(pid: 50, CGRect(x: 0, y: 33, width: 1728, height: 1037))
        #expect(AXAccessibility.windowOwnerPID(at: CGPoint(x: 356, y: 923), in: [dock, chrome], excluding: 10) == 50)
        // Over nothing but the Dock's window (the menu bar's strip here): no window takes the click.
        #expect(AXAccessibility.windowOwnerPID(at: CGPoint(x: 356, y: 10), in: [dock, chrome], excluding: 10) == nil)
        // Another app's window at the Dock's level, or a window named Dock at another level, still counts.
        var other = dock
        other[kCGWindowOwnerName as String] = "Grammarly Desktop"
        #expect(AXAccessibility.windowOwnerPID(at: CGPoint(x: 356, y: 923), in: [other, chrome], excluding: 10) == 70)
        var level0 = dock
        level0[kCGWindowLayer as String] = NSNumber(value: 0)
        #expect(AXAccessibility.windowOwnerPID(at: CGPoint(x: 356, y: 923), in: [level0, chrome], excluding: 10) == 70)
    }

    @Test func aProcessThatIsNotRunningOwnsNothing() {
        let ax = AXAccessibility()
        let gone = AXUIElementCreateApplication(pid_t(Int32.max - 7))
        #expect(ax.queue.sync { ax.ownerBundleID(of: gone) } == nil)
    }

    @Test func aHelperAppInsideAnotherBelongsToTheOuterApp() throws {
        let helper = URL(fileURLWithPath: "/System/Applications/Passwords.app/Contents/Library/LoginItems/PasswordsMenuBarExtra.app")
        #expect(AXAccessibility.outermostApp(containing: helper)?.path == "/System/Applications/Passwords.app")
        // Passwords' menu-bar extra is its own process with its own bundle ID, and counts as Passwords.
        try #require(FileManager.default.fileExists(atPath: helper.path))
        #expect(AXAccessibility.owningAppBundleID(bundleURL: helper, bundleID: "com.apple.Passwords.MenuBarExtra")
                == "com.apple.Passwords")
    }

    @Test func aTopLevelAppOrAProcessOutsideAnyAppKeepsItsOwnBundleID() {
        let dock = URL(fileURLWithPath: "/System/Library/CoreServices/Dock.app")
        #expect(AXAccessibility.outermostApp(containing: dock)?.path == dock.path)
        #expect(AXAccessibility.owningAppBundleID(bundleURL: dock, bundleID: "com.apple.dock") == "com.apple.dock")
        let tool = URL(fileURLWithPath: "/usr/libexec/sometool")
        #expect(AXAccessibility.outermostApp(containing: tool) == nil)
        #expect(AXAccessibility.owningAppBundleID(bundleURL: tool, bundleID: "com.example.tool") == "com.example.tool")
        #expect(AXAccessibility.owningAppBundleID(bundleURL: nil, bundleID: nil) == nil)
        // An outer folder named like an app that isn't one keeps the process's own bundle ID.
        let fake = URL(fileURLWithPath: "/nonexistent/Fake.app/Contents/Library/LoginItems/Helper.app")
        #expect(AXAccessibility.owningAppBundleID(bundleURL: fake, bundleID: "com.example.helper") == "com.example.helper")
    }
}
