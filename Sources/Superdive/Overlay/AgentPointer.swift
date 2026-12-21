import AppKit
import QuartzCore
import Synchronization
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import enum SuperdiveCore.Venue
import enum SuperdiveMac.SyntheticPointerEvent

// MARK: The Mac's pointer

/// Hides the Mac's pointer while Superdive draws its own in its place, and shows it again.
///
/// macOS ignores `CGDisplayHideCursor` from an app that isn't in front unless its WindowServer connection sets the
/// private "SetsCursorInBackground" property (resolved with `dlsym`, never linked: on a macOS without it nothing is
/// hidden, and Superdive keeps moving the Mac's own pointer). The hide belongs to Superdive's connection, so if Superdive
/// quits or crashes the WindowServer shows the pointer again by itself (measured on macOS 27.0.1, a SIGKILL included).
final class SystemPointerVisibility: Sendable {
    struct Calls: Sendable {
        /// Lets this app hide the pointer while another app is in front. False when this macOS doesn't allow it.
        var allowInBackground: @Sendable () -> Bool
        var hide: @Sendable () -> Void
        var show: @Sendable () -> Void
    }

    private struct State {
        var allowed: Bool?
        var hidden = false
    }

    private let calls: Calls
    private let state = Mutex(State())

    init(calls: Calls = .live) {
        self.calls = calls
    }

    var isHidden: Bool { state.withLock { $0.hidden } }

    /// Hides it, once however often asked. False when it can't be hidden while another app is in front.
    @discardableResult
    func hide() -> Bool {
        state.withLock { state in
            if state.hidden { return true }
            if state.allowed == nil { state.allowed = calls.allowInBackground() }
            guard state.allowed == true else { return false }
            calls.hide()
            state.hidden = true
            return true
        }
    }

    /// Shows it again if this hid it. Safe from any thread: the takeover tap calls it before the main thread hears.
    func show() {
        state.withLock { state in
            guard state.hidden else { return }
            calls.show()
            state.hidden = false
        }
    }
}

extension SystemPointerVisibility.Calls {
    static let live = SystemPointerVisibility.Calls(
        allowInBackground: { WindowServerConnection.allowPointerHidingInBackground() },
        hide: { _ = CGDisplayHideCursor(CGMainDisplayID()) },
        show: { _ = CGDisplayShowCursor(CGMainDisplayID()) }
    )
}

private enum WindowServerConnection {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> CGError

    static func allowPointerHidingInBackground() -> Bool {
        let handle = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let main = dlsym(handle, "CGSMainConnectionID") ?? dlsym(handle, "SLSMainConnectionID"),
              let set = dlsym(handle, "CGSSetConnectionProperty") ?? dlsym(handle, "SLSSetConnectionProperty")
        else { return false }
        let connection = unsafeBitCast(main, to: MainConnection.self)()
        let setProperty = unsafeBitCast(set, to: SetProperty.self)
        return setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == .success
    }
}

// MARK: Motion

/// The drawn pointer's motion, stepped once a frame. It grows in from the tip as it takes over, lights up with a
/// silhouette-hugging dynamic glow when moving or acting, banks with the dive and streaks on a fast glide, shuts its
/// seam on a press with a ripple from the tip, and fades as it lets go. Under Reduce Motion it only swaps in and out,
/// and a press only shuts the seam. Pure, for tests.
struct AgentPointerMotion: Equatable, Sendable {
    /// Most it banks, about 11°.
    static let maxTilt: CGFloat = 0.2
    /// Bank per point a second of travel across.
    static let tiltPerSpeed: CGFloat = 0.00008
    /// Speeds (points a second) where the dive streaks start to show and show fully.
    static let streakFrom: CGFloat = 900
    static let streakFull: CGFloat = 3600
    /// Speeds (points a second) where the movement aura starts to light up and reaches full glow.
    static let glowFrom: CGFloat = 25
    static let glowFull: CGFloat = 450
    /// Impulse duration on appear, press, or synthetic movement hops so even instant jumps visibly glow.
    static let moveImpulseDuration: Double = 0.24
    static let glowRiseTau: Double = 0.025
    static let glowDecayTau: Double = 0.16
    static let rippleDuration: Double = 0.32
    /// However short the click, the seam shows at least this far shut.
    static let pressShown: CGFloat = 0.85

    var reduceMotion: Bool
    private(set) var pose = AgentPointerArt.Pose(presence: 0)
    /// Taken over: shown, or growing in. False while it fades out.
    private(set) var shown = false
    private var lastPoint: CGPoint?
    private var velocity = CGVector.zero
    private var pressed = false
    private var pressPending = false
    private var rippleAge: Double?
    private var glowImpulse: Double = 0

