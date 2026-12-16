import Darwin
import Foundation

/// Picks the installed app a spoken or typed name means.
///
/// Tiers, first hit wins: an exact match, then a prefix match ("note" → "Notes"), then a token match where every
/// query word starts a word of the name ("chrome" → "Google Chrome"). Case, diacritics, punctuation, a trailing
/// ".app" and extra spaces are ignored. Within a tier, several hits are resolved to the one with the fewest words
/// ("chrome" → "Google Chrome" over "Google Chrome Canary"). A remaining tie is ambiguous and returns nil.
public func fuzzyMatchApp(_ query: String, in names: [String]) -> String? {
    guard !names.isEmpty else { return nil }

    var wantedBytes = ContiguousArray<UInt8>()
    wantedBytes.reserveCapacity(query.utf8.count)
    var wantedTokens = ContiguousArray<Range<Int>>()
    wantedTokens.reserveCapacity(4)
    let wantedIsASCII = normalizeAppNameInto(query, bytes: &wantedBytes, tokens: &wantedTokens)
    guard !wantedBytes.isEmpty else { return nil }

    let queryUTF8Count = query.utf8.count
    let frozenWantedBytes = wantedBytes
    let frozenWantedTokens = wantedTokens

    return frozenWantedBytes.withUnsafeBufferPointer { wantedBuf in
        frozenWantedTokens.withUnsafeBufferPointer { wantedTokBuf in
            var cachedWantedString: String?
            func wantedString() -> String {
                if let cached = cachedWantedString { return cached }
                let str = String(decoding: wantedBuf, as: UTF8.self)
                cachedWantedString = str
                return str
            }

            var cachedWantedTokenStrings: [String]?
            func wantedTokenStrings() -> [String] {
                if let cached = cachedWantedTokenStrings { return cached }
                let list = frozenWantedTokens.map { range in
                    String(decoding: wantedBuf[range], as: UTF8.self)
                }
                cachedWantedTokenStrings = list
                return list
            }

            let stackByteCap = 256
            let stackTokenCap = 32

            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: stackByteCap) { stackBytes in
                withUnsafeTemporaryAllocation(of: Range<Int>.self, capacity: stackTokenCap) { stackTokens in
                    guard let stackByteBase = stackBytes.baseAddress,
                          let stackTokenBase = stackTokens.baseAddress else { return nil }

                    // Fallback reusable scratch buffers for non-ASCII or unusually long (>256 byte) names.
                    var fallbackBytes = ContiguousArray<UInt8>()
                    var fallbackTokens = ContiguousArray<Range<Int>>()

                    var tier2MinTokens = Int.max
                    var tier2BestOriginal: String?
                    var tier2BestBytes = ContiguousArray<UInt8>()
                    var tier2BestIsASCII = true
                    var tier2Ambiguous = false

                    var tier3MinTokens = Int.max
                    var tier3BestOriginal: String?
                    var tier3BestBytes = ContiguousArray<UInt8>()
                    var tier3BestIsASCII = true
                    var tier3Ambiguous = false

                    @inline(__always)
                    func evaluateASCII(
                        name: String,
                        cBuf: UnsafeBufferPointer<UInt8>,
                        cTokBuf: UnsafeBufferPointer<Range<Int>>
                    ) -> String? {
                        if cBuf.count == wantedBuf.count && bufferEquals(cBuf, wantedBuf) {
                            return name
                        }

                        let tokenCount = cTokBuf.count
                        if tokenCount < tier2MinTokens || (tokenCount == tier2MinTokens && !tier2Ambiguous) {
                            if cBuf.count > wantedBuf.count && bufferHasPrefix(cBuf, wantedBuf) {
                                if tokenCount < tier2MinTokens {
                                    tier2MinTokens = tokenCount
                                    tier2BestOriginal = name
                                    tier2BestBytes.removeAll(keepingCapacity: true)
                                    tier2BestBytes.append(contentsOf: cBuf)
                                    tier2BestIsASCII = true
                                    tier2Ambiguous = false
                                } else if !normalizedBufferEquals(
                                    cBuf, isASCII: true,
                                    tier2BestBytes, isASCII: tier2BestIsASCII
                                ) {
                                    tier2Ambiguous = true
                                }
                                return nil
                            }
                        }

                        if tier2MinTokens == Int.max,
                           tokenCount < tier3MinTokens || (tokenCount == tier3MinTokens && !tier3Ambiguous),
                           asciiBufferTokensMatch(
                               candidateBuffer: cBuf,
                               candidateTokens: cTokBuf,
                               wantedBuffer: wantedBuf,
                               wantedTokens: wantedTokBuf
                           )
                        {
                            if tokenCount < tier3MinTokens {
                                tier3MinTokens = tokenCount
                                tier3BestOriginal = name
                                tier3BestBytes.removeAll(keepingCapacity: true)
                                tier3BestBytes.append(contentsOf: cBuf)
                                tier3BestIsASCII = true
                                tier3Ambiguous = false
                            } else if !normalizedBufferEquals(
                                cBuf, isASCII: true,
                                tier3BestBytes, isASCII: tier3BestIsASCII
                            ) {
                                tier3Ambiguous = true
                            }
                        }
                        return nil
                    }

                    for name in names {
                        // Identical raw string guarantees a Tier 1 exact match (query is already proven non-empty).
                        if name.utf8.count == queryUTF8Count && name == query {
                            return name
                        }

                        // Fast stack-allocated ASCII normalization path (zero heap allocs, zero CoW checks).
                        if wantedIsASCII {
                            var copy = name
                            let stackResult = copy.withUTF8 { rawBuf in
                                normalizeASCIIIntoStack(
                                    rawBuf,
                                    outBytes: stackByteBase,
                                    maxBytes: stackByteCap,
                                    outTokens: stackTokenBase,
                                    maxTokens: stackTokenCap
                                )
                            }
                            if let (byteCount, tokenCount) = stackResult {
                                guard byteCount > 0 else { continue }
                                let cBuf = UnsafeBufferPointer(start: stackByteBase, count: byteCount)
                                let cTokBuf = UnsafeBufferPointer(start: stackTokenBase, count: tokenCount)
                                if let exact = evaluateASCII(name: name, cBuf: cBuf, cTokBuf: cTokBuf) {
                                    return exact
                                }
                                continue
                            }
                        }

                        let candidateIsASCII = normalizeAppNameInto(
                            name,
                            bytes: &fallbackBytes,
                            tokens: &fallbackTokens
                        )
                        guard !fallbackBytes.isEmpty else { continue }

                        if wantedIsASCII && candidateIsASCII {
                            let exact: String? = fallbackBytes.withUnsafeBufferPointer { cBuf in
                                fallbackTokens.withUnsafeBufferPointer { cTokBuf in
                                    evaluateASCII(name: name, cBuf: cBuf, cTokBuf: cTokBuf)
                                }
                            }
                            if let exact { return exact }
                            continue
                        }

                        // Unicode-aware fallback for strings that remain non-ASCII after folding.
                        let tokenCount = fallbackTokens.count
                        let candidateNorm = String(decoding: fallbackBytes, as: UTF8.self)
                        let wantedNorm = wantedString()

                        if candidateNorm == wantedNorm {
                            return name
                        }

                        if tokenCount < tier2MinTokens || (tokenCount == tier2MinTokens && !tier2Ambiguous) {
                            if candidateNorm.hasPrefix(wantedNorm) {
                                if tokenCount < tier2MinTokens {
                                    tier2MinTokens = tokenCount
                                    tier2BestOriginal = name
                                    tier2BestBytes.removeAll(keepingCapacity: true)
                                    tier2BestBytes.append(contentsOf: fallbackBytes)
                                    tier2BestIsASCII = candidateIsASCII
                                    tier2Ambiguous = false
                                } else if !normalizedBytesEqual(
                                    fallbackBytes, isASCII: candidateIsASCII,
                                    tier2BestBytes, isASCII: tier2BestIsASCII
                                ) {
                                    tier2Ambiguous = true
                                }
                                continue
                            }
                        }

                        guard tier2MinTokens == Int.max else { continue }
                        guard tokenCount < tier3MinTokens || (tokenCount == tier3MinTokens && !tier3Ambiguous) else {
                            continue
                        }

                        let cTokens = fallbackTokens.map { range in
                            String(decoding: fallbackBytes[range], as: UTF8.self)
                        }
                        if unicodeTokensMatch(candidateTokens: cTokens, wantedTokens: wantedTokenStrings()) {
                            if tokenCount < tier3MinTokens {
                                tier3MinTokens = tokenCount
                                tier3BestOriginal = name
                                tier3BestBytes.removeAll(keepingCapacity: true)
                                tier3BestBytes.append(contentsOf: fallbackBytes)
                                tier3BestIsASCII = candidateIsASCII
                                tier3Ambiguous = false
                            } else if !normalizedBytesEqual(
                                fallbackBytes, isASCII: candidateIsASCII,
                                tier3BestBytes, isASCII: tier3BestIsASCII
                            ) {
                                tier3Ambiguous = true
                            }
                        }
                    }

                    if tier2MinTokens != Int.max {
                        return tier2Ambiguous ? nil : tier2BestOriginal
                    }
                    if tier3MinTokens != Int.max {
                        return tier3Ambiguous ? nil : tier3BestOriginal
                    }
                    return nil
                }
            }
        }
    }
}

