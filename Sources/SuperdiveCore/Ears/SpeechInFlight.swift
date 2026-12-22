import Foundation

/// The speech sent to Scribe that no answer has come for yet, as the microphone's gate heard it. The words showing don't
/// tell: on a slow connection a whole sentence can be said, and lost, before its first word shows.
///
/// - A text Superdive asked for (`commitSent`) answers the speech before that commit, whatever has been said since. One
///   Scribe sent by itself answers the speech that had ended as it came: the user may have gone on already.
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
    }

    /// A pause this much longer than the silence Scribe ends a turn at has ended one, however the two are measured.
    private static let margin: Duration = .milliseconds(200)
    /// More than that is noise nobody waits for a text of.
    private static let keeps = 64

    private var runs: [Run] = []
    /// When Superdive sent the commits that are not answered yet.
    private var asked: [ContinuousClock.Instant] = []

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
        runs[last].ended = at
    }

    public mutating func commitSent(at now: ContinuousClock.Instant) { asked.append(now) }

    /// Scribe sent `text`, which is empty when it heard no words. `silence`: how long a pause it ends a turn at by itself.
    public mutating func answered(with text: String, silence: Duration) {
        // The turn it ended by itself at an earlier pause, on its way ever since: it has only the words from before that
        // pause, and the commit asked for after it is still to be answered.
        let words = Self.words(text)
        let resumed = runs.indices.dropFirst().last { index in
            guard let ended = runs[index - 1].ended, !words.isEmpty else { return false }
            return ended.duration(to: runs[index].began) >= silence + Self.margin && Self.words(runs[index].shown) == words
        }
        if let resumed { return runs.removeFirst(resumed) }
        guard !asked.isEmpty else { return runs.removeAll { $0.ended != nil } }
        let before = asked.removeFirst()
        runs.removeAll { $0.began < before }
    }

    /// The connection it was sent on is gone, but the speech goes to the next one: no commit is waited for.
    public mutating func startsOver() { asked = [] }

    /// It is lost, or dropped: nothing more will come of it.
    public mutating func forget() { self = SpeechInFlight() }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
