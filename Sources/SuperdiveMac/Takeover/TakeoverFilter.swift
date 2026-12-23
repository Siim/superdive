import CoreGraphics
import Foundation
import SuperdiveCore

/// What user input counts as taking over from Superdive.
public enum TakeoverScope: Sendable, Equatable {
    /// Foreground mode (default): any user mouse movement, click, scroll or key outside the HUD takes over.
    case foreground
    /// Background mode (BG8): the user keeps working freely in their own apps; only input aimed at `targetPID`
    /// (clicks or scrolls on any of its windows, keys while it is frontmost, or activating it) takes over.
    case background(targetPID: Int32, targetWindowID: UInt32? = nil)

    /// The background target process, or nil in foreground mode.
    public var targetPID: Int32? {
        if case .background(let pid, _) = self { return pid }
        return nil
    }

    /// Maps a Pilot `Venue` to the matching takeover scope.
    public init(venue: Venue) {
        switch venue {
        case .foreground:
            self = .foreground
        case .background(let target):
            self = .background(targetPID: target.app.pid, targetWindowID: target.windowID)
        }
    }
}

/// The takeover decision for one input event, without any event tap. `TakeoverMonitor` feeds it every event.
public struct TakeoverFilter: Sendable {
    public enum Kind: Sendable, Equatable {
        case mouseMoved
        case mouseDown
        /// The pointer moving with a button held: the user is dragging something, which changes the screen like a click.
        case mouseDragged
        case scroll
        case keyDown(keyCode: Int64, isRepeat: Bool)
        case flagsChanged
        /// An application became frontmost (`NSWorkspace.didActivateApplicationNotification`).
        case appActivated(pid: Int32)
    }

    public struct Input: Sendable, Equatable {
        public var kind: Kind
        /// Global points, y down. Ignored for keyboard and activation events.
        public var location: CGPoint
        /// Seconds on any monotonic clock.
        public var time: Double
        /// Carries `SuperdiveEventTag`.
        public var isSynthetic: Bool
        /// Over one of Superdive's own windows whose frame moves (the HUD), as the monitor's `isExcluded` says.
        public var isExcluded: Bool
        /// Just after the user answered a review or pressed Resume on the HUD: the one continuous trip of the pointer back
        /// to their work is not a takeover (clicks, scrolls and keys still are, and so is a move after the pointer has
        /// rested; see `tripGap`).
        public var inPointerGrace: Bool
        /// Background mode (BG8): owner pid of the topmost interactive window under `location` (mouse-down and scroll).
        public var windowPID: Int32?
        /// Background mode (BG8): frontmost / focused application pid (keys, modifiers and Escape).
        public var frontPID: Int32?
        /// Background mode (BG8): whether Superdive's own HUD currently has keyboard focus (so Escape twice stops).
        public var hudFocused: Bool
        /// Modifier flags on keyboard events (`keyDown`, `flagsChanged`). Empty for mouse events or synthetic defaults.
        public var flags: CGEventFlags

        public init(kind: Kind, location: CGPoint = .zero, time: Double, isSynthetic: Bool = false,
                    isExcluded: Bool = false, inPointerGrace: Bool = false, windowPID: Int32? = nil,
                    frontPID: Int32? = nil, hudFocused: Bool = false, flags: CGEventFlags = []) {
            self.kind = kind
            self.location = location
            self.time = time
            self.isSynthetic = isSynthetic
            self.isExcluded = isExcluded
            self.inPointerGrace = inPointerGrace
            self.windowPID = windowPID
            self.frontPID = frontPID
            self.hudFocused = hudFocused
            self.flags = flags
        }
    }

    /// One of Superdive's own global shortcuts (such as Type, `⌥⇧Space`).
    public struct ShortcutMatch: Sendable, Equatable {
        public static let modifierMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]

        public var keyCode: Int64
        public var modifiers: CGEventFlags

        public init(keyCode: Int64, modifiers: CGEventFlags) {
            self.keyCode = keyCode
            self.modifiers = modifiers.intersection(Self.modifierMask)
        }

