import Foundation

/// The user's own names and terms (Settings › Words), one per line the way they are written, if need be with what the
/// recogniser hears for them in front: "hau gas = Haugas".
///
/// - They go to Scribe as key terms (`ScribeCodec.speechKeyterms(apps:words:)`), and the Brain is told how to spell them
///   (`spellingNote`).
/// - `fix` puts them right in what either recogniser heard: spelling, spacing and capitals ("super scribe" becomes
///   "Superscribe"). Only whole words with exactly the same letters are touched, so "superscribed" stays as it is.
public struct Vocabulary: Sendable, Equatable {
    /// "heard = written", or only what is written.
    struct Entry: Sendable, Equatable {
        var written: String
        var heard: String?
    }

    private struct Fix: Sendable, Equatable {
        var written: String
        /// The user wrote what is heard for it: that is taken at its word, everyday words included.
        var asked: Bool
        /// The words `written` itself is made of, in lower case.
        var words: [String]
    }

    public static let maxEntries = 200
    static let maxEntryLength = 80
    /// How much of the Brain's instructions the words may take.
    static let maxSpellingCharacters = 500

    /// As the user typed it in Settings.
    public var text: String {
        didSet { if text != oldValue { read() } }
    }
    private(set) var entries: [Entry] = []
    private var fixes: [String: Fix] = [:]
    private var longestKey = 0

    public init(_ text: String = "") {
        self.text = text
        read()
    }

    public static func == (a: Vocabulary, b: Vocabulary) -> Bool { a.text == b.text }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
    /// The names and terms as they are written, in the user's order.
    public var words: [String] {
        var seen = Set<String>()
        return entries.map(\.written).filter { seen.insert($0.lowercased()).inserted }
    }

    private mutating func read() {
        entries = []
        fixes = [:]
        for line in text.split(whereSeparator: \.isNewline) where entries.count < Self.maxEntries {
            if let entry = Self.entry(String(line)) { entries.append(entry) }
        }
        for entry in entries {
            let key = Self.key(entry.written)
            // "C++" and "C" have the same letters: a name that lives by its signs is only fixed when the user says how.
            if key.count > 1, Self.isPlain(entry.written), fixes[key] == nil {
                fixes[key] = Fix(written: entry.written, asked: false, words: Self.lowerWords(entry.written))
            }
            if let heard = entry.heard {
                let heardKey = Self.key(heard)
                if !heardKey.isEmpty { fixes[heardKey] = Fix(written: entry.written, asked: true, words: Self.lowerWords(heard)) }
            }
        }
        longestKey = fixes.keys.map(\.count).max() ?? 0
    }

    static func entry(_ line: String) -> Entry? {
        let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let written = parts.last, written.count <= maxEntryLength, written.contains(where: isWordCharacter) else { return nil }
        guard parts.count == 2, parts[0].count <= maxEntryLength, parts[0].contains(where: isWordCharacter) else {
            return Entry(written: written, heard: nil)
        }
        return Entry(written: written, heard: parts[0])
    }

    // MARK: Changing it by voice

    /// Puts `word` on a line of its own. False when it is there already, or can't be a word.
    public mutating func add(_ word: String) -> Bool {
        let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = Self.entry(word), !entries.contains(where: { $0.written == entry.written }),
              entries.count < Self.maxEntries else { return false }
        // The same word with other capitals takes the old one's line.
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        if entry.heard == nil, let old = lines.firstIndex(where: { Self.entry($0).map { $0.heard == nil && Self.key($0.written) == Self.key(word) } ?? false }) {
            lines[old] = word
        } else {
            while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
            lines.append(word)
        }
        text = lines.joined(separator: "\n")
        return true
    }

    /// Takes `word`'s lines away, whatever its capitals and spacing. False when it isn't there.
    public mutating func remove(_ word: String) -> Bool {
        let key = Self.key(word)
        guard !key.isEmpty else { return false }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let kept = lines.filter { Self.entry($0).map { Self.key($0.written) != key } ?? true }
        guard kept.count < lines.count else { return false }
        text = kept.joined(separator: "\n")
        return true
    }

    // MARK: For the Brain

    /// Goes with the user's instructions to the Brain, so it spells them right. Nil when there are none.
    public var spellingNote: String? {
        let list = Self.fitting(words, characters: Self.maxSpellingCharacters)
        return list.isEmpty ? nil : "Spell these names and terms exactly like this: " + list.joined(separator: ", ") + "."
    }

    /// The first of `words` that fit in `characters` together.
    static func fitting(_ words: [String], characters: Int) -> [String] {
        var left = characters
        return Array(words.prefix { word in
            left -= word.count + 2
            return left >= 0
        })
    }

    // MARK: Putting them right

