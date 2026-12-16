import Foundation
import Synchronization

/// Drops what the microphone heard from the computer's own speakers: a mic segment that repeats the computer-audio
/// transcript of the last few seconds. Scored on word overlap, so a user talking over a video ("pause this video",
/// "summarise what she just said") still gets through. 20/20 on the measured bleed and barge-in set, under 0.1 ms
/// a check (open-mic-neon.md, section 4).
public enum EchoFilter {
    /// How far back the computer-audio transcript is compared.
    public static let window: Duration = .seconds(8)
    /// A mic segment scoring at least this is the computer's own audio.
    public static let threshold = 0.65

    private struct Bigram: Hashable, Sendable {
        let first: String
        let second: String
    }

    /// Bounded FIFO ring cache of normalized historical speaker utterances so repeated checks across the 8 s window
    /// never re-lowercase or re-tokenize unchanged segments.
    private struct TokenCache: Sendable {
        static let maxEntries = 64
        static let maxCachedUTF8Bytes = 2048

        var entries: [String: [String]] = [:]
        var ring: [String] = []
        var cursor = 0

        mutating func insert(_ key: String, tokens: [String]) {
            guard entries[key] == nil else { return }
            if ring.count < Self.maxEntries {
                ring.append(key)
            } else {
                let evicted = ring[cursor]
                entries.removeValue(forKey: evicted)
                ring[cursor] = key
                cursor += 1
                if cursor == Self.maxEntries { cursor = 0 }
            }
            entries[key] = tokens
        }
    }

    private static let tokenCache = Mutex(TokenCache())

    /// 0 (nothing in common) to 1 (every word and word pair of `mic` was in `heard`): 0.45 × unigram containment +
    /// 0.55 × bigram containment. A segment of one or two words scores 1 only as an exact run of words in `heard`.
    public static func score(_ mic: String, against heard: [String]) -> Double {
        let words = normalized(mic)
        guard !words.isEmpty, !heard.isEmpty else { return 0 }
        let pool = cachedTokens(for: heard)

        let wordCount = words.count
        if wordCount == 1 {
            let target = words[0]
            for seg in pool where seg.contains(target) {
                return 1
            }
            return 0
        }
        if wordCount == 2 {
            let w0 = words[0]
            let w1 = words[1]
            for seg in pool {
                let count = seg.count
                guard count >= 2 else { continue }
                let limit = count - 1
                var i = 0
                while i < limit {
                    if seg[i] == w0 && seg[i &+ 1] == w1 {
                        return 1
                    }
                    i &+= 1
                }
            }
            return 0
        }

        let pairCount = wordCount - 1
        // Stack-only bitmask matching for typical utterances (3...16 words): zero Set/Dictionary/bigram allocations.
        if wordCount <= 16 {
            let fullWordMask: UInt64 = (1 &<< wordCount) &- 1
            let fullPairMask: UInt64 = (1 &<< pairCount) &- 1
            var wordHits: UInt64 = 0
            var pairHits: UInt64 = 0

            for seg in pool {
                guard !seg.isEmpty else { continue }
                var prev = ""
                var hasPrev = false
                for token in seg {
                    var remWords = fullWordMask & ~wordHits
                    while remWords != 0 {
                        let bit = remWords.trailingZeroBitCount
                        if words[bit] == token {
                            wordHits |= (1 &<< bit)
                        }
                        remWords &= remWords &- 1
                    }
                    if hasPrev {
                        var remPairs = fullPairMask & ~pairHits
                        while remPairs != 0 {
                            let bit = remPairs.trailingZeroBitCount
                            if words[bit] == prev && words[bit &+ 1] == token {
                                pairHits |= (1 &<< bit)
                            }
                            remPairs &= remPairs &- 1
                        }
                    }
                    if wordHits == fullWordMask && pairHits == fullPairMask {
                        return 1
                    }
                    prev = token
                    hasPrev = true
                }
            }
            guard wordHits != 0 || pairHits != 0 else { return 0 }
            let unigram = Double(wordHits.nonzeroBitCount) / Double(wordCount)
            let bigram = Double(pairHits.nonzeroBitCount) / Double(pairCount)
            return 0.45 * unigram + 0.55 * bigram
        }

        // Longer utterances (> 16 words): index only the mic's words and bigrams (no string concatenation) and stream
        // heard tokens with early exit once every mic word and bigram is matched.
        var unmatchedWords: [String: Int] = Dictionary(minimumCapacity: wordCount)
        var unmatchedPairs: [Bigram: Int] = Dictionary(minimumCapacity: pairCount)
        for i in 0..<wordCount {
            unmatchedWords[words[i], default: 0] += 1
            if i > 0 {
                unmatchedPairs[Bigram(first: words[i - 1], second: words[i]), default: 0] += 1
            }
        }
        var matchedWords = 0
        var matchedPairs = 0
        for seg in pool {
            guard !seg.isEmpty else { continue }
            var prev = ""
            var hasPrev = false
            for token in seg {
                if !unmatchedWords.isEmpty, let hits = unmatchedWords.removeValue(forKey: token) {
                    matchedWords += hits
                }
                if hasPrev, !unmatchedPairs.isEmpty,
                   let hits = unmatchedPairs.removeValue(forKey: Bigram(first: prev, second: token)) {
                    matchedPairs += hits
                }
                if unmatchedWords.isEmpty && unmatchedPairs.isEmpty {
                    return 1
                }
                prev = token
                hasPrev = true
            }
        }
        guard matchedWords > 0 || matchedPairs > 0 else { return 0 }
        let unigram = Double(matchedWords) / Double(wordCount)
        let bigram = Double(matchedPairs) / Double(pairCount)
        return 0.45 * unigram + 0.55 * bigram
    }

