import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Watches the user's mouse and keyboard while Superdive acts, with a listen-only session event tap on its own thread.
///
/// In `.foreground` scope (default): events tagged with `SuperdiveEventTag`, pointer jitter up to 8 pt and mouse events
/// inside `excludedRects` or where `isExcluded` says so are ignored. A nudge of the mouse (`HandMotion`) holds the `brake`
/// until the hand rests (`onNudge`). Any other user input calls `onTakeover`; two Escape presses within 1 s call
/// `onDoubleEscape` instead (the first Escape alone calls nothing). While `escapeOnly` (no task runs: the user is talking
/// or typing a request in), only the double Escape counts and nothing else is watched for. While `passive`, only the
/// double Escape counts, and a click, scroll or key that would have been a takeover is timed (`passiveInputAt`); while
/// `pointerFree`, pointer moves are the user's (a click, scroll or key is a takeover then); while `reviewing`, pointer
/// travel is the user's and a click, scroll or key away from the HUD calls `onLeftReview`; while the card is
/// `countingDown` too, the first touch of the mouse calls `onStoppedCountdown`.
///
/// In `.background(targetPID, targetWindowID)` scope (BG8): pointer moves never pause; clicks and scrolls pause only
/// when the topmost interactive window under the point belongs to `targetPID` (skipping Superdive's own windows, the
/// pointer's cursor layer, and the Dock's / system full-screen transparent layers); keys and modifiers pause only while
/// `targetPID` is frontmost; activating `targetPID` (`NSWorkspace.didActivateApplicationNotification`) pauses at once;
/// and Escape twice stops only while `targetPID` is frontmost or the HUD has focus (`isHUDFocused`), or in any app for a
/// coding agent's task (`stopsAnywhere`).
///
/// A takeover engages `brake` right on the tap's thread, before `onTakeover`: the action in flight stops at its next
/// event without waiting for any hop. Any input of the user's at all, over the HUD too, is timed (`userInputAt`).
/// Callbacks run on the monitor's thread (or notification thread for activation); hop to your own actor in them.
public final class TakeoverMonitor: Sendable {
    public typealias Callback = @Sendable () -> Void

    /// The Dock's window level (`kCGDockWindowLevel`).
    public static let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
    /// Scroll events reuse the last window list for this long to avoid hitting CGWindowList at 60–120 Hz.
    public static let scrollCacheDuration: Duration = .milliseconds(100)

    private struct WindowListCache {
        var windows: [WindowRecord] = []
        var screens: [CGRect] = []
        var updatedAt: ContinuousClock.Instant?
    }

    /// A takeover, for the HUD and the log to say what it was.
    public struct Takeover: Sendable, Equatable {
        public var cause: DiagnosticPauseCause
        /// Where the pointer was, for the mouse. Nil for a key or an app coming to the front.
        public var location: CGPoint?
        public var at: ContinuousClock.Instant
    }

    private struct State {
        var filter = TakeoverFilter()
        var lastTakeover: Takeover?
        var onNudge: Callback?
        var onTakeover: Callback?
        var onDoubleEscape: Callback?
        var onLeftReview: Callback?
        var onStoppedCountdown: Callback?
        var isExcluded: (@Sendable (CGPoint) -> Bool)?
        var windowOwner: (@Sendable (CGPoint) -> Int32?)?
        var frontmostPID: (@Sendable () -> Int32?)?
        var isHUDFocused: (@Sendable () -> Bool)?
        var windowCache = WindowListCache()
        /// Until then, pointer travel is not a takeover (see `allowPointerTravel`).
        var pointerGraceUntil: ContinuousClock.Instant?
        /// See `passiveInputAt`.
        var passiveInputAt: ContinuousClock.Instant?
        /// See `userInputAt`.
        var userInputAt: ContinuousClock.Instant?
        /// See `userActedAt`.
        var userActedAt: ContinuousClock.Instant?
        /// See `actedElsewhereAt`.
        var actedElsewhereAt: ContinuousClock.Instant?
        var brake: ActionBrake?
    }

    private final class Running: @unchecked Sendable {
        // @unchecked: `tap` and `runLoop` are set once on the tap thread before `start()` returns, then only read.
        // `activationObserver` is set once in `start()` and removed in `stop()`.
        var tap: CFMachPort?
        var runLoop: CFRunLoop?
        var activationObserver: (any NSObjectProtocol)?
        /// Started with signals that hear no input: there is no tap.
        var isDeaf = false
    }

