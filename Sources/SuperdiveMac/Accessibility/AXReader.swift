import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// The Accessibility calls background mode makes, behind a seam so tests can stand in a fake tree. Call only from one
/// serial queue (AX IPC blocks).
///
/// There is deliberately no system-wide hit test here. `AXUIElementCopyElementAtPosition` on the system-wide element
/// returns whatever is on top at the point, which for a covered target is the user's window. The system-wide element
/// is read for one thing only, the AXFocusedApplication.
public protocol AXReader: Sendable {
    /// The application element for `pid`, with this reader's messaging timeout.
    func application(_ pid: pid_t) -> AXUIElement
    /// `attributes` in one round trip; missing or failed ones come back nil.
    func values(_ element: AXUIElement, _ attributes: [String]) -> [AnyObject?]
    func attribute(_ element: AXUIElement, _ name: String) -> AnyObject?
    /// Up to `limit` children.
    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement]
    func actions(_ element: AXUIElement) -> [String]
    /// The CGWindowID of an AXWindow, through the private `_AXUIElementGetWindow`; nil when it is unavailable.
    func windowID(of window: AXUIElement) -> UInt32?
    /// The pid of the system-wide AXFocusedApplication: the app holding the user's keyboard focus.
    func focusedApplicationPID() -> pid_t?
    /// The element at `point` as `app`'s own hit test finds it, never the system-wide one's (which answers with the
    /// window on top). Grounding asks it first; it found the fixture's button at a covered point (`superdive bgcheck`).
    func element(in app: AXUIElement, at point: CGPoint) -> AXUIElement?
}

/// `AXReader` over the real Accessibility API.
public struct LiveAXReader: AXReader, @unchecked Sendable {
    // @unchecked: holds an immutable system-wide AXUIElement reference alongside a value timeout.
    public let messagingTimeout: Float
    private let systemWide: AXUIElement

    public init(messagingTimeout: Float = 0.12) {
        self.messagingTimeout = messagingTimeout
        let systemWide = AXUIElementCreateSystemWide()
        // Sets the process-wide default timeout so child elements never inherit macOS's 6.0 s default.
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        self.systemWide = systemWide
    }

    public func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return app
    }

    public func values(_ element: AXUIElement, _ attributes: [String]) -> [AnyObject?] { AX.values(element, attributes) }

    func values(_ element: AXUIElement, _ attributes: AX.CFAttrList) -> [AnyObject?] { AX.values(element, attributes) }

    func copyRawValues(_ element: AXUIElement, _ attributes: AX.CFAttrList) -> CFArray? {
        AX.copyRawValues(element, attributes)
    }

    public func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? { AX.attribute(element, name) }

    func attribute(_ element: AXUIElement, _ name: AX.CFAttrName) -> AnyObject? { AX.attribute(element, name) }

    public func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] { AX.children(element, limit: limit) }

    func visibleChildren(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        AX.children(element, attribute: AX.cfVisibleChildren, limit: limit)
    }

    public func actions(_ element: AXUIElement) -> [String] { AX.actions(element) }

    public func windowID(of window: AXUIElement) -> UInt32? {
        guard let function = PrivateAX.getWindow else { return nil }
        var id: CGWindowID = 0
        guard function(window, &id) == .success, id != 0 else { return nil }
        return id
    }

    public func focusedApplicationPID() -> pid_t? {
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        return AX.element(AX.attribute(systemWide, AX.cfFocusedApplication)).flatMap(AX.pid)
    }

    public func element(in app: AXUIElement, at point: CGPoint) -> AXUIElement? {
        guard point.x.isFinite, point.y.isFinite, !AX.isOwnProcess(app) else { return nil }
        var raw: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &raw) == .success,
              let hit = raw, !AX.isOwnProcess(hit) else { return nil }
        return hit
    }
}

/// Private Accessibility functions, looked up at run time so a future macOS without them degrades instead of failing
/// to load.
enum PrivateAX {
    typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    /// `_AXUIElementGetWindow`: the CGWindowID of an AXWindow.
    static let getWindow: GetWindow? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindow.self)
    }()
}
