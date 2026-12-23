import Foundation

/// Text as its reader sees it.
enum EvalText {
    /// The same to the eye, and typed for one another by macOS and by Brains.
    private static let twins: [Character: Character] = [
        "\u{2010}": "-", "\u{2011}": "-", "\u{2018}": "'", "\u{2019}": "'", "\u{201C}": "\"", "\u{201D}": "\"",
        "\u{00A0}": " ", "\u{202F}": " ", "\u{2009}": " ",
    ]

    /// `text` with plain quotes, hyphens and spaces, and without what can't be seen. A dash stays one.
    static func plain(_ text: String) -> String {
        EvalNumber.visible(String(text.map { twins[$0] ?? $0 }))
    }
}

/// Reads a number the way a person reads it on the screen, in any locale.
enum EvalNumber {
    private static let grouping: Set<Character> = [".", ",", " ", "\u{00A0}", "\u{202F}", "\u{2009}", "'", "\u{2019}", "\u{066C}"]
    private static let decimal: Set<Character> = [".", ",", "\u{066B}"]

    /// `text` without the marks that are there but not seen: Calculator puts one for the writing direction before its number.
    static func visible(_ text: String) -> String {
        String(text.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }.map(Character.init))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The numbers `text` may stand for when it is one number and nothing else, or none. "1,234" is two: which one depends on
    /// the locale. "84,000" is only the large one, since nothing writes zeros at the end of a fraction.
    static func readings(_ text: String) -> Set<Decimal> {
        var characters = Array(visible(text))
        var negative = false
        if let first = characters.first, "-\u{2212}\u{2013}".contains(first) {
            negative = true
            characters.removeFirst()
        }
        var groups = [""]
        var separators: [Character] = []
        for character in characters {
            if let digit = digit(character) {
                groups[groups.count - 1].append(String(digit))
            } else if grouping.contains(character) || decimal.contains(character) {
                separators.append(character)
                groups.append("")
            } else {
                return []
            }
        }
        // A decimal point just typed: "84."
        if groups.count > 1, groups.last == "", decimal.contains(separators[separators.count - 1]) {
            groups.removeLast()
            separators.removeLast()
        }
        guard groups.allSatisfy({ !$0.isEmpty }) else { return [] }
        var found: Set<Decimal> = []
        func add(_ whole: some Collection<String>, _ fraction: String? = nil) {
            guard let value = Decimal(string: whole.joined() + (fraction.map { "." + $0 } ?? ""), locale: Locale(identifier: "en_US_POSIX"))
            else { return }
            found.insert(negative ? -value : value)
        }
        let grouped = isGrouped(groups, by: separators)
        if grouped { add(groups) }
        if let last = separators.last, decimal.contains(last), !separators.dropLast().contains(last),
           isGrouped(Array(groups.dropLast()), by: Array(separators.dropLast())), let fraction = groups.last,
           !(grouped && fraction.allSatisfy { $0 == "0" }) {
            add(groups.dropLast(), fraction)
        }
        return found
    }

    /// Whether `separators` part `groups` as thousands do: one kind of them, three digits after the last, two or three between,
    /// and no zero in front ("0,084" is a small number).
    private static func isGrouped(_ groups: [String], by separators: [Character]) -> Bool {
        guard groups.count > 1 else { return true }
        return Set(separators).count == 1 && grouping.contains(separators[0]) && groups[0].count <= 3 && groups[0].first != "0"
            && groups[groups.count - 1].count == 3 && groups.dropFirst().dropLast().allSatisfy { (2...3).contains($0.count) }
    }

    private static func digit(_ character: Character) -> Int? {
        guard character.unicodeScalars.count == 1, character.unicodeScalars.first?.properties.generalCategory == .decimalNumber
        else { return nil }
        return character.wholeNumberValue
    }

    /// The number a calculator with these texts on its display shows, top to bottom: beside it there may be the sum it came
    /// from ("12×7"), or the empty lines of its RPN stack.
    static func shown(in texts: [String]) -> Set<Decimal> {
        let numbers = texts.map(readings).filter { !$0.isEmpty }
        let filled = numbers.filter { $0 != [0] }
        return (filled.count == 1 ? filled.first : numbers.last) ?? []
    }

    /// The number a text ends with: "437", "19 × 23 = 437", "The answer is 437."
    static func last(in text: String) -> Set<Decimal> { all(in: text).last ?? [] }

    /// The numbers in a text, in their order.
    static func all(in text: String) -> [Set<Decimal>] {
        let whole = readings(text)
        if !whole.isEmpty { return [whole] }
        return text.split { $0.isWhitespace || "=+*/×÷()".contains($0) }
            .map { readings($0.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?\"'"))) }
            .filter { !$0.isEmpty }
    }
}