    private let windowServer: any WindowServerReads
    private let ownPID: Int32
    private let signals: MacSignals
    private let state = Mutex(State())
    private let running = Mutex<Running?>(nil)

    /// `signals`: with ones that hear no input, `start` makes no tap, and only what `handle` is given counts.
    public init(windowServer: any WindowServerReads = LiveWindowServer(),
                ownPID: Int32 = ProcessInfo.processInfo.processIdentifier, signals: MacSignals = .real) {
        self.windowServer = windowServer
        self.ownPID = ownPID
        self.signals = signals
    }

    /// Foreground (default) or scoped to one background target app (BG8).
    public var scope: TakeoverScope {
        get { state.withLock { $0.filter.scope } }
        set {
            state.withLock { state in
                if state.filter.scope != newValue {
                    state.filter.scope = newValue
                    state.windowCache = WindowListCache()
                }
            }
        }
    }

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

    /// Optional override for resolving the owner pid of the topmost window at a global point in `.background` scope.
    /// Nil (default) reads from `windowServer` via `windowOwnerPID(at:in:ownPID:screens:)` (with a 100 ms cache for
    /// scrolls and fresh reads for clicks).
    public var windowOwner: (@Sendable (CGPoint) -> Int32?)? {
        get { state.withLock { $0.windowOwner } }
        set { state.withLock { $0.windowOwner = newValue } }
    }

    /// Optional override for reading the frontmost app pid in `.background` scope. Nil (default) reads
    /// `windowServer.frontmostPID()`.
    public var frontmostPID: (@Sendable () -> Int32?)? {
        get { state.withLock { $0.frontmostPID } }
        set { state.withLock { $0.frontmostPID = newValue } }
    }

    /// Asked on the tap thread for keyboard events in `.background` scope: true while Superdive's HUD has keyboard
    /// focus, so Escape twice stops the background task.
    public var isHUDFocused: (@Sendable () -> Bool)? {
        get { state.withLock { $0.isHUDFocused } }
        set { state.withLock { $0.isHUDFocused = newValue } }
    }

    /// Escape twice stops whatever app is in front (`TakeoverFilter.stopsAnywhere`): a coding agent's task.
    public var stopsAnywhere: Bool {
        get { state.withLock { $0.filter.stopsAnywhere } }
        set { state.withLock { $0.filter.stopsAnywhere = newValue } }
    }

    /// No task runs: only Escape twice counts, as a stop (`TakeoverFilter.escapeOnly`).
    public var escapeOnly: Bool {
        get { state.withLock { $0.filter.escapeOnly } }
        set { state.withLock { $0.filter.escapeOnly = newValue } }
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

    /// When the user last gave any input, takeover or not, over the HUD included (`TakeoverFilter.lastUserInput`).
    public var userInputAt: ContinuousClock.Instant? {
        state.withLock { $0.userInputAt }
    }

    /// When the user last clicked, scrolled, dragged or pressed a key (`TakeoverFilter.lastUserAct`).
    public var userActedAt: ContinuousClock.Instant? {
        state.withLock { $0.userActedAt }
    }

    /// When the user last clicked, scrolled, dragged or pressed a key away from Superdive, or went to the app a task works
    /// in, also while the task was paused already: from then on the screen is theirs, whatever it was paused for.
    public var actedElsewhereAt: ContinuousClock.Instant? {
        state.withLock { $0.actedElsewhereAt }
    }

    /// The input that last took over from a task that was acting (not input while it was paused already), since `start`.
    public var lastTakeover: Takeover? { state.withLock { $0.lastTakeover } }

    /// What the user's newest takeover was, also one while the task was paused already (`lastTakeover` is what paused it).
    public var lastCause: DiagnosticPauseCause? { state.withLock { $0.filter.lastCause } }

    /// Called as a nudge of the mouse begins, on the tap's thread, once the brake holds: the pointer is the user's until
    /// the hand rests.
    public var onNudge: Callback? {
        get { state.withLock { $0.onNudge } }
        set { state.withLock { $0.onNudge = newValue } }
    }

    /// The Talk shortcut while a review card can be answered by voice (`TakeoverFilter.answerShortcut`).
    public var answerShortcut: TakeoverFilter.ShortcutMatch? {
        get { state.withLock { $0.filter.answerShortcut } }
        set { state.withLock { $0.filter.answerShortcut = newValue } }
    }

    /// Engaged by every takeover, on the tap's thread before `onTakeover` runs: user input wins mid-action.
    public var brake: ActionBrake? {
        get { state.withLock { $0.brake } }
        set { state.withLock { $0.brake = newValue } }
    }

    /// Whether an action decided on a look at the screen taken at `lastLook` (nil: none) is blind to the user's input
    /// at `passiveInput` (nil: none): they were busy at the screen after the look, while takeover was passive.
    public static func isBlind(to passiveInput: ContinuousClock.Instant?, lastLook: ContinuousClock.Instant?) -> Bool {
        guard let passiveInput else { return false }
        guard let lastLook else { return true }
        return passiveInput > lastLook
    }

    /// Owner pid of the topmost interactive window containing `point` in `windows` (front to back), skipping
    /// Superdive's own windows (HUD/overlay), fully transparent windows, the pointer's cursor layer, and the Dock's and
    /// other full-screen transparent system layers above normal windows (PR #53/#55).
    public static func windowOwnerPID(at point: CGPoint, in windows: [WindowRecord], ownPID: Int32,
                                      screens: [CGRect] = []) -> Int32? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        for window in windows {
            guard window.pid > 0, window.pid != ownPID, window.alpha > 0 else { continue }
            guard window.bounds.contains(point) else { continue }
            if window.ownerName == "Dock" && window.layer == dockLayer { continue }
            if window.layer > 0,
               window.layer >= VisibleArea.cursorLayer
                   || screens.contains(where: { window.bounds.insetBy(dx: -1, dy: -1).contains($0) }) {
                continue
            }
            return window.pid
        }
        return nil
    }

