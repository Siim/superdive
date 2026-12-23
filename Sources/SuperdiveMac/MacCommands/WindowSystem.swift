import AppKit
import ApplicationServices
import Foundation
import SuperdiveCore

/// One app window.
struct DeskWindow: @unchecked Sendable, Equatable {
    // @unchecked: an AXUIElement is an immutable reference; it is only messaged on `LiveWindowSystem`'s queue.
    var element: AXUIElement
    var pid: Int32
    /// The app's name, for what the user is told.
    var app: String

    static func == (a: Self, b: Self) -> Bool { a.pid == b.pid && CFEqual(a.element, b.element) }
}

struct WindowState: Sendable, Equatable {
    var frame: CGRect
    var isFullScreen = false
    var isMinimized = false
    var canResize = true
}

/// What `WindowArranger` needs of macOS, behind a seam for tests.
protocol WindowSystem: Sendable {
    /// Whether the user has allowed Accessibility.
    func isAllowed() async -> Bool
    /// The screens, the one with the menu bar first, in global points, y down.
    func screens() async -> [WindowLayout.Screen]
    /// The first `count` windows from the front, but Superdive's own.
    func frontWindows(_ count: Int) async -> [DeskWindow]
    /// The window of a running app that "Safari" means: its main one. Nil when it isn't running or has none here.
    func window(ofAppNamed name: String) async -> DeskWindow?
    /// The app `name` means when the user hides it from Superdive: `window(ofAppNamed:)` doesn't find that one.
    func hiddenApp(named name: String) async -> HiddenApp?
    /// Opens the app, or brings a window of the running one here, as a click in the Dock does. False: no such app.
    func open(_ name: String, activate: Bool) async throws -> Bool
    /// Nil once the window is gone.
    func state(of window: DeskWindow) async -> WindowState?
    func setFrame(of window: DeskWindow, to frame: CGRect, resize: Bool) async
    func unminimize(_ window: DeskWindow) async
    /// Puts the windows above the others, the first on top. `activate`: the app of the first comes to the front.
    func raise(_ windows: [DeskWindow], activate: Bool) async
}

/// `WindowSystem` over Accessibility and the window server.
final class LiveWindowSystem: WindowSystem, Sendable {
    private let reader = LiveAXReader(messagingTimeout: 0.5)
    private let server = LiveWindowServer()
    private let apps = InstalledApps.shared
    /// AX calls wait for the app they ask.
    private let queue = DispatchQueue(label: "com.superdive.accessibility.windows", qos: .userInteractive)

    private static let fullScreen = "AXFullScreen"
    private static let enhanced = "AXEnhancedUserInterface"
    /// Smaller ones are palettes and helpers without a place of their own.
    private static let smallest: CGFloat = 100