/// Pre-normalized app name representation storing UTF-8 token ranges instead of per-token String allocations.
struct AppNameKey: Sendable {
    let original: String
    let normalized: String
    let tokenRanges: ContiguousArray<Range<Int>>
    let isASCII: Bool

    var isEmpty: Bool { normalized.isEmpty }
    var tokenCount: Int { tokenRanges.count }

    var tokens: [String] {
        guard !tokenRanges.isEmpty else { return [] }
        var copy = normalized
        return copy.withUTF8 { buffer in
            tokenRanges.map { range in
                String(decoding: buffer[range], as: UTF8.self)
            }
        }
    }

    init(_ name: String) {
        var bytes = ContiguousArray<UInt8>()
        bytes.reserveCapacity(name.utf8.count)
        var ranges = ContiguousArray<Range<Int>>()
        ranges.reserveCapacity(4)
        let ascii = normalizeAppNameInto(name, bytes: &bytes, tokens: &ranges)
        self.original = name
        self.normalized = String(decoding: bytes, as: UTF8.self)
        self.tokenRanges = ranges
        self.isASCII = ascii
    }

    init(original: String, normalized: String, tokenRanges: ContiguousArray<Range<Int>>, isASCII: Bool) {
        self.original = original
        self.normalized = normalized
        self.tokenRanges = tokenRanges
        self.isASCII = isASCII
    }
}

