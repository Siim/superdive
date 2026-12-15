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

    /// Splits `text` into unicode chunks of at most `maxUnits` UTF-16 units and Return presses for "\n", "\r\n" and
    /// "\r". Chunks end on grapheme boundaries when a grapheme fits (so "👍🏽" or "é" stay whole), and never inside
    /// a surrogate pair even when a single grapheme is longer than a chunk (long ZWJ emoji sequences).
    public static func pieces(_ text: String, maxUnits: Int = maxUnits) -> [TypingPiece] {
        let limit = max(2, maxUnits)
        var result: [TypingPiece] = []
        var buffer: [UInt16] = []
        func flush() {
            if !buffer.isEmpty { result.append(.text(buffer)); buffer = [] }
        }
        for character in text {
            if character == "\n" || character == "\r\n" || character == "\r" {
                flush()
                result.append(.returnKey)
                continue
            }
            let units = Array(String(character).utf16)
            if buffer.count + units.count <= limit {
                buffer.append(contentsOf: units)
                continue
            }
            flush()
            if units.count <= limit {
                buffer = units
                continue
            }
            // A grapheme longer than a chunk: split at scalar boundaries.
            for scalar in character.unicodeScalars {
                let scalarUnits = Array(String(scalar).utf16)
                if buffer.count + scalarUnits.count > limit { flush() }
                buffer.append(contentsOf: scalarUnits)
            }
        }
        flush()
        return result
    }
}