/// A text or rich text document as its reader sees it.
struct EvalDocument: Equatable {
    struct Run: Equatable {
        var text: String
        var bold: Bool
    }

    var runs: [Run]

    var text: String { runs.map(\.text).joined() }
    var isAllBold: Bool { runs.allSatisfy { $0.bold || $0.text.allSatisfy(\.isWhitespace) } }

    /// The lines that say something. `inList`: without the bullets and boxes that Notes puts before them; in a file they are text.
    static func lines(_ text: String, inList: Bool = false) -> [String] {
        text.split(whereSeparator: \.isNewline).map { line in
            var line = EvalText.plain(String(line).replacingOccurrences(of: "\u{FFFC}", with: ""))
            if inList, let mark = line.first, "•◦▪-–*".contains(mark), line.dropFirst().first?.isWhitespace == true {
                line = line.dropFirst().trimmingCharacters(in: .whitespaces)
            }
            return line
        }.filter { !$0.isEmpty }
    }

    init?(_ data: Data) {
        if data.starts(with: Array(#"{\rtf"#.utf8)) {
            runs = Self.read(rtf: data)
        } else if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) {
            runs = [Run(text: text, bold: false)]
        } else {
            return nil
        }
    }

    private static let skippedGroups: Set<String> = [
        "colortbl", "stylesheet", "info", "pict", "expandedcolortbl", "listtable", "listoverridetable", "header", "footer",
        "generator", "filetbl",
    ]

    /// The text of an RTF document and whether each part is bold: by `\b`, or in a bold font ("Helvetica-Bold"), as TextEdit
    /// writes it.
    private static func read(rtf data: Data) -> [Run] {
        struct State {
            var bold = false
            var font = 0
            var inFonts = false
            var skips = false
            /// Characters after each `\u` that stand in for it.
            var standIns = 1
        }
        var state = State()
        var outer: [State] = []
        var fonts: [Int: String] = [:]
        var runs: [Run] = []
        var left = 0

        func put(_ text: String) {
            guard !state.skips else { return }
            if state.inFonts {
                fonts[state.font, default: ""] += text
                return
            }
            if left > 0 { left -= 1; return }
            let name = fonts[state.font]?.lowercased() ?? ""
            let bold = state.bold || name.contains("bold") || name.contains("heavy") || name.contains("black")
            if runs.last?.bold == bold { runs[runs.count - 1].text += text } else { runs.append(Run(text: text, bold: bold)) }
        }

        let bytes = Array(data)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "{"): outer.append(state)
            case UInt8(ascii: "}"): state = outer.popLast() ?? State()
            case 10, 13: break
            case UInt8(ascii: "\\"):
                guard index < bytes.count else { break }
                let next = bytes[index]
                guard isLetter(next) else {
                    index += 1
                    switch next {
                    case UInt8(ascii: "'"):
                        let hex = String(decoding: bytes[index..<min(index + 2, bytes.count)], as: UTF8.self)
                        index = min(index + 2, bytes.count)
                        if let code = UInt8(hex, radix: 16) { put(String(data: Data([code]), encoding: .windowsCP1252) ?? "?") }
                    case UInt8(ascii: "*"): state.skips = true
                    case UInt8(ascii: "~"): put(" ")
                    case 10, 13: put("\n")
                    default: put(String(decoding: [next], as: UTF8.self))
                    }
                    break
                }
                var word = ""
                while index < bytes.count, isLetter(bytes[index]) { word.append(Character(UnicodeScalar(bytes[index]))); index += 1 }
                var number = ""
                while index < bytes.count, (48...57).contains(bytes[index]) || (number.isEmpty && bytes[index] == UInt8(ascii: "-")) {
                    number.append(Character(UnicodeScalar(bytes[index])))
                    index += 1
                }
                if index < bytes.count, bytes[index] == UInt8(ascii: " ") { index += 1 }
                switch word {
                case "b": state.bold = number != "0"
                case "plain": state.bold = false
                case "f": state.font = Int(number) ?? 0
                case "fonttbl": state.inFonts = true
                case "par", "line": put("\n")
                case "tab": put("\t")
                case "uc": state.standIns = Int(number) ?? 1
                case "u":
                    left = 0
                    if let code = Int(number), let scalar = UnicodeScalar(UInt16(truncatingIfNeeded: code)) { put(String(Character(scalar))) }
                    left = state.standIns
                case let word where skippedGroups.contains(word): state.skips = true
                default: break
                }
            default: put(String(decoding: [byte], as: UTF8.self))
            }
        }
        return runs
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
}
