import Foundation

/// Pure matching and safety rules for acting on stable speech prefixes before a request is committed (G15).
///
/// - `relation(prefix:committed:)` compares a speculative partial transcript against a committed (or newer partial)
///   request: exact match, word-boundary prefix extension without retraction, or contradiction.
/// - `isSideEffectFree(_:)` gates which steps may run before commit: only non-risky `open_app` (launch / focus
///   window) with a non-empty app name. Nothing that clicks, types, presses keys, scrolls, drags, points, waits,
///   says, or is risky ever runs before commit.
/// - `leadingSafeSteps(in:)` extracts only the contiguous leading prefix of safe steps, stopping at the first
///   ineligible step so nothing ever skips ahead.
/// - `isEligiblePartial(_:)` decides whether a stable partial is worth planning ahead: 3+ words (as before) or a
///   2-word app-opening prefix such as "open Numbers".
public enum SpeculationPrefix: Sendable {
    /// Minimum word count for general speculative planning (non-open-app partials).
    public static let minimumWords = 3

    /// How a committed (or newer partial) transcript relates to an earlier stable speech prefix.
    public enum Relation: Sendable, Equatable {
        /// Both normalize to the same word sequence (ignoring case, filler words, extra whitespace, and punctuation).
        case exact
        /// The committed text extends the prefix at a word boundary without contradicting or retracting it.
        /// `remainder` holds the normalized trailing words after the prefix.
        case prefix(remainder: String)
        /// The committed text diverges from, shortens, or contradicts/retracts the prefix.
        case contradiction
    }

    /// Leading punctuation trimmed off each token while preserving internal characters (`don't`, `apple.com`, `cmd+a`).
    private static let edgePunctuation = CharacterSet(charactersIn: ".,!?;:…—–-\"'()[]«»“”‘’")

    /// App-opening verbs that can start a valid 2-word side-effect-free prefix (e.g. "open Numbers", "launch Safari").
    private static let shortOpenVerbs: Set<String> = ["open", "launch", "start"]

    /// Incomplete second words that shouldn't trigger 2-word app-opening speculation ("open the", "open a", "open my").
    private static let incompleteOpenTargets: Set<String> = ["the", "a", "an", "my", "this", "that", "it", "up"]

    /// Leading words right after the prefix that retract, cancel, or switch away from what was said so far
    /// (e.g. "open Numbers, actually open Notes", "open Numbers wait no", "open Numbers cancel").
    private static let leadingRetractions: Set<String> = [
        "no", "nope", "nah", "wait", "actually", "instead", "cancel", "stop",
        "sorry", "oops", "scratch", "forget", "nevermind", "nvm", "don't", "dont",
    ]

    /// Multi-word retraction or intent-switching phrases anywhere in the remainder.
    private static let retractionPhrases: [[String]] = [
        ["never", "mind"],
        ["forget", "it"],
        ["forget", "that"],
        ["scratch", "that"],
        ["no", "wait"],
        ["oh", "wait"],
        ["oh", "no"],
        ["actually", "no"],
        ["cancel", "that"],
        ["i", "meant"],
        ["not", "that"],
        ["instead", "of"],
        ["rather", "than"],
        ["don't", "do", "that"],
        ["do", "not", "do", "that"],
        ["change", "of", "plan"],
    ]

    /// Normalized word tokens of `text`, applying `Grammar.normalize` and trimming edge punctuation per word.
    public static func tokens(of text: String) -> [String] {
        Grammar.normalize(text)
            .split(whereSeparator: \.isWhitespace)
            .compactMap { slice -> String? in
                let cleaned = String(slice).trimmingCharacters(in: edgePunctuation)
                return cleaned.isEmpty ? nil : cleaned
            }
    }

    /// Compares a stable speech `prefix` against a `committed` (or newer partial) transcript.
    public static func relation(prefix: String, committed: String) -> Relation {
        let prefixTokens = tokens(of: prefix)
        let committedTokens = tokens(of: committed)
        guard !prefixTokens.isEmpty, committedTokens.count >= prefixTokens.count else {
            return .contradiction
        }
        guard committedTokens.starts(with: prefixTokens) else {
            return .contradiction
        }
        if committedTokens.count == prefixTokens.count {
            return .exact
        }
        let remainder = Array(committedTokens.dropFirst(prefixTokens.count))
        if contradictsPrefix(remainder) {
            return .contradiction
        }
        return .prefix(remainder: remainder.joined(separator: " "))
    }

    /// Whether `step` is side-effect-free and allowed to run from a stable speech prefix before commit.
    ///
    /// Only non-risky `open_app` (launching or focusing an app window) with a non-empty app name qualifies.
    /// Clicking, typing, pressing keys, scrolling, dragging, pointing, waiting, saying, or any risky step never
    /// runs before commit.
    public static func isSideEffectFree(_ step: Step) -> Bool {
        guard !step.risky, step.kind == .openApp else { return false }
        guard let app = step.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else { return false }
        return true
    }

    /// The contiguous leading steps of `steps` eligible to run before commit.
    /// Stops at the first ineligible step so nothing ever skips ahead past a click, type, key, scroll, drag, or
    /// risky step.
    public static func leadingSafeSteps(in steps: [Step]) -> [Step] {
        Array(steps.prefix(while: isSideEffectFree))
    }

    /// Whether `partial` is substantial enough to plan ahead: at least 3 words (as before), or a 2-word app-opening
    /// prefix such as "open Numbers" or "launch Safari" whose leading `open_app` can run side-effect-free while the
    /// user finishes speaking.
    public static func isEligiblePartial(_ partial: String) -> Bool {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.split(whereSeparator: \.isWhitespace).count >= minimumWords { return true }
        let words = tokens(of: trimmed)
        guard words.count == 2, let verb = words.first, shortOpenVerbs.contains(verb) else {
            return false
        }
        return !incompleteOpenTargets.contains(words[1])
    }

    private static func contradictsPrefix(_ remainder: [String]) -> Bool {
        guard let first = remainder.first else { return false }
        if leadingRetractions.contains(first) { return true }
        if remainder.last == "instead" { return true }
        for phrase in retractionPhrases where containsPhrase(phrase, in: remainder) {
            return true
        }
        return false
    }

    private static func containsPhrase(_ phrase: [String], in words: [String]) -> Bool {
        guard !phrase.isEmpty, words.count >= phrase.count else { return false }
        for start in 0...(words.count - phrase.count) {
            if words[start..<(start + phrase.count)].elementsEqual(phrase) { return true }
        }
        return false
    }
}