/// Reusable, pre-normalized and deduplicated search index for cached app catalogs.
///
/// Guarantees exact 1:1 parity with `fuzzyMatchApp(_:in:)` while resolving Tier 1 exact matches in O(1)
/// and avoiding re-normalizing catalog names on every query.
struct AppSearchIndex: Sendable {
    let keys: [AppNameKey]
    let exactIndex: [String: String]

    init(names: [String]) {
        guard !names.isEmpty else {
            self.keys = []
            self.exactIndex = [:]
            return
        }

        var keys: [AppNameKey] = []
        keys.reserveCapacity(names.count)
        var exactIndex: [String: String] = [:]
        exactIndex.reserveCapacity(names.count)

        var scratchBytes = ContiguousArray<UInt8>()
        scratchBytes.reserveCapacity(64)
        var scratchTokens = ContiguousArray<Range<Int>>()
        scratchTokens.reserveCapacity(8)

        for name in names {
            let isASCII = normalizeAppNameInto(name, bytes: &scratchBytes, tokens: &scratchTokens)
            guard !scratchBytes.isEmpty else { continue }
            let normalized = String(decoding: scratchBytes, as: UTF8.self)
            guard exactIndex[normalized] == nil else { continue }
            exactIndex[normalized] = name
            keys.append(AppNameKey(
                original: name,
                normalized: normalized,
                tokenRanges: ContiguousArray(scratchTokens),
                isASCII: isASCII
            ))
        }

        self.keys = keys
        self.exactIndex = exactIndex
    }