    init(reduceMotion: Bool = false) {
        self.reduceMotion = reduceMotion
    }

    /// Gone: let go and faded out, so the panel can go.
    var isGone: Bool { !shown && pose.presence == 0 }

    /// Something still moves, so the next frame differs even with the pointer still.
    var isAnimating: Bool {
        pose.presence != (shown ? 1 : 0) || pose.tilt != 0 || pose.streak != 0 || pose.ripple != nil
            || pose.glow != 0 || (shown && glowImpulse > 0)
            || pose.press != ((pressed || pressPending) ? 1 : 0)
    }

    mutating func appear(at point: CGPoint) {
        shown = true
        lastPoint = point
        velocity = .zero
        // Visible at once where the Mac's pointer just went, then grown in.
        pose.presence = reduceMotion ? 1 : max(pose.presence, 0.4)
        if !reduceMotion { glowImpulse = Self.moveImpulseDuration }
    }

    mutating func disappear() {
        shown = false
        pressed = false
        pressPending = false
        glowImpulse = 0
        if reduceMotion { pose = AgentPointerArt.Pose(presence: 0) }
    }

    mutating func press() {
        pressed = true
        pressPending = true
        if !reduceMotion {
            rippleAge = 0
            glowImpulse = Self.moveImpulseDuration
        }
    }

    mutating func release() {
        pressed = false
    }

    /// Pulses the movement aura on synthetic hops (including `.fast` single-hop instant jumps).
    mutating func pulseMovement() {
        guard !reduceMotion else { return }
        glowImpulse = Self.moveImpulseDuration
    }

    /// One frame `dt` seconds on, the pointer now at `point` (global, y down).
    mutating func step(to point: CGPoint, dt: Double) {
        let dt = max(dt, 1.0 / 1000)
        if let lastPoint {
            let raw = CGVector(dx: (point.x - lastPoint.x) / dt, dy: (point.y - lastPoint.y) / dt)
            let blend = Self.blend(dt, tau: 0.03)
            velocity = CGVector(dx: velocity.dx + (raw.dx - velocity.dx) * blend,
                                dy: velocity.dy + (raw.dy - velocity.dy) * blend)
            // Still: exactly still, so it stands upright and stops drawing.
            if hypot(velocity.dx, velocity.dy) < 2 { velocity = .zero }
        }
        lastPoint = point
        let speed = hypot(velocity.dx, velocity.dy)

        let presenceTarget: CGFloat = shown ? 1 : 0
        pose.presence = reduceMotion ? presenceTarget
            : Self.approach(pose.presence, presenceTarget, tau: shown ? 0.045 : 0.035, dt: dt)

        // A click can go down and up within one frame: the seam still shuts that far before it opens.
        if pressPending, pose.press >= (reduceMotion ? 1 : Self.pressShown) { pressPending = false }
        let pressTarget: CGFloat = (pressed || pressPending) ? 1 : 0
        pose.press = reduceMotion ? pressTarget
            : Self.approach(pose.press, pressTarget, tau: pressTarget > pose.press ? 0.02 : 0.06, dt: dt)
        if reduceMotion, pressTarget == 1 { pressPending = false }

        if reduceMotion {
            pose.tilt = 0
            pose.streak = 0
            pose.ripple = nil
            pose.glow = 0
            rippleAge = nil
            glowImpulse = 0
            return
        }

        let tiltTarget = min(max(velocity.dx * Self.tiltPerSpeed, -Self.maxTilt), Self.maxTilt)
        pose.tilt = Self.approach(pose.tilt, shown ? tiltTarget : 0, tau: 0.06, dt: dt, snap: 0.002)

        let streakTarget = min(max((speed - Self.streakFrom) / (Self.streakFull - Self.streakFrom), 0), 1)
        if speed > 50 { pose.travel = CGVector(dx: velocity.dx / speed, dy: velocity.dy / speed) }
        pose.streak = Self.approach(pose.streak, shown ? streakTarget : 0,
                                    tau: streakTarget > pose.streak ? 0.02 : 0.09, dt: dt)

        glowImpulse = max(0, glowImpulse - dt)
        let speedGlow = min(max((speed - Self.glowFrom) / (Self.glowFull - Self.glowFrom), 0), 1)
        let impulseGlow = min(max(CGFloat(glowImpulse / 0.14), 0), 1)
        let glowTarget: CGFloat = shown ? max(speedGlow, impulseGlow, pose.press * 0.85) : 0
        pose.glow = Self.approach(pose.glow, glowTarget,
                                  tau: glowTarget > pose.glow ? Self.glowRiseTau : Self.glowDecayTau,
                                  dt: dt, snap: 0.005)

        if let age = rippleAge {
            let next = age + dt
            if next >= Self.rippleDuration {
                rippleAge = nil
                pose.ripple = nil
            } else {
                rippleAge = next
                pose.ripple = CGFloat(next / Self.rippleDuration)
            }
        }
    }

