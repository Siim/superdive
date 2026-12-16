import Foundation

/// One piece of text input: a unicode string event, or a Return key press for a line break.
public enum TypingPiece: Equatable, Sendable {
    case text([UInt16])
    case returnKey

    public var string: String? {
        if case .text(let units) = self { return String(decoding: units, as: UTF16.self) }
        return nil
    }
}

public enum TextChunker {
    /// `CGEvent.keyboardSetUnicodeString` drops anything past 20 UTF-16 units.
    public static let maxUnits = 20

    private enum FastPassResult {
        case done([TypingPiece])
        case singleUnicodeChunk(Int)
        case fallback
    }

    @inline(__always)
    private static func widenASCII(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> [UInt16] {
        let count = end - start
        return [UInt16](unsafeUninitializedCapacity: count) { buffer, initializedCount in
            for offset in 0..<count {
                buffer.initializeElement(at: offset, to: UInt16(bytes[start + offset]))
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private static func makeUTF16Slice(
        _ utf16: String.UTF16View,
        from start: String.Index,
        to end: String.Index,
        count: Int
    ) -> [UInt16] {
        var units: [UInt16] = []
        units.reserveCapacity(count)
        units.append(contentsOf: utf16[start..<end])
        return units
    }

    /// Splits `text` into unicode chunks of at most `maxUnits` UTF-16 units and Return presses for "\n", "\r\n" and
    /// "\r". Chunks end on grapheme boundaries when a grapheme fits (so "👍🏽" or "é" stay whole), and never inside
    /// a surrogate pair even when a single grapheme is longer than a chunk (long ZWJ emoji sequences).
    public static func pieces(_ text: String, maxUnits: Int = maxUnits) -> [TypingPiece] {
        guard !text.isEmpty else { return [] }
        let limit = max(2, maxUnits)

        var mutableText = text
        let fastResult = mutableText.withUTF8 { bytes -> FastPassResult in
            let count = bytes.count
            guard count > 0 else { return .done([]) }

            // Single-byte fast path (hit on every ASCII character from per-character typing callers).
            if count == 1 {
                let b = bytes[0]
                if b == 0x0A || b == 0x0D { return .done([.returnKey]) }
                return .done([.text([UInt16(b)])])
            }
            if count == 2 && bytes[0] == 0x0D && bytes[1] == 0x0A {
                return .done([.returnKey])
            }

            // Classify ASCII and line-break presence in a single tight byte loop.
            var orAll: UInt8 = 0
            var hasNewline = false
            for i in 0..<count {
                let b = bytes[i]
                orAll |= b
                if b == 0x0A || b == 0x0D { hasNewline = true }
            }

            if orAll < 0x80 {
                // Fast path: entire text is pure ASCII and fits in one chunk with no line breaks.
                if !hasNewline && count <= limit {
                    return .done([.text(Self.widenASCII(bytes, from: 0, to: count))])
                }

                let estimatedChunks = count <= limit ? 1 : (count - 1) / limit + 1
                var result: [TypingPiece] = []
                result.reserveCapacity(estimatedChunks)

                if !hasNewline {
                    var offset = 0
                    while offset < count {
                        let end = min(offset + limit, count)
                        result.append(.text(Self.widenASCII(bytes, from: offset, to: end)))
                        offset = end
                    }
                    return .done(result)
                }

                var start = 0
                var i = 0
                while i < count {
                    let b = bytes[i]
                    if b == 0x0A || b == 0x0D {
                        if i > start {
                            result.append(.text(Self.widenASCII(bytes, from: start, to: i)))
                        }
                        result.append(.returnKey)
                        i += 1
                        if b == 0x0D && i < count && bytes[i] == 0x0A {
                            i += 1
                        }
                        start = i
                        continue
                    }
                    i += 1
                    if i - start == limit {
                        result.append(.text(Self.widenASCII(bytes, from: start, to: i)))
                        start = i
                    }
                }
                if i > start {
                    result.append(.text(Self.widenASCII(bytes, from: start, to: i)))
                }
                return .done(result)
            }

            // Non-ASCII single-chunk fast path: no line breaks and total UTF-16 code units fit in `limit`.
            if !hasNewline && (limit >= Int.max / 3 || count <= limit * 3) {
                var utf16Units = 0
                for i in 0..<count {
                    let b = bytes[i]
                    if (b & 0xC0) != 0x80 {
                        utf16Units += b >= 0xF0 ? 2 : 1
                    }
                }
                if utf16Units <= limit {
                    return .singleUnicodeChunk(utf16Units)
                }
            }

            return .fallback
        }

        switch fastResult {
        case .done(let pieces):
            return pieces
        case .singleUnicodeChunk(let unitCount):
            var units: [UInt16] = []
            units.reserveCapacity(unitCount)
            units.append(contentsOf: mutableText.utf16)
            return [.text(units)]
        case .fallback:
            break
        }

        // General Unicode path: single-pass slice-based chunking preserving grapheme boundaries
        // (and scalar boundaries for graphemes longer than `limit` UTF-16 units).
        let utf8 = mutableText.utf8
        let utf16 = mutableText.utf16
        let scalars = mutableText.unicodeScalars
        let endIndex = mutableText.endIndex
        let utf8Count = utf8.count
        var result: [TypingPiece] = []
        result.reserveCapacity(utf8Count <= limit ? 1 : (utf8Count - 1) / limit + 1)

        var chunkStart = mutableText.startIndex
        var chunkEnd = chunkStart
        var chunkUnits = 0
        var i = mutableText.startIndex

        while i < endIndex {
            let firstByte = utf8[i]
            if firstByte == 0x0A || firstByte == 0x0D {
                if chunkUnits > 0 {
                    result.append(.text(makeUTF16Slice(utf16, from: chunkStart, to: chunkEnd, count: chunkUnits)))
                    chunkUnits = 0
                }
                result.append(.returnKey)
                let after = utf8.index(after: i)
                if firstByte == 0x0D && after < endIndex && utf8[after] == 0x0A {
                    i = utf8.index(after: after)
                } else {
                    i = after
                }
                chunkStart = i
                chunkEnd = i
                continue
            }

            let next: String.Index
            let charUnits: Int
            if firstByte < 0x80 {
                let afterByte = utf8.index(after: i)
                if afterByte == endIndex || utf8[afterByte] < 0x80 {
                    next = afterByte
                    charUnits = 1
                } else {
                    next = mutableText.index(after: i)
                    charUnits = utf16.distance(from: i, to: next)
                }
            } else {
                next = mutableText.index(after: i)
                charUnits = utf16.distance(from: i, to: next)
            }

            if chunkUnits + charUnits <= limit {
                if chunkUnits == 0 { chunkStart = i }
                chunkEnd = next
                chunkUnits += charUnits
                i = next
                continue
            }

            if chunkUnits > 0 {
                result.append(.text(makeUTF16Slice(utf16, from: chunkStart, to: chunkEnd, count: chunkUnits)))
                chunkUnits = 0
            }

            if charUnits <= limit {
                chunkStart = i
                chunkEnd = next
                chunkUnits = charUnits
                i = next
                continue
            }

            // A grapheme longer than a chunk: split at scalar boundaries (never inside a surrogate pair).
            var scalarIndex = i
            chunkStart = i
            chunkEnd = i
            while scalarIndex < next {
                let scalar = scalars[scalarIndex]
                let nextScalar = scalars.index(after: scalarIndex)
                let scalarUnits = scalar.value > 0xFFFF ? 2 : 1
                if chunkUnits + scalarUnits > limit {
                    if chunkUnits > 0 {
                        result.append(.text(makeUTF16Slice(utf16, from: chunkStart, to: chunkEnd, count: chunkUnits)))
                    }
                    chunkStart = scalarIndex
                    chunkEnd = nextScalar
                    chunkUnits = scalarUnits
                } else {
                    chunkEnd = nextScalar
                    chunkUnits += scalarUnits
                }
                scalarIndex = nextScalar
            }
            i = next
        }

        if chunkUnits > 0 {
            result.append(.text(makeUTF16Slice(utf16, from: chunkStart, to: chunkEnd, count: chunkUnits)))
        }
        return result
    }
}
