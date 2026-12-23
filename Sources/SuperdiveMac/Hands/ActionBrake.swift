import CoreGraphics
import Foundation
import Synchronization

/// User input wins mid-action. A takeover, a pause asked for on the HUD or a locked screen engages it, from any thread
/// (the takeover tap's own, so it lands before any hop to the Pilot), and `CGEventHands` checks it before every event it
/// posts: the rest of the action in flight is dropped at the next event boundary (`ActionInterrupted`). It stays
/// engaged, failing every action at once, until released by Resume or the next task's start.
///
/// A nudge of the mouse only holds it (`handMoved`): from the same event boundary Hands post nothing until the hand has
/// rested for `handRest`, then go on, or have the Pilot look again when the pointer was on its way (`ActionHeld`). So
/// whether a move turns out a bump or a takeover, Superdive lets go at the same moment.
///
/// Stop doesn't engage it: stopping cancels the task, which Hands check at the same boundaries.
public final class ActionBrake: Sendable {
    private struct State {
        var engaged = false
        var engagedAt: ContinuousClock.Instant?
        /// The last event Hands posted. After `engagedAt`, it is what still went out (letting go of what was down, or
        /// one already on its way).
        var lastPost: ContinuousClock.Instant?
        /// For each engagement since released: how long synthetic input went on after it.
        var overruns: [Duration] = []
        /// When Stop was first asked for (`stopped`).
        var stoppedAt: ContinuousClock.Instant?
        /// The last move of a nudge (`handMoved`), and how many nudges there have been.
        var handMovedAt: ContinuousClock.Instant?
        var nudges = 0
    }

    private let state = Mutex(State())

    public init() {}

    public var isEngaged: Bool { state.withLock { $0.engaged } }

    /// When it was last engaged.
    public var engagedAt: ContinuousClock.Instant? { state.withLock { $0.engagedAt } }

    /// The hand has left the mouse alone once it has been still for this long.
    public static let handRest: Duration = .milliseconds(150)

    /// The user's hand nudged the mouse (`TakeoverFilter.Decision.hold`), or keeps on in the same nudge. Returns whether
    /// this begins one.
    @discardableResult
    public func handMoved(at now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock { state in
            let begins = !Self.isMoving(state, at: now)
            if begins { state.nudges += 1 }
            state.handMovedAt = now
            return begins
        }
    }

    /// The hand is still on its nudge: nothing is posted.
    public func isHandMoving(at now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock { Self.isMoving($0, at: now) }
    }

    /// How many nudges so far: an action during which it goes up was aimed before the hand moved the pointer.
    public var nudges: Int { state.withLock { $0.nudges } }

    private static func isMoving(_ state: State, at now: ContinuousClock.Instant) -> Bool {
        state.handMovedAt.map { $0.duration(to: now) < handRest } ?? false
    }

    public func engage() {
        state.withLock { state in
            guard !state.engaged else { return }
            state.engaged = true
            state.engagedAt = .now
        }
    }

    public func release() {
        state.withLock { state in
            guard state.engaged else { return }
            state.overruns.append(Self.overrun(state))
            state.engaged = false
        }
    }

    /// A new run starts: released, and measured afresh (`overruns`, `stopOverrun`), so a long-lived session (the app,
    /// `superdive listen`) reports each run's own takeovers and Stop.
    public func runStarted() {
        state.withLock { state in
            state.engaged = false
            state.engagedAt = nil
            state.overruns = []
            state.stoppedAt = nil
            state.handMovedAt = nil
        }
    }

    /// Hands posted an event at `time` (`CGEventHands`): while engaged, it counts toward that takeover's overrun, which
    /// `release` settles.
    func posted(at time: ContinuousClock.Instant) {
        state.withLock { $0.lastPost = time }
    }

    /// For each takeover so far, released or still engaged: how long synthetic input went on after it (zero when
    /// nothing was posted after it). The live check for "user input wins" (G2) wants each under 50 ms.
    public var overruns: [Duration] {
        state.withLock { state in state.engaged ? state.overruns + [Self.overrun(state)] : state.overruns }
    }

    /// Stop was asked for (Escape twice, Ctrl-C, the Stop button, "stop"), for `stopOverrun`. Only the
    /// first time in a run counts (`runStarted`). It doesn't engage the brake: stopping cancels the task, which Hands
    /// check at the same event boundaries.
    public func stopped() {
        state.withLock { state in
            if state.stoppedAt == nil { state.stoppedAt = .now }
        }
    }

    /// How long synthetic input went on after Stop (`stopped`): zero when nothing was posted after it, nil before Stop.
    /// The live check for "stop at every moment" (G3) wants it under 200 ms.
    public var stopOverrun: Duration? {
        state.withLock { state in
            guard let stoppedAt = state.stoppedAt else { return nil }
            guard let last = state.lastPost else { return .zero }
            return max(.zero, stoppedAt.duration(to: last))
        }
    }

    /// What the live checks read once a run ends: how long synthetic input went on after each takeover (G2 wants each
    /// under 50 ms), then after Stop (G3 wants under 200 ms).
    public var measurements: [String] {
        overruns.map { "takeover → last synthetic event: \(Self.milliseconds($0)) ms" }
            + (stopOverrun.map { ["stop → last synthetic event: \(Self.milliseconds($0)) ms"] } ?? [])
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let components = duration.components
        return String(format: "%.0f", Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15)
    }

    private static func overrun(_ state: State) -> Duration {
        guard let engagedAt = state.engagedAt, let last = state.lastPost else { return .zero }
        return max(.zero, engagedAt.duration(to: last))
    }
}

/// Where `CGEventHands` sends its events. The app and the CLI post them at the HID tap; tests record them.
public protocol EventPoster: Sendable {
    func post(_ event: CGEvent)
}

/// Posts at the HID tap, so synthetic input looks like hardware input to apps.
public struct HIDEventPoster: EventPoster {
    public init() {}

    public func post(_ event: CGEvent) {
        event.post(tap: .cghidEventTap)
    }
}