    public static func isEcho(_ mic: String, against heard: [String]) -> Bool {
        score(mic, against: heard) >= threshold
    }

    private static func cachedTokens(for heard: [String]) -> [[String]] {
        var pool = [[String]](repeating: [], count: heard.count)
        var misses: [(index: Int, text: String)] = []
        tokenCache.withLock { cache in
            for i in 0..<heard.count {
                let text = heard[i]
                if text.isEmpty { continue }
                if let cached = cache.entries[text] {
                    pool[i] = cached
                } else {
                    misses.append((i, text))
                }
            }
        }
        if !misses.isEmpty {
            var toCache: [(String, [String])] = []
            toCache.reserveCapacity(misses.count)
            for (index, text) in misses {
                let tokens = normalized(text)
                pool[index] = tokens
                if text.utf8.count <= TokenCache.maxCachedUTF8Bytes {
                    toCache.append((text, tokens))
                }
            }
            if !toCache.isEmpty {
                tokenCache.withLock { cache in
                    for (text, tokens) in toCache {
                        cache.insert(text, tokens: tokens)
                    }
                }
            }
        }
        return pool
    }

    /// Lowercased words without punctuation.
    static func normalized(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var fastResult: [String]?
        let isContiguous = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else {
                fastResult = []
                return true
            }
            let count = buf.count
            var result: [String] = []
            var i = 0
            while i < count {
                let b = base[i]
                if b >= 0x80 { return false }
                if isASCIIWordByte(b) {
                    let start = i
                    var hasUpper = (b >= 0x41 && b <= 0x5A)
                    i &+= 1
                    while i < count {
                        let c = base[i]
                        if c >= 0x80 { return false }
                        if !isASCIIWordByte(c) { break }
                        if c >= 0x41 && c <= 0x5A { hasUpper = true }
                        i &+= 1
                    }
                    var wStart = start
                    var wEnd = i
                    while wStart < wEnd && base[wStart] == 0x27 { wStart &+= 1 }
                    while wEnd > wStart && base[wEnd &- 1] == 0x27 { wEnd &-= 1 }
                    if wStart < wEnd {
                        let len = wEnd &- wStart
                        let word = String(unsafeUninitializedCapacity: len) { dst in
                            let dstBase = dst.baseAddress!
                            if !hasUpper {
                                UnsafeMutableRawPointer(dstBase).copyMemory(
                                    from: UnsafeRawPointer(base.advanced(by: wStart)),
                                    byteCount: len
                                )
                            } else {
                                var k = 0
                                while k < len {
                                    let ch = base[wStart &+ k]
                                    dstBase[k] = (ch >= 0x41 && ch <= 0x5A) ? (ch | 0x20) : ch
                                    k &+= 1
                                }
                            }
                            return len
                        }
                        result.append(word)
                    }
                } else {
                    i &+= 1
                }
            }
            fastResult = result
            return true
        }
        if isContiguous == true, let fastResult {
            return fastResult
        }
        return normalizedUnicode(text)
    }

    @inline(__always)
    private static func isASCIIWordByte(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A)
            || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x27
    }

    private static func normalizedUnicode(_ text: String) -> [String] {
        let lower = text.lowercased()
        var result: [String] = []
        var i = lower.startIndex
        let end = lower.endIndex
        while i < end {
            let ch = lower[i]
            if ch.isLetter || ch.isNumber || ch == "'" {
                let start = i
                lower.formIndex(after: &i)
                while i < end {
                    let c = lower[i]
                    if !c.isLetter && !c.isNumber && c != "'" { break }
                    lower.formIndex(after: &i)
                }
                var wStart = start
                var wEnd = i
                while wStart < wEnd && lower[wStart] == "'" {
                    lower.formIndex(after: &wStart)
                }
                while wEnd > wStart {
                    let prev = lower.index(before: wEnd)
                    if lower[prev] == "'" {
                        wEnd = prev
                    } else {
                        break
                    }
                }
                if wStart < wEnd {
                    result.append(String(lower[wStart..<wEnd]))
                }
            } else {
                lower.formIndex(after: &i)
            }
        }
        return result
    }
}

extension TranscriptLog {
    /// The computer-audio segments committed within `window` before `now`, then the one still being spoken, oldest
    /// first. What the echo filter compares a mic segment against.
    public func recent(within window: Duration, now: ContinuousClock.Instant) -> [String] {
        // Entries are appended chronologically; scan from the newest so old entries outside the 8 s window are skipped.
        var start = entries.count
        while start > 0 && now - entries[start - 1].at <= window {
            start -= 1
        }
        let recentCount = entries.count - start
        let total = recentCount + (partial != nil ? 1 : 0)
        guard total > 0 else { return [] }
        var result: [String] = []
        result.reserveCapacity(total)
        for index in start..<entries.count {
            result.append(entries[index].text)
        }
        if let partial {
            result.append(partial)
        }
        return result
    }
}
