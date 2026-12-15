import Foundation

/// When to plan a spoken request ahead (`Pilot.prepare`): once its partial transcript has stayed the same for 250 ms
/// while no task runs. `Pilot.run` then adopts the plan when the committed sentence matches. Pure: time is passed in,
/// as in `StatusDebouncer`, so tests drive it without a clock.
struct SpeculationTimer {
    static let window: Duration = .milliseconds(250)
    /// The Pilot plans ahead only from three words, so shorter partials aren't worth a trip to it.
    static let minimumWords = 3

    /// The partial waiting out the window, and when it may go.
    private(set) var pending: String?
    private(set) var deadline: ContinuousClock.Instant?
    /// The last partial handed out, so the same words aren't prepared twice in a row.
    private var prepared: String?

    /// A partial transcript arrived. Different words restart the wait; the same words keep it.
    mutating func heard(_ partial: String, at now: ContinuousClock.Instant) {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != pending else { return }
        guard text != prepared, text.split(whereSeparator: \.isWhitespace).count >= Self.minimumWords else {
            cancel()
            return
        }
        pending = text
        deadline = now + Self.window
    }

    /// Call at or after `deadline`. The partial to prepare, when it stayed the same long enough and no task runs.
    mutating func fire(at now: ContinuousClock.Instant, busy: Bool) -> String? {
        guard let pending, let deadline, now >= deadline else { return nil }
        cancel()
        guard !busy else { return nil }
        prepared = pending
        return pending
    }

    /// A commit, Stop or Talk again: nothing waiting goes ahead.
    mutating func cancel() {
        pending = nil
        deadline = nil
    }

    /// A new listening session.
    mutating func reset() {
        cancel()
        prepared = nil
    }
}