    /// An explicit review waits: pointer travel is the user's, but a click, scroll or key away from the HUD calls
    /// `onLeftReview` (see `TakeoverFilter.reviewing`).
    public var reviewing: Bool {
        get { state.withLock { $0.filter.reviewing } }
        set { state.withLock { $0.filter.reviewing = newValue } }
    }

    /// The waiting review's card counts down: the user's hand on the mouse calls `onStoppedCountdown`, once
    /// (`TakeoverFilter.countingDown`).
    public var countingDown: Bool {
        get { state.withLock { $0.filter.countingDown } }
        set { state.withLock { $0.filter.countingDown = newValue } }
    }

    /// The HUD text field holds keyboard focus (`TakeoverFilter.hudFocused`): HUD typing does not trigger takeover.
    public var hudFocused: Bool {
        get { state.withLock { $0.filter.hudFocused } }
        set { state.withLock { $0.filter.hudFocused = newValue } }
    }

    /// Superdive's own global shortcuts, never a takeover (`TakeoverFilter.ignoredShortcuts`).
    public var ignoredShortcuts: [TakeoverFilter.ShortcutMatch] {
        get { state.withLock { $0.filter.ignoredShortcuts } }
        set { state.withLock { $0.filter.ignoredShortcuts = newValue } }
    }

    /// Convenience single-shortcut view over `ignoredShortcuts`.
    public var ignoredShortcut: TakeoverFilter.ShortcutMatch? {
        get { state.withLock { $0.filter.ignoredShortcut } }
        set { state.withLock { $0.filter.ignoredShortcut = newValue } }
    }

    /// Records the target of an outgoing synthetic pointer event (`CGEventHands.onSyntheticPointer`) so a
    /// WindowServer-coalesced untagged `.mouseMoved` within 40 ms and 3 pt is absorbed as synthetic jitter rather than
    /// aborting an in-flight click.
    public func noteSyntheticPointer(at point: CGPoint, at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.filter.noteSyntheticPointer(at: point, at: now) }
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

    public var onStoppedCountdown: Callback? {
        get { state.withLock { $0.onStoppedCountdown } }
        set { state.withLock { $0.onStoppedCountdown = newValue } }
    }

    /// True while the tap exists and is enabled.
    public var isArmed: Bool {
        running.withLock { running in
            guard let tap = running?.tap else { return running?.isDeaf == true }
            return CGEvent.tapIsEnabled(tap: tap)
        }
    }

