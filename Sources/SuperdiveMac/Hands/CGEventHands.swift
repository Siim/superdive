import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Synthetic mouse and keyboard input through one private `CGEventSource`.
///
/// Every event carries `SuperdiveEventTag` in `eventSourceUserData` and is posted at the HID tap, so it looks like
/// hardware input to apps while `TakeoverMonitor` can still tell it from the user's.
public final class CGEventHands: Hands, @unchecked Sendable {
    // @unchecked: `source` is only used to create events (thread-safe in CoreGraphics); `speed` is behind a Mutex.

    public let accessibility: AXAccessibility
    public let apps: any AppCatalog
    private let source: CGEventSource?
    private let speedSetting: Mutex<CursorSpeed>

    /// How visibly the pointer travels.
    public var speed: CursorSpeed {
        get { speedSetting.withLock { $0 } }
        set { speedSetting.withLock { $0 = newValue } }
    }

    /// How long the button stays down in a click.
    public let clickHold: Duration = .milliseconds(10)

    public init(accessibility: AXAccessibility = .shared, apps: any AppCatalog = InstalledApps.shared,
                speed: CursorSpeed = .instant) {
        self.accessibility = accessibility
        self.apps = apps
        speedSetting = Mutex(speed)
        let source = CGEventSource(stateID: .privateState)
        // Don't hold back the user's hardware events after ours: takeover must see them at once.
        source?.localEventsSuppressionInterval = 0
        source?.userData = SuperdiveEventTag
        self.source = source
    }

    public func perform(_ action: Action) async throws {
        switch action {
        case let .click(point, button, count):
            try await click(at: point, button: button, count: count)
        case let .press(element, clickIfFails):
            try await press(element, clickIfFails: clickIfFails)
        case let .type(text, into):
            try await type(text, into: into)
        case let .keys(chord):
            try await press(chord)
        case let .scroll(direction, point):
            try await scroll(direction, at: point)
        case let .openApp(name):
            try await openApp(name)
        }
    }

    // MARK: Pointer

    /// The pointer location in global points (y down).
    public static func cursorLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// Moves the pointer to `point` at the current speed. Each step is a tagged mouseMoved event, which moves the
    /// visible cursor and updates hover state. (No `CGWarpMouseCursorPosition`: a warp briefly suppresses the user's
    /// own hardware events, which would delay takeover.)
    public func move(to point: CGPoint) async throws {
        let start = Self.cursorLocation()
        let distance = hypot(point.x - start.x, point.y - start.y)
        let path = CursorPath.points(from: start, to: point, duration: speed.duration(forDistance: distance))
        let interval = Duration.seconds(1 / CursorPath.rate)
        let clock = ContinuousClock()
        var deadline = clock.now
        for (index, step) in path.enumerated() {
            if index > 0 {
                deadline += interval
                try await clock.sleep(until: deadline, tolerance: .milliseconds(1))
            }
            try post(mouse: .mouseMoved, at: step, button: .left)
        }
    }

    public func click(at point: CGPoint, button: MouseButton = .left, count: Int = 1) async throws {
        try validate(point)
        if hypot(Self.cursorLocation().x - point.x, Self.cursorLocation().y - point.y) > 0.5 {
            try await move(to: point)
        }
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = button == .right
            ? (.rightMouseDown, .rightMouseUp, .right)
            : (.leftMouseDown, .leftMouseUp, .left)
        let clicks = min(3, max(1, count))
        for clickState in 1...clicks {
            if clickState > 1 { try await Task.sleep(for: .milliseconds(30)) }
            try post(mouse: down, at: point, button: cgButton, clickState: clickState)
            try await Task.sleep(for: clickHold)
            try post(mouse: up, at: point, button: cgButton, clickState: clickState)
        }
    }

    private func validate(_ point: CGPoint) throws {
        guard point.x.isFinite, point.y.isFinite else { throw SuperdiveError.invalidOutput("a click point off the screen") }
    }

    private func post(mouse type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int = 1) throws {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        else { throw SuperdiveError.permission(Permission.accessibility.title) }
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        post(event)
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        event.post(tap: .cghidEventTap)
    }

    // MARK: Press

    public func press(_ element: UIElement, clickIfFails: Bool = true) async throws {
        switch await accessibility.press(element) {
        case .pressed, .timedOut:
            return
        case .unknownElement, .failed:
            // AX only (a re-fire after a click): nothing more happens.
            guard clickIfFails else { return }
            let frame = element.frame
            guard frame.width > 0, frame.height > 0 else {
                throw SuperdiveError.refused("That control is gone from the screen.")
            }
            try await click(at: CGPoint(x: frame.midX, y: frame.midY))
        }
    }

    // MARK: Keyboard

