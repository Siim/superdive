import Foundation

/// The speech sent to Scribe that no answer has come for yet, as the microphone's gate heard it. The words showing don't
/// tell: on a slow connection a whole sentence can be said, and lost, before its first word shows.
///
/// - A text Superdive asked for (`commitSent`) answers the speech before that commit, whatever has been said since. One
///   Scribe sent by itself answers the speech that had ended as it came: the user may have gone on already.
/// - Scribe can be sure of an end before the gate is, which waits a quarter of a second to say so. A text that comes while
///   only one stretch goes on is about that one, and what is left of it begins with the text (`isRest`).
/// - Scribe ends a turn at a long pause, and on a slow connection that text comes only after the commit for all of it. Where
///   it can't be told from the answer to that commit, both are waited for: Scribe answers every commit, so when no more
///   comes, it was the answer (`waited`).
/// - Speech stays here until it is answered, also by an empty text, or given up (`forget`).
/// Pure; times come in.
public struct SpeechInFlight: Sendable, Equatable {
    /// One stretch of speech, between two pauses.
    private struct Run: Sendable, Equatable {
        var began: ContinuousClock.Instant
        /// Nil while it goes on.
        var ended: ContinuousClock.Instant?
        /// The uncommitted words that showed as it began: those of the speech before it.
        var shown: String
        /// A text has the beginning of it.
        var isRest = false
    }

    /// A pause this much shorter than the silence Scribe ends a turn at may have ended one: the two aren't measured alike.
    private static let slack: Duration = .milliseconds(100)
    /// More than that is noise nobody waits for a text of.
    private static let keeps = 64

    private var runs: [Run] = []
    /// When Superdive sent the commits that are not answered yet.
    private var asked: [ContinuousClock.Instant] = []
    /// The last text, taken for an earlier turn's, may have been the answer to the last commit.
    private var mayBeAnswered = false

    public init() {}

    public var isEmpty: Bool { runs.isEmpty }
    /// When the oldest of it began.
    public var began: ContinuousClock.Instant? { runs.first?.began }

    /// The gate heard speech begin at `at`. `shown`: the words showing then.
    public mutating func speechStarted(at: ContinuousClock.Instant, shown: String) {
        if runs.count == Self.keeps { runs.removeFirst() }
        runs.append(Run(began: at, shown: shown))
    }

    public mutating func speechStopped(at: ContinuousClock.Instant) {
        guard let last = runs.indices.last, runs[last].ended == nil else { return }
        // It had ended as its text came, and only the gate hadn't said so: nothing is left of it.
        if runs[last].isRest, at <= runs[last].began { return runs.removeSubrange(last...) }
        runs[last].ended = at
    }

    public mutating func commitSent(at now: ContinuousClock.Instant) { asked.append(now) }

    /// Scribe sent `text` at `now`, which is empty when it heard no words. `silence`: how long a pause it ends a turn at by
    /// itself. `patience`: how long a text is waited for.
    public mutating func answered(with text: String, silence: Duration, patience: Duration, at now: ContinuousClock.Instant) {
        mayBeAnswered = false
        // The turn it ended by itself at an earlier pause, on its way ever since: it has only the words from before that
        // pause, and the commit asked for after it is still to be answered.
        let resumed = runs.indices.dropFirst().last { index in
            guard let turnEnd = runs[index - 1].ended.map({ $0 + silence }), !Self.words(text).isEmpty else { return false }
            return runs[index].began >= turnEnd - Self.slack && now <= turnEnd + patience && Self.adds(nothing: text, to: runs[index].shown)
        }
        if let resumed, let turnEnd = runs[resumed - 1].ended.map({ $0 + silence }) {
            runs.removeFirst(resumed)
            // So is one sent in that pause, unless Scribe had ended the turn before it: that one gets an answer of its own.
            asked.removeAll { $0 < turnEnd }
            mayBeAnswered = !asked.isEmpty
            return
        }
        guard asked.isEmpty else {
            let before = asked.removeFirst()
            return runs.removeAll { $0.began < before }
        }
        let hadEnded = runs.contains { $0.ended != nil }
        runs.removeAll { $0.ended != nil }
        guard !hadEnded, !runs.isEmpty, !Self.words(text).isEmpty else { return }
        runs[0] = Run(began: now, shown: "", isRest: true)
    }

    /// Scribe refused the last commit as the microphone closed: less than 0.3 s of sound came since its last text, so what
    /// that text cut into has no more words. Speech that began after it may, and that text wasn't the answer to the commit.
    public mutating func refused() {
        runs.removeAll(where: \.isRest)
        mayBeAnswered = false
    }

    /// Nothing more came, on a connection that is still there.
    public mutating func waited() {
        if mayBeAnswered { forget() }
    }

    /// The connection it was sent on is gone, but the speech goes to the next one: no commit is waited for.
    public mutating func startsOver() {
        asked = []
        mayBeAnswered = false
    }

    /// It is lost, or dropped: nothing more will come of it.
    public mutating func forget() { self = SpeechInFlight() }

    /// `text` has no more in it than showed already. Not word for word: the final text spells some otherwise ("draft" and
    /// "drafts", "half past five" and "5:30", "10 am" and "10 a.m.").
    private static func adds(nothing text: String, to shown: String) -> Bool {
        let now = words(text), before = words(shown)
        return now.count <= before.count || now.joined().count <= before.joined().count
    }

    private static func words(_ text: String) -> [Substring] {
        text.split { !$0.isLetter && !$0.isNumber }
    }
}