    func match(_ query: String) -> String? {
        guard !keys.isEmpty else { return nil }

        var wantedBytes = ContiguousArray<UInt8>()
        wantedBytes.reserveCapacity(query.utf8.count)
        var wantedTokens = ContiguousArray<Range<Int>>()
        wantedTokens.reserveCapacity(4)
        let wantedIsASCII = normalizeAppNameInto(query, bytes: &wantedBytes, tokens: &wantedTokens)
        guard !wantedBytes.isEmpty else { return nil }

        let wantedNorm = String(decoding: wantedBytes, as: UTF8.self)
        if let exact = exactIndex[wantedNorm] {
            return exact
        }

        let frozenWantedBytes = wantedBytes
        let frozenWantedTokens = wantedTokens

        return frozenWantedBytes.withUnsafeBufferPointer { wantedBuf in
            frozenWantedTokens.withUnsafeBufferPointer { wantedTokBuf in
                var cachedWantedTokenStrings: [String]?
                func wantedTokenStrings() -> [String] {
                    if let cached = cachedWantedTokenStrings { return cached }
                    let list = frozenWantedTokens.map { range in
                        String(decoding: wantedBuf[range], as: UTF8.self)
                    }
                    cachedWantedTokenStrings = list
                    return list
                }

                var tier2MinTokens = Int.max
                var tier2BestOriginal: String?
                var tier2Ambiguous = false

                var tier3MinTokens = Int.max
                var tier3BestOriginal: String?
                var tier3Ambiguous = false

                enum IndexedMatch {
                    case prefix
                    case token
                    case none
                }

                for candidate in keys {
                    let tokenCount = candidate.tokenCount
                    let canTier2 = tokenCount < tier2MinTokens || (tokenCount == tier2MinTokens && !tier2Ambiguous)
                    let canTier3 = tier2MinTokens == Int.max
                        && (tokenCount < tier3MinTokens || (tokenCount == tier3MinTokens && !tier3Ambiguous))
                    guard canTier2 || canTier3 else { continue }

                    if wantedIsASCII && candidate.isASCII {
                        // Single `withUTF8` extraction covers both Tier 2 and Tier 3 checks with zero allocations.
                        var norm = candidate.normalized
                        let match: IndexedMatch = norm.withUTF8 { cBuf in
                            if canTier2 && cBuf.count > wantedBuf.count && bufferHasPrefix(cBuf, wantedBuf) {
                                return .prefix
                            }
                            if canTier3 {
                                let matched = candidate.tokenRanges.withUnsafeBufferPointer { cTokBuf in
                                    asciiBufferTokensMatch(
                                        candidateBuffer: cBuf,
                                        candidateTokens: cTokBuf,
                                        wantedBuffer: wantedBuf,
                                        wantedTokens: wantedTokBuf
                                    )
                                }
                                if matched { return .token }
                            }
                            return .none
                        }

                        switch match {
                        case .prefix:
                            if tokenCount < tier2MinTokens {
                                tier2MinTokens = tokenCount
                                tier2BestOriginal = candidate.original
                                tier2Ambiguous = false
                            } else {
                                // `keys` is already deduplicated by `normalized`, so a second hit at the same tokenCount is distinct.
                                tier2Ambiguous = true
                            }
                        case .token:
                            if tokenCount < tier3MinTokens {
                                tier3MinTokens = tokenCount
                                tier3BestOriginal = candidate.original
                                tier3Ambiguous = false
                            } else {
                                tier3Ambiguous = true
                            }
                        case .none:
                            break
                        }
                    } else {
                        if canTier2 && candidate.normalized.hasPrefix(wantedNorm) {
                            if tokenCount < tier2MinTokens {
                                tier2MinTokens = tokenCount
                                tier2BestOriginal = candidate.original
                                tier2Ambiguous = false
                            } else {
                                tier2Ambiguous = true
                            }
                            continue
                        }
                        if canTier3 && unicodeTokensMatch(
                            candidateTokens: candidate.tokens,
                            wantedTokens: wantedTokenStrings()
                        ) {
                            if tokenCount < tier3MinTokens {
                                tier3MinTokens = tokenCount
                                tier3BestOriginal = candidate.original
                                tier3Ambiguous = false
                            } else {
                                tier3Ambiguous = true
                            }
                        }
                    }
                }

                if tier2MinTokens != Int.max {
                    return tier2Ambiguous ? nil : tier2BestOriginal
                }
                if tier3MinTokens != Int.max {
                    return tier3Ambiguous ? nil : tier3BestOriginal
                }
                return nil
            }
        }
    }
}

