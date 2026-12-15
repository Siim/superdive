import CoreGraphics
import Foundation
import SkycloneCore
import Synchronization

/// Watches the user's mouse and keyboard while Skyclone acts, with a listen-only session event tap on its own thread.
///
/// Events tagged with `SkycloneEventTag`, pointer jitter up to 3 pt and mouse events inside `excludedRects` are
/// ignored. Any other user input calls `onTakeover`; two Escape presses within 600 ms call `onDoubleEscape` instead
/// (the first Escape alone calls nothing). Callbacks run on the monitor's thread; hop to your own actor in them.
public final class TakeoverMonitor: Sendable {
    public typealias Callback = @Sendable () -> Void

    private struct State {
        var filter = TakeoverFilter()
        var onTakeover: Callback?
        var onDoubleEscape: Callback?
    }

    private final class Running: @unchecked Sendable {
        // @unchecked: `tap` and `runLoop` are set once on the tap thread before `start()` returns, then only read.
        var tap: CFMachPort?
        var runLoop: CFRunLoop?
    }

    private let state = Mutex(State())
    private let running = Mutex<Running?>(nil)

    public init() {}

    /// Global rects (y down) where mouse input is Skyclone's own, such as the HUD panel.
    public var excludedRects: [CGRect] {
        get { state.withLock { $0.filter.excludedRects } }
        set { state.withLock { $0.filter.excludedRects = newValue } }
    }

    public var onTakeover: Callback? {
        get { state.withLock { $0.onTakeover } }
        set { state.withLock { $0.onTakeover = newValue } }
    }

    public var onDoubleEscape: Callback? {
        get { state.withLock { $0.onDoubleEscape } }
        set { state.withLock { $0.onDoubleEscape = newValue } }
    }

    /// True while the tap exists and is enabled.
    public var isArmed: Bool {
        running.withLock { running in
            guard let tap = running?.tap else { return false }
            return CGEvent.tapIsEnabled(tap: tap)
        }
    }

    static let eventMask: CGEventMask = [
        CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
        .rightMouseDragged, .scrollWheel, .keyDown, .flagsChanged,
    ].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }

    /// Creates the tap and starts listening. Does nothing when already started.
    /// Throws `SkycloneError.permission("Input Monitoring")` when macOS refuses the tap.
    public func start() throws {
        if running.withLock({ $0 != nil }) { return }
        let pointer = CGEvent(source: nil)?.location
        state.withLock { $0.filter.reset(anchor: pointer) }

        let box = Running()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            // The tap thread owns a reference to the monitor until its run loop ends.
            let userInfo = Unmanaged.passRetained(self).toOpaque()
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                              eventsOfInterest: Self.eventMask, callback: takeoverTapCallback,
                                              userInfo: userInfo) else {
                Unmanaged<TakeoverMonitor>.fromOpaque(userInfo).release()
                ready.signal()
                return
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            let runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            box.tap = tap
            box.runLoop = runLoop
            ready.signal()
            CFRunLoopRun()
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(tap)
            Unmanaged<TakeoverMonitor>.fromOpaque(userInfo).release()
        }
        thread.name = "com.skyclone.takeover"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        guard box.tap != nil else {
            throw SkycloneError.permission("Input Monitoring")
        }
        running.withLock { $0 = box }
    }

    public func stop() {
        guard let box = running.withLock({ running -> Running? in
            defer { running = nil }
            return running
        }) else { return }
        if let tap = box.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop = box.runLoop { CFRunLoopStop(runLoop) }
    }

    // MARK: Tap

    fileprivate func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap = running.withLock({ $0?.tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        default:
            break
        }
        guard let kind = Self.kind(of: type, event: event) else { return }
        let input = TakeoverFilter.Input(
            kind: kind, location: event.location, time: Double(event.timestamp) / 1e9,
            isSynthetic: event.getIntegerValueField(.eventSourceUserData) == SkycloneEventTag)
        let (decision, callback) = state.withLock { state -> (TakeoverFilter.Decision, Callback?) in
            let decision = state.filter.handle(input)
            switch decision {
            case .ignore: return (decision, nil)
            case .takeover: return (decision, state.onTakeover)
            case .doubleEscape: return (decision, state.onDoubleEscape)
            }
        }
        if decision != .ignore { callback?() }
    }

    static func kind(of type: CGEventType, event: CGEvent) -> TakeoverFilter.Kind? {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged: .mouseMoved
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: .mouseDown
        case .scrollWheel: .scroll
        case .keyDown:
            .keyDown(keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                     isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .flagsChanged: .flagsChanged
        default: nil
        }
    }
}

private func takeoverTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                 userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo {
        Unmanaged<TakeoverMonitor>.fromOpaque(userInfo).takeUnretainedValue().handle(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}
