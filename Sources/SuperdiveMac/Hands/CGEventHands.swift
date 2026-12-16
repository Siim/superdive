import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Synthetic mouse and keyboard input through one private `CGEventSource`.
///
/// Every event carries `SuperdiveEventTag` in `eventSourceUserData` and is posted at the HID tap, so it looks like
/// hardware input to apps while `TakeoverMonitor` can still tell it from the user's.
///
/// User input wins mid-action: before every posted event (each glide sample, click, character or chunk of long text,
/// chord part and scroll tick) it checks the `brake` (a takeover) and the task's cancellation (Stop), and drops the
/// rest of the action at that boundary. A cut-off glide never clicks. What is already down is still let go: a mouse
/// button goes up, a key and the modifiers held for it go up, and a scroll gesture ends, so nothing stays pressed
/// behind the user's own input. A brake throws `ActionInterrupted` (saying whether anything with an effect landed
/// first); a stop throws `CancellationError`, or `ActionInterrupted(partial: true)` once something with an effect
/// landed (the Return that sent a message's first line), so the Pilot never reports that nothing was sent.
public final class CGEventHands: Hands, @unchecked Sendable {
    // @unchecked: `source` is only used to create events (thread-safe in CoreGraphics); `actionSpeedSetting` is behind a Mutex.

    public let accessibility: AXAccessibility
    public let apps: any AppCatalog
    /// Engaged by a takeover: the action in flight stops at its next event.
    public let brake: ActionBrake?
    private let source: CGEventSource?
    private let actionSpeedSetting: Mutex<ActionSpeed>
    private let poster: any EventPoster
    private let pointer: @Sendable () -> CGPoint
    private let reduceMotion: @Sendable () -> Bool
    private let pauseOverride: (@Sendable (Duration) async throws -> Void)?
    private let secureFocus: (@Sendable () async -> Bool)?
    private let unaimedScroll: (@Sendable () async -> CGPoint?)?
    private let scrollPaneAt: (@Sendable (CGPoint) async -> ScrollPane?)?
    private let focusedElement: (@Sendable () async -> UIElement?)?
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private let hudFocusedCheck = Mutex<(@Sendable () -> Bool)?>(nil)
    private let syntheticPointerCallback = Mutex<(@Sendable (CGPoint) -> Void)?>(nil)
    private let clickWindowServer: (any WindowServerReads)?
    private let ownPID: Int32
    private let activatePID: (@Sendable (Int32) async throws -> Void)?
    private let lastPost = Mutex<ContinuousClock.Instant?>(nil)