// MARK: - UTF-8 Normalization & Comparison Helpers

@inline(__always)
private func isASCIIWhitespaceOrNewline(_ byte: UInt8) -> Bool {
    byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
}

@inline(__always)
private func asciiNormalizedByte(_ byte: UInt8) -> UInt8 {
    if (byte &- 0x61) <= 25 { return byte }        // 'a'...'z'
    if (byte &- 0x41) <= 25 { return byte | 0x20 } // 'A'...'Z'
    if (byte &- 0x30) <= 9 { return byte }         // '0'...'9'
    return 0
}

/// Stack-buffer ASCII normalizer for the hot path.
/// Returns `(byteCount, tokenCount)` on success, or `nil` if input is non-ASCII or exceeds stack capacities.
@inline(__always)
private func normalizeASCIIIntoStack(
    _ buffer: UnsafeBufferPointer<UInt8>,
    outBytes: UnsafeMutablePointer<UInt8>,
    maxBytes: Int,
    outTokens: UnsafeMutablePointer<Range<Int>>,
    maxTokens: Int
) -> (byteCount: Int, tokenCount: Int)? {
    let count = buffer.count
    guard count > 0, let base = buffer.baseAddress else {
        return (0, 0)
    }

    var orAll: UInt8 = 0
    for i in 0..<count {
        orAll |= base[i]
    }
    if (orAll & 0x80) != 0 {
        return nil
    }

    var start = 0
    var end = count
    while end > start && isASCIIWhitespaceOrNewline(base[end - 1]) {
        end &-= 1
    }
    while start < end && isASCIIWhitespaceOrNewline(base[start]) {
        start &+= 1
    }
    if end - start >= 4,
       base[end - 4] == 0x2E,            // '.'
       (base[end - 3] | 0x20) == 0x61,   // 'a' / 'A'
       (base[end - 2] | 0x20) == 0x70,   // 'p' / 'P'
       (base[end - 1] | 0x20) == 0x70    // 'p' / 'P'
    {
        end &-= 4
    }

    guard end - start <= maxBytes else { return nil }

    var outLen = 0
    var tokLen = 0
    var inToken = false
    var tokenStart = 0
    var i = start
    while i < end {
        let norm = asciiNormalizedByte(base[i])
        if norm != 0 {
            if !inToken {
                if outLen > 0 {
                    outBytes[outLen] = 0x20
                    outLen &+= 1
                }
                tokenStart = outLen
                inToken = true
            }
            outBytes[outLen] = norm
            outLen &+= 1
        } else if inToken {
            guard tokLen < maxTokens else { return nil }
            (outTokens + tokLen).initialize(to: tokenStart..<outLen)
            tokLen &+= 1
            inToken = false
        }
        i &+= 1
    }
    if inToken {
        guard tokLen < maxTokens else { return nil }
        (outTokens + tokLen).initialize(to: tokenStart..<outLen)
        tokLen &+= 1
    }
    return (outLen, tokLen)
}