    static let eventMask: CGEventMask = [
        CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
        .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown, .flagsChanged,
    ].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }

    /// Creates the tap and starts listening. Already started (watching for Escape twice while the user talked), it only
    /// starts over from where the pointer is now, as a new tap would; an Escape already pressed still counts.
    /// Throws `SuperdiveError.permission(Permission.inputMonitoring.title)` when macOS refuses the tap.
    public func start() throws {
        let pointer = signals.hearsInput ? CGEvent(source: nil)?.location : nil
        let modifiers = signals.hearsInput ? CGEventSource.flagsState(.hidSystemState) : []
        state.withLock { state in
            state.filter.reset(anchor: pointer, modifiers: modifiers)
            state.windowCache = WindowListCache()
            state.passiveInputAt = nil
            state.userInputAt = nil
            state.userActedAt = nil
            state.actedElsewhereAt = nil
            state.lastTakeover = nil
        }
        if running.withLock({ $0 != nil }) { return }

        let box = Running()
        if signals.hearsInput { try listen(box) } else { box.isDeaf = true }
        box.activationObserver = signals.workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.handleActivation(pid: app.processIdentifier)
        }
        running.withLock { $0 = box }
    }

    /// Puts the tap in `box`, on a thread of its own.
    private func listen(_ box: Running) throws {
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
    }

    public func stop() {
        guard let box = running.withLock({ running -> Running? in
            defer { running = nil }
            return running
        }) else { return }
        if let observer = box.activationObserver {
            signals.workspace.removeObserver(observer)
        }
        if let tap = box.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop = box.runLoop { CFRunLoopStop(runLoop) }
        state.withLock { $0.windowCache = WindowListCache() }
    }

    // MARK: Tap and activation

    /// Handles an application becoming frontmost (`NSWorkspace.didActivateApplicationNotification`, or injected in tests).
    /// In `.background(targetPID, _)` scope, activating `targetPID` pauses immediately (and engages `brake` first).
    public func handleActivation(pid: Int32, at time: Double? = nil, now: ContinuousClock.Instant = .now) {
        let eventTime = time ?? Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        let (decision, callback) = state.withLock { state -> (TakeoverFilter.Decision, Callback?) in
            state.windowCache = WindowListCache()
            let input = TakeoverFilter.Input(kind: .appActivated(pid: pid), time: eventTime, frontPID: pid)
            return Self.apply(input, to: &state, now: now)
        }
        if decision != .ignore { callback?() }
    }

    /// One event from the tap (tests feed events they made).
    func handle(type: CGEventType, event: CGEvent, now: ContinuousClock.Instant = .now) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap = running.withLock({ $0?.tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        default:
            break
        }
        guard let kind = Self.kind(of: type, event: event) else { return }
        let location = event.location
        let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == SuperdiveEventTag
        let isMouse = kind == .mouseMoved || kind == .mouseDown || kind == .mouseDragged || kind == .scroll

        // Snapshot hooks and check scroll cache under the lock; run external callbacks and CGWindowList outside it.
        let (scope, escapeOnly, excludedByRect, isExcluded, windowOwner, frontmostPID, isHUDFocused, cachedWindowPID) =
            state.withLock { state -> (TakeoverScope, Bool, Bool, (@Sendable (CGPoint) -> Bool)?,
                                       (@Sendable (CGPoint) -> Int32?)?, (@Sendable () -> Int32?)?,
                                       (@Sendable () -> Bool)?, Int32??) in
                let byRect = isMouse && state.filter.excludedRects.contains { $0.contains(location) }
                var cachedPID: Int32?? = nil
                if case .background = state.filter.scope, !state.filter.escapeOnly, !isSynthetic, !byRect,
                   kind == .scroll, state.windowOwner == nil,
                   let updated = state.windowCache.updatedAt {
                    let age = updated.duration(to: now)
                    if age >= .zero && age < Self.scrollCacheDuration {
                        cachedPID = .some(Self.windowOwnerPID(at: location, in: state.windowCache.windows,
                                                              ownPID: ownPID, screens: state.windowCache.screens))
                    }
                }
                return (state.filter.scope, state.filter.escapeOnly, byRect, state.isExcluded, state.windowOwner,
                        state.frontmostPID, state.isHUDFocused, cachedPID)
            }

        // Asked outside the state lock: the predicate takes its own.
        let excluded = isMouse ? (isExcluded?(location) ?? false) : false

        var windowPID: Int32?
        var frontPID: Int32?
        var hudFocused = false
        var refreshedCache: WindowListCache?

        if case .background = scope, !isSynthetic {
            switch kind {
            case .mouseDown, .scroll:
                if !excluded, !excludedByRect, !escapeOnly {
                    if let windowOwner {
                        windowPID = windowOwner(location)
                    } else if let cachedWindowPID {
                        windowPID = cachedWindowPID
                    } else {
                        let screens = windowServer.screens()
                        let windows = windowServer.onScreenWindows()
                        refreshedCache = WindowListCache(windows: windows, screens: screens, updatedAt: now)
                        windowPID = Self.windowOwnerPID(at: location, in: windows, ownPID: ownPID, screens: screens)
                    }
                }
            case .keyDown:
                frontPID = frontmostPID?() ?? windowServer.frontmostPID()
                hudFocused = isHUDFocused?() ?? false
            case .flagsChanged:
                frontPID = frontmostPID?() ?? windowServer.frontmostPID()
            case .mouseMoved, .mouseDragged, .appActivated:
                break
            }
        }

        let (decision, callback) = state.withLock { state -> (TakeoverFilter.Decision, Callback?) in
            if let refreshedCache { state.windowCache = refreshedCache }
            let input = TakeoverFilter.Input(
                kind: kind, location: location, time: Double(event.timestamp) / 1e9,
                isSynthetic: isSynthetic, isExcluded: excluded,
                inPointerGrace: state.pointerGraceUntil.map { now < $0 } ?? false,
                windowPID: windowPID, frontPID: frontPID, hudFocused: hudFocused, flags: event.flags)
            return Self.apply(input, to: &state, now: now)
        }
        if decision != .ignore { callback?() }
    }

    private static func apply(_ input: TakeoverFilter.Input, to state: inout State,
                              now: ContinuousClock.Instant) -> (TakeoverFilter.Decision, Callback?) {
        let passiveBefore = state.filter.lastPassiveInput
        let inputBefore = state.filter.lastUserInput
        let actBefore = state.filter.lastUserAct
        // With nothing to hold back (no brake), or paused already, a small move is the user's input as any other.
        let paused = state.brake?.isEngaged ?? false
        state.filter.holdsNudges = state.brake != nil && !paused
        let decision = state.filter.handle(input, now: now)
        if decision == .takeover || decision == .leftReview, state.filter.lastCause.map({ $0 != .moved && $0 != .modifier }) == true {
            state.actedElsewhereAt = now
        }
        if state.filter.lastPassiveInput != passiveBefore { state.passiveInputAt = now }
        if state.filter.lastUserInput != inputBefore { state.userInputAt = now }
        if state.filter.lastUserAct != actBefore { state.userActedAt = now }
        switch decision {
        case .ignore: return (decision, nil)
        case .hold:
            let begins = state.brake?.handMoved(at: now) ?? false
            return (decision, begins ? state.onNudge : nil)
        case .takeover:
            if !paused || state.lastTakeover == nil { state.lastTakeover = takeover(input, by: state.filter.lastCause, at: now) }
            state.brake?.engage()
            return (decision, state.onTakeover)
        case .doubleEscape: return (decision, state.onDoubleEscape)
        case .leftReview:
            state.lastTakeover = takeover(input, by: state.filter.lastCause, at: now)
            return (decision, state.onLeftReview)
        case .stoppedCountdown: return (decision, state.onStoppedCountdown)
        }
    }

    private static func takeover(_ input: TakeoverFilter.Input, by cause: DiagnosticPauseCause?,
                                 at now: ContinuousClock.Instant) -> Takeover {
        let isMouse: Bool = switch input.kind {
        case .mouseMoved, .mouseDown, .mouseDragged, .scroll: true
        case .keyDown, .flagsChanged, .appActivated: false
        }
        return Takeover(cause: cause ?? .other, location: isMouse ? input.location : nil, at: now)
    }

    /// The app whose window `takeover` clicked, scrolled or dragged in, or for a key the one in front: for the HUD to name.
    /// Nil when it isn't known, and for a move, which is over an app only by chance. Reads the window list: not on the main
    /// thread.
    public func app(of takeover: Takeover) -> Int32? {
        switch takeover.cause {
        case .clicked, .dragged, .scrolled:
            guard let location = takeover.location else { return nil }
            return Self.windowOwnerPID(at: location, in: windowServer.onScreenWindows(), ownPID: ownPID,
                                       screens: windowServer.screens())
        case .key, .modifier, .appActivated:
            return windowServer.frontmostPID().flatMap { $0 == ownPID ? nil : $0 }
        case .moved, .asked, .correcting, .locked, .passwordField, .other:
            return nil
        }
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
