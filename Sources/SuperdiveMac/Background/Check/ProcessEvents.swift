import CoreGraphics
import Darwin
import Foundation
import SuperdiveCore

/// Private CoreGraphics functions, looked up at run time so a future macOS without them degrades instead of failing to
/// load.
enum PrivateCG {
    typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void

    /// `CGEventSetWindowLocation`: the point inside the target window a posted mouse event is at.
    static let setWindowLocation: SetWindowLocation? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetWindowLocation.self)
    }()
}

/// Events posted to one app's process, for the measuring stick (`superdive bgcheck`). The background hands (BG5, BG6)
/// will use the same rules:
/// - Only `postToPid` to the target: never the HID or session tap, never a move or warp of the user's pointer. Posted
///   events never reach the session tap or the user's front app (measured).
/// - Every event comes from a private-state source, carries `SuperdiveEventTag`, and has field 51 set to the target
///   window, since AppKit routes posted mouse events by it (measured). Keys go to the app's key window whatever field
///   51 says (measured on the fixture), so the hands will post them only at a target that is its app's key and main
///   window.
/// - `mayPost` is asked before every gesture (a key's down and up, a click's down and up); when it says no (the target
///   became one of the user's apps), posting stops. A down that was posted always gets its up, so no key or button is
///   left held in the target (a button left in AppKit's tracking loop, a key a web page thinks is still down).
public struct ProcessEvents: Sendable {
    /// CGEvent field 51: the window an event is for (NSEvent.windowNumber). Undocumented.
    public static let windowField = CGEventField(rawValue: 51)!
    /// Gap between posted key events, as the probes used.
    public static let keyGap: Duration = .milliseconds(6)

    public let pid: Int32
    public let windowID: UInt32
    public let mayPost: @Sendable () async -> Bool
    /// Delivers an event to a pid: `CGEvent.postToPid`, or a recorder in tests.
    let deliver: @Sendable (CGEvent, Int32) -> Void

    public init(pid: Int32, windowID: UInt32, mayPost: @escaping @Sendable () async -> Bool) {
        self.init(pid: pid, windowID: windowID, mayPost: mayPost) { event, pid in event.postToPid(pid) }
    }

    init(pid: Int32, windowID: UInt32, mayPost: @escaping @Sendable () async -> Bool,
         deliver: @escaping @Sendable (CGEvent, Int32) -> Void) {
        self.pid = pid
        self.windowID = windowID
        self.mayPost = mayPost
        self.deliver = deliver
    }

    /// Whether posted mouse events can carry a window location on this macOS (private function present).
    public static var windowLocationAvailable: Bool { PrivateCG.setWindowLocation != nil }

    // MARK: Building

    private static func source() -> CGEventSource? {
        let source = CGEventSource(stateID: .privateState)
        source?.userData = SuperdiveEventTag
        return source
    }

    /// A key event for the target, built but not posted.
    public func keyEvent(code: CGKeyCode, down: Bool, text: String?, flags: CGEventFlags = []) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: Self.source(), virtualKey: code, keyDown: down) else { return nil }
        event.flags = flags
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        tag(event)
        return event
    }

    /// A mouse event for the target at `point` (global), built but not posted. With `windowOrigin`, its location inside
    /// the window is set too (private): AppKit needs it, or the click lands at the window's corner (measured).
    public func mouseEvent(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left, clickState: Int64 = 1,
                           windowOrigin: CGPoint?) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: Self.source(), mouseType: type, mouseCursorPosition: point,
                                  mouseButton: button) else { return nil }
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        tag(event)
        if let windowOrigin, let setLocation = PrivateCG.setWindowLocation {
            setLocation(event, CGPoint(x: point.x - windowOrigin.x, y: point.y - windowOrigin.y))
        }
        return event
    }

    /// A line scroll for the target at `point`, built but not posted.
    public func scrollEvent(at point: CGPoint, lines: Int32, windowOrigin: CGPoint?) -> CGEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: Self.source(), units: .line, wheelCount: 1, wheel1: lines,
                                  wheel2: 0, wheel3: 0) else { return nil }
        event.location = point
        tag(event)
        if let windowOrigin, let setLocation = PrivateCG.setWindowLocation {
            setLocation(event, CGPoint(x: point.x - windowOrigin.x, y: point.y - windowOrigin.y))
        }
        return event
    }

    private func tag(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        event.setIntegerValueField(Self.windowField, value: Int64(windowID))
    }

    // MARK: Posting

    /// Posts one gesture: `down`, a `hold`, then `up`, after one `mayPost`. Once the down is out, the up always follows,
    /// whatever `mayPost` would say by then. False when posting stopped (nothing was posted) or an event couldn't be built.
    private func gesture(_ down: CGEvent?, hold: Duration, _ up: CGEvent?) async -> Bool {
        precondition(pid > 0 && pid != getpid(), "Posted events go to the background target only.")
        guard let down, let up, await mayPost() else { return false }
        deliver(down, pid)
        try? await Task.sleep(for: hold)
        deliver(up, pid)
        return true
    }

    /// Types `text`, one key down and up per character, `keyGap` apart. False when posting stopped.
    public func type(_ text: String) async -> Bool {
        for character in text {
            let name = String(character).lowercased()
            let code = KeyCodes.table[name] ?? 0
            let key = String(character)
            guard await gesture(keyEvent(code: code, down: true, text: key), hold: Self.keyGap,
                                keyEvent(code: code, down: false, text: key)) else { return false }
            try? await Task.sleep(for: Self.keyGap)
        }
        return true
    }

    /// Presses `chord` as one key with its modifier flags set. False when posting stopped or the key is unknown.
    public func press(_ chord: KeyChord) async -> Bool {
        guard let code = KeyCodes.table[chord.key] else { return false }
        var flags: CGEventFlags = []
        if chord.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if chord.modifiers.contains(.shift) { flags.insert(.maskShift) }
        if chord.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if chord.modifiers.contains(.control) { flags.insert(.maskControl) }
        let text = chord.key.count == 1 ? chord.key : nil
        guard await gesture(keyEvent(code: code, down: true, text: text, flags: flags), hold: Self.keyGap,
                            keyEvent(code: code, down: false, text: text, flags: flags)) else { return false }
        try? await Task.sleep(for: Self.keyGap)
        return true
    }

    /// A click at `point` (global), held for `hold`; `count` 2 is a double click. Right clicks with `button: .right`.
    /// False when posting stopped before a click; every click that started was finished.
    public func click(at point: CGPoint, windowOrigin: CGPoint?, button: CGMouseButton = .left, count: Int = 1,
                      hold: Duration = .milliseconds(40)) async -> Bool {
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        for click in 1...max(1, count) {
            let state = Int64(click)
            guard await gesture(mouseEvent(down, at: point, button: button, clickState: state, windowOrigin: windowOrigin),
                                hold: hold,
                                mouseEvent(up, at: point, button: button, clickState: state, windowOrigin: windowOrigin)) else {
                return false
            }
            if click < count { try? await Task.sleep(for: .milliseconds(60)) }
        }
        return true
    }

    /// Scrolls `lines` at `point` (negative: down the page).
    public func scroll(at point: CGPoint, lines: Int32, windowOrigin: CGPoint?) async -> Bool {
        precondition(pid > 0 && pid != getpid(), "Posted events go to the background target only.")
        guard let event = scrollEvent(at: point, lines: lines, windowOrigin: windowOrigin), await mayPost() else { return false }
        deliver(event, pid)
        return true
    }
}
