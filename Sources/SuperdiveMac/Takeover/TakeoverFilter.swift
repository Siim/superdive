import CoreGraphics
import Foundation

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
    }

    public struct Input: Sendable, Equatable {
        public var kind: Kind
        /// Global points, y down. Ignored for keyboard events.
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
        /// Modifier flags on keyboard events (`keyDown`, `flagsChanged`). Empty for mouse events or synthetic defaults.
        public var flags: CGEventFlags

        public init(kind: Kind, location: CGPoint = .zero, time: Double, isSynthetic: Bool = false,
                    isExcluded: Bool = false, inPointerGrace: Bool = false, flags: CGEventFlags = []) {
            self.kind = kind
            self.location = location
            self.time = time
            self.isSynthetic = isSynthetic
            self.isExcluded = isExcluded
            self.inPointerGrace = inPointerGrace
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

    /// Mouse events inside these global rects (the HUD, say) are not a takeover.
    public var excludedRects: [CGRect]
    /// Pointer movement up to this many points from the last known position is jitter.
    public var jitter: CGFloat
    /// Two Escapes within this many seconds stop the task.
    public var escapeWindow: Double
    /// No task runs (the user is talking a request in): only Escape twice counts, as a stop. Nothing is a takeover,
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
    /// A global shortcut (the Type shortcut under `KeepFocusMode.automatic`) whose non-Shift modifier prefix and
    /// triggering keyDown are ignored instead of triggering takeover before the HUD opens. Ignored while `reviewing`.
    public var ignoredShortcut: ShortcutMatch?

    /// In the pointer grace, moves further apart than this many seconds end the trip back from the HUD: the pointer
    /// rested, so the next move is a new gesture and a takeover.
    public var tripGap: Double = 0.15

    /// When (on `Input.time`'s clock) the user last gave any input, over Superdive's own HUD included and whether or not
    /// it was a takeover: a key, a modifier, a click, a scroll, a drag, or a move beyond `jitter`. Superdive's own events
    /// don't count. Auto-resume waits for it to stop, and input during its countdown cancels it.
    public private(set) var lastUserInput: Double?
    /// Where the pointer was at the last user input or Superdive move: the reference for `lastUserInput`'s jitter.
    private var inputAnchor: CGPoint?

    /// Where the pointer was last seen: the reference for jitter.
    public private(set) var anchor: CGPoint?
    private var firstEscapeAt: Double?
    /// The last move of the current trip back from the HUD, and whether that trip is over.
    private var lastTripMove: Double?
    private var tripOver = false

    /// A new pointer grace begins (Approve or Resume on the HUD): the next moves are the trip back from it.
    public mutating func startTrip() {
        lastTripMove = nil
        tripOver = false
    }

    /// Skydive's window for Escape twice.
    public static let defaultEscapeWindow = 1.0

    public init(excludedRects: [CGRect] = [], jitter: CGFloat = 3, escapeWindow: Double = defaultEscapeWindow) {
        self.excludedRects = excludedRects
        self.jitter = jitter
        self.escapeWindow = escapeWindow
    }

    /// Sets the jitter reference, e.g. to the pointer position when the monitor starts. A first Escape already pressed
    /// stays armed: Escape twice within the window stops across it (the tap going from Escape alone to full takeover).
    public mutating func reset(anchor: CGPoint?) {
        self.anchor = anchor
        inputAnchor = anchor
    }

    public mutating func handle(_ input: Input) -> Decision {
        noteInput(input)
        switch input.kind {
        case .mouseMoved, .mouseDown, .mouseDragged, .scroll:
            return handleMouse(input)
        case let .keyDown(keyCode, isRepeat):
            guard !input.isSynthetic else { return .ignore }
            guard keyCode == Int64(KeyCodes.escape) else {
                if !escapeOnly, !reviewing,
                   hudFocused || ignoredShortcut?.matchesKey(keyCode: keyCode, flags: input.flags) == true {
                    firstEscapeAt = nil
                    return .ignore
                }
                return takeover(at: input.time, changesScreen: true)
            }
            if isRepeat { return .ignore }
            if let first = firstEscapeAt, input.time - first <= escapeWindow, input.time >= first {
                firstEscapeAt = nil
                return .doubleEscape
            }
            // The first Escape only arms the stop; on its own it is not a takeover.
            firstEscapeAt = input.time
            return .ignore
        case .flagsChanged:
            if input.isSynthetic { return .ignore }
            // A modifier alone (reaching for a shortcut) leaves no review; the key it goes with does.
            if reviewing {
                firstEscapeAt = nil
                return .ignore
            }
            if !escapeOnly,
               hudFocused || ignoredShortcut?.matchesModifierPrefix(input.flags) == true {
                firstEscapeAt = nil
                return .ignore
            }
            return takeover(at: input.time, changesScreen: false)
        }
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
            return .ignore
        }
        let previous = anchor
        // Our own moves, the HUD, a teach step and travel to or back from the HUD still move the pointer: follow them so
        // the next user move is measured from there.
        let ours = input.isSynthetic || input.isExcluded || excludedRects.contains { $0.contains(input.location) }
        let travel = !ours && input.kind == .mouseMoved && (reviewing || continuesTrip(input))
        if ours || travel {
            anchor = input.location
            return .ignore
        }
        if input.kind == .mouseMoved {
            guard let previous else {
                anchor = input.location
                return .ignore
            }
            // Keep the anchor while within jitter, so slow drift still adds up to a takeover.
            guard hypot(input.location.x - previous.x, input.location.y - previous.y) > jitter else { return .ignore }
        }
        anchor = input.location
        let isMove = input.kind == .mouseMoved
        return takeover(at: input.time, changesScreen: !isMove, isMove: isMove)
    }

    /// Times the user's input (`lastUserInput`) before any mode decides what it means.
    private mutating func noteInput(_ input: Input) {
        if input.kind == .mouseMoved {
            // Superdive's own moves, and the user's beyond jitter, set where the next move is measured from.
            guard let last = inputAnchor else {
                inputAnchor = input.location
                return
            }
            guard input.isSynthetic || hypot(input.location.x - last.x, input.location.y - last.y) > jitter else { return }
            inputAnchor = input.location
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
