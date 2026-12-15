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

        public init(kind: Kind, location: CGPoint = .zero, time: Double, isSynthetic: Bool = false) {
            self.kind = kind
            self.location = location
            self.time = time
            self.isSynthetic = isSynthetic
        }
    }

    public enum Decision: Sendable, Equatable {
        case ignore
        case takeover
        case doubleEscape
    }

    /// Mouse events inside these global rects (the HUD, say) are not a takeover.
    public var excludedRects: [CGRect]
    /// Pointer movement up to this many points from the last known position is jitter.
    public var jitter: CGFloat
    /// Two Escapes within this many seconds stop the task.
    public var escapeWindow: Double

    /// Where the pointer was last seen: the reference for jitter.
    public private(set) var anchor: CGPoint?
    private var firstEscapeAt: Double?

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
            return input.isSynthetic ? .ignore : takeover()
        }
    }

    private mutating func handleMouse(_ input: Input) -> Decision {
        let previous = anchor
        // Our own moves and the HUD still move the pointer: follow them so the next user move is measured from there.
        if input.isSynthetic || excludedRects.contains(where: { $0.contains(input.location) }) {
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

    private mutating func takeover() -> Decision {
        firstEscapeAt = nil
        return .takeover
    }
}