    private func onQueue<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: body()) } }
    }

    func isAllowed() async -> Bool { Permissions.status(.accessibility) == .granted }

    func screens() async -> [WindowLayout.Screen] {
        await MainActor.run {
            let height = NSScreen.screens.first?.frame.height ?? 0
            return NSScreen.screens.map {
                WindowLayout.Screen(frame: WindowLayout.flipped($0.frame, primaryHeight: height),
                                    visible: WindowLayout.flipped($0.visibleFrame, primaryHeight: height))
            }
        }
    }

    // MARK: Finding

    func frontWindows(_ count: Int) async -> [DeskWindow] {
        await onQueue { [self] in
            var found: [DeskWindow] = []
            for record in server.onScreenWindows() where found.count < count {
                guard record.layer == 0, record.pid != AX.ownPID, record.alpha > 0,
                      record.bounds.width >= Self.smallest, record.bounds.height >= Self.smallest,
                      let element = windows(of: record.pid).first(where: { isRecord(record, $0) }) else { continue }
                found.append(DeskWindow(element: element, pid: record.pid, app: name(of: record.pid, else: record.ownerName)))
            }
            return found
        }
    }

    func window(ofAppNamed name: String) async -> DeskWindow? {
        guard let app = await apps.runningApp(named: name) else { return nil }
        return await onQueue { [self] in
            let element = reader.application(app.pid)
            let all = windows(of: app.pid)
            let main = [AX.mainWindow, AX.focusedWindow].compactMap { AX.element(reader.attribute(element, $0)) }
                .filter { window in all.contains { CFEqual($0, window) } }
            // One that shows before one in the Dock.
            let window = (main + all).first { AX.bool(reader.attribute($0, AX.minimized)) != true } ?? all.first
            return window.map { DeskWindow(element: $0, pid: app.pid, app: app.name) }
        }
    }

    func hiddenApp(named name: String) async -> HiddenApp? {
        guard HiddenApps.shared.isActive, let app = apps.resolve(named: name) else { return nil }
        return HiddenApps.shared.app(for: app.bundleID)
    }

    /// The app's real windows: no sheets, palettes or dialogs. An app that draws its own may not say what they are.
    private func windows(of pid: Int32) -> [AXUIElement] {
        let all = ((reader.attribute(reader.application(pid), AX.windows) as? [AnyObject]) ?? []).compactMap { AX.element($0) }
            .map { (window: $0, subrole: AX.string(reader.attribute($0, AX.subrole)) ?? "") }
        let standard = all.filter { $0.subrole == "AXStandardWindow" }
        return (standard.isEmpty ? all.filter { ["", "AXUnknown"].contains($0.subrole) } : standard).map(\.window)
    }

    private func isRecord(_ record: WindowRecord, _ window: AXUIElement) -> Bool {
        if let id = reader.windowID(of: window) { return id == record.id }
        return frame(of: window).map { TargetFinder.sameFrame($0, record.bounds) } ?? false
    }

    private func name(of pid: Int32, else fallback: String) -> String {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? fallback
    }

    func open(_ name: String, activate: Bool) async throws -> Bool {
        let url: URL
        if let running = await apps.runningApp(named: name), let app = NSRunningApplication(processIdentifier: running.pid) {
            // Hidden windows are there, only not shown.
            if app.isHidden { app.unhide() }
            guard let bundle = app.bundleURL else { return false }
            url = bundle
        } else {
            guard let found = apps.url(forAppNamed: name) ?? apps.matchApp(name).flatMap(apps.url(forAppNamed:)) else { return false }
            url = found
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            throw SuperdiveError.refused("Couldn't open \(url.deletingPathExtension().lastPathComponent).")
        }
        return true
    }

    // MARK: Reading and moving

    private func frame(of window: AXUIElement) -> CGRect? {
        let values = reader.values(window, [AX.position, AX.size])
        return AX.frame(origin: values[0], extent: values[1])
    }

    func state(of window: DeskWindow) async -> WindowState? {
        await onQueue { [self] in
            guard let frame = frame(of: window.element) else { return nil }
            var canResize = DarwinBoolean(true)
            AXUIElementIsAttributeSettable(window.element, AX.size as CFString, &canResize)
            return WindowState(frame: frame, isFullScreen: AX.bool(reader.attribute(window.element, Self.fullScreen)) ?? false,
                               isMinimized: AX.bool(reader.attribute(window.element, AX.minimized)) ?? false,
                               canResize: canResize.boolValue)
        }
    }

    func setFrame(of window: DeskWindow, to frame: CGRect, resize: Bool) async {
        await onQueue { [self] in
            guard window.pid != AX.ownPID else { return }
            let app = reader.application(window.pid)
            // With this on (Superdive turns it on in Chromium apps to read them), the app animates every change and
            // ends up somewhere on the way.
            let enhanced = AX.bool(reader.attribute(app, Self.enhanced)) == true
            if enhanced { AXUIElementSetAttributeValue(app, Self.enhanced as CFString, kCFBooleanFalse) }
            defer { if enhanced { AXUIElementSetAttributeValue(app, Self.enhanced as CFString, kCFBooleanTrue) } }
            var origin = frame.origin, size = frame.size
            guard let position = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return }
            // The size first and last: a window is kept as small as the screen it is on, before and after it moves.
            if resize { AXUIElementSetAttributeValue(window.element, AX.size as CFString, extent) }
            AXUIElementSetAttributeValue(window.element, AX.position as CFString, position)
            if resize { AXUIElementSetAttributeValue(window.element, AX.size as CFString, extent) }
        }
    }

    func unminimize(_ window: DeskWindow) async {
        await onQueue { _ = AXUIElementSetAttributeValue(window.element, AX.minimized as CFString, kCFBooleanFalse) }
    }

    func raise(_ windows: [DeskWindow], activate: Bool) async {
        await onQueue { [self] in
            for window in windows.reversed() where window.pid != AX.ownPID {
                AXUIElementPerformAction(window.element, "AXRaise" as CFString)
                if activate { AXUIElementSetAttributeValue(reader.application(window.pid), AX.frontmost as CFString, kCFBooleanTrue) }
            }
        }
    }
}
