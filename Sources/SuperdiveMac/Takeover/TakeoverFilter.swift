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

    /// A global shortcut chord (such as the Type shortcut `⌥⇧Space`) that opens Superdive's HUD without counting as
    /// a takeover when `KeepFocusMode.automatic` is active.
    public struct ShortcutMatch: Sendable, Equatable {
        public static let modifierMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        public static let nonShiftMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]

        public var keyCode: Int64
        public var modifiers: CGEventFlags

        public init(keyCode: Int64, modifiers: CGEventFlags) {
            self.keyCode = keyCode
            self.modifiers = modifiers.intersection(Self.modifierMask)
        }

        public func matchesKey(keyCode: Int64, flags: CGEventFlags) -> Bool {
            keyCode == self.keyCode && flags.intersection(Self.modifierMask) == modifiers
        }

        /// True while holding a non-Shift modifier prefix of this shortcut (e.g. `⌥` or `⌥⇧` on the way to `⌥⇧Space`).
        /// Bare Shift, empty flags, or unrelated modifiers such as `⌘` never match and still trigger takeover.
        public func matchesModifierPrefix(_ flags: CGEventFlags) -> Bool {
            let active = flags.intersection(Self.modifierMask)
            guard !active.isEmpty, active.isSubset(of: modifiers) else { return false }
            return !active.intersection(Self.nonShiftMask).isEmpty
        }
    }

    public enum Decision: Sendable, Equatable {
        case ignore
        case takeover
        case doubleEscape
        /// While `reviewing`: the user clicked, scrolled or typed somewhere other than the HUD, so the screen the
        /// review was about may have changed.
        case leftReview
    }

    /// Foreground (whole screen, default) or scoped to one background target app (BG8).
    public var scope: TakeoverScope = .foreground
    /// Mouse events inside these global rects (the HUD, say) are not a takeover.
    public var excludedRects: [CGRect]
    /// Pointer movement up to this many points from the last known position is jitter.
    public var jitter: CGFloat
    /// Two Escapes within this many seconds stop the task.
    public var escapeWindow: Double
    /// No task runs (the user is talking or typing a request in): only Escape twice counts, as a stop. Nothing is a takeover,
    /// and pointer moves don't break an Escape pair. Takes precedence over every other mode.
    public var escapeOnly = false
    /// The user is meant to act (a teach step): only Escape twice counts, as a stop. A click, scroll or key that would
    /// have been a takeover is remembered (`lastPassiveInput`), so an action the Pilot decided on before it can be held
    /// back.
    public var passive = false
    /// Between the steps of a lesson, while the Pilot looks for the next thing to show: the user moving the pointer on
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
    /// The HUD text field holds keyboard focus during a running task (`KeepFocusMode.automatic`): typing and modifier
    /// keys in the HUD are ignored instead of triggering takeover, while Escape twice still stops and mouse input
    /// outside the HUD still triggers takeover. Ignored while `reviewing`.
    public var hudFocused = false
    /// Global shortcuts (such as Type and Push-to-Talk) whose non-Shift modifier prefix and triggering keyDown are
    /// ignored instead of triggering takeover. Ignored while `reviewing`.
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
    /// Where the pointer was at the last user input or Superdive move: the reference for `lastUserInput`'s jitter.
    private var inputAnchor: CGPoint?
    private var lastInputSubJitter: (location: CGPoint, time: Double)?

    /// Where the pointer was last seen: the reference for jitter.
    public private(set) var anchor: CGPoint?
    private var lastSubJitter: (location: CGPoint, time: Double)?
    private var lastModifiers: CGEventFlags = []
    private var lastSyntheticPointer: (point: CGPoint, at: ContinuousClock.Instant)?
    private var firstEscapeAt: Double?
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

    public init(excludedRects: [CGRect] = [], jitter: CGFloat = defaultJitter, escapeWindow: Double = defaultEscapeWindow,
                scope: TakeoverScope = .foreground) {
        self.excludedRects = excludedRects
        self.jitter = jitter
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
        lastSubJitter = nil
        lastInputSubJitter = nil
        lastModifiers = modifiers.intersection(ShortcutMatch.modifierMask)
        lastSyntheticPointer = nil
    }

    /// Records the target of an outgoing synthetic pointer event so an untagged `.mouseMoved` coalesced by
    /// WindowServer within `syntheticPointerGrace` (40 ms) and `syntheticPointerRadius` (3 pt) is absorbed as
    /// synthetic jitter rather than firing a false takeover between `move()` and `mouseDown`.
    public mutating func noteSyntheticPointer(at point: CGPoint, at now: ContinuousClock.Instant = .now) {
        lastSyntheticPointer = (point, now)
    }

    public mutating func handle(_ input: Input, now: ContinuousClock.Instant = .now) -> Decision {
        if isSyntheticPointerJitter(input, now: now) {
            anchor = input.location
            inputAnchor = input.location
            lastSubJitter = nil
            lastInputSubJitter = nil
            return .ignore
        }
        noteInput(input)
        switch input.kind {
        case .mouseMoved, .mouseDown, .mouseDragged, .scroll:
            return handleMouse(input)
        case let .keyDown(keyCode, isRepeat):
            return handleKeyDown(keyCode: keyCode, isRepeat: isRepeat, input: input)
        case .flagsChanged:
            return handleFlagsChanged(input)
        case .appActivated(let pid):
            return handleAppActivated(pid: pid, input: input)
        }
    }

    private func isSyntheticPointerJitter(_ input: Input, now: ContinuousClock.Instant) -> Bool {
        guard input.kind == .mouseMoved, !input.isSynthetic, let synthetic = lastSyntheticPointer else {
            return false
        }
        let age = synthetic.at.duration(to: now)
        guard age >= .zero, age <= Self.syntheticPointerGrace else { return false }
        return hypot(input.location.x - synthetic.point.x, input.location.y - synthetic.point.y)
            <= Self.syntheticPointerRadius
    }

    private func matchesIgnoredShortcutKey(keyCode: Int64, flags: CGEventFlags) -> Bool {
        ignoredShortcuts.contains { $0.matchesKey(keyCode: keyCode, flags: flags) }
    }

    private func matchesIgnoredShortcutPrefix(_ flags: CGEventFlags) -> Bool {
        ignoredShortcuts.contains { $0.matchesModifierPrefix(flags) }
    }

    private mutating func handleKeyDown(keyCode: Int64, isRepeat: Bool, input: Input) -> Decision {
        guard !input.isSynthetic else { return .ignore }
        if case .background(let targetPID, _) = scope {
            let onTarget = targetPID > 0 && input.frontPID == targetPID
            guard keyCode == Int64(KeyCodes.escape) else {
                if !escapeOnly, !reviewing,
                   hudFocused || input.hudFocused
                       || matchesIgnoredShortcutKey(keyCode: keyCode, flags: input.flags) {
                    firstEscapeAt = nil
                    return .ignore
                }
                if onTarget { return takeover(at: input.time, changesScreen: true) }
                // Typing in the focused HUD disarms a pending first Escape without taking over.
                if input.hudFocused { firstEscapeAt = nil }
                return .ignore
            }
            // Background mode (BG8): Escape twice stops only while the target app is frontmost or the HUD has focus.
            guard onTarget || input.hudFocused || hudFocused else {
                firstEscapeAt = nil
                return .ignore
            }
            return handleEscape(at: input.time, isRepeat: isRepeat)
        }
        guard keyCode == Int64(KeyCodes.escape) else {
            if !escapeOnly, !reviewing,
               hudFocused || matchesIgnoredShortcutKey(keyCode: keyCode, flags: input.flags) {
                firstEscapeAt = nil
                return .ignore
            }
            return takeover(at: input.time, changesScreen: true)
        }
        return handleEscape(at: input.time, isRepeat: isRepeat)
    }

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
        if input.isSynthetic { return .ignore }
        let active = input.flags.intersection(ShortcutMatch.modifierMask)
        let added = active.subtracting(lastModifiers)
        lastModifiers = active
        // Modifier key-up, Caps Lock, or Fn alone (no Command/Shift/Option/Control newly pressed) never takes over.
        if added.isEmpty { return .ignore }
        if case .background(let targetPID, _) = scope {
            guard targetPID > 0, input.frontPID == targetPID else { return .ignore }
        }
        // A modifier alone (reaching for a shortcut) leaves no review; the key it goes with does.
        if reviewing {
            firstEscapeAt = nil
            return .ignore
        }
        if !escapeOnly, hudFocused || matchesIgnoredShortcutPrefix(input.flags) {
            firstEscapeAt = nil
            return .ignore
        }
        return takeover(at: input.time, changesScreen: false)
    }

    private mutating func handleAppActivated(pid: Int32, input: Input) -> Decision {
        guard !input.isSynthetic else { return .ignore }
        guard case .background(let targetPID, _) = scope, targetPID > 0, pid == targetPID else { return .ignore }
        return takeover(at: input.time, changesScreen: true)
    }

    /// A takeover, unless the user is meant to act (remembered when it `changesScreen`: a click, scroll or key), or only
    /// moved the pointer between a lesson's steps. Either way a stray key disarms a pending first Escape.
    private mutating func takeover(at time: Double, changesScreen: Bool, isMove: Bool = false) -> Decision {
        firstEscapeAt = nil
        if escapeOnly { return .ignore }
        if reviewing { return .leftReview }
        if passive {
            if changesScreen { lastPassiveInput = time }
            return .ignore
        }
        return pointerFree && isMove ? .ignore : .takeover
    }

    private mutating func handleMouse(_ input: Input) -> Decision {
        if escapeOnly {
            anchor = input.location
            lastSubJitter = nil
            return .ignore
        }
        let previous = anchor
        // Our own moves, the HUD, a teach step and travel to or back from the HUD still move the pointer: follow them so
        // the next user move is measured from there.
        let ours = input.isSynthetic || input.isExcluded || excludedRects.contains { $0.contains(input.location) }
        if case .background(let targetPID, _) = scope {
            anchor = input.location
            lastSubJitter = nil
            if ours { return .ignore }
            switch input.kind {
            case .mouseMoved, .mouseDragged:
                // Background mode (BG8): pointer travel (and drags started in the user's app) never pause.
                return .ignore
            case .mouseDown, .scroll:
                guard targetPID > 0, input.windowPID == targetPID else { return .ignore }
                return takeover(at: input.time, changesScreen: true, isMove: false)
            case .keyDown, .flagsChanged, .appActivated:
                return .ignore
            }
        }
        let travel = !ours && input.kind == .mouseMoved && (reviewing || continuesTrip(input))
        if ours || travel {
            anchor = input.location
            lastSubJitter = nil
            return .ignore
        }
        if input.kind == .mouseMoved {
            guard var reference = previous else {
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
            if hypot(input.location.x - reference.x, input.location.y - reference.y) <= jitter {
                if idleDecayed { anchor = input.location }
                lastSubJitter = (input.location, input.time)
                return .ignore
            }
        }
        anchor = input.location
        lastSubJitter = nil
        let isMove = input.kind == .mouseMoved
        return takeover(at: input.time, changesScreen: !isMove, isMove: isMove)
    }

    /// Times the user's input (`lastUserInput`) before any mode decides what it means.
    private mutating func noteInput(_ input: Input) {
        if case .appActivated(let pid) = input.kind {
            if !input.isSynthetic, let target = scope.targetPID, target > 0, pid == target {
                lastUserInput = input.time
            }
            return
        }
        if input.kind == .mouseMoved {
            // Superdive's own moves, and the user's beyond jitter, set where the next move is measured from.
            if input.isSynthetic {
                inputAnchor = input.location
                lastInputSubJitter = nil
                return
            }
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
            if hypot(input.location.x - last.x, input.location.y - last.y) <= jitter {
                if idleDecayed { inputAnchor = input.location }
                lastInputSubJitter = (input.location, input.time)
                return
            }
            inputAnchor = input.location
            lastInputSubJitter = nil
        }
        if !input.isSynthetic { lastUserInput = input.time }
    }

    /// In the pointer grace, a move that follows the last one within `tripGap` is still the trip back from the HUD.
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