    private static func blend(_ dt: Double, tau: Double) -> CGFloat {
        CGFloat(1 - exp(-dt / tau))
    }

    /// Eases `value` toward `target` with time constant `tau`, landing exactly once within `snap`.
    private static func approach(_ value: CGFloat, _ target: CGFloat, tau: Double, dt: Double,
                                 snap: CGFloat = 0.004) -> CGFloat {
        let next = value + (target - value) * blend(dt, tau: tau)
        return abs(target - next) <= snap ? target : next
    }
}

// MARK: Inbox from other threads

/// The drawn pointer's inbox from other threads: the hands' pointer events (on the action's thread) and a takeover (on
/// the takeover tap's thread). On a takeover it shows the Mac's pointer at once, without waiting for the main thread.
final class AgentPointerFeed: Sendable {
    enum Signal: Sendable, Equatable {
        /// A synthetic pointer event while Superdive's pointer isn't drawn yet (it takes over), or a press either way.
        case pointer(SyntheticPointerEvent)
        /// The user took over: the Mac's pointer is already back.
        case takeover
    }

    /// After the last synthetic event, a pointer this much off it has been moved by someone else: the user.
    static let userMoveDistance: CGFloat = 3
    static let userMoveQuiet: Duration = .milliseconds(80)

    let system: SystemPointerVisibility

    private struct State {
        var enabled = false
        /// Drawn, or asked to be: moves stop going to the main thread, which follows the pointer itself.
        var engaged = false
        var lastSynthetic: CGPoint?
        var lastSyntheticAt: ContinuousClock.Instant?
        var syntheticSeq: UInt64 = 0
        var isBlocked: (@Sendable () -> Bool)?
        var receive: (@Sendable (Signal) -> Void)?
    }

    private let state = Mutex(State())

    init(system: SystemPointerVisibility = SystemPointerVisibility()) {
        self.system = system
    }

    /// Whether Superdive draws its own pointer at all (Settings › Speed › Pointer).
    var enabled: Bool {
        get { state.withLock { $0.enabled } }
        set { state.withLock { $0.enabled = newValue } }
    }

    /// True while the action brake is engaged: a takeover, until Resume. Superdive's pointer doesn't take over then,
    /// even for a move that was already on its way when the user's hand came in.
    var isBlocked: (@Sendable () -> Bool)? {
        get { state.withLock { $0.isBlocked } }
        set { state.withLock { $0.isBlocked = newValue } }
    }

    /// Where signals go (the controller, which hops to the main thread).
    var receive: (@Sendable (Signal) -> Void)? {
        get { state.withLock { $0.receive } }
        set { state.withLock { $0.receive = newValue } }
    }

    var blocked: Bool { (state.withLock { $0.isBlocked })?() ?? false }

    /// Incremented on every synthetic `.move`, `.drag`, or `.down` so the display link catches single-hop jumps.
    var syntheticSequence: UInt64 { state.withLock { $0.syntheticSeq } }

    /// From `CGEventHands.onPointerEvent`, on the action's thread.
    func note(_ event: SyntheticPointerEvent, now: ContinuousClock.Instant = .now) {
        let receive = state.withLock { state -> (@Sendable (Signal) -> Void)? in
            state.lastSynthetic = event.point
            state.lastSyntheticAt = now
            switch event {
            case .move, .drag, .down:
                state.syntheticSeq &+= 1
            case .up:
                break
            }
            guard state.enabled else { return nil }
            switch event {
            case .move, .drag:
                guard !state.engaged else { return nil }
                state.engaged = true
                return state.receive
            case .down, .up:
                state.engaged = true
                return state.receive
            }
        }
        receive?(.pointer(event))
    }

    /// The takeover tap saw the user's input, on its own thread: the Mac's pointer comes back now.
    func userTookOver() {
        system.show()
        let receive = state.withLock { state -> (@Sendable (Signal) -> Void)? in
            state.engaged = false
            return state.receive
        }
        receive?(.takeover)
    }

    /// The main thread let go of the pointer (or couldn't take it): the next synthetic move asks again.
    func disengaged() {
        state.withLock { $0.engaged = false }
    }