    /// `heard` with the user's names and terms written their way. Everything else stays exactly as it was.
    public func fix(_ heard: String) -> String {
        guard !fixes.isEmpty, !heard.isEmpty else { return heard }
        let tokens = Self.tokens(heard)
        var fixed = ""
        var copied = heard.startIndex
        var index = 0
        while index < tokens.count {
            guard let match = longestMatch(tokens, from: index, in: heard) else { index += 1; continue }
            let range = tokens[index].lowerBound..<tokens[match.end].upperBound
            if heard[range] != match.written {
                fixed += heard[copied..<range.lowerBound] + match.written
                copied = range.upperBound
            }
            index = match.end + 1
        }
        return copied == heard.startIndex ? heard : fixed + heard[copied...]
    }

    private func longestMatch(_ tokens: [Range<String.Index>], from start: Int, in text: String) -> (written: String, end: Int)? {
        var key = "", words: [String] = []
        var found: (written: String, end: Int)?
        for end in start..<tokens.count {
            if end > start, !Self.joins(text[tokens[end - 1].upperBound..<tokens[end].lowerBound]) { break }
            let word = text[tokens[end]].lowercased()
            words.append(word)
            key += word
            if key.count > longestKey { break }
            if let fix = fixes[key], Self.applies(fix, to: words, as: text[tokens[start].lowerBound..<tokens[end].upperBound]) {
                found = (fix.written, end)
            }
        }
        return found
    }

    private static func applies(_ fix: Fix, to words: [String], as heard: Substring) -> Bool {
        if fix.asked, words == fix.words { return true }
        // A word the user writes small keeps the capital a sentence starts with.
        if words.count == 1, fix.written == words[0], heard.dropFirst() == fix.written.dropFirst() { return false }
        // The same words: only capitals (and signs between them) differ. "It" or "to do" alone say nothing about a name.
        if words == fix.words { return !words.allSatisfy(everyday.contains) }
        // Other words that happen to run together to the same letters: "to get her" isn't "Together", "a i" is "AI".
        return words.allSatisfy { $0.count == 1 } || !words.contains(where: everyday.contains)
    }

    /// Small words everybody says all the time. A name that looks like one ("IT", "Will") is left as it was heard, and
    /// they never run together into a name.
    static let everyday: Set<String> = [
        "a", "an", "the", "i", "me", "my", "we", "us", "our", "you", "your", "he", "him", "his", "she", "her", "it", "its",
        "they", "them", "this", "that", "is", "am", "are", "was", "be", "been", "do", "did", "does", "has", "had", "have",
        "will", "can", "may", "must", "would", "could", "should", "to", "of", "in", "on", "at", "by", "for", "from", "with",
        "as", "if", "or", "and", "but", "not", "no", "yes", "so", "up", "out", "off", "all", "any", "one", "get", "go",
        "got", "see", "say", "new", "now", "then", "than", "there", "here", "who", "what", "when", "how", "why", "just",
        "ja", "ei", "et", "ka", "on", "oli", "olen", "oled", "pole", "ole", "ma", "mina", "sa", "sina", "ta", "tema", "me",
        "meie", "te", "teie", "nad", "nemad", "mu", "minu", "su", "sinu", "see", "seda", "selle", "need", "kui", "siis",
        "aga", "või", "ning", "kas", "mis", "kes", "kus", "nii", "ära", "üks", "oma", "saab", "veel", "juba", "ju", "no",
    ]

    /// Whether the words around `gap` may be one name: only spaces between them, or one sign with none.
    private static func joins(_ gap: Substring) -> Bool {
        if gap.allSatisfy({ $0 == " " || $0 == "\u{A0}" }) { return true }
        return gap.count == 1 && gap.allSatisfy { "-.'\u{2019}_&/".contains($0) }
    }

    /// Only letters, digits and signs a recogniser leaves out or spaces out.
    private static func isPlain(_ written: String) -> Bool {
        written.allSatisfy { isWordCharacter($0) || " -.'\u{2019}_&/".contains($0) }
    }

    private static func isWordCharacter(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    static func key(_ text: String) -> String { String(text.lowercased().filter(isWordCharacter)) }

    private static func lowerWords(_ text: String) -> [String] { tokens(text).map { text[$0].lowercased() } }

    private static func tokens(_ text: String) -> [Range<String.Index>] {
        var tokens: [Range<String.Index>] = []
        var start: String.Index?
        for index in text.indices {
            if isWordCharacter(text[index]) {
                if start == nil { start = index }
            } else if let open = start {
                tokens.append(open..<index)
                start = nil
            }
        }
        if let start { tokens.append(start..<text.endIndex) }
        return tokens
    }
}

extension Vocabulary: Codable {
    public init(from decoder: any Decoder) throws { self.init(try decoder.singleValueContainer().decode(String.self)) }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}