    /// How often `type(_:into:)` polls Accessibility for focus to settle after clicking a field, and its cap.
    static let focusPollInterval: Duration = .milliseconds(5)
    static let focusPollTimeout: Duration = .milliseconds(60)
    /// Shorter focus-settle cap when clicking inside an already-focused editable field (repositioning the caret).
    static let sameEditableFieldFocusPollTimeout: Duration = .milliseconds(15)
    /// Accessibility roles representing editable text inputs (mirrors `Pilot.editableRoles`).
    static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXTokenField", "AXSecureTextField",
    ]
    /// How often `scroll(.top/.bottom)` polls the scroll pane after `Home`/`End`, and its cap.
    static let scrollEndPollInterval: Duration = .milliseconds(20)
    static let scrollEndPollTimeout: Duration = .milliseconds(120)
    /// Poll interval and Accessibility nudge delay when waiting for an activated app to come to the front.
    static let frontmostPollInterval: Duration = .milliseconds(15)
    static let frontmostNudgeDelay: Duration = .milliseconds(150)
    /// Maximum wait for a non-frontmost normal-layer window's app to become frontmost before clicking it.
    static let clickActivationTimeout: Duration = .milliseconds(400)

    /// Returns true while the HUD text field holds keyboard focus (`KeepFocusMode.automatic`), so `scroll(.top/.bottom)`
    /// uses wheel gestures instead of posting `Home`/`End`/`cmd+arrow` key events into the HUD.
    public var isHUDFocused: (@Sendable () -> Bool)? {
        get { hudFocusedCheck.withLock { $0 } }
        set { hudFocusedCheck.withLock { $0 = newValue } }
    }

    /// Called right before posting a synthetic pointer event (`mouseMoved`, clicks, drags) so `TakeoverMonitor` can
    /// absorb WindowServer-coalesced micro-jitter at that position instead of firing a false takeover.
    public var onSyntheticPointer: (@Sendable (CGPoint) -> Void)? {
        get { syntheticPointerCallback.withLock { $0 } }
        set { syntheticPointerCallback.withLock { $0 = newValue } }
    }

    /// How quickly and visibly pointer movement, clicks, typing, and key presses are paced.
    public var actionSpeed: ActionSpeed {
        get { actionSpeedSetting.withLock { $0 } }
        set { actionSpeedSetting.withLock { $0 = newValue } }
    }

    /// Concrete pacing parameters for the current `actionSpeed` and macOS Reduce Motion preference.
    public var pacing: ActionPacing {
        actionSpeed.pacing(reduceMotion: reduceMotion())
    }

    /// Legacy cursor-travel view of `actionSpeed`.
    public var speed: CursorSpeed {
        get { CursorSpeed(actionSpeed: actionSpeed) }
        set { actionSpeed = ActionSpeed(cursorSpeed: newValue) }
    }

    /// How long the button stays down in a click for the current `actionSpeed`.
    public var clickHold: Duration { pacing.clickHold }

    /// How long a drag holds the button down before it moves, and still at its last point before it lets go: apps
    /// read a quick press-and-move as a click. Tuned live.
    public let dragHold: Duration = .milliseconds(50)
    public let dragDwell: Duration = .milliseconds(80)

    /// When the last event was posted. How long input went on after each takeover is `ActionBrake.overruns`.
    public var lastPosted: ContinuousClock.Instant? { lastPost.withLock { $0 } }

    public convenience init(accessibility: AXAccessibility = .shared, apps: any AppCatalog = InstalledApps.shared,
                            actionSpeed: ActionSpeed = .balanced, brake: ActionBrake? = nil,
                            onSyntheticPointer: (@Sendable (CGPoint) -> Void)? = nil) {
        self.init(accessibility: accessibility, apps: apps, actionSpeed: actionSpeed, brake: brake,
                  poster: HIDEventPoster(), pointer: { Self.cursorLocation() },
                  reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
                  pause: nil, secureFocus: nil, onSyntheticPointer: onSyntheticPointer,
                  clickWindowServer: LiveWindowServer(), ownPID: ProcessInfo.processInfo.processIdentifier,
                  activatePID: nil)
    }

    public convenience init(accessibility: AXAccessibility = .shared, apps: any AppCatalog = InstalledApps.shared,
                            speed: CursorSpeed, brake: ActionBrake? = nil,
                            onSyntheticPointer: (@Sendable (CGPoint) -> Void)? = nil) {
        self.init(accessibility: accessibility, apps: apps, actionSpeed: ActionSpeed(cursorSpeed: speed), brake: brake,
                  onSyntheticPointer: onSyntheticPointer)
    }

    /// `poster` receives every event; `pointer` says where the pointer is; `reduceMotion` reports macOS Reduce Motion;
    /// `pause` overrides `Task.sleep` in deterministic pacing tests; `secureFocus` says whether a password field has the
    /// focus, `unaimedScroll` where a scroll with no point goes, `scrollPane` what scroll area is at a point,
    /// `focusedElement` what has keyboard focus (nil: ask Accessibility), `now`/`sleep` drive post-click focus and
    /// scroll-end polling, `onSyntheticPointer` reports synthetic pointer coordinates before posting, and
    /// `clickWindowServer`/`ownPID`/`activatePID` activate non-frontmost normal-layer windows before clicking (nil in
    /// tests so fake posters never touch live WindowServer state).
    init(accessibility: AXAccessibility, apps: any AppCatalog, actionSpeed: ActionSpeed, brake: ActionBrake?,
         poster: any EventPoster, pointer: @escaping @Sendable () -> CGPoint,
         reduceMotion: @escaping @Sendable () -> Bool = { false },
         pause: (@Sendable (Duration) async throws -> Void)? = nil,
         secureFocus: (@Sendable () async -> Bool)?, unaimedScroll: (@Sendable () async -> CGPoint?)? = nil,
         scrollPane: (@Sendable (CGPoint) async -> ScrollPane?)? = nil,
         focusedElement: (@Sendable () async -> UIElement?)? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onSyntheticPointer: (@Sendable (CGPoint) -> Void)? = nil,
         clickWindowServer: (any WindowServerReads)? = nil,
         ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
         activatePID: (@Sendable (Int32) async throws -> Void)? = nil) {
        self.accessibility = accessibility
        self.apps = apps
        self.brake = brake
        self.poster = poster
        self.pointer = pointer
        self.reduceMotion = reduceMotion
        self.pauseOverride = pause
        self.secureFocus = secureFocus
        self.unaimedScroll = unaimedScroll
        scrollPaneAt = scrollPane
        self.focusedElement = focusedElement
        self.now = now
        self.sleep = sleep
        self.clickWindowServer = clickWindowServer
        self.ownPID = ownPID
        self.activatePID = activatePID
        syntheticPointerCallback.withLock { $0 = onSyntheticPointer }
        actionSpeedSetting = Mutex(actionSpeed)
        let source = CGEventSource(stateID: .privateState)
        // Don't hold back the user's hardware events after ours: takeover must see them at once.
        source?.localEventsSuppressionInterval = 0
        source?.userData = SuperdiveEventTag
        self.source = source
    }

    convenience init(accessibility: AXAccessibility, apps: any AppCatalog, speed: CursorSpeed, brake: ActionBrake?,
                     poster: any EventPoster, pointer: @escaping @Sendable () -> CGPoint,
                     secureFocus: (@Sendable () async -> Bool)?, unaimedScroll: (@Sendable () async -> CGPoint?)? = nil,
                     scrollPane: (@Sendable (CGPoint) async -> ScrollPane?)? = nil,
                     focusedElement: (@Sendable () async -> UIElement?)? = nil,
                     now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
                     sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.init(accessibility: accessibility, apps: apps, actionSpeed: ActionSpeed(cursorSpeed: speed), brake: brake,
                  poster: poster, pointer: pointer, reduceMotion: { false }, pause: nil, secureFocus: secureFocus,
                  unaimedScroll: unaimedScroll, scrollPane: scrollPane, focusedElement: focusedElement,
                  now: now, sleep: sleep)
    }

    public func perform(_ action: Action) async throws {
        let stroke = Stroke()
        do {
            switch action {
            case let .click(point, button, count):
                try await click(at: point, button: button, count: count, stroke: stroke)
            case let .press(element, clickIfFails):
                try await press(element, clickIfFails: clickIfFails, stroke: stroke)
            case let .type(text, into):
                try await type(text, into: into, stroke: stroke)
            case let .keys(chord):
                try await press(chord, stroke: stroke)
            case let .scroll(direction, point):
                try await scroll(direction, at: point, stroke: stroke)
            case let .openApp(name):
                try checkpoint(stroke)
                try await openApp(name)
            case let .drag(points):
                try await drag(points, stroke: stroke)
            }
        } catch is CancellationError where stroke.landed {
            // Stopped part-way: what landed is said, as for a takeover.
            throw ActionInterrupted(partial: true)
        }
    }

    // MARK: Event boundaries

    /// One action's events so far: whether anything with an effect (a click, a key, a character, a scroll tick) was
    /// posted, so an action cut off part-way says so. Pointer moves don't count.
    private final class Stroke {
        var landed = false
    }

    /// Before each event: Stop (cancellation) or a takeover (the brake) drops the rest of the action. Stop comes first:
    /// a stopped task ends, where a cut-off one pauses.
    private func checkpoint(_ stroke: Stroke) throws {
        if Task.isCancelled { throw CancellationError() }
        if brake?.isEngaged == true { throw ActionInterrupted(partial: stroke.landed) }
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
        try await move(to: point, stroke: Stroke())
    }

    private func sleep(for duration: Duration) async throws {
        guard duration > .zero else { return }
        if let pauseOverride {
            try await pauseOverride(duration)
        } else {
            try await Task.sleep(for: duration)
        }
    }

    private func move(to point: CGPoint, stroke: Stroke) async throws {
        let start = pointer()
        let distance = hypot(point.x - start.x, point.y - start.y)
        let duration = pacing.glideDuration(forDistance: distance)
        let path = CursorPath.points(from: start, to: point, duration: duration)
        let interval = Duration.seconds(1 / CursorPath.rate)
        let clock = ContinuousClock()
        var deadline = clock.now
        var previous = start
        for (index, step) in path.enumerated() {
            if index > 0 {
                if let pauseOverride {
                    try await pauseOverride(interval)
                } else {
                    deadline += interval
                    try await clock.sleep(until: deadline, tolerance: .milliseconds(1))
                }
            }
            try checkpoint(stroke)
            try post(mouse: .mouseMoved, at: step, button: .left, from: previous)
            previous = step
        }
    }

    /// Returns the owner PID of the topmost window at `point` only when it is a normal-layer (`layer == 0`) window
    /// belonging to another process (`pid != ownPID` and `pid != frontmostPID`).
    ///
    /// Skips Superdive's own windows, transparent windows, the cursor layer, Dock overlays, and full-screen system
    /// layers. Returns `nil` whenever a non-normal-layer window (menu bar `layer >= 24`, open menu, popover, or
    /// floating overlay) sits at `point`, so clicks on system UI or popovers never activate an unrelated window behind.
    static func clickActivationTargetPID(
        at point: CGPoint,
        in windows: [WindowRecord],
        frontmostPID: Int32?,
        ownPID: Int32,
        screens: [CGRect] = []
    ) -> Int32? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        for window in windows {
            guard window.isOnScreen, window.pid > 0, window.pid != ownPID, window.alpha > 0 else { continue }
            guard window.bounds.contains(point) else { continue }
            if window.ownerName == "Dock" && window.layer == TakeoverMonitor.dockLayer { continue }
            if window.layer > 0,
               window.layer >= VisibleArea.cursorLayer
                   || screens.contains(where: { window.bounds.insetBy(dx: -1, dy: -1).contains($0) }) {
                continue
            }
            guard window.layer == 0 else { return nil }
            guard window.pid != frontmostPID else { return nil }
            return window.pid
        }
        return nil
    }

    /// Activates the owning regular app of a non-frontmost normal-layer window under `point` before clicking so views
    /// with `acceptsFirstMouse == false` don't swallow the first click just to focus the window.
    private func activateWindowIfNeeded(at point: CGPoint, stroke: Stroke) async throws {
        guard let windowServer = clickWindowServer else { return }
        try checkpoint(stroke)
        let windows = windowServer.onScreenWindows()
        let screens = windowServer.screens()
        let frontPID = windowServer.frontmostPID()
        guard let targetPID = Self.clickActivationTargetPID(
            at: point, in: windows, frontmostPID: frontPID, ownPID: ownPID, screens: screens
        ) else { return }
        try checkpoint(stroke)
        if let activatePID {
            try await activatePID(targetPID)
            return
        }
        guard let running = NSRunningApplication(processIdentifier: targetPID),
              running.activationPolicy == .regular else { return }
        running.activate()
        await accessibility.raise(pid: targetPID)
        try await waitUntilFrontmost(pid: targetPID, timeout: Self.clickActivationTimeout, stroke: stroke)
    }

    public func click(at point: CGPoint, button: MouseButton = .left, count: Int = 1) async throws {
        try await click(at: point, button: button, count: count, stroke: Stroke())
    }

    private func click(at point: CGPoint, button: MouseButton = .left, count: Int = 1, stroke: Stroke) async throws {
        try validate(point)
        try await activateWindowIfNeeded(at: point, stroke: stroke)
        let pacing = self.pacing
        let here = pointer()
        if hypot(here.x - point.x, here.y - point.y) > 0.5 {
            try await move(to: point, stroke: stroke)
            try checkpoint(stroke)
            if pacing.postMoveDwell > .zero {
                try await sleep(for: pacing.postMoveDwell)
                try checkpoint(stroke)
            }
        }
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = button == .right
            ? (.rightMouseDown, .rightMouseUp, .right)
            : (.leftMouseDown, .leftMouseUp, .left)
        let clicks = min(3, max(1, count))
        for clickState in 1...clicks {
            if clickState > 1 { try await sleep(for: pacing.multiClickGap) }
            try checkpoint(stroke)
            try post(mouse: down, at: point, button: cgButton, clickState: clickState)
            stroke.landed = true
            // The button never stays down: the up follows whatever happens meanwhile.
            try? await sleep(for: pacing.clickHold)
            try post(mouse: up, at: point, button: cgButton, clickState: clickState)
        }
    }

    /// Presses at `points[0]`, moves through the rest with the button held and lets go at the last. The glide to the
    /// first point goes at the user's speed; cut off there, nothing is pressed. The stroke itself is paced on its own
    /// (`CursorPath.stroke`, 120 Hz), never by the speed setting: an instant one would be a single jump. Once the
    /// button is down it always comes up, where the stroke got to, whatever cuts it off: a takeover (part of it landed,
    /// `ActionInterrupted(partial: true)`), Stop or an error. Holding still before it moves and at its end, it lets go
    /// at once for either (`holdStill`).
    private func drag(_ points: [CGPoint], stroke: Stroke) async throws {
        guard let first = points.first, points.count >= 2 else {
            throw SuperdiveError.invalidOutput("a drag needs at least two points")
        }
        for point in points { try validate(point) }
        let here = pointer()
        if hypot(here.x - first.x, here.y - first.y) > 0.5 {
            try await move(to: first, stroke: stroke)
        }
        try checkpoint(stroke)
        try post(mouse: .leftMouseDown, at: first, button: .left)
        stroke.landed = true
        var last = first
        do {
            await holdStill(for: dragHold)
            try checkpoint(stroke)
            let interval = Duration.seconds(1 / CursorPath.rate)
            let clock = ContinuousClock()
            var deadline = clock.now
            for sample in CursorPath.stroke(through: points) {
                deadline += interval
                // Not throwing: Stop is caught at the checkpoint, which lets the button up.
                try? await clock.sleep(until: deadline, tolerance: .milliseconds(1))
                try checkpoint(stroke)
                try post(mouse: .leftMouseDragged, at: sample, button: .left, from: last)
                last = sample
            }
            await holdStill(for: dragDwell)
            // Taken over (the user's hand may have moved it on) or stopped while it held still at the end: it was cut
            // off, and a Stop says part of it landed (`perform`).
            try checkpoint(stroke)
        } catch {
            try? post(mouse: .leftMouseUp, at: last, button: .left)
            throw error
        }
        try post(mouse: .leftMouseUp, at: last, button: .left)
    }

    /// Waits `duration` with the button down, cut short as soon as a takeover engages the brake or Stop cancels the
    /// task (polled every 5 ms): the button then goes up well within the takeover's 50 ms.
    private func holdStill(for duration: Duration) async {
        let clock = ContinuousClock()
        let deadline = clock.now + duration
        while clock.now < deadline, brake?.isEngaged != true, !Task.isCancelled {
            try? await clock.sleep(until: min(deadline, clock.now + .milliseconds(5)), tolerance: .milliseconds(1))
        }
    }

    private func validate(_ point: CGPoint) throws {
        guard point.x.isFinite, point.y.isFinite else { throw SuperdiveError.invalidOutput("a click point off the screen") }
    }

    /// `previous`: where the last move or drag step left the pointer, which its delta fields say it moved from.
    private func post(mouse type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int = 1,
                      from previous: CGPoint? = nil) throws {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        else { throw SuperdiveError.permission(Permission.accessibility.title) }
        event.flags = []
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        if let previous {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - previous.x).rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - previous.y).rounded()))
        }
        if let notify = syntheticPointerCallback.withLock({ $0 }) {
            notify(point)
        }
        post(event)
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        poster.post(event)
        let now = ContinuousClock.now
        lastPost.withLock { $0 = now }
        brake?.posted(at: now)
    }

    // MARK: Press

    public func press(_ element: UIElement, clickIfFails: Bool = true) async throws {
        try await press(element, clickIfFails: clickIfFails, stroke: Stroke())
    }

    private func press(_ element: UIElement, clickIfFails: Bool, stroke: Stroke) async throws {
        try checkpoint(stroke)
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
            try await click(at: CGPoint(x: frame.midX, y: frame.midY), stroke: stroke)
        }
    }

    // MARK: Keyboard

    public func type(_ text: String, into point: CGPoint? = nil) async throws {
        try await type(text, into: point, stroke: Stroke())
    }

    /// Identity of the focused element for post-click focus polling, ignoring `UIElement.snapshot` (which increments on
    /// every Accessibility read).
    struct FocusToken: Sendable, Equatable {
        var id: Int
        var role: String
        var subrole: String?
        var label: String?
        var frame: CGRect
        var ownerBundleID: String?
        var isSecure: Bool

        init(_ element: UIElement) {
            id = element.id
            role = element.role
            subrole = element.subrole
            label = element.label
            frame = element.frame
            ownerBundleID = element.ownerBundleID
            isSecure = element.isSecure
        }
    }

    private func currentFocus() async -> FocusToken? {
        let element = if let focusedElement { await focusedElement() } else { await accessibility.focusedElement() }
        return element.map(FocusToken.init)
    }

    private func isSecureFocus() async -> Bool {
        if let secureFocus { return await secureFocus() }
        return await accessibility.focusIsSecure()
    }

    /// Polls Accessibility after clicking a field to focus it, returning as soon as focus lands on a different element
    /// (or a password field, which `type` then refuses) and capping cleanly at `focusPollTimeout` if focus never
    /// changes — or at `sameEditableFieldFocusPollTimeout` (15 ms) when clicking inside an already-focused editable
    /// field. Transient `nil` readings while focus moves from one field to another keep polling rather than typing
    /// before the target field accepts keys.
    private func waitForFocusChange(from before: FocusToken?, clicked point: CGPoint, stroke: Stroke) async throws {
        let alreadyFocusedEditable = before.map {
            Self.editableRoles.contains($0.role) && $0.frame.contains(point)
        } ?? false
        let timeout = alreadyFocusedEditable ? Self.sameEditableFieldFocusPollTimeout : Self.focusPollTimeout
        let deadline = now() + timeout
        while true {
            try checkpoint(stroke)
            if let after = await currentFocus() {
                if after != before { return }
            } else if await isSecureFocus() {
                return
            }
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { return }
            try await sleep(min(Self.focusPollInterval, remaining))
        }
    }

    private func type(_ text: String, into point: CGPoint?, stroke: Stroke) async throws {
        let pacing = self.pacing
        if let point {
            try checkpoint(stroke)
            let beforeFocus = await currentFocus()
            try await click(at: point, stroke: stroke)
            try await waitForFocusChange(from: beforeFocus, clicked: point, stroke: stroke)
        }
        if await isSecureFocus() {
            throw SuperdiveError.refused("Superdive doesn't type into password fields.")
        }
        // Some apps (Calculator, games, terminals) read one character per key event, so short text goes one
        // grapheme per event. Long text goes in 20-unit chunks for speed: the brake is checked before every posted
        // event, so a takeover lets at most the one chunk in flight through.
        let pieces = text.count <= 48 ? text.flatMap { TextChunker.pieces(String($0)) } : TextChunker.pieces(text)
        for (index, piece) in pieces.enumerated() {
            try checkpoint(stroke)
            switch piece {
            case .returnKey:
                try await tap(key: KeyCodes.returnKey, flags: [], pacing: pacing, stroke: stroke)
                if index + 1 < pieces.count {
                    try checkpoint(stroke)
                    try await sleep(for: max(pacing.typingInterval, pacing.interKeyDelay))
                }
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
                stroke.landed = true
                if index + 1 < pieces.count {
                    try checkpoint(stroke)
                    try await sleep(for: pacing.typingInterval)
                }
            }
        }
    }

    public func press(_ chord: KeyChord) async throws {
        try await press(chord, stroke: Stroke())
    }

    private func press(_ chord: KeyChord, stroke: Stroke) async throws {
        guard let (code, flags) = KeyCodes.resolve(chord) else {
            throw SuperdiveError.invalidOutput("unknown key \(chord.key)")
        }
        let pacing = self.pacing
        // Modifier keys go down first and up last, like fingers on a keyboard. Cut off part-way, the ones down go up:
        // a modifier left down would change every key the user presses next.
        var held: [KeyModifier] = []
        var heldFlags: CGEventFlags = []
        do {
            for modifier in chord.modifiers.sorted() {
                try checkpoint(stroke)
                heldFlags.formUnion(KeyCodes.flags(for: [modifier]))
                try postKey(KeyCodes.modifierKeys[modifier]!, down: true, flags: heldFlags)
                held.append(modifier)
                if pacing.interKeyDelay > .zero {
                    try checkpoint(stroke)
                    try await sleep(for: pacing.interKeyDelay)
                }
            }
            try checkpoint(stroke)
            try await tap(key: code, flags: flags, pacing: pacing, stroke: stroke)
        } catch {
            letGo(held, flags: heldFlags)
            throw error
        }
        letGo(held, flags: heldFlags)
    }

    /// Releases the modifiers in `held` (pressed in that order, `flags` all down), last pressed first.
    private func letGo(_ held: [KeyModifier], flags: CGEventFlags) {
        var flags = flags
        for modifier in held.reversed() {
            flags.subtract(KeyCodes.flags(for: [modifier]))
            try? postKey(KeyCodes.modifierKeys[modifier]!, down: false, flags: flags)
        }
    }

    /// A key down and up. The up always follows, also when the task is stopped meanwhile.
    private func tap(key: CGKeyCode, flags: CGEventFlags, pacing: ActionPacing, stroke: Stroke) async throws {
        try postKey(key, down: true, flags: flags)
        stroke.landed = true
        try? await sleep(for: pacing.keyTapDuration)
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
        try await scroll(direction, at: point, stroke: Stroke())
    }

    /// Gestures at most for a scroll to the top or bottom by the wheel (`wheelToEnd`), and the pixels per tick in them.
    static let wheelToEndGestures = 30
    static let wheelToEndStep: Int32 = 144

    /// Scrolls at `point`, or with no point under the pointer while it is over a window of the app in front, otherwise in
    /// that app's frontmost window (`AXAccessibility.unaimedScrollPoint`): never over another app's window. The pointer
    /// goes there first: the window under it is what scrolls.
    private func scroll(_ direction: ScrollDirection, at point: CGPoint?, stroke: Stroke) async throws {
        let location: CGPoint
        if let point {
            location = point
        } else if let found = await unaimedScrollPoint() {
            location = found
        } else {
            throw SuperdiveError.refused("Nothing to scroll: the app in front has no window on screen.")
        }
        try validate(location)
        if hypot(pointer().x - location.x, pointer().y - location.y) > 0.5 {
            try await move(to: location, stroke: stroke)
        }
        switch direction {
        case .up, .down:
            try await wheel(direction == .up ? Self.scrollStep : -Self.scrollStep, at: location, stroke: stroke)
        case .top, .bottom:
            let toTop = direction == .top
            let pane = await scrollPane(at: location)
            if isHUDFocused?() == true || (pane != nil && !pane!.holdsFocus) {
                // While the HUD field holds focus (or the keyboard focus is in another pane), keys would land in the
                // HUD or scroll the wrong pane (and cmd+arrow in Finder may open a file or leave the folder).
                return try await wheelToEnd(toTop, at: location, from: pane?.position, stroke: stroke)
            }
            try await press(KeyChord(key: toTop ? "home" : "end"), stroke: stroke)
            let position = try await waitForScrollEnd(toTop: toTop, at: location, stroke: stroke)
            // Home/End don't reach every view (web text fields, some lists). When the scroll position is readable and
            // didn't get there, use cmd+arrow. When it isn't readable, stop: cmd+up means "enclosing folder" in Finder.
            if let position, toTop ? position > 0.01 : position < 0.99 {
                try await press(KeyChord(modifiers: [.command], key: toTop ? "up" : "down"), stroke: stroke)
            }
        }
    }

    /// Polls `scrollPane(at:)` after `Home`/`End` every `scrollEndPollInterval` up to `scrollEndPollTimeout`, exiting
    /// as soon as the pane reaches the requested end (`<= 0.01` for top, `>= 0.99` for bottom).
    private func waitForScrollEnd(toTop: Bool, at location: CGPoint, stroke: Stroke) async throws -> Double? {
        let deadline = now() + Self.scrollEndPollTimeout
        var position: Double?
        while true {
            try checkpoint(stroke)
            position = await scrollPane(at: location)?.position
            if let position, toTop ? position <= 0.01 : position >= 0.99 {
                return position
            }
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { return position }
            try await sleep(min(Self.scrollEndPollInterval, remaining))
        }
    }

    private func unaimedScrollPoint() async -> CGPoint? {
        if let unaimedScroll { return await unaimedScroll() }
        return await accessibility.unaimedScrollPoint()
    }

    private func scrollPane(at point: CGPoint) async -> ScrollPane? {
        if let scrollPaneAt { return await scrollPaneAt(point) }
        return await accessibility.scrollPane(at: point)
    }

    /// One wheel gesture at `location`: `scrollSteps` ticks of `delta` pixels. A gesture that began ends, also when it
    /// is cut off: an app left mid-gesture may keep scrolling.
    private func wheel(_ delta: Int32, at location: CGPoint, stroke: Stroke) async throws {
        var began = false
        do {
            for step in 0..<Self.scrollSteps {
                try checkpoint(stroke)
                guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                          wheel1: delta, wheel2: 0, wheel3: 0)
                else { throw SuperdiveError.permission(Permission.accessibility.title) }
                event.location = location
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: step == 0 ? 1 : 2)  // began, changed
                post(event)
                began = true
                stroke.landed = true
                try await Task.sleep(for: .milliseconds(8))
            }
        } catch {
            if began { endScroll(at: location) }
            throw error
        }
        endScroll(at: location)
    }

    /// Scrolls the pane at `location` to its top or bottom by the wheel, which reaches the pane under the pointer
    /// whatever has the keyboard focus: gestures until its position (`from` before the first) says it got there, at
    /// most `wheelToEndGestures`. One gesture when the position can't be read.
    private func wheelToEnd(_ toTop: Bool, at location: CGPoint, from start: Double?, stroke: Stroke) async throws {
        var position = start
        for _ in 0..<Self.wheelToEndGestures {
            if let position, toTop ? position <= 0.01 : position >= 0.99 { return }
            try await wheel(toTop ? Self.wheelToEndStep : -Self.wheelToEndStep, at: location, stroke: stroke)
            guard position != nil else { return }
            position = await scrollPane(at: location)?.position
            guard position != nil else { return }
        }
    }

    private func endScroll(at location: CGPoint) {
        guard let end = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0,
                                wheel3: 0) else { return }
        end.location = location
        end.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        end.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)  // ended
        post(end)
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

    struct RunningAppRecord: Sendable {
        var localizedName: String?
        var bundleName: String?
        var bundleURL: URL?
    }

    /// Pure matching core for `resolveApp(_:)`: checks running apps (matching both `localizedName` and bundle
    /// filename) + cached catalog names first, invoking `scanFolders` only on cache miss.
    static func matchAppURL(
        query: String,
        running: [RunningAppRecord],
        catalogNames: [String],
        cachedURL: (String) -> URL?,
        scanFolders: () -> [String: URL]
    ) -> URL? {
        func runningURL(for match: String) -> URL? {
            let key = match.lowercased()
            return running.first { app in
                app.localizedName?.lowercased() == key
                    || app.bundleName?.lowercased() == key
            }?.bundleURL
        }
        let runningNames = running.flatMap { [$0.localizedName, $0.bundleName].compactMap { $0 } }
        if let match = fuzzyMatchApp(query, in: runningNames + catalogNames) {
            if let found = runningURL(for: match) { return found }
            if let found = cachedURL(match) { return found }
        }
        let installed = scanFolders()
        let everything = runningNames + installed.values.map { $0.deletingPathExtension().lastPathComponent }
        if let match = fuzzyMatchApp(query, in: everything) {
            let key = match.lowercased()
            return runningURL(for: match) ?? installed[key]
        }
        return nil
    }

    /// The bundle URL `name` means: a bundle ID, then running apps + the cached catalog, then a fresh folder scan.
    public func resolveApp(_ name: String) async -> URL? {
        var query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.lowercased().hasSuffix(".app") { query = String(query.dropLast(4)) }
        guard !query.isEmpty else { return nil }
        if query.contains("."), !query.contains(" "),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return url
        }
        let running = InstalledApps.runningRegularApps().map { app in
            RunningAppRecord(
                localizedName: app.localizedName,
                bundleName: app.bundleURL?.deletingPathExtension().lastPathComponent,
                bundleURL: app.bundleURL
            )
        }
        let catalogNames = await apps.appNames()
        let installedApps = (apps as? InstalledApps) ?? InstalledApps.shared
        return Self.matchAppURL(
            query: query,
            running: running,
            catalogNames: catalogNames,
            cachedURL: { installedApps.url(forAppNamed: $0) },
            scanFolders: { InstalledApps.scanFolders() }
        )
    }

    /// Waits for the app just opened to come to the front, nudging it once. Taken over meanwhile, it stops waiting and
    /// never nudges: the user's app stays in front. Opening again only brings the app forward, so nothing landed that a
    /// second try would repeat (`ActionInterrupted.partial` is false).
    func waitUntilFrontmost(pid: pid_t, timeout: Duration) async throws {
        try await waitUntilFrontmost(pid: pid, timeout: timeout, stroke: Stroke())
    }

    private func waitUntilFrontmost(pid: pid_t, timeout: Duration, stroke: Stroke) async throws {
        let clock = ContinuousClock()
        let started = clock.now
        let deadline = started + timeout
        var nudged = false
        while clock.now < deadline {
            if await accessibility.frontmostApp()?.pid == pid { return }
            try checkpoint(stroke)
            // A background process may not be allowed to activate apps; after a moment, ask through Accessibility.
            if !nudged, started.duration(to: clock.now) >= Self.frontmostNudgeDelay {
                nudged = true
                NSRunningApplication(processIdentifier: pid)?.activate()
                await accessibility.raise(pid: pid)
            }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            try await Task.sleep(for: min(Self.frontmostPollInterval, remaining))
        }
    }
}