/// Normalizes `name` into reusable UTF-8 byte and token-range buffers.
/// Returns `true` when the normalized output is pure ASCII.
@inline(__always)
private func normalizeAppNameInto(
    _ name: String,
    bytes outBytes: inout ContiguousArray<UInt8>,
    tokens outTokens: inout ContiguousArray<Range<Int>>
) -> Bool {
    var copy = name
    let wasASCII = copy.withUTF8 { buffer in
        normalizeASCIIBuffer(buffer, into: &outBytes, tokens: &outTokens)
    }
    if wasASCII {
        return true
    }
    return normalizeUnicode(name, into: &outBytes, tokens: &outTokens)
}

private func normalizeASCIIBuffer(
    _ buffer: UnsafeBufferPointer<UInt8>,
    into outBytes: inout ContiguousArray<UInt8>,
    tokens outTokens: inout ContiguousArray<Range<Int>>
) -> Bool {
    let count = buffer.count
    guard count > 0, let base = buffer.baseAddress else {
        outBytes.removeAll(keepingCapacity: true)
        outTokens.removeAll(keepingCapacity: true)
        return true
    }

    var orAll: UInt8 = 0
    for i in 0..<count {
        orAll |= base[i]
    }
    if (orAll & 0x80) != 0 {
        return false
    }

    outBytes.removeAll(keepingCapacity: true)
    outTokens.removeAll(keepingCapacity: true)

    var start = 0
    var end = count
    while end > start && isASCIIWhitespaceOrNewline(base[end - 1]) {
        end &-= 1
    }
    while start < end && isASCIIWhitespaceOrNewline(base[start]) {
        start &+= 1
    }
    if end - start >= 4,
       base[end - 4] == 0x2E,            // '.'
       (base[end - 3] | 0x20) == 0x61,   // 'a' / 'A'
       (base[end - 2] | 0x20) == 0x70,   // 'p' / 'P'
       (base[end - 1] | 0x20) == 0x70    // 'p' / 'P'
    {
        end &-= 4
    }

    var inToken = false
    var tokenStart = 0
    var i = start
    while i < end {
        let norm = asciiNormalizedByte(base[i])
        if norm != 0 {
            if !inToken {
                if !outBytes.isEmpty {
                    outBytes.append(0x20)
                }
                tokenStart = outBytes.count
                inToken = true
            }
            outBytes.append(norm)
        } else if inToken {
            outTokens.append(tokenStart..<outBytes.count)
            inToken = false
        }
        i &+= 1
    }
    if inToken {
        outTokens.append(tokenStart..<outBytes.count)
    }
    return true
}

private func normalizeUnicode(
    _ name: String,
    into outBytes: inout ContiguousArray<UInt8>,
    tokens outTokens: inout ContiguousArray<Range<Int>>
) -> Bool {
    outBytes.removeAll(keepingCapacity: true)
    outTokens.removeAll(keepingCapacity: true)

    var text = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        .lowercased()
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasSuffix(".app") {
        text.removeLast(4)
    }

    var orAll: UInt8 = 0
    var inToken = false
    var tokenStart = 0

    for ch in text {
        if ch.isLetter || ch.isNumber {
            if !inToken {
                if !outBytes.isEmpty {
                    outBytes.append(0x20)
                }
                tokenStart = outBytes.count
                inToken = true
            }
            for byte in ch.utf8 {
                orAll |= byte
                outBytes.append(byte)
            }
        } else if inToken {
            outTokens.append(tokenStart..<outBytes.count)
            inToken = false
        }
    }
    if inToken {
        outTokens.append(tokenStart..<outBytes.count)
    }
    return (orAll & 0x80) == 0
}

