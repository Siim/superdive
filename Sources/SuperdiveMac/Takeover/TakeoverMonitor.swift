import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Watches the user's mouse and keyboard while Superdive acts, with a listen-only session event tap on its own thread.
///
/// Events tagged with `SuperdiveEventTag`, pointer jitter up to 3 pt and mouse events inside `excludedRects` or where
/// `isExcluded` says so are ignored. Any other user input calls `onTakeover`; two Escape presses within 600 ms call
/// `onDoubleEscape` instead (the first Escape alone calls nothing). While `passive`, only the double Escape counts, and
/// a click, scroll or key that would have been a takeover is timed (`passiveInputAt`); while `pointerFree`, pointer
/// moves are the user's (a click, scroll or key is a takeover then); while `reviewing`, pointer travel is the user's and
/// a click, scroll or key away from the HUD calls `onLeftReview`.
/// Callbacks run on the monitor's thread; hop to your own actor in them.
public final class TakeoverMonitor: Sendable {
    public typealias Callback = @Sendable () -> Void

    private struct State {
        var filter = TakeoverFilter()
        var onTakeover: Callback?
        var onDoubleEscape: Callback?
        var onLeftReview: Callback?
        var isExcluded: (@Sendable (CGPoint) -> Bool)?
        /// Until then, pointer travel is not a takeover (see `allowPointerTravel`).
        var pointerGraceUntil: ContinuousClock.Instant?
        /// See `passiveInputAt`.
        var passiveInputAt: ContinuousClock.Instant?
    }

    private final class Running: @unchecked Sendable {
        // @unchecked: `tap` and `runLoop` are set once on the tap thread before `start()` returns, then only read.
        var tap: CFMachPort?
        var runLoop: CFRunLoop?
    }

    private let state = Mutex(State())
    private let running = Mutex<Running?>(nil)

    public init() {}

    /// Global rects (y down) where mouse input is Superdive's own, such as the HUD panel.
    public var excludedRects: [CGRect] {
        get { state.withLock { $0.filter.excludedRects } }
        set { state.withLock { $0.filter.excludedRects = newValue } }
    }

    /// Asked on the tap thread for each mouse event: true where the input is on Superdive's own window whose frame
    /// moves (the HUD), so pressing Stop or Resume there is never a takeover. Keep it fast and lock-free or nearly so.
    public var isExcluded: (@Sendable (CGPoint) -> Bool)? {
        get { state.withLock { $0.isExcluded } }
        set { state.withLock { $0.isExcluded = newValue } }
    }

    /// The user is meant to act (a teach step): only Escape twice counts.
    public var passive: Bool {
        get { state.withLock { $0.filter.passive } }
        set { state.withLock { $0.filter.passive = newValue } }
    }

    /// Between a lesson's steps: moving the pointer is the user's, a click, scroll or key a takeover
    /// (`TakeoverFilter.pointerFree`).
    public var pointerFree: Bool {
        get { state.withLock { $0.filter.pointerFree } }
        set { state.withLock { $0.filter.pointerFree = newValue } }
    }

    /// When the user last clicked, scrolled or pressed a key while only `passive` kept that from being a takeover, since
    /// `start` or `clearPassiveInput` (`TakeoverFilter.lastPassiveInput`).
    public var passiveInputAt: ContinuousClock.Instant? {
        state.withLock { $0.passiveInputAt }
    }

    public func clearPassiveInput() {
        state.withLock { $0.passiveInputAt = nil }
    }

    /// Whether an action decided on a look at the screen taken at `lastLook` (nil: none) is blind to the user's input
    /// at `passiveInput` (nil: none): they were busy at the screen after the look, while takeover was passive.
    public static func isBlind(to passiveInput: ContinuousClock.Instant?, lastLook: ContinuousClock.Instant?) -> Bool {
        guard let passiveInput else { return false }
        guard let lastLook else { return true }
        return passiveInput > lastLook
    }

    /// An explicit review waits: pointer travel is the user's, but a click, scroll or key away from the HUD calls
    /// `onLeftReview` (see `TakeoverFilter.reviewing`).
    public var reviewing: Bool {
        get { state.withLock { $0.filter.reviewing } }
        set { state.withLock { $0.filter.reviewing = newValue } }
    }

    /// For at most `duration` from now, the pointer's one continuous trip back to the user's work after Approve or
    /// Resume on the HUD is not a takeover. Clicks, scrolls and keys still are, and so is any move once the pointer has
    /// rested (`TakeoverFilter.tripGap`).
    public func allowPointerTravel(for duration: Duration) {
        state.withLock { state in
            state.pointerGraceUntil = .now + duration
            state.filter.startTrip()
        }
    }

    public var onTakeover: Callback? {
        get { state.withLock { $0.onTakeover } }
        set { state.withLock { $0.onTakeover = newValue } }
    }

    public var onDoubleEscape: Callback? {
        get { state.withLock { $0.onDoubleEscape } }
        set { state.withLock { $0.onDoubleEscape = newValue } }
    }

    public var onLeftReview: Callback? {
        get { state.withLock { $0.onLeftReview } }
        set { state.withLock { $0.onLeftReview = newValue } }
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
        .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown, .flagsChanged,
    ].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }

    /// Creates the tap and starts listening. Does nothing when already started.
    /// Throws `SuperdiveError.permission(Permission.inputMonitoring.title)` when macOS refuses the tap.
    public func start() throws {
        if running.withLock({ $0 != nil }) { return }
        let pointer = CGEvent(source: nil)?.location
        state.withLock { state in
            state.filter.reset(anchor: pointer)
            state.passiveInputAt = nil
        }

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
        thread.name = "com.superdive.takeover"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        guard box.tap != nil else {
            throw SuperdiveError.permission(Permission.inputMonitoring.title)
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
        let location = event.location
        let isMouse = kind == .mouseMoved || kind == .mouseDown || kind == .scroll
        // Asked outside the state lock: the predicate takes its own.
        let excluded = isMouse ? (state.withLock { $0.isExcluded }?(location) ?? false) : false
        let now = ContinuousClock.now
        let (decision, callback) = state.withLock { state -> (TakeoverFilter.Decision, Callback?) in
            let input = TakeoverFilter.Input(
                kind: kind, location: location, time: Double(event.timestamp) / 1e9,
                isSynthetic: event.getIntegerValueField(.eventSourceUserData) == SuperdiveEventTag, isExcluded: excluded,
                inPointerGrace: state.pointerGraceUntil.map { now < $0 } ?? false)
            let passiveBefore = state.filter.lastPassiveInput
            let decision = state.filter.handle(input)
            if state.filter.lastPassiveInput != passiveBefore { state.passiveInputAt = now }
            switch decision {
            case .ignore: return (decision, nil)
            case .takeover: return (decision, state.onTakeover)
            case .doubleEscape: return (decision, state.onDoubleEscape)
            case .leftReview: return (decision, state.onLeftReview)
            }
        }
        if decision != .ignore { callback?() }
    }

    static func kind(of type: CGEventType, event: CGEvent) -> TakeoverFilter.Kind? {
        switch type {
        case .mouseMoved: .mouseMoved
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: .mouseDragged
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
