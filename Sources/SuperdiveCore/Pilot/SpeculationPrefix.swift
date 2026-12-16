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

    /// App-opening verbs that can start a valid 2-word side-effect-free prefix (e.g. "open Numbers", "launch Safari").
    private static let shortOpenVerbs: Set<Substring> = ["open", "launch", "start"]

    /// Incomplete second words that shouldn't trigger 2-word app-opening speculation ("open the", "open a", "open my").
    private static let incompleteOpenTargets: Set<Substring> = ["the", "a", "an", "my", "this", "that", "it", "up"]

    /// Leading words right after the prefix that retract, cancel, or switch away from what was said so far
    /// (e.g. "open Numbers, actually open Notes", "open Numbers wait no", "open Numbers cancel").
    private static let leadingRetractions: Set<Substring> = [
        "no", "nope", "nah", "wait", "actually", "instead", "cancel", "stop",
        "sorry", "oops", "scratch", "forget", "nevermind", "nvm", "don't", "dont",
    ]

    /// Leading/trailing punctuation trimmed off each token while preserving internal characters (`don't`, `apple.com`, `cmd+a`).
    /// Matches `".,!?;:…—–-\"'()[]«»“”‘’"` directly on Unicode scalar values without Foundation `CharacterSet` bridging.
    @inline(__always)
    private static func isEdgePunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0021, // !
             0x0022, // "
             0x0027, // '
             0x0028, // (
             0x0029, // )
             0x002C, // ,
             0x002D, // -
             0x002E, // .
             0x003A, // :
             0x003B, // ;
             0x003F, // ?
             0x005B, // [
             0x005D, // ]
             0x00AB, // «
             0x00BB, // »
             0x2013, // –
             0x2014, // —
             0x2018, // ‘
             0x2019, // ’
             0x201C, // “
             0x201D, // ”
             0x2026: // …
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func trimEdgePunctuation(_ slice: Substring) -> Substring {
        let scalars = slice.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end && isEdgePunctuation(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            if isEdgePunctuation(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        return slice[start..<end]
    }

    /// Single-pass slice tokenizer over an already-normalized string (zero per-token `String` allocations).
    private static func tokenSlices(of normalized: String) -> [Substring] {
        var result: [Substring] = []
        result.reserveCapacity(8)
        var idx = normalized.startIndex
        let end = normalized.endIndex
        while idx < end {
            while idx < end && normalized[idx].isWhitespace {
                idx = normalized.index(after: idx)
            }
            let start = idx
            while idx < end && !normalized[idx].isWhitespace {
                idx = normalized.index(after: idx)
            }
            if start < idx {
                let cleaned = trimEdgePunctuation(normalized[start..<idx])
                if !cleaned.isEmpty {
                    result.append(cleaned)
                }
            }
        }
        return result
    }

    /// Normalized word tokens of `text`, applying `Grammar.normalize` and trimming edge punctuation per word.
    public static func tokens(of text: String) -> [String] {
        let normalized = Grammar.normalize(text)
        guard !normalized.isEmpty else { return [] }
        return tokenSlices(of: normalized).map(String.init)
    }

    /// Compares a stable speech `prefix` against a `committed` (or newer partial) transcript.
    public static func relation(prefix: String, committed: String) -> Relation {
        let normalizedPrefix = Grammar.normalize(prefix)
        guard !normalizedPrefix.isEmpty else { return .contradiction }
        let normalizedCommitted = Grammar.normalize(committed)
        guard !normalizedCommitted.isEmpty else { return .contradiction }

        // Fast path: identical normalized strings with at least one non-punctuation token avoid token array allocation.
        if normalizedPrefix == normalizedCommitted {
            let hasToken = normalizedPrefix.contains { ch in
                !ch.isWhitespace && !ch.unicodeScalars.allSatisfy(isEdgePunctuation)
            }
            return hasToken ? .exact : .contradiction
        }

        let prefixTokens = tokenSlices(of: normalizedPrefix)
        let committedTokens = tokenSlices(of: normalizedCommitted)
        guard !prefixTokens.isEmpty, committedTokens.count >= prefixTokens.count else {
            return .contradiction
        }
        for i in 0..<prefixTokens.count {
            if committedTokens[i] != prefixTokens[i] {
                return .contradiction
            }
        }
        if committedTokens.count == prefixTokens.count {
            return .exact
        }
        let remainder = committedTokens[prefixTokens.count...]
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
        guard !step.risky, step.kind == .openApp,
              let app = step.app,
              app.contains(where: { !$0.isWhitespace }) else { return false }
        return true
    }

    /// The contiguous leading steps of `steps` eligible to run before commit.
    /// Stops at the first ineligible step so nothing ever skips ahead past a click, type, key, scroll, drag, or
    /// risky step.
    public static func leadingSafeSteps(in steps: [Step]) -> [Step] {
        guard let first = steps.first, isSideEffectFree(first) else { return [] }
        return Array(steps.prefix(while: isSideEffectFree))
    }

    /// Whether `partial` is substantial enough to plan ahead: at least 3 words (as before), or a 2-word app-opening
    /// prefix such as "open Numbers" or "launch Safari" whose leading `open_app` can run side-effect-free while the
    /// user finishes speaking.
    public static func isEligiblePartial(_ partial: String) -> Bool {
        var wordCount = 0
        var inWord = false
        for ch in partial {
            if ch.isWhitespace {
                inWord = false
            } else if !inWord {
                inWord = true
                wordCount += 1
                if wordCount >= minimumWords { return true }
            }
        }
        // Only 2-word inputs can yield a 2-token `open <App>` prefix (`Grammar.normalize` never inserts whitespace).
        guard wordCount == 2 else { return false }
        let normalized = Grammar.normalize(partial)
        guard !normalized.isEmpty else { return false }
        let words = tokenSlices(of: normalized)
        guard words.count == 2, shortOpenVerbs.contains(words[0]) else {
            return false
        }
        return !incompleteOpenTargets.contains(words[1])
    }

    /// Single-pass retraction/contradiction detector over trailing tokens using O(1) first-word dispatch.
    private static func contradictsPrefix(_ remainder: ArraySlice<Substring>) -> Bool {
        guard let first = remainder.first else { return false }
        if leadingRetractions.contains(first) { return true }
        if remainder.last == "instead" { return true }

        let count = remainder.count
        guard count >= 2 else { return false }
        let base = remainder.startIndex
        let limit = count - 1
        for offset in 0..<limit {
            let i = base + offset
            switch remainder[i] {
            case "never":
                if remainder[i + 1] == "mind" { return true }
            case "forget":
                let next = remainder[i + 1]
                if next == "it" || next == "that" { return true }
            case "scratch":
                if remainder[i + 1] == "that" { return true }
            case "no":
                if remainder[i + 1] == "wait" { return true }
            case "oh":
                let next = remainder[i + 1]
                if next == "wait" || next == "no" { return true }
            case "actually":
                if remainder[i + 1] == "no" { return true }
            case "cancel":
                if remainder[i + 1] == "that" { return true }
            case "i":
                if remainder[i + 1] == "meant" { return true }
            case "not":
                if remainder[i + 1] == "that" { return true }
            case "instead":
                if remainder[i + 1] == "of" { return true }
            case "rather":
                if remainder[i + 1] == "than" { return true }
            case "don't":
                if offset + 2 < count && remainder[i + 1] == "do" && remainder[i + 2] == "that" { return true }
            case "do":
                if offset + 3 < count && remainder[i + 1] == "not" && remainder[i + 2] == "do" && remainder[i + 3] == "that" {
                    return true
                }
            case "change":
                if offset + 2 < count && remainder[i + 1] == "of" && remainder[i + 2] == "plan" { return true }
            default:
                break
            }
        }
        return false
    }
}
