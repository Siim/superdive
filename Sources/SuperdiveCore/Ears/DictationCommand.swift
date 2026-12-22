import Foundation

/// What a sentence said while dictating does instead of being typed, in English or Estonian.
///
/// Only a sentence that is one of these phrases and nothing more counts: said on its own, with a pause before and after.
/// The same words with others around them are typed, and "type scratch that" types "Scratch that".
public enum DictationCommand: Sendable, Equatable {
    /// "scratch that": takes back the last thing dictation did.
    case takeBack
    /// "make it shorter": changes what was dictated.
    case rewrite(DictationRewrite.Change)
    /// "new line", "new paragraph".
    case lineBreak(paragraph: Bool)
    /// "dictate in English", "add Haugas to my words".
    case setting(DictationSetting)
    /// Words to type: "type" was said in front of a phrase that would have been a command.
    case words(String)

    /// Nil when `sentence` is to be typed. Runs on every sentence and every few letters said while dictating, so
    /// anything else is turned away on its length or its first word.
    public static func parse(_ sentence: String) -> DictationCommand? {
        guard sentence.utf8.count <= DictationPhrases.longest else { return nil }
        let phrase = DictationPhrases.normalized(sentence)
        guard let first = phrase.split(separator: " ", maxSplits: 1).first else { return nil }
        if DictationPhrases.typeWords.contains(first) {
            guard let words = DictationPhrases.afterTypeWord(sentence), parse(words) != nil else { return nil }
            return .words(words)
        }
        if let setting = DictationSetting.parse(sentence) { return .setting(setting) }
        guard DictationPhrases.firstWords.contains(first), !sentence.contains("?") else { return nil }
        return DictationPhrases.commands[phrase]
    }

    /// Whether the words so far may become an edit that needs the model, so it can get ready meanwhile.
    public static func mayRewrite(_ partial: String) -> Bool {
        guard partial.utf8.count <= DictationPhrases.longest else { return false }
        let words = DictationPhrases.normalized(partial).split(separator: " ")
        return words.count >= 2 && DictationPhrases.rewriteStarts.contains(words.prefix(2).joined(separator: " "))
    }
}

/// What the user can change by voice, while dictating or as a request.
public enum DictationSetting: Sendable, Equatable {
    /// Type in this language (`DictationLanguage.code`), or what is said ("").
    case typeIn(String)
    case addWord(String)
    case removeWord(String)

    public static func parse(_ sentence: String) -> DictationSetting? {
        guard sentence.utf8.count <= DictationPhrases.longest else { return nil }
        let phrase = DictationPhrases.normalized(sentence)
        guard let first = phrase.split(separator: " ", maxSplits: 1).first,
              // "dictate: in English" types "in English".
              DictationPhrases.settingStarts.contains(first), !sentence.contains(where: { $0 == "?" || $0 == ":" }) else { return nil }
        if let code = DictationPhrases.typeIn[phrase] { return .typeIn(code) }
        for (verb, places) in DictationPhrases.adding where verb == first {
            if let word = DictationPhrases.word(in: sentence, verb: verb, places: places) { return .addWord(word) }
        }
        for (verb, places) in DictationPhrases.removing where verb == first {
            if let word = DictationPhrases.word(in: sentence, verb: verb, places: places) { return .removeWord(word) }
        }
        return nil
    }
}

/// The phrases themselves, spelled out once, so a sentence is looked up rather than matched piece by piece.
enum DictationPhrases {
    /// In bytes. The longest are "add … to my vocabulary" with a name of 50 characters.
    static let longest = 110
    static let typeWords: Set<Substring> = ["type", "kirjuta"]
    static let settingStarts: Set<Substring> = ["dictate", "dikteeri", "add", "lisa", "remove", "eemalda", "kustuta"]

