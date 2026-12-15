import CoreGraphics
import Foundation

/// The takeover decision for one input event, without any event tap. `TakeoverMonitor` feeds it every event.
public struct TakeoverFilter: Sendable {
    public enum Kind: Sendable, Equatable {
        case mouseMoved
        case mouseDown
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
        /// Carries `SkycloneEventTag`.
        public var isSynthetic: Bool
        /// Over one of Superdive's own windows whose frame moves (the HUD), as the monitor's `isExcluded` says.
        public var isExcluded: Bool
        /// Just after the user answered a review or pressed Resume on the HUD: the one continuous trip of the pointer back
        /// to their work is not a takeover (clicks, scrolls and keys still are, and so is a move after the pointer has
        /// rested; see `tripGap`).
        public var inPointerGrace: Bool

        public init(kind: Kind, location: CGPoint = .zero, time: Double, isSynthetic: Bool = false,
                    isExcluded: Bool = false, inPointerGrace: Bool = false) {
            self.kind = kind
            self.location = location
            self.time = time
            self.isSynthetic = isSynthetic
            self.isExcluded = isExcluded
            self.inPointerGrace = inPointerGrace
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
    /// The user is meant to act (a teach step): only Escape twice counts, as a stop.
    public var passive = false
    /// An explicit review waits for the user, who moves the pointer to the HUD to answer it. Pointer travel is theirs,
    /// and a modifier key alone is nothing, but a click or scroll outside the HUD, or any key but Escape, is
    /// `.leftReview`. Escape twice still stops. Takes precedence over `passive`.
    public var reviewing = false

    /// In the pointer grace, moves further apart than this many seconds end the trip back from the HUD: the pointer
    /// rested, so the next move is a new gesture and a takeover.
    public var tripGap: Double = 0.15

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

    public init(excludedRects: [CGRect] = [], jitter: CGFloat = 3, escapeWindow: Double = 0.6) {
        self.excludedRects = excludedRects
        self.jitter = jitter
        self.escapeWindow = escapeWindow
    }

    /// Sets the jitter reference, e.g. to the pointer position when the monitor starts.
    public mutating func reset(anchor: CGPoint?) {
        self.anchor = anchor
        firstEscapeAt = nil
    }

    public mutating func handle(_ input: Input) -> Decision {
        switch input.kind {
        case .mouseMoved, .mouseDown, .scroll:
            return handleMouse(input)
        case let .keyDown(keyCode, isRepeat):
            guard !input.isSynthetic else { return .ignore }
            guard keyCode == Int64(KeyCodes.escape) else { return takeover() }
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
            return takeover()
        }
    }

    /// A takeover, unless the user is meant to act. Either way a stray key disarms a pending first Escape.
    private mutating func takeover() -> Decision {
        firstEscapeAt = nil
        if reviewing { return .leftReview }
        return passive ? .ignore : .takeover
    }

    private mutating func handleMouse(_ input: Input) -> Decision {
        let previous = anchor
        // Our own moves, the HUD, a teach step and travel to or back from the HUD still move the pointer: follow them so
        // the next user move is measured from there.
        let ours = input.isSynthetic || input.isExcluded || excludedRects.contains { $0.contains(input.location) }
        let travel = !ours && input.kind == .mouseMoved && (reviewing || continuesTrip(input))
        if ours || travel || (passive && !reviewing) {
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
        return takeover()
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
