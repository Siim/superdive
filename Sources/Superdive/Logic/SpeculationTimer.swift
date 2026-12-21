import Foundation
import enum SuperdiveCore.SpeculationPrefix

/// When to plan a spoken request ahead (`Pilot.prepare`) or pre-check its addressee (`SpokenRouter.steady`):
/// - Once a partial transcript has stayed unchanged for `window` (160 ms) while no task runs; OR
/// - Immediately (0 ms wait, once per locked clause) when continuous fluent speech crosses a compound joiner after an
///   actionable leading clause (`"open Safari and..."`, `"switch to Mail then..."`, `"click Compose and..."`,
///   `"ava Mail ja..."`), via `SpeculationPrefix.lockedActionablePrefix(in:)`.
/// `Pilot.run` then adopts the plan when the committed sentence matches or extends the prefix.
/// Pure: time is passed in, as in `StatusDebouncer`, so tests drive it without a clock.
struct SpeculationTimer {
    static let window: Duration = .milliseconds(160)
    /// General partials need three words; 2-word open-app and safe click prefixes are also eligible (`SpeculationPrefix`).
    static let minimumWords = SpeculationPrefix.minimumWords

    /// The partial waiting out the window, and when it may go.
    private(set) var pending: String?
    private(set) var deadline: ContinuousClock.Instant?
    /// The last partial handed out, so the same words aren't prepared twice in a row.
    private var prepared: String?
    /// The locked leading clause already fired early in this utterance, so it fires at most once per clause.
    private var firedLockedPrefix: String?
    private var pendingIsLocked = false

    /// A partial transcript arrived. Different words restart the wait; the same words keep it; a newly word-locked
    /// actionable prefix fires immediately (`deadline = now`) once per clause without waiting for a pause.
    /// Returns `true` when the new partial contradicts the partial already handed out to prepare, so callers can drop
    /// the stale speculative plan immediately without waiting for commit.
    @discardableResult
    mutating func heard(_ partial: String, at now: ContinuousClock.Instant) -> Bool {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let contradicted: Bool
        if let prepared, !text.isEmpty, SpeculationPrefix.relation(prefix: prepared, committed: text) == .contradiction {
            self.prepared = nil
            self.firedLockedPrefix = nil
            contradicted = true
        } else {
            if let firedLockedPrefix, !text.isEmpty,
               SpeculationPrefix.relation(prefix: firedLockedPrefix, committed: text) == .contradiction {
                self.firedLockedPrefix = nil
            }
            contradicted = false
        }

        // Mid-sentence locked-prefix early fire: when fluent speech crosses a compound joiner after an actionable
        // open-app or safe click clause, fire that clause immediately (0 ms wait) once without waiting for a pause.
        if let locked = SpeculationPrefix.lockedActionablePrefix(in: text) {
            let alreadyPrepared = prepared.map {
                SpeculationPrefix.relation(prefix: locked, committed: $0) != .contradiction
            } ?? false
            let alreadyLockedFired = firedLockedPrefix.map {
                SpeculationPrefix.relation(prefix: $0, committed: locked) == .exact
            } ?? false
            if !alreadyPrepared && !alreadyLockedFired {
                if let existingPending = pending,
                   SpeculationPrefix.relation(prefix: existingPending, committed: locked) == .exact,
                   let existingDeadline = deadline, existingDeadline <= now {
                    return contradicted
                }
                pending = locked
                deadline = now
                pendingIsLocked = true
                return contradicted
            }
        }

        guard text != pending else { return contradicted }
        let sameAsPrepared = prepared.map { SpeculationPrefix.relation(prefix: $0, committed: text) == .exact } ?? false
        let eligible = SpeculationPrefix.isEligiblePartial(text) || VoiceRouting.isCompleteFastCommand(text)
        guard !sameAsPrepared, eligible else {
            cancel()
            return contradicted
        }
        pending = text
        deadline = now + Self.window
        pendingIsLocked = false
        return contradicted
    }

    /// Call at or after `deadline`. The partial to prepare, when it stayed the same long enough (or locked early) and
    /// no task runs.
    mutating func fire(at now: ContinuousClock.Instant, busy: Bool) -> String? {
        guard let pending, let deadline, now >= deadline else { return nil }
        let wasLocked = pendingIsLocked
        cancel()
        guard !busy else { return nil }
        prepared = pending
        if wasLocked {
            firedLockedPrefix = pending
        }
        return pending
    }

    /// A commit, Stop or Talk again: nothing waiting goes ahead.
    mutating func cancel() {
        pending = nil
        deadline = nil
        pendingIsLocked = false
    }

    /// A new listening session.
    mutating func reset() {
        cancel()
        prepared = nil
        firedLockedPrefix = nil
    }
}