    static let commands: [String: DictationCommand] = {
        var all: [String: DictationCommand] = [:]
        func add(_ command: DictationCommand, _ phrases: [String]) { for phrase in phrases { all[phrase] = command } }

        add(.takeBack, ["scratch that", "scratch this", "delete that", "undo that", "scratch the last sentence", "delete the last sentence",
                        "kustuta see", "kustuta see ära", "kustuta viimane lause", "võta tagasi", "võta see tagasi"])
        add(.lineBreak(paragraph: false), ["new line", "newline", "uus rida"])
        add(.lineBreak(paragraph: true), ["new paragraph", "uus lõik"])

        let english: [(DictationRewrite.Change, [String])] = [
            (.shorter, ["shorter"]), (.longer, ["longer"]), (.moreFormal, ["more formal"]),
            (.lessFormal, ["less formal", "more casual", "more informal"]), (.friendlier, ["friendlier", "more friendly"]),
            (.politer, ["more polite", "politer"]), (.simpler, ["simpler", "clearer"]),
        ]
        for (change, words) in english {
            for thing in ["it", "that", "this"] {
                for much in ["", "a bit ", "a little ", "a little bit ", "much "] {
                    add(.rewrite(change), words.map { "make \(thing) \(much)\($0)" })
                }
            }
        }
        let estonian: [(DictationRewrite.Change, [String])] = [
            (.shorter, ["lühemaks"]), (.longer, ["pikemaks"]), (.moreFormal, ["ametlikumaks", "formaalsemaks"]),
            (.lessFormal, ["vabamaks", "vähem ametlikuks", "vähem ametlikumaks"]), (.friendlier, ["sõbralikumaks"]),
            (.politer, ["viisakamaks"]), (.simpler, ["lihtsamaks", "selgemaks"]),
        ]
        for (change, words) in estonian {
            for thing in ["", "see ", "seda "] {
                for much in ["", "natuke ", "veidi ", "palju "] {
                    add(.rewrite(change), words.map { "tee \(thing)\(much)\($0)" })
                }
            }
        }
        add(.rewrite(.grammar), ["fix the grammar", "fix my grammar", "fix grammar", "correct the grammar", "fix the spelling",
                                 "fix the grammar and spelling", "fix the spelling and grammar",
                                 "paranda grammatika", "paranda grammatikat", "paranda grammatikavead", "paranda õigekiri",
                                 "paranda kirjavead", "paranda keelevead"])
        for thing in ["it", "that", "this"] {
            add(.rewrite(.list(numbered: false)), ["make \(thing) a list", "turn \(thing) into a list", "make \(thing) a bulleted list",
                                                   "make \(thing) a bullet list", "turn \(thing) into a bulleted list"])
            add(.rewrite(.list(numbered: true)), ["make \(thing) a numbered list", "turn \(thing) into a numbered list"])
        }
        add(.rewrite(.list(numbered: false)), ["tee sellest loend", "tee sellest nimekiri", "tee sellest loetelu",
                                               "tee see loendiks", "tee see nimekirjaks", "tee see loeteluks"])
        add(.rewrite(.list(numbered: true)), ["tee sellest nummerdatud loend", "tee sellest nummerdatud nimekiri"])
        for language in DictationLanguage.all {
            for thing in ["it", "that", "this"] {
                add(.rewrite(.translate(language.code)), ["translate \(thing) to \(language.name.lowercased())",
                                                          "translate \(thing) into \(language.name.lowercased())"])
            }
            add(.rewrite(.translate(language.code)), ["tõlgi see \(language.estonian) keelde", "tõlgi seda \(language.estonian) keelde",
                                                      "tõlgi \(language.estonian) keelde"])
        }
        return all
    }()

    static let firstWords = Set(commands.keys.compactMap { $0.split(separator: " ").first })

    /// The first two words of every phrase that needs the model.
    static let rewriteStarts: Set<String> = Set(commands.compactMap { phrase, command in
        guard case .rewrite = command else { return nil }
        return phrase.split(separator: " ").prefix(2).joined(separator: " ")
    })