        @inline(__always)
        public func matchesKey(keyCode: Int64, flags: CGEventFlags) -> Bool {
            keyCode == self.keyCode && (flags.rawValue & Self.modifierMask.rawValue) == modifiers.rawValue
        }

        /// True while some of this shortcut's modifiers are held and no other, in whatever order they went down (`⌥`, `⇧` or
        /// `⌥⇧` on the way to `⌥⇧Space`). No modifier, or one of another shortcut such as `⌘`, never matches.
        @inline(__always)
        public func matchesModifierPrefix(_ flags: CGEventFlags) -> Bool {
            let activeRaw = flags.rawValue & Self.modifierMask.rawValue
            return activeRaw != 0 && (activeRaw & modifiers.rawValue) == activeRaw
        }
    }

    public enum Decision: Sendable, Equatable {
        case ignore
        /// The user's hand nudged the mouse: Superdive lets go of the pointer now, waits for the hand to rest and looks
        /// again before it goes on. The task doesn't pause (`HandMotion`).
        case hold
        case takeover
        case doubleEscape
        /// While `reviewing`: the user clicked, scrolled or typed somewhere other than the HUD, so the screen the
        /// review was about may have changed.
        case leftReview
        /// While `countingDown`: the user touched the mouse. The countdown stops and the card waits for their answer;
        /// nothing pauses, as they may be on their way to it.
        case stoppedCountdown
    }

    /// Foreground (whole screen, default) or scoped to one background target app (BG8).
    public var scope: TakeoverScope = .foreground
    /// Mouse events inside these global rects (the HUD, say) are not a takeover.
    public var excludedRects: [CGRect]
    /// Pointer movement up to this many points from the last known position is jitter.
    public var jitter: CGFloat {
        didSet { jitterSquared = Self.squaredRadius(jitter) }
    }
    /// Precomputed `jitter * jitter` (or `-1` when `jitter < 0` / NaN) so every hot-path check avoids `hypot`/`sqrt`.
    private var jitterSquared: CGFloat
    /// Two Escapes within this many seconds stop the task.
    public var escapeWindow: Double
    /// No task runs (the user is talking or typing a request in): only Escape twice counts, as a stop. Nothing is a takeover,
    /// and pointer moves don't break an Escape pair. Takes precedence over every other mode.
    public var escapeOnly = false
    /// Escape twice stops in every app, also in background scope. For a task the user didn't start themselves (a coding
    /// agent's), which works behind their windows without their having chosen that: they can't be expected to go to its
    /// app first. Off, Escape in the user's own app is that app's (Vim) while a task works behind it.
    public var stopsAnywhere = false
    /// The user is meant to act (a teach step): only Escape twice counts, as a stop. A click, scroll or key that would
    /// have been a takeover is remembered (`lastPassiveInput`), so an action the Pilot decided on before it can be held
    /// back.
    public var passive = false
    /// While Superdive thinks before it acts, or between the steps of a lesson, while the Pilot looks for the next thing
    /// to show: the user moving the pointer on
    /// from the step they just did is theirs, but a click, scroll or key is a takeover, since the Pilot may scroll to
    /// look. Ignored while `passive`.
    public var pointerFree = false
    /// When (on `Input.time`'s clock) the user last clicked, scrolled or pressed a key while only `passive` kept that
    /// from being a takeover. Nil until then. Pointer moves and a modifier key alone don't count: they change nothing on
    /// screen an action could be blind to, and the user moves the pointer on from every step they do.
    public private(set) var lastPassiveInput: Double?
    /// An explicit review waits for the user, who moves the pointer to the HUD to answer it. Pointer travel is theirs,
    /// and a modifier key alone is nothing, but a click or scroll outside the HUD, or any key but Escape, is
    /// `.leftReview`. Escape twice still stops. Takes precedence over `passive`.
    public var reviewing = false
    /// The card of the review that waits (`reviewing`) counts down. The user moving the mouse beyond the jitter,
    /// clicking or scrolling on the HUD, or pressing Type or Dictate is `.stoppedCountdown`, once: this turns itself off
    /// with it.
    public var countingDown = false
    /// The HUD text field holds keyboard focus during a running task (`KeepFocusMode.automatic`): typing and modifier
    /// keys in the HUD are ignored instead of triggering takeover, while Escape twice still stops and mouse input
    /// outside the HUD still triggers takeover. While `reviewing`, the card waits until the user has finished typing, and
    /// their keys are no step away from it.
    public var hudFocused = false
    /// The Talk shortcut while a review card can be answered by voice. Pressed while the card counts down, it leaves the
    /// countdown to the talking, which holds it; any other of `ignoredShortcuts` stops it (`.stoppedCountdown`).
    public var answerShortcut: ShortcutMatch?
    /// Whether a small or brief move is only held for (`.hold`). Off, every move beyond the jitter is a takeover: with
    /// nothing to hold back, or paused already, when it is the user's input as any other.
    public var holdsNudges = true
    /// Superdive's own global shortcuts (Talk, Type, Dictate). Pressing one is never the user taking over nor leaving a
    /// review: not its modifiers on the way, not the key, and not the key's repeats while it is held.
    public var ignoredShortcuts: [ShortcutMatch] = []
    /// Convenience single-shortcut view over `ignoredShortcuts` (gets the first shortcut; setting replaces the list).
    public var ignoredShortcut: ShortcutMatch? {
        get { ignoredShortcuts.first }
        set { ignoredShortcuts = newValue.map { [$0] } ?? [] }
    }

    /// In the pointer grace, moves further apart than this many seconds end the trip back from the HUD: the pointer
    /// rested, so the next move is a new gesture and a takeover.
    public var tripGap: Double = 0.15
    /// Consecutive sub-jitter pointer moves separated by at least this many seconds reset the anchor so isolated
    /// resting trackpad vibrations don't accumulate across seconds into a false takeover.
    public var idleAnchorResetGap: Double = defaultIdleAnchorResetGap

    /// When (on `Input.time`'s clock) the user last gave any input, over Superdive's own HUD included and whether or not
    /// it was a takeover: a key, a modifier, a click, a scroll, a drag, or a move beyond `jitter`. Superdive's own events
    /// don't count. Auto-resume waits for it to stop, and input during its countdown cancels it.
    public private(set) var lastUserInput: Double?
    /// The same for input that does something: a click, a scroll, a drag or a key, not moving the pointer or a modifier.
    public private(set) var lastUserAct: Double?
    /// What the last takeover (or leaving a review) was.
    public private(set) var lastCause: DiagnosticPauseCause?
    /// Where the pointer was at the last user input or Superdive move: the reference for `lastUserInput`'s jitter.
    private var inputAnchor: CGPoint?
    private var lastInputSubJitter: (location: CGPoint, time: Double)?

    /// Where the pointer was last seen: the reference for jitter.
    public private(set) var anchor: CGPoint?
    private var lastSubJitter: (location: CGPoint, time: Double)?
    /// Where any mouse event last put the pointer: what a user's move is measured from for `hand`.
    private var pointer: CGPoint?
    /// The user's hand on the mouse while Superdive acts.
    private var hand = HandMotion()
    private var lastModifiers: CGEventFlags = []
    /// Superdive's latest move, and the one before it when that was just before (one glide).
    private var lastSyntheticPointer: (point: CGPoint, at: ContinuousClock.Instant, from: CGPoint?)?
    private var firstEscapeAt: Double?
    /// The key of `ignoredShortcuts` that went down last, until another key does: its repeats may come without the
    /// modifiers, which are often let go first, and once the card or state it was pressed in is gone.
    private var shortcutKey: Int64?
    /// The last move of the current trip back from the HUD, and whether that trip is over.
    private var lastTripMove: Double?
    private var tripOver = false

    /// A new pointer grace begins (Approve or Resume on the HUD): the next moves are the trip back from it.
    public mutating func startTrip() {
        lastTripMove = nil
        tripOver = false
    }

    /// Default pointer jitter tolerance in points.
    public static let defaultJitter: CGFloat = 8
    /// Skydive's window for Escape twice.
    public static let defaultEscapeWindow = 1.0
    /// Default idle gap (seconds) between sub-jitter mouse moves that resets the anchor.
    public static let defaultIdleAnchorResetGap = 0.25
    /// Grace window and radius for absorbing WindowServer-coalesced untagged `.mouseMoved` micro-jitter near a
    /// synthetic pointer move (`noteSyntheticPointer(at:at:)`).
    public static let syntheticPointerGrace: Duration = .milliseconds(40)
    public static let syntheticPointerRadius: CGFloat = 3
    private static let syntheticPointerRadiusSquared: CGFloat = syntheticPointerRadius * syntheticPointerRadius
    private static let escapeKeyCode = Int64(KeyCodes.escape)

    public init(excludedRects: [CGRect] = [], jitter: CGFloat = defaultJitter, escapeWindow: Double = defaultEscapeWindow,
                scope: TakeoverScope = .foreground) {
        self.excludedRects = excludedRects
        self.jitter = jitter
        self.jitterSquared = Self.squaredRadius(jitter)
        self.escapeWindow = escapeWindow
        self.scope = scope
    }

    /// Sets the jitter reference, e.g. to the pointer position when the monitor starts, and optionally seeds the
    /// currently held modifier flags so releasing an already-held modifier never fires a takeover. A first Escape
    /// already pressed stays armed: Escape twice within the window stops across it (the tap going from Escape alone to
    /// full takeover).
    public mutating func reset(anchor: CGPoint?, modifiers: CGEventFlags = []) {
        self.anchor = anchor
        inputAnchor = anchor
        pointer = anchor
        hand.reset()
        lastSubJitter = nil
        lastInputSubJitter = nil
        lastModifiers = CGEventFlags(rawValue: modifiers.rawValue & ShortcutMatch.modifierMask.rawValue)
        lastSyntheticPointer = nil
    }

    /// Records the target of an outgoing synthetic pointer event so an untagged `.mouseMoved` coalesced by
    /// WindowServer within `syntheticPointerGrace` (40 ms) and `syntheticPointerRadius` (3 pt) is absorbed as
    /// synthetic jitter rather than firing a false takeover between `move()` and `mouseDown`. Within a glide that goes
    /// for the step before it too, which the tap may still be on: what the hand adds is summed up over a glide
    /// (`HandMotion`), and such leftovers must not add up to a hand.
    public mutating func noteSyntheticPointer(at point: CGPoint, at now: ContinuousClock.Instant = .now) {
        let previous = lastSyntheticPointer.flatMap { last -> CGPoint? in
            let age = last.at.duration(to: now)
            return age >= .zero && age <= Self.syntheticPointerGrace ? last.point : nil
        }
        lastSyntheticPointer = (point, now, previous)
    }

    public mutating func handle(_ input: Input, now: ContinuousClock.Instant = .now) -> Decision {
        switch input.kind {
        case .mouseMoved:
            return handleMouseMoved(input, now: now)
        case .mouseDown, .scroll:
            if !input.isSynthetic { noteAct(at: input.time) }
            return handleNonMoveMouse(input, isDrag: false)
        case .mouseDragged:
            if !input.isSynthetic { noteAct(at: input.time) }
            return handleNonMoveMouse(input, isDrag: true)
        case let .keyDown(keyCode, isRepeat):
            guard !input.isSynthetic else { return .ignore }
            noteAct(at: input.time)
            return handleKeyDown(keyCode: keyCode, isRepeat: isRepeat, input: input)
        case .flagsChanged:
            guard !input.isSynthetic else { return .ignore }
            lastUserInput = input.time
            return handleFlagsChanged(input)
        case .appActivated(let pid):
            return handleAppActivated(pid: pid, input: input)
        }
    }

    @inline(__always)
    private mutating func noteAct(at time: Double) {
        lastUserInput = time
        lastUserAct = time
    }

    @inline(__always)
    private static func squaredRadius(_ radius: CGFloat) -> CGFloat {
        radius >= 0 ? radius * radius : -1
    }

    @inline(__always)
    private static func isWithinDistanceSquared(_ a: CGPoint, _ b: CGPoint, maxSquared: CGFloat) -> Bool {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy <= maxSquared
    }

    @inline(__always)
    private static func rectContains(_ rect: CGRect, _ point: CGPoint) -> Bool {
        let w = rect.size.width
        let h = rect.size.height
        if w > 0 && h > 0 {
            let x = rect.origin.x
            let y = rect.origin.y
            return point.x >= x && point.x < x + w && point.y >= y && point.y < y + h
        }
        if w == 0 || h == 0 { return false }
        return rect.contains(point)
    }

    @inline(__always)
    private func isInExcludedRects(_ point: CGPoint) -> Bool {
        guard !excludedRects.isEmpty else { return false }
        for rect in excludedRects {
            if Self.rectContains(rect, point) { return true }
        }
        return false
    }

    @inline(__always)
    private func matchesIgnoredShortcutKey(keyCode: Int64, flags: CGEventFlags) -> Bool {
        guard !ignoredShortcuts.isEmpty else { return false }
        let maskedRaw = flags.rawValue & ShortcutMatch.modifierMask.rawValue
        for shortcut in ignoredShortcuts {
            if shortcut.keyCode == keyCode && shortcut.modifiers.rawValue == maskedRaw {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private func matchesIgnoredShortcutPrefix(activeRaw: UInt64) -> Bool {
        guard activeRaw != 0 else { return false }
        for shortcut in ignoredShortcuts {
            if (activeRaw & shortcut.modifiers.rawValue) == activeRaw {
                return true
            }
        }
        return false
    }

    /// Whether a key that went down is one of Superdive's own shortcuts, or still the last one repeating.
    private mutating func isOwnShortcut(keyCode: Int64, isRepeat: Bool, flags: CGEventFlags) -> Bool {
        if isRepeat, keyCode == shortcutKey { return true }
        let matches = matchesIgnoredShortcutKey(keyCode: keyCode, flags: flags)
        shortcutKey = matches ? keyCode : nil
        return matches
    }

    private mutating func handleKeyDown(keyCode: Int64, isRepeat: Bool, input: Input) -> Decision {
        if isOwnShortcut(keyCode: keyCode, isRepeat: isRepeat, flags: input.flags) {
            firstEscapeAt = nil
            // Reaching for Type or Dictate, the user is about to do something else than let the card go ahead by itself.
            if answerShortcut?.matchesKey(keyCode: keyCode, flags: input.flags) != true, stopsCountdown() { return .stoppedCountdown }
            return .ignore
        }
        if case .background(let targetPID, _) = scope {
            let onTarget = targetPID > 0 && input.frontPID == targetPID
            guard keyCode == Self.escapeKeyCode else {
                if !escapeOnly, hudFocused || input.hudFocused {
                    firstEscapeAt = nil
                    return .ignore
                }
                if onTarget { return takeover(at: input.time, by: .key) }
                // Typing in the focused HUD disarms a pending first Escape without taking over, and so does typing
                // anywhere an Escape counts.
                if input.hudFocused || stopsAnywhere { firstEscapeAt = nil }
                return .ignore
            }
            // Background mode (BG8): Escape twice stops only while the target app is frontmost or the HUD has focus, or
            // anywhere for a coding agent's task.
            guard onTarget || input.hudFocused || hudFocused || stopsAnywhere else {
                firstEscapeAt = nil
                return .ignore
            }
            return handleEscape(at: input.time, isRepeat: isRepeat)
        }
        guard keyCode == Self.escapeKeyCode else {
            if !escapeOnly, hudFocused {
                firstEscapeAt = nil
                return .ignore
            }
            return takeover(at: input.time, by: .key)
        }
        return handleEscape(at: input.time, isRepeat: isRepeat)
    }

    @inline(__always)
    private mutating func handleEscape(at time: Double, isRepeat: Bool) -> Decision {
        if isRepeat { return .ignore }
        if let first = firstEscapeAt, time - first <= escapeWindow, time >= first {
            firstEscapeAt = nil
            return .doubleEscape
        }
        // The first Escape only arms the stop; on its own it is not a takeover.
        firstEscapeAt = time
        return .ignore
    }

    private mutating func handleFlagsChanged(_ input: Input) -> Decision {
        let activeRaw = input.flags.rawValue & ShortcutMatch.modifierMask.rawValue
        let addedRaw = activeRaw & ~lastModifiers.rawValue
        lastModifiers = CGEventFlags(rawValue: activeRaw)
        // Modifier key-up, Caps Lock, or Fn alone (no Command/Shift/Option/Control newly pressed) never takes over.
        if addedRaw == 0 { return .ignore }
        if case .background(let targetPID, _) = scope {
            guard targetPID > 0, input.frontPID == targetPID else { return .ignore }
        }
        // A modifier alone (reaching for a shortcut) leaves no review; the key it goes with does.
        if reviewing {
            firstEscapeAt = nil
            return .ignore
        }
        if !escapeOnly, hudFocused || matchesIgnoredShortcutPrefix(activeRaw: activeRaw) {
            firstEscapeAt = nil
            return .ignore
        }
        return takeover(at: input.time, by: .modifier)
    }

    private mutating func handleAppActivated(pid: Int32, input: Input) -> Decision {
        guard !input.isSynthetic,
              case .background(let targetPID, _) = scope,
              targetPID > 0,
              pid == targetPID else {
            return .ignore
        }
        lastUserInput = input.time
        return takeover(at: input.time, by: .appActivated)
    }

    /// A takeover, unless the user is meant to act (remembered when it changes the screen: a click, scroll or key, not a
    /// move or a modifier alone), or only moved the pointer between a lesson's steps. Either way a stray key disarms a
    /// pending first Escape.
    @inline(__always)
    private mutating func takeover(at time: Double, by cause: DiagnosticPauseCause) -> Decision {
        firstEscapeAt = nil
        if escapeOnly { return .ignore }
        if reviewing {
            lastCause = cause
            return .leftReview
        }
        if passive {
            if cause != .moved, cause != .modifier { lastPassiveInput = time }
            return .ignore
        }
        if pointerFree, cause == .moved { return .ignore }
        lastCause = cause
        return .takeover
    }

    private mutating func handleMouseMoved(_ input: Input, now: ContinuousClock.Instant) -> Decision {
        let from = pointer
        pointer = input.location
        if input.isSynthetic {
            anchor = input.location
            inputAnchor = input.location
            lastSubJitter = nil
            lastInputSubJitter = nil
            return .ignore
        }
        if let synthetic = lastSyntheticPointer {
            let age = synthetic.at.duration(to: now)
            func isLeft(near point: CGPoint) -> Bool {
                Self.isWithinDistanceSquared(input.location, point, maxSquared: Self.syntheticPointerRadiusSquared)
            }
            if age >= .zero, age <= Self.syntheticPointerGrace,
               isLeft(near: synthetic.point) || synthetic.from.map(isLeft) == true {
                anchor = input.location
                inputAnchor = input.location
                lastSubJitter = nil
                lastInputSubJitter = nil
                return .ignore
            }
        }
        let inputBefore = lastUserInput
        noteUserMouseMoved(input)
        if lastUserInput != inputBefore, stopsCountdown() {
            anchor = input.location
            lastSubJitter = nil
            return .stoppedCountdown
        }
        if escapeOnly {
            anchor = input.location
            lastSubJitter = nil
            hand.reset()
            return .ignore
        }
        if case .background = scope {
            // Background mode (BG8): pointer travel never pauses; keep anchor synced for scope switches.
            anchor = input.location
            lastSubJitter = nil
            hand.reset()
            return .ignore
        }
        // The HUD, a review and travel back from the HUD still move the pointer: follow them so the next user move is
        // measured from there.
        let ours = input.isExcluded || isInExcludedRects(input.location)
        if ours || reviewing || continuesTrip(input) {
            anchor = input.location
            lastSubJitter = nil
            hand.reset()
            return .ignore
        }
        // Superdive acts, and may be moving the pointer itself: the hand is read from what it adds.
        if holdsNudges, !passive, !pointerFree, let from {
            return judgeHand(input, from: from)
        }
        hand.reset()
        guard var reference = anchor else {
            anchor = input.location
            lastSubJitter = nil
            return .ignore
        }
        let idleDecayed: Bool
        if let last = lastSubJitter, input.time - last.time >= idleAnchorResetGap {
            reference = last.location
            anchor = last.location
            lastSubJitter = nil
            idleDecayed = true
        } else {
            idleDecayed = false
        }
        // Keep the anchor while within jitter so continuous slow drift still adds up to a takeover,
        // but reset it when consecutive sub-jitter moves are >= idleAnchorResetGap apart so isolated
        // resting trackpad vibrations don't accumulate across seconds.
        if Self.isWithinDistanceSquared(input.location, reference, maxSquared: jitterSquared) {
            if idleDecayed { anchor = input.location }
            lastSubJitter = (input.location, input.time)
            return .ignore
        }
        anchor = input.location
        lastSubJitter = nil
        return takeover(at: input.time, by: .moved)
    }

    /// A move of the user's while Superdive acts: a resting hand's jitter, a nudge to wait out, or a takeover.
    private mutating func judgeHand(_ input: Input, from: CGPoint) -> Decision {
        let delta = CGVector(dx: input.location.x - from.x, dy: input.location.y - from.y)
        switch hand.moved(by: delta, at: input.time, jitter: jitter, stillRest: idleAnchorResetGap) {
        case .still:
            // A pause from here on measures the user's moves from where the pointer is.
            anchor = input.location
            lastSubJitter = nil
            return .ignore
        case .nudge:
            // Not a takeover, so an Escape pressed with it still counts towards a stop.
            anchor = input.location
            lastSubJitter = nil
            return .hold
        case .grab:
            hand.reset()
            anchor = input.location
            lastSubJitter = nil
            return takeover(at: input.time, by: .moved)
        }
    }

    private mutating func handleNonMoveMouse(_ input: Input, isDrag: Bool) -> Decision {
        anchor = input.location
        pointer = input.location
        lastSubJitter = nil
        if !input.isSynthetic { hand.reset() }
        let cause: DiagnosticPauseCause = isDrag ? .dragged : input.kind == .scroll ? .scrolled : .clicked
        if input.isSynthetic || escapeOnly { return .ignore }
        if case .background(let targetPID, _) = scope {
            if isDrag || input.isExcluded { return .ignore }
            guard targetPID > 0, input.windowPID == targetPID else {
                // Something else was done between two Escapes: they aren't a pair.
                if stopsAnywhere { firstEscapeAt = nil }
                return .ignore
            }
            if isInExcludedRects(input.location) { return .ignore }
            return takeover(at: input.time, by: cause)
        }
        if input.isExcluded || isInExcludedRects(input.location) { return stopsCountdown() ? .stoppedCountdown : .ignore }
        return takeover(at: input.time, by: cause)
    }

    /// Whether the user stops a countdown now, with the mouse or a shortcut: one shows, and nobody has stopped it yet.
    private mutating func stopsCountdown() -> Bool {
        guard countingDown, reviewing, !escapeOnly else { return false }
        countingDown = false
        return true
    }

    /// Times non-synthetic user pointer moves (`lastUserInput`) before any mode decides what they mean.
    @inline(__always)
    private mutating func noteUserMouseMoved(_ input: Input) {
        guard var last = inputAnchor else {
            inputAnchor = input.location
            lastInputSubJitter = nil
            return
        }
        let idleDecayed: Bool
        if let prevSub = lastInputSubJitter, input.time - prevSub.time >= idleAnchorResetGap {
            last = prevSub.location
            inputAnchor = prevSub.location
            lastInputSubJitter = nil
            idleDecayed = true
        } else {
            idleDecayed = false
        }
        if Self.isWithinDistanceSquared(input.location, last, maxSquared: jitterSquared) {
            if idleDecayed { inputAnchor = input.location }
            lastInputSubJitter = (input.location, input.time)
            return
        }
        inputAnchor = input.location
        lastInputSubJitter = nil
        lastUserInput = input.time
    }

    /// In the pointer grace, a move that follows the last one within `tripGap` is still the trip back from the HUD.
    @inline(__always)
    private mutating func continuesTrip(_ input: Input) -> Bool {
        guard input.inPointerGrace, !tripOver else { return false }
        if let last = lastTripMove, input.time - last > tripGap {
            tripOver = true
            return false
        }
        lastTripMove = input.time
        return true
    }
}
