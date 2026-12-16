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
    private static func window(pid: pid_t, _ frame: CGRect, alpha: Double = 1, layer: Int = 0) -> [String: Any] {
        [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowAlpha as String: NSNumber(value: alpha),
         kCGWindowLayer as String: NSNumber(value: layer),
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

    @Test func ownProcessElementsAreNeverMessagedThroughAX() async {
        let own = AXUIElementCreateApplication(AX.ownPID)
        #expect(AX.isOwnProcess(own))
        #expect(!AX.isOwnProcess(AXUIElementCreateSystemWide()))
        #expect(AX.attribute(own, AX.role) == nil)
        let values = AX.values(own, [AX.role, AX.title])
        #expect(values.count == 2)
        #expect(values.allSatisfy { $0 == nil })
        #expect(AX.actions(own).isEmpty)
        #expect(AX.children(own, limit: 10).isEmpty)
        #expect(LiveAXReader().element(in: own, at: CGPoint(x: 10, y: 10)) == nil)
        let recipient = RecipientField.read(pid: AX.ownPID)
        #expect(recipient.window == nil && recipient.recipient == nil)

        let ax = AXAccessibility()
        #expect(await ax.raise(pid: AX.ownPID) == false)
        #expect(ax.queue.sync { ax.pointerElement(from: own) } == nil)
        #expect(AXAccessibility.readSelectedText(from: own) == nil)
        #expect(AXAccessibility.readSelectedText(from: AXUIElementCreateApplication(pid_t(Int32.max - 7)),
                                                 secureInputActive: { true }) == nil)
        var elementValues = [AnyObject?](repeating: nil, count: AX.elementAttributes.count)
        elementValues[0] = "AXButton" as NSString
        let info = AXNodeInfo(values: elementValues)
        let registered = ax.queue.sync {
            ax.makeElement(own, info: info, snapshot: 1, id: 0, inWebArea: false, actions: [AX.press], label: .some("Own"))
        }
        #expect(await ax.press(registered) == .unknownElement)
    }

    @Test func hitTestNeverTargetsSystemWideOverOwnWindows() {
        let me: pid_t = 10
        let point = CGPoint(x: 500, y: 500)
        let screens = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]
        let safari = Self.window(pid: 50, CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let hud = Self.window(pid: me, CGRect(x: 400, y: 400, width: 300, height: 200), layer: 3)

        let overlayOnly = [
            Self.window(pid: me, CGRect(x: 0, y: 0, width: 1000, height: 1000), layer: AXAccessibility.overlayWindowLayer),
            safari,
        ]
        #expect(AXAccessibility.hitTestTarget(at: point, in: overlayOnly, ownPID: me, screens: screens) == .systemWide)

        #expect(AXAccessibility.hitTestTarget(at: point, in: [hud, safari], ownPID: me, screens: screens) == .application(50))
        #expect(AXAccessibility.hitTestTarget(at: point, in: [hud], ownPID: me, screens: screens) == .skip)

        let settings = Self.window(pid: me, CGRect(x: 400, y: 400, width: 300, height: 300), layer: 0)
        #expect(AXAccessibility.hitTestTarget(at: point, in: [settings, safari], ownPID: me, screens: screens) == .skip)

        let popup = Self.window(pid: 40, CGRect(x: 450, y: 450, width: 200, height: 200), layer: 101)
        #expect(AXAccessibility.hitTestTarget(at: point, in: [popup, hud, safari], ownPID: me, screens: screens) == .application(40))

        let distantHUD = Self.window(pid: me, CGRect(x: 0, y: 0, width: 100, height: 100), layer: 3)
        #expect(AXAccessibility.hitTestTarget(at: point, in: [distantHUD, safari], ownPID: me, screens: screens) == .systemWide)

        let transparentHUD = Self.window(pid: me, CGRect(x: 400, y: 400, width: 300, height: 200), alpha: 0, layer: 3)
        #expect(AXAccessibility.hitTestTarget(at: point, in: [transparentHUD, safari], ownPID: me, screens: screens) == .systemWide)
        // Under the HUD, neither the pointer's window nor a screen-sized system layer (the Dock's, Notification
        // Center's) takes the hit-test: the app whose window is next does.
        let pointer = Self.window(pid: 1, CGRect(x: 490, y: 490, width: 32, height: 32), layer: VisibleArea.cursorLayer)
        #expect(AXAccessibility.hitTestTarget(at: point, in: [pointer, hud, safari], ownPID: me, screens: screens) == .application(50))
        let dock = Self.window(pid: 2, CGRect(x: 0, y: 0, width: 1000, height: 1000), layer: 20)
        #expect(AXAccessibility.hitTestTarget(at: point, in: [dock, hud, safari], ownPID: me, screens: screens) == .application(50))
    }
}