    static let typeIn: [String: String] = {
        var all: [String: String] = [:]
        for phrase in ["dictate as spoken", "dictate as i speak", "dictate what i say", "dictate in the same language",
                       "dictate in the language i speak", "dikteeri nagu räägin", "dikteeri nii nagu räägin",
                       "dikteeri nagu ma räägin", "dikteeri nii nagu ma räägin", "dikteeri samas keeles"] {
            all[phrase] = ""
        }
        for language in DictationLanguage.all {
            all["dictate in \(language.name.lowercased())"] = language.code
            all["dikteeri \(language.estonian) keeles"] = language.code
        }
        return all
    }()

    static let adding: [(verb: String, places: [String])] = [
        ("add", ["to my words", "to my vocabulary", "to my dictionary", "to my word list"]),
        ("lisa", ["minu sõnadesse", "mu sõnadesse", "minu sõnade hulka", "mu sõnade hulka", "minu sõnastikku", "mu sõnastikku"]),
    ]
    static let removing: [(verb: String, places: [String])] = [
        ("remove", ["from my words", "from my vocabulary", "from my dictionary", "from my word list"]),
        ("eemalda", ["minu sõnadest", "mu sõnadest", "minu sõnade hulgast", "mu sõnade hulgast", "minu sõnastikust", "mu sõnastikust"]),
        ("kustuta", ["minu sõnadest", "mu sõnadest", "minu sõnade hulgast", "mu sõnade hulgast", "minu sõnastikust", "mu sõnastikust"]),
    ]

    /// Lower case, words only, without a "please" (or Superdive's name, a habit from Talk) around them.
    static func normalized(_ sentence: String) -> String {
        var words = sentence.lowercased().split { !$0.isLetter && !$0.isNumber }
        if words.count > 1, words.first == "superdive" { words.removeFirst() }
        if words.count > 1, let first = words.first, first == "please" || first == "palun" { words.removeFirst() }
        if words.count > 1, let last = words.last, last == "please" || last == "palun" { words.removeLast() }
        return words.joined(separator: " ")
    }

    /// `sentence` without the "type" it starts with, starting with a capital when it did.
    static func afterTypeWord(_ sentence: String) -> String? {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let gap = trimmed.firstIndex(where: { !$0.isLetter }),
              typeWords.contains(trimmed[..<gap].lowercased()[...]) else { return nil }
        let rest = trimmed[gap...].drop { !$0.isLetter && !$0.isNumber }
        guard let first = rest.first else { return nil }
        return trimmed.first?.isUppercase == true ? first.uppercased() + rest.dropFirst() : String(rest)
    }

    private static let pronouns: Set<String> = [
        "it", "this", "that", "these", "those", "them", "him", "her", "me", "a word", "the word", "word", "words",
        "see", "seda", "selle", "need", "neid", "teda", "sõna",
    ]

    /// The name in "add Haugas to my words", as it was heard; "lisa minu sõnadesse Haugas" too. Nil when it isn't one
    /// short name.
    static func word(in sentence: String, verb: String, places: [String]) -> String? {
        var rest = sentence.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        func dropEnd() { while let last = rest.last, " .!,".contains(last) { rest.removeLast() } }
        dropEnd()
        for please in [" please", " palun"] {
            if let range = rest.range(of: please, options: [.caseInsensitive, .backwards, .anchored]) { rest = rest[..<range.lowerBound] }
        }
        dropEnd()
        guard let start = rest.range(of: verb + " ", options: .caseInsensitive) else { return nil }
        rest = rest[start.upperBound...]
        for place in places {
            var name: Substring?
            if let end = rest.range(of: " " + place, options: [.caseInsensitive, .backwards, .anchored]) {
                name = rest[..<end.lowerBound]
            } else if let front = rest.range(of: place + " ", options: [.caseInsensitive, .anchored]) {
                name = rest[front.upperBound...]
            }
            guard let name else { continue }
            let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: " \"\u{201C}\u{201D}\u{201E}'\u{2019},.:"))
            guard (1...50).contains(clean.count), clean.split(separator: " ").count <= 5, clean.contains(where: \.isLetter),
                  !clean.contains("="), !clean.contains(where: \.isNewline), !pronouns.contains(clean.lowercased()) else { return nil }
            return clean
        }
        return nil
    }
}
