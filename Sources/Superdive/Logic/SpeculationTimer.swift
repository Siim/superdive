import Foundation
import enum SuperdiveCore.SpeculationPrefix

/// When to plan a spoken request ahead (`Pilot.prepare`): once its partial transcript has stayed the same for 250 ms
/// while no task runs. `Pilot.run` then adopts the plan when the committed sentence matches or extends the prefix.
/// Pure: time is passed in, as in `StatusDebouncer`, so tests drive it without a clock.
struct SpeculationTimer {
    static let window: Duration = .milliseconds(250)
    /// General partials need three words; 2-word app-opening prefixes ("open Numbers") are also eligible (`SpeculationPrefix`).
    static let minimumWords = SpeculationPrefix.minimumWords

    /// The partial waiting out the window, and when it may go.
    private(set) var pending: String?
    private(set) var deadline: ContinuousClock.Instant?
    /// The last partial handed out, so the same words aren't prepared twice in a row.
    private var prepared: String?

    /// A partial transcript arrived. Different words restart the wait; the same words keep it.
    /// Returns `true` when the new partial contradicts the partial already handed out to prepare, so callers can drop
    /// the stale speculative plan immediately without waiting for commit.
    @discardableResult
    mutating func heard(_ partial: String, at now: ContinuousClock.Instant) -> Bool {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let contradicted: Bool
        if let prepared, !text.isEmpty, SpeculationPrefix.relation(prefix: prepared, committed: text) == .contradiction {
            self.prepared = nil
            contradicted = true
        } else {
            contradicted = false
        }
        guard text != pending else { return contradicted }
        let sameAsPrepared = prepared.map { SpeculationPrefix.relation(prefix: $0, committed: text) == .exact } ?? false
        guard !sameAsPrepared, SpeculationPrefix.isEligiblePartial(text) else {
            cancel()
            return contradicted
        }
        pending = text
        deadline = now + Self.window
        return contradicted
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
