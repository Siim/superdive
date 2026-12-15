import Foundation

/// When the open mic commits a segment itself instead of waiting for Scribe's 1.5 s silence: Scribe v3 Live's
/// `turn_probability` has stayed at `threshold` or above for `hold` on the same words, and the local voice-activity
/// gate has heard no speech for `silence`. Scribe only commits on its own at 0.9, which short imperative commands rarely
/// reach (they plateau at 0.82–0.88), so this saves about 0.4–0.6 s on a finished command. The local silence check keeps
/// it from cutting a sentence the user has already carried on (open-mic-neon.md, section 3). Pure; times come in.
public struct TurnCommitTracker: Sendable, Equatable {
    public var threshold: Double = 0.80
    public var hold: Duration = .milliseconds(350)
    public var silence: Duration = .milliseconds(450)

    private var text = ""
    private var highSince: ContinuousClock.Instant?
    private var speaking = false
    private var silentSince: ContinuousClock.Instant?
    /// The words already committed by this tracker, so the same segment is committed once.
    private var committedText: String?

    public init() {}

    /// A partial transcript. New words restart the hold; an empty partial clears it.
    public mutating func partial(_ words: String) {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != text else { return }
        text = trimmed
        highSince = nil
    }

    /// The `turn_probability` that came with the last partial.
    public mutating func turn(_ probability: Double, at now: ContinuousClock.Instant) {
        guard !text.isEmpty, probability >= threshold else {
            highSince = nil
            return
        }
        if highSince == nil { highSince = now }
    }

    /// The local gate heard speech start: any commit waiting is off until it stops again.
    public mutating func speechStarted() {
        speaking = true
        silentSince = nil
    }

    /// The local gate's last speech frame ended at `at`.
    public mutating func speechStopped(at: ContinuousClock.Instant) {
        speaking = false
        silentSince = at
    }

    /// Scribe committed the segment (on its own or because this asked): the next one starts fresh.
    public mutating func committed() {
        text = ""
        highSince = nil
        committedText = nil
    }

    /// When a commit is due, nil while it can't be (no confident partial, or the user is talking).
    public var deadline: ContinuousClock.Instant? {
        guard let silentSince, !speaking, !text.isEmpty, committedText != text else { return nil }
        // "Stop" or "wait" never gets a confident turn (it peaks near 0.6, so Scribe would take its full 1.5 s of
        // silence): it is committed on the local silence alone.
        if SpokenControl.parse(text) != nil { return silentSince + silence }
        guard let highSince else { return nil }
        return max(highSince + hold, silentSince + silence)
    }

    /// True once per segment, when the commit is due at `now`.
    public mutating func fire(at now: ContinuousClock.Instant) -> Bool {
        guard let deadline, now >= deadline else { return false }
        committedText = text
        return true
    }
}
