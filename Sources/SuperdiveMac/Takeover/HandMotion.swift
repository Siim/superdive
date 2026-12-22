import CoreGraphics

/// Tells a bump of the mouse (a nudge of the desk, a sleeve on the trackpad) from a hand taking over, from the user's
/// pointer moves alone. `TakeoverFilter` feeds it every one of them while Superdive acts.
///
/// Superdive lets go of the pointer at the first move beyond a resting hand's jitter either way, so taking over never
/// feels slower. What is decided here is what happens next: a nudge is over once the hand rests, and Superdive looks at
/// the screen again and goes on; a grab pauses the task.
///
/// A gesture is a grab as soon as one of these holds:
/// - it reached `farReach` from where it began: no bump goes that far, however quick;
/// - it is neither small nor brief: past `smallReach` and still going after `briefTime`;
/// - it keeps going (`steadyTime`), however slowly: a slow, deliberate drift; or it never rests (`longest`), however
///   small, so Superdive is never held for longer than that without saying so;
/// - it goes back and forth (`shakes` turns): a bump comes back once at most, a hand shaking the pointer to get it back
///   doesn't stop;
/// - with the nudges just before it (`patience`), it adds up to `farReach`, or there are `mostNudges` of them already: the
///   hand is on the mouse, moving in steps.
///
/// Moves are summed as what the hand added to wherever the pointer was, so a hand moving against Superdive's own glide,
/// which puts the pointer back on its path 120 times a second, is read like any other.
public struct HandMotion: Sendable, Equatable {
    public enum Reading: Sendable, Equatable {
        /// Within the jitter of a resting hand.
        case still
        /// Small or brief so far: Superdive waits for the hand to rest.
        case nudge
        /// The hand is taking over.
        case grab
    }

    /// In points, from where the gesture began.
    public static let smallReach: CGFloat = 40
    public static let farReach: CGFloat = 120
    public static let steadyReach: CGFloat = 16
    /// A way back at least this long is a turn, not the wobble of a line.
    public static let turnReach: CGFloat = 10
    public static let shakes = 3
    /// In seconds, from the first move beyond the jitter.
    public static let briefTime = 0.25
    public static let steadyTime = 0.5
    public static let longest = 1.0
    /// Moves further apart than this are two gestures: the hand rested between them (`ActionBrake.handRest`).
    public static let rest = 0.15
    /// How long a nudge counts towards the next ones.
    public static let patience = 1.5
    public static let mostNudges = 4

    /// What the hand has added to the pointer's position since the gesture began, and the furthest that got.
    private var offset = CGPoint.zero
    private var reach: CGFloat = 0
    /// When the gesture got beyond the jitter, and its last move.
    private var began: Double?
    private var last: Double?
    /// Where it last turned back, and the furthest it has been from there.
    private var turnedAt = CGPoint.zero
    private var outmost = CGPoint.zero
    private var turns = 0
    /// The nudges before this gesture that still count.
    private var nudges: [Nudge] = []

    private struct Nudge: Sendable, Equatable {
        var ended: Double
        var reach: CGFloat
    }

    public init() {}

    /// The user's hand moved the pointer by `delta` at `time` (seconds on any monotonic clock). `jitter`: how far a
    /// resting hand may stray; `stillRest`: how long it must have been still for its strays to start over.
    public mutating func moved(by delta: CGVector, at time: Double, jitter: CGFloat, stillRest: Double) -> Reading {
        if let last, time - last >= (began == nil ? stillRest : Self.rest) { endGesture() }
        last = time
        offset.x += delta.dx
        offset.y += delta.dy
        reach = max(reach, Self.length(offset))
        guard reach > jitter else { return .still }
        let began = self.began ?? time
        self.began = began
        followTurns()
        nudges.removeAll { time - $0.ended > Self.patience }
        let going = time - began
        let grabs = reach >= Self.farReach
            || (going >= Self.briefTime && reach >= Self.smallReach)
            || (going >= Self.steadyTime && reach >= Self.steadyReach) || going >= Self.longest
            || turns >= Self.shakes || nudges.count >= Self.mostNudges
            || (!nudges.isEmpty && nudges.reduce(reach) { $0 + $1.reach } >= Self.farReach)
        return grabs ? .grab : .nudge
    }

    /// The pointer is the user's, or Superdive's again after a pause: nothing before now counts.
    public mutating func reset() {
        self = HandMotion()
    }

    private mutating func endGesture() {
        var kept = nudges
        if began != nil, let last { kept.append(Nudge(ended: last, reach: reach)) }
        self = HandMotion()
        nudges = kept
    }

    private mutating func followTurns() {
        if Self.length(offset, from: turnedAt) >= Self.length(outmost, from: turnedAt) {
            outmost = offset
        } else if Self.length(offset, from: outmost) >= Self.turnReach {
            turns += 1
            turnedAt = outmost
            outmost = offset
        }
    }

    private static func length(_ point: CGPoint, from origin: CGPoint = .zero) -> CGFloat {
        let dx = point.x - origin.x, dy = point.y - origin.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