    /// Whether the pointer at `point` (global, y down) was moved by someone other than Superdive: off the last synthetic
    /// event by more than `userMoveDistance`, with none for `userMoveQuiet`. Catches the user's hand also when the
    /// takeover tap can't (no Input Monitoring) or doesn't count it (a review waiting, where pointer travel is theirs).
    func isUserMove(to point: CGPoint, now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock { state in
            guard let last = state.lastSynthetic, let at = state.lastSyntheticAt else { return false }
            guard at.duration(to: now) >= Self.userMoveQuiet else { return false }
            return hypot(point.x - last.x, point.y - last.y) > Self.userMoveDistance
        }
    }
}

// MARK: When it lets go

enum AgentPointerPolicy {
    /// Pilot events after which the pointer is the user's again. Planning (a re-plan between steps), acting and a review
    /// counting down keep Superdive's pointer where it is: it rests on the control it is about to press.
    static func releases(on event: PilotEvent) -> Bool {
        switch event {
        case .state(let state):
            switch state {
            case .idle, .routing, .waiting, .paused, .done, .failed, .stopped: return true
            case .planning, .acting, .confirming: return false
            }
        case .outcome:
            return true
        case .venue(let venue):
            return venue.target != nil
        default:
            return false
        }
    }
}

// MARK: Controller

/// Superdive's own pointer in the foreground: while Superdive moves the pointer, the Mac's pointer is hidden and the
/// app icon's Facet pointer is drawn with its tip exactly where the real one is, in a small click-through panel that
/// follows the pointer every display frame. It takes over at Superdive's first pointer event
/// of a task and hands back the moment the user moves, takes over, or the task pauses, waits for the user or ends.
@MainActor
final class AgentPointerController {
    let feed: AgentPointerFeed

    /// Settings › Speed › Pointer. The Mac pointer style never draws, and changing to it lets go at once.
    var style: AgentPointerStyle = .glass {
        didSet {
            guard style != oldValue else { return }
            feed.enabled = style.drawsOwnPointer && supported
            if !style.drawsOwnPointer { release() }
            view?.palette = AgentPointerArt.palette(for: style, increasedContrast: increasedContrast)
        }
    }

    private(set) var isEngaged = false
    private var supported = true
    private var motion = AgentPointerMotion()
    private var increasedContrast = false
    private var panel: AgentPointerPanel?
    private var view: AgentPointerView?
    private var link: CADisplayLink?
    private let linkTarget = DisplayLinkTarget()
    private var lastTimestamp: CFTimeInterval?
    private var lastSyntheticSeq: UInt64 = 0

