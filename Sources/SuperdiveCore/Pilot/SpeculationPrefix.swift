import Foundation

/// Pure matching and safety rules for acting on stable speech prefixes before a request is committed (G15).
///
/// - `relation(prefix:committed:)` compares a speculative partial transcript against a committed (or newer partial)
///   request: exact match, word-boundary prefix extension without retraction, or contradiction.
/// - `isSideEffectFree(_:)` gates which steps may run before commit: only non-risky `open_app` (launch / focus
///   window) with a non-empty app name. Nothing that clicks, types, presses keys, scrolls, drags, points, waits,
///   says, or is risky ever runs before commit.
/// - `mayOpen(_:ahead:apps:)` holds an app back while the words that name it may still turn out to mean something else.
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

    /// App-opening verbs that can start a valid 2-word side-effect-free prefix (e.g. "open Numbers", "ava Mail").
    private static let shortOpenVerbs: Set<Substring> = [
        "open", "launch", "start",
        "ava", "avada", "käivita", "käivitada",
    ]

    /// Safe click/point verbs that can start a valid 2-word pre-location prefix (e.g. "click Compose", "kliki Seaded").
    private static let shortClickVerbs: Set<Substring> = [
        "click", "tap", "kliki", "klõpsa", "puuduta",
    ]

    /// Incomplete second words that shouldn't trigger 2-word app-opening speculation ("open the", "open a", "open my").
    private static let incompleteOpenTargets: Set<Substring> = [
        "the", "a", "an", "my", "this", "that", "it", "up", "on", "at", "to",
        "see", "seda", "selle", "sellele", "rakendus", "äpp",
    ]

    /// Incomplete or deictic words that shouldn't trigger 2-word click/point speculation ("click on", "click the", "tap it").
    private static let incompleteClickTargets: Set<Substring> = [
        "the", "a", "an", "on", "at", "to", "my", "this", "that", "it",
        "here", "there", "see", "seda", "selle", "sellele", "sinna", "siia", "seal",
        "nupp", "nuppu", "nupule", "nupu",
    ]

    /// Explicit retraction words right after a compound joiner ("open Safari and actually...", "ava Mail ja tühista").
    /// Deliberately excludes `"wait"` so `"open Numbers and wait for it to load"` remains valid.
    private static let postJoinerLeadingRetractions: Set<Substring> = [
        "no", "nope", "nah", "actually", "instead", "cancel", "stop",
        "sorry", "oops", "scratch", "forget", "nevermind", "nvm", "don't", "dont",
        "ei", "oota", "tegelikult", "hoopis", "tühista", "unusta", "peata",
    ]

    private static let trailingCompoundJoinerSuffixes: [String] = [
        " and then", " and", " then", " after that", " afterwards",
        " ja siis", " ja", " ning siis", " ning",
    ]

    private static let leadingJoinerPrefixes: [String] = [
        "and then ", "and ", "then ", "after that ", "afterwards ",
        "ja siis ", "ja ", "ning siis ", "ning ",
    ]

    private static let openWrapperPrefixes: [String] = ["the app ", "the ", "rakendus ", "äpp "]
    private static let openWrapperSuffixes: [String] = [" application", " app", " rakendus", " äpp"]

    private static let clickClausePrefixes: [(prefix: String, estonian: Bool)] = [
        ("double click on ", false),
        ("double click ", false),
        ("double-click on ", false),
        ("double-click ", false),
        ("double tap ", false),
        ("right click on ", false),
        ("right click ", false),
        ("right-click on ", false),
        ("right-click ", false),
        ("click on ", false),
        ("click ", false),
        ("tap on ", false),
        ("tap ", false),
        ("point at ", false),
        ("point to ", false),
        ("kliki ", true),
        ("klõpsa ", true),
        ("puuduta ", true),
        ("osuta ", true),
    ]

    private static let estonianClickPrefixes: [String] = ["nupule ", "nuppu "]
    private static let estonianClickSuffixes: [String] = [" nupule", " nuppu", " nupu"]
    private static let bareEstonianControlNouns: Set<Substring> = ["nupp", "nuppu", "nupule", "nupu"]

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

    /// Whether `partial` is substantial enough to plan ahead: at least 3 words (as before), a 2-word app-opening
    /// prefix such as "open Numbers" / "ava Mail", or a 2-word safe click/point prefix such as "click Compose" /
    /// "tap Settings" / "kliki Seaded".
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
        // Only 2-word inputs can yield a 2-token open/click prefix (`Grammar.normalize` never inserts whitespace).
        guard wordCount == 2 else { return false }
        let normalized = Grammar.normalize(partial)
        guard !normalized.isEmpty else { return false }
        let words = tokenSlices(of: normalized)
        guard words.count == 2 else { return false }
        let verb = words[0], target = words[1]
        if shortOpenVerbs.contains(verb) {
            return !incompleteOpenTargets.contains(target) && !Grammar.isDeictic(String(target))
        }
        if shortClickVerbs.contains(verb) {
            return !incompleteClickTargets.contains(target)
                && !Grammar.isDeictic(String(target))
                && !RiskWords.isRisky(String(target))
        }
        return false
    }

    /// Returns a word-locked leading actionable clause whenever `partial` starts with an open-app clause
    /// (`<open/launch/start/switch to/ava/käivita> <X> <and/then/ja/ning/...>`) OR a safe click/point clause
    /// (`<click/tap/kliki> <X> <and/then/ja/...>`) followed by a compound joiner and no retraction words, so
    /// `SpeculationTimer` can fire immediately mid-sentence without waiting for a pause.
    public static func lockedActionablePrefix(in partial: String) -> String? {
        let originalSub = Grammar.trimWhitespaceAndNewlines(partial)
        guard !originalSub.isEmpty, Grammar.typedText(String(originalSub)) == nil else { return nil }
        let normalized = Grammar.normalize(partial)
        guard !normalized.isEmpty else { return nil }

        guard let split = firstJoinerSplit(in: normalized[...]) else { return nil }
        let head = split.head
        guard !head.isEmpty else { return nil }
        let headString = String(head)

        // Never lock a prefix when the remainder retracts or contradicts it.
        guard relation(prefix: headString, committed: normalized) != .contradiction else { return nil }
        if !split.afterJoiner.isEmpty, contradictsAfterJoiner(split.afterJoiner) {
            return nil
        }

        // 1. Word-locked open-app clause ("open Safari and ...", "switch to Mail then ...", "ava Mail ja ...").
        if Grammar.commonShortcut(headString) == nil,
           let rawTarget = Grammar.stripOpenAppPrefixSlice(head) {
            let cleaned = stripOpenWrappers(rawTarget)
            let targetWords = tokenSlices(of: String(cleaned))
            if !targetWords.isEmpty,
               targetWords.count <= 4,
               !(targetWords.count == 1 && incompleteOpenTargets.contains(targetWords[0])),
               !Grammar.isDeictic(String(cleaned)) {
                return restoreCaseForward(head, from: originalSub)
            }
        }

        // 2. Word-locked safe click/point clause ("click Compose and ...", "tap Settings then ...", "kliki Seaded ja ...").
        if extractSafeClickTarget(from: head, original: originalSub) != nil {
            return restoreCaseForward(head, from: originalSub)
        }

        return nil
    }

    /// Extracts a clean, non-risky UI target name from `"click <Target>"`, `"click on <Target>"`, `"tap <Target>"`,
    /// `"point at <Target>"`, `"kliki <Target>"`, or their compound prefixes (`"click Compose and write..."` ->
    /// `"Compose"`), so `Pilot.prepare` can pre-locate the control via Tier-0 AX/OCR and glide the arrow mid-sentence.
    public static func leadingClickTarget(in partial: String) -> String? {
        let originalSub = Grammar.trimWhitespaceAndNewlines(partial)
        guard !originalSub.isEmpty, Grammar.typedText(String(originalSub)) == nil else { return nil }
        let normalized = Grammar.normalize(partial)
        guard !normalized.isEmpty else { return nil }

        let clause: Substring
        if let split = firstJoinerSplit(in: normalized[...]) {
            guard !split.head.isEmpty else { return nil }
            let headString = String(split.head)
            guard relation(prefix: headString, committed: normalized) != .contradiction else { return nil }
            if !split.afterJoiner.isEmpty, contradictsAfterJoiner(split.afterJoiner) {
                return nil
            }
            clause = split.head
        } else {
            clause = normalized[...]
        }

        return extractSafeClickTarget(from: clause, original: originalSub)
    }

    private static func firstJoinerSplit(in text: Substring) -> (head: Substring, afterJoiner: Substring)? {
        if let cutIdx = Grammar.firstCompoundJoinerIndex(in: text) {
            let head = Grammar.trimHorizontalWhitespace(text[..<cutIdx])
            var tail = text[cutIdx...]
            if tail.hasPrefix(", ") || tail.hasPrefix("; ") {
                tail = Grammar.trimHorizontalWhitespace(tail.dropFirst(2))
            } else {
                tail = Grammar.trimHorizontalWhitespace(tail)
                for prefix in leadingJoinerPrefixes where tail.hasPrefix(prefix) {
                    tail = Grammar.trimHorizontalWhitespace(tail.dropFirst(prefix.count))
                    break
                }
            }
            return (head, tail)
        }

        for suffix in trailingCompoundJoinerSuffixes where text.hasSuffix(suffix) {
            let head = Grammar.trimHorizontalWhitespace(text.dropLast(suffix.count))
            return (head, "")
        }
        return nil
    }

    private static func contradictsAfterJoiner(_ afterJoiner: Substring) -> Bool {
        let tokens = tokenSlices(of: String(afterJoiner))
        guard let first = tokens.first else { return false }
        if postJoinerLeadingRetractions.contains(first) { return true }
        if tokens.last == "instead" || tokens.last == "hoopis" { return true }
        for token in tokens {
            if token == "tegelikult" || token == "tühista" || token == "nevermind" || token == "nvm" {
                return true
            }
        }
        // Check multi-word retraction phrases without rejecting benign `"and wait for it to load"`.
        let count = tokens.count
        guard count >= 2 else { return false }
        for i in 0..<(count - 1) {
            if tokens[i] == "wait", tokens[i + 1] == "no" { return true }
        }
        return containsRetractionPhrase(tokens[...])
    }

    private static func stripOpenWrappers(_ raw: Substring) -> Substring {
        var value = Grammar.trimHorizontalWhitespace(raw)
        for prefix in openWrapperPrefixes where value.hasPrefix(prefix) {
            value = value.dropFirst(prefix.count)
            break
        }
        for suffix in openWrapperSuffixes where value.hasSuffix(suffix) {
            value = value.dropLast(suffix.count)
            break
        }
        return Grammar.trimHorizontalWhitespace(value)
    }

    private static func extractSafeClickTarget(from clause: Substring, original: Substring) -> String? {
        for entry in clickClausePrefixes where clause.hasPrefix(entry.prefix) {
            var rest = Grammar.trimHorizontalWhitespace(clause.dropFirst(entry.prefix.count))
            if entry.estonian {
                if rest.hasSuffix(" peale") {
                    rest = Grammar.trimHorizontalWhitespace(rest.dropLast(6))
                }
                for prefix in estonianClickPrefixes where rest.hasPrefix(prefix) {
                    rest = Grammar.trimHorizontalWhitespace(rest.dropFirst(prefix.count))
                    break
                }
                for suffix in estonianClickSuffixes where rest.hasSuffix(suffix) {
                    rest = Grammar.trimHorizontalWhitespace(rest.dropLast(suffix.count))
                    break
                }
                if bareEstonianControlNouns.contains(rest) { return nil }
            } else {
                if rest.hasPrefix("on ") {
                    rest = Grammar.trimHorizontalWhitespace(rest.dropFirst(3))
                }
                for article in ["the ", "a ", "an "] where rest.hasPrefix(article) {
                    rest = Grammar.trimHorizontalWhitespace(rest.dropFirst(article.count))
                    break
                }
            }

            guard !rest.isEmpty, rest.index(after: rest.startIndex) < rest.endIndex else { return nil }
            let targetTokens = tokenSlices(of: String(rest))
            guard !targetTokens.isEmpty, targetTokens.count <= 5 else { return nil }
            if targetTokens.count == 1, incompleteClickTargets.contains(targetTokens[0]) {
                return nil
            }
            let targetLower = String(rest)
            guard !Grammar.isDeictic(targetLower), !RiskWords.isRisky(targetLower), !SpokenTime.saysWhenToClick(rest) else {
                return nil
            }
            return restoreCaseForward(rest, from: original)
        }
        return nil
    }

    private static func restoreCaseForward(_ lowered: Substring, from original: Substring) -> String {
        if let range = original.range(of: lowered, options: .caseInsensitive) {
            return String(original[range])
        }
        return String(lowered)
    }

    /// Single-pass retraction/contradiction detector over trailing tokens using O(1) first-word dispatch.
    private static func contradictsPrefix(_ remainder: ArraySlice<Substring>) -> Bool {
        guard let first = remainder.first else { return false }
        if leadingRetractions.contains(first) { return true }
        if remainder.last == "instead" { return true }
        return containsRetractionPhrase(remainder)
    }

    private static func containsRetractionPhrase(_ remainder: ArraySlice<Substring>) -> Bool {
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

    /// Whether `app` may open while `partial` is still being said: only when the partial names it, and the rest can't make
    /// those words mean something else. "Open messages" may go on "in Slack", "ava muusika" "kaust", and "open Google"
    /// "Docs". So everyday words wait for the whole sentence, except written as a name ("open Notes") or with the next thing
    /// to do after them ("open notes and write …", "ava muusika ja mängi …").
    public static func mayOpen(_ app: String, ahead partial: String, apps: [String]) -> Bool {
        let words = partial.split(whereSeparator: \.isWhitespace)
        let entries = AppMatcher.buildEntries(for: apps)
        let speaksEstonian = Grammar.speaksEstonian(words.map { trimEdgePunctuation($0.lowercased()[...]) })
        for start in words.indices {
            for count in stride(from: min(4, words.count - start), to: 0, by: -1) {
                let said = trimEdgePunctuation(words[start..<start + count].joined(separator: " ")[...])
                let name = String(said)
                let found = AppMatcher.matchNamed(name, entries: entries)
                    ?? (speaksEstonian ? AppMatcher.mentionedInEstonian(name.lowercased(), moves: false, entries: entries) : nil)
                guard found == app || AppMatcher.isShortName(name, of: app, entries: entries) else { continue }
                if AppMatcher.goesOn(after: name, than: app, entries: entries) { return false }
                let isEveryday = speaksEstonian ? AppMatcher.isEverydayEstonian(name)
                    : AppMatcher.isContentWord(name) || AppMatcher.isEverydayWord(name) && name.first?.isUppercase != true
                // "Open the notes app" can't be about anything else.
                let isCalledAnApp = start + count < words.count && ["app", "application", "äpp", "rakendus"].contains(trimEdgePunctuation(words[start + count].lowercased()[...]))
                return !isEveryday || isCalledAnApp || isFollowedByAVerb(words, from: start + count)
            }
        }
        return false
    }

    /// "Open notes | and write", "ava muusika, | mängi": the name is over, and something else is to be done.
    private static func isFollowedByAVerb(_ words: [Substring], from index: Int) -> Bool {
        var index = index
        let hasComma = index > 0 && index <= words.count && [",", ";"].contains(words[index - 1].last)
        while index < words.count, ["and", "then", "ja", "ning", "siis"].contains(words[index].lowercased()) { index += 1 }
        guard index < words.count, hasComma || ["and", "then", "ja", "ning", "siis"].contains(words[index - 1].lowercased()) else { return false }
        return LaterGrammar.verbs.contains(String(trimEdgePunctuation(words[index].lowercased()[...])))
    }
}