@inline(__always)
private func bufferEquals(
    _ lhs: UnsafeBufferPointer<UInt8>,
    _ rhs: UnsafeBufferPointer<UInt8>
) -> Bool {
    let count = lhs.count
    guard count == rhs.count else { return false }
    guard count > 0 else { return true }
    guard let lBase = lhs.baseAddress, let rBase = rhs.baseAddress else { return false }
    if lBase[0] != rBase[0] { return false }
    if count == 1 { return true }
    return Darwin.memcmp(lBase + 1, rBase + 1, count - 1) == 0
}

@inline(__always)
private func bufferHasPrefix(
    _ buffer: UnsafeBufferPointer<UInt8>,
    _ prefix: UnsafeBufferPointer<UInt8>
) -> Bool {
    let prefixCount = prefix.count
    guard buffer.count >= prefixCount else { return false }
    guard prefixCount > 0 else { return true }
    guard let bBase = buffer.baseAddress, let pBase = prefix.baseAddress else { return false }
    if bBase[0] != pBase[0] { return false }
    if prefixCount == 1 { return true }
    return Darwin.memcmp(bBase + 1, pBase + 1, prefixCount - 1) == 0
}

@inline(__always)
private func normalizedBufferEquals(
    _ lhs: UnsafeBufferPointer<UInt8>, isASCII lhsASCII: Bool,
    _ rhs: ContiguousArray<UInt8>, isASCII rhsASCII: Bool
) -> Bool {
    if lhsASCII && rhsASCII {
        return rhs.withUnsafeBufferPointer { rBuf in
            bufferEquals(lhs, rBuf)
        }
    }
    return String(decoding: lhs, as: UTF8.self) == String(decoding: rhs, as: UTF8.self)
}

@inline(__always)
private func normalizedBytesEqual(
    _ lhs: ContiguousArray<UInt8>, isASCII lhsASCII: Bool,
    _ rhs: ContiguousArray<UInt8>, isASCII rhsASCII: Bool
) -> Bool {
    if lhsASCII && rhsASCII {
        return lhs.withUnsafeBufferPointer { lBuf in
            rhs.withUnsafeBufferPointer { rBuf in
                bufferEquals(lBuf, rBuf)
            }
        }
    }
    return String(decoding: lhs, as: UTF8.self) == String(decoding: rhs, as: UTF8.self)
}

@inline(__always)
private func asciiBufferTokensMatch(
    candidateBuffer: UnsafeBufferPointer<UInt8>,
    candidateTokens: UnsafeBufferPointer<Range<Int>>,
    wantedBuffer: UnsafeBufferPointer<UInt8>,
    wantedTokens: UnsafeBufferPointer<Range<Int>>
) -> Bool {
    guard let cBase = candidateBuffer.baseAddress, let wBase = wantedBuffer.baseAddress else {
        return wantedTokens.isEmpty
    }
    for wRange in wantedTokens {
        let wOff = wRange.lowerBound
        let wLen = wRange.count
        guard wLen > 0 else { continue }
        let wFirst = wBase[wOff]
        var matched = false
        for cRange in candidateTokens where cRange.count >= wLen {
            let cOff = cRange.lowerBound
            if cBase[cOff] == wFirst {
                if wLen == 1 || Darwin.memcmp(cBase + cOff + 1, wBase + wOff + 1, wLen - 1) == 0 {
                    matched = true
                    break
                }
            }
        }
        if !matched { return false }
    }
    return true
}

private func unicodeTokensMatch(candidateTokens: [String], wantedTokens: [String]) -> Bool {
    wantedTokens.allSatisfy { word in
        candidateTokens.contains { $0.hasPrefix(word) }
    }
}