    init(feed: AgentPointerFeed = AgentPointerFeed()) {
        self.feed = feed
        feed.enabled = style.drawsOwnPointer
        feed.receive = { [weak self] signal in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.receive(signal) }
            }
        }
        linkTarget.onTick = { [weak self] timestamp in self?.tick(timestamp: timestamp) }
    }

    /// What a Pilot event means for the pointer (from the app's event stream).
    func apply(_ event: PilotEvent) {
        if AgentPointerPolicy.releases(on: event) { release() }
    }

    /// Hands the pointer back: the Mac's shows at once, Superdive's fades where it is.
    func release() {
        feed.system.show()
        feed.disengaged()
        guard isEngaged else { return }
        isEngaged = false
        motion.disappear()
        startLink()
    }

    private func receive(_ signal: AgentPointerFeed.Signal) {
        switch signal {
        case .takeover:
            release()
        case .pointer(let event):
            switch event {
            case .move, .drag:
                engage()
            case .down:
                engage()
                if isEngaged { motion.press() }
            case .up:
                motion.release()
            }
        }
    }

    private func engage() {
        guard !isEngaged else { return }
        guard style.drawsOwnPointer, supported, !feed.blocked else {
            feed.disengaged()
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let (panel, view) = ensurePanel(height: AgentPointerArt.height * Self.systemPointerScale())
        view.palette = AgentPointerArt.palette(for: style, increasedContrast: increasedContrast)
        let location = NSEvent.mouseLocation
        if motion.reduceMotion != reduceMotion || motion.isGone { motion = AgentPointerMotion(reduceMotion: reduceMotion) }
        motion.appear(at: Self.global(location))
        lastSyntheticSeq = feed.syntheticSequence
        view.pose = motion.pose
        place(panel, view: view, at: location)
        view.display()
        panel.orderFrontRegardless()
        // Drawn first, then the Mac's pointer goes: never a frame with no pointer at all.
        guard feed.system.hide() else {
            // This macOS doesn't let a background app hide the pointer: keep moving the Mac's own, never two.
            supported = false
            feed.enabled = false
            feed.disengaged()
            motion = AgentPointerMotion(reduceMotion: reduceMotion)
            panel.orderOut(nil)
            return
        }
        isEngaged = true
        lastTimestamp = nil
        startLink()
    }

    private func tick(timestamp: CFTimeInterval) {
        guard let panel, let view else { return stopLink() }
        let dt = lastTimestamp.map { min(max(timestamp - $0, 1.0 / 240), 1.0 / 20) } ?? 1.0 / 120
        lastTimestamp = timestamp
        let location = NSEvent.mouseLocation
        let point = Self.global(location)
        if isEngaged, feed.isUserMove(to: point) { release() }
        let seq = feed.syntheticSequence
        if seq != lastSyntheticSeq {
            lastSyntheticSeq = seq
            if isEngaged { motion.pulseMovement() }
        }
        motion.step(to: point, dt: dt)
        place(panel, view: view, at: location)
        if view.pose != motion.pose { view.pose = motion.pose }
        if motion.isGone {
            panel.orderOut(nil)
            stopLink()
        }
    }

    /// The panel's frame for the tip at `location` (AppKit, y up).
    private func place(_ panel: AgentPointerPanel, view: AgentPointerView, at location: CGPoint) {
        let size = panel.frame.size
        let origin = CGPoint(x: location.x - view.tip.x, y: location.y - (size.height - view.tip.y))
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    private func ensurePanel(height: CGFloat) -> (AgentPointerPanel, AgentPointerView) {
        if let panel, let view, view.pointerHeight == height { return (panel, view) }
        panel?.orderOut(nil)
        let side = (height * 4.5).rounded()
        let panel = AgentPointerPanel(contentRect: NSRect(x: 0, y: 0, width: side, height: side),
                                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        // Above the HUD, the overlay's highlights and its dismiss button: it is the pointer.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // In the user's screen recordings and screen shares, as the Mac's pointer would be: without it they'd show no
        // pointer at all while Superdive moves it. Superdive's own capture leaves out every window it owns
        // (`DisplayRouter.makeContentFilter`), so the Reflexes and the Brain never see it.
        panel.sharingType = .readOnly
        let view = AgentPointerView(frame: NSRect(x: 0, y: 0, width: side, height: side), pointerHeight: height)
        panel.contentView = view
        let link = view.displayLink(target: linkTarget, selector: #selector(DisplayLinkTarget.tick(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link?.invalidate()
        self.link = link
        self.panel = panel
        self.view = view
        return (panel, view)
    }

    private func startLink() {
        link?.isPaused = false
    }

    private func stopLink() {
        link?.isPaused = true
        lastTimestamp = nil
    }

    /// The pointer size set in System Settings › Accessibility › Display, 1 to 4.
    private static func systemPointerScale() -> CGFloat {
        let value = CFPreferencesCopyAppValue("mouseDriverCursorSize" as CFString,
                                              "com.apple.universalaccess" as CFString) as? Double
        return CGFloat(min(max(value ?? 1, 1), 4))
    }

    /// AppKit's global point (y up from the primary display's bottom) in CG's (y down from its top).
    private static func global(_ appKit: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return ScreenGeometry.globalPoint(fromAppKit: appKit, primaryHeight: primaryHeight)
    }
}

/// `CADisplayLink` wants an Objective-C target.
@MainActor
private final class DisplayLinkTarget: NSObject {
    var onTick: (@MainActor (CFTimeInterval) -> Void)?

    @objc func tick(_ link: CADisplayLink) {
        onTick?(link.timestamp)
    }
}

/// The click-through panel the pointer is drawn in: never key or main, and never in anyone's accessibility tree.
final class AgentPointerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
}

/// Draws the pointer with its tip `tip` points from the top left.
final class AgentPointerView: NSView {
    let pointerHeight: CGFloat
    var pose = AgentPointerArt.Pose(presence: 0) {
        didSet { if pose != oldValue { needsDisplay = true } }
    }
    var palette = AgentPointerArt.palette(for: .glass) {
        didSet { needsDisplay = true }
    }

    var tip: CGPoint { CGPoint(x: (pointerHeight * 1.75).rounded(), y: (pointerHeight * 1.75).rounded()) }

    init(frame: NSRect, pointerHeight: CGFloat) {
        self.pointerHeight = pointerHeight
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    /// Onto a display with another pixel density: drawn again for its pixels (and its shadow, measured in pixels).
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(bounds)
        AgentPointerArt.draw(in: context, tip: tip, height: pointerHeight, pose: pose, palette: palette,
                             pixelScale: window?.backingScaleFactor ?? 2, yUpDevice: true)
    }
}