    public func type(_ text: String, into point: CGPoint? = nil) async throws {
        if let point {
            try await click(at: point)
            try await Task.sleep(for: .milliseconds(60))
        }
        if await accessibility.focusIsSecure() {
            throw SuperdiveError.refused("Superdive doesn't type into password fields.")
        }
        // Some apps (Calculator, games, terminals) read one character per key event, so short text goes one
        // grapheme per event. Long text goes in 20-unit chunks for speed.
        let pieces = text.count <= 48 ? text.flatMap { TextChunker.pieces(String($0)) } : TextChunker.pieces(text)
        for piece in pieces {
            switch piece {
            case .returnKey:
                try await tap(key: KeyCodes.returnKey, flags: [])
            case .text(var units):
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                else { throw SuperdiveError.permission(Permission.accessibility.title) }
                for event in [down, up] {
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                }
                post(down)
                post(up)
                try await Task.sleep(for: .milliseconds(4))
            }
        }
    }

    public func press(_ chord: KeyChord) async throws {
        guard let (code, flags) = KeyCodes.resolve(chord) else {
            throw SuperdiveError.invalidOutput("unknown key \(chord.key)")
        }
        // Modifier keys go down first and up last, like fingers on a keyboard.
        let modifiers = chord.modifiers.sorted()
        var held: CGEventFlags = []
        for modifier in modifiers {
            held.formUnion(KeyCodes.flags(for: [modifier]))
            try postKey(KeyCodes.modifierKeys[modifier]!, down: true, flags: held)
        }
        try await tap(key: code, flags: flags)
        for modifier in modifiers.reversed() {
            held.subtract(KeyCodes.flags(for: [modifier]))
            try postKey(KeyCodes.modifierKeys[modifier]!, down: false, flags: held)
        }
    }

    private func tap(key: CGKeyCode, flags: CGEventFlags) async throws {
        try postKey(key, down: true, flags: flags)
        try await Task.sleep(for: .milliseconds(8))
        try postKey(key, down: false, flags: flags)
    }

    private func postKey(_ key: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
        else { throw SuperdiveError.permission(Permission.accessibility.title) }
        event.flags = flags
        post(event)
    }

    // MARK: Scroll

    /// Pixels per scroll step; 8 steps make about 8 lines.
    static let scrollStep: Int32 = 36
    static let scrollSteps = 8

    public func scroll(_ direction: ScrollDirection, at point: CGPoint? = nil) async throws {
        if let point {
            try validate(point)
            try await move(to: point)
        }
        let location = point ?? Self.cursorLocation()
        switch direction {
        case .up, .down:
            let delta = direction == .up ? Self.scrollStep : -Self.scrollStep
            for step in 0..<Self.scrollSteps {
                guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                          wheel1: delta, wheel2: 0, wheel3: 0)
                else { throw SuperdiveError.permission(Permission.accessibility.title) }
                event.location = location
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: step == 0 ? 1 : 2)  // began, changed
                post(event)
                try await Task.sleep(for: .milliseconds(8))
            }
            if let end = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) {
                end.location = location
                end.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                end.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)  // ended
                post(end)
            }
        case .top, .bottom:
            let toTop = direction == .top
            try await press(KeyChord(key: toTop ? "home" : "end"))
            try await Task.sleep(for: .milliseconds(120))
            // Home/End don't reach every view (web text fields, some lists). When the scroll position is readable and
            // didn't get there, use cmd+arrow. When it isn't readable, stop: cmd+up means "enclosing folder" in Finder.
            if let position = await accessibility.verticalScrollPosition(at: location),
               toTop ? position > 0.01 : position < 0.99 {
                try await press(KeyChord(modifiers: [.command], key: toTop ? "up" : "down"))
            }
        }
    }

    // MARK: Apps

    public func openApp(_ name: String) async throws {
        guard let url = await resolveApp(name) else { throw SuperdiveError.refused("No app named \(name)") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            throw SuperdiveError.refused("Couldn't open \(url.deletingPathExtension().lastPathComponent).")
        }
        try await waitUntilFrontmost(pid: app.processIdentifier, timeout: .seconds(3))
    }

    /// The bundle URL `name` means: a bundle ID, then a fuzzy match over the catalog, then a folder scan.
    public func resolveApp(_ name: String) async -> URL? {
        var query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.lowercased().hasSuffix(".app") { query = String(query.dropLast(4)) }
        guard !query.isEmpty else { return nil }
        if query.contains("."), !query.contains(" "),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return url
        }
        let installed = InstalledApps.scanFolders()
        let running = InstalledApps.runningRegularApps()
        func url(for match: String) -> URL? {
            let key = match.lowercased()
            return running.first { $0.localizedName?.lowercased() == key }?.bundleURL ?? installed[key]
        }
        if let match = fuzzyMatchApp(query, in: await apps.appNames()), let found = url(for: match) { return found }
        let everything = running.compactMap(\.localizedName) + installed.values.map { $0.deletingPathExtension().lastPathComponent }
        if let match = fuzzyMatchApp(query, in: everything), let found = url(for: match) { return found }
        return nil
    }

    private func waitUntilFrontmost(pid: pid_t, timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var nudged = false
        while clock.now < deadline {
            if await accessibility.frontmostApp()?.pid == pid { return }
            // A background process may not be allowed to activate apps; after a moment, ask through Accessibility.
            if !nudged, deadline - clock.now < timeout - .milliseconds(500) {
                nudged = true
                NSRunningApplication(processIdentifier: pid)?.activate()
                await accessibility.raise(pid: pid)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
