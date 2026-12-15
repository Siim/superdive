import Foundation

/// Drops what the microphone heard from the computer's own speakers: a mic segment that repeats the computer-audio
/// transcript of the last few seconds. Scored on word overlap, so a user talking over a video ("pause this video",
/// "summarise what she just said") still gets through. 20/20 on the measured bleed and barge-in set, under 0.1 ms
/// a check (open-mic-neon.md, section 4).
public enum EchoFilter {
    /// How far back the computer-audio transcript is compared.
    public static let window: Duration = .seconds(8)
    /// A mic segment scoring at least this is the computer's own audio.
    public static let threshold = 0.65

    /// 0 (nothing in common) to 1 (every word and word pair of `mic` was in `heard`): 0.45 × unigram containment +
    /// 0.55 × bigram containment. A segment of one or two words scores 1 only as an exact run of words in `heard`.
    public static func score(_ mic: String, against heard: [String]) -> Double {
        let words = normalized(mic)
        guard !words.isEmpty else { return 0 }
        let pool = heard.map(normalized).filter { !$0.isEmpty }
        guard !pool.isEmpty else { return 0 }
        if words.count <= 2 {
            return pool.contains { contains($0, run: words) } ? 1 : 0
        }
        let heardWords = Set(pool.flatMap { $0 })
        let heardPairs = Set(pool.flatMap(pairs))
        let unigram = Double(words.filter(heardWords.contains).count) / Double(words.count)
        let micPairs = pairs(words)
        let bigram = Double(micPairs.filter(heardPairs.contains).count) / Double(max(micPairs.count, 1))
        return 0.45 * unigram + 0.55 * bigram
    }

    public static func isEcho(_ mic: String, against heard: [String]) -> Bool {
        score(mic, against: heard) >= threshold
    }

    /// Lowercased words without punctuation.
    static func normalized(_ text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    private static func pairs(_ words: [String]) -> [String] {
        guard words.count > 1 else { return [] }
        return (1..<words.count).map { words[$0 - 1] + " " + words[$0] }
    }

    private static func contains(_ haystack: [String], run needle: [String]) -> Bool {
        guard needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { Array(haystack[$0..<$0 + needle.count]) == needle }
    }
}

extension TranscriptLog {
    /// The computer-audio segments committed within `window` before `now`, then the one still being spoken, oldest
    /// first. What the echo filter compares a mic segment against.
    public func recent(within window: Duration, now: ContinuousClock.Instant) -> [String] {
        entries.filter { now - $0.at <= window }.map(\.text) + (partial.map { [$0] } ?? [])
    }
}
