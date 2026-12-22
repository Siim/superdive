import Foundation

/// The many wordings of one command, written short: "(turn|put) volume (up|)" is four phrases. A group in brackets is a
/// choice, and an empty choice leaves the words out. Groups don't nest.
enum PhraseTable {
    static func expand(_ pattern: String) -> [String] {
        guard let open = pattern.firstIndex(of: "("), let close = pattern[open...].firstIndex(of: ")") else {
            return [pattern.split(separator: " ").joined(separator: " ")]
        }
        let choices = pattern[pattern.index(after: open)..<close].split(separator: "|", omittingEmptySubsequences: false)
        let before = String(pattern[..<open]), after = String(pattern[pattern.index(after: close)...])
        return choices.flatMap { expand(before + String($0) + after) }
    }

    static func expand(_ patterns: [String]) -> [String] { patterns.flatMap { expand($0) } }
}

/// A whole number from 0 to 100, in digits or in English or Estonian words: "30", "thirty five", "kolmkümmend viis",
/// "kolmekümne".
enum SpokenNumber {
    /// The number `words` start with, and how many of them it took.
    static func read(_ words: ArraySlice<Substring>) -> (value: Int, count: Int)? {
        guard let first = words.first else { return nil }
        if let digits = Int(first) { return (0...100).contains(digits) ? (digits, 1) : nil }
        guard let value = single(first) else { return nil }
        if let next = words.dropFirst().first {
            if value == 1, next == "hundred" { return (100, 2) }
            if let units = self.value(next), joins(value, units) { return (value + units, 2) }
        }
        return (value, 1)
    }

    /// The number that one word is: "thirty", "thirty-five", "kolmekümne".
    static func single(_ word: Substring) -> Int? {
        if let value = value(word) { return value }
        guard let dash = word.firstIndex(of: "-"), let tens = value(word[..<dash]),
              let units = value(word[word.index(after: dash)...]), joins(tens, units) else { return nil }
        return tens + units
    }

    private static func joins(_ tens: Int, _ units: Int) -> Bool {
        (20...90).contains(tens) && tens.isMultiple(of: 10) && (1...9).contains(units)
    }

    private static func value(_ word: Substring) -> Int? {
        named[word] ?? (word.hasSuffix("le") ? named[word.dropLast(2)] : nil)
    }

    private static let named: [Substring: Int] = {
        var named: [Substring: Int] = [
            "zero": 0, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
            "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
            "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90, "hundred": 100,
            "null": 0, "nulli": 0, "kümme": 10, "kümne": 10, "sada": 100, "saja": 100,
        ]
        let english = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        let estonian = ["üks", "kaks", "kolm", "neli", "viis", "kuus", "seitse", "kaheksa", "üheksa"]
        // Genitive: "kolmekümne protsendi peale".
        let genitive = ["ühe", "kahe", "kolme", "nelja", "viie", "kuue", "seitsme", "kaheksa", "üheksa"]
        for unit in 1...9 {
            named[Substring(english[unit - 1])] = unit
            named[Substring(estonian[unit - 1])] = unit
            named[Substring(genitive[unit - 1])] = unit
            named[Substring(estonian[unit - 1] + "teist")] = 10 + unit
            named[Substring(genitive[unit - 1] + "teistkümne")] = 10 + unit
            guard unit > 1 else { continue }
            named[Substring(estonian[unit - 1] + "kümmend")] = unit * 10
            named[Substring(genitive[unit - 1] + "kümne")] = unit * 10
        }
        return named
    }()
}
