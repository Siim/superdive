import Foundation

/// What buttons say in Estonian when pressing them can't be undone, for the rules that go by a control's name
/// (`RiskWords`, `SafetyRules`). macOS itself has no Estonian, but websites and Estonian apps do, and nothing else asks
/// about a control that is found by its name.
///
/// Whole words only, in the few forms a button uses, so what is merely about it isn't meant: "Saadetud" (sent),
/// "Tellimused" (orders), "Kinnitatud" (confirmed).
public enum EstonianControls {
    public enum Act: Sendable, Equatable {
        case send, post, share, submit, delete, pay, transfer, restart, logOut
        /// Confirms, signs, replaces and the like.
        case other

        /// Whether it sends what was written, as `RiskWords.sends` means it.
        var sends: Bool { [.send, .post, .submit].contains(self) }
        /// The same, and what else takes something out of the app (`SafetyRules.sendsContent`).
        var sendsContent: Bool { sends || self == .share || self == .transfer }
        var pays: Bool { self == .pay || self == .transfer }
    }

    /// "Kustuta", "Kustutage", "Kustutan", "kustutada", "kustutama": the order, the polite one, "I …", and after another
    /// verb ("Soovin kustutada", "Mine allkirjastama").
    private static func forms(_ verb: String) -> [String] { ["", "ge", "n", "da", "ma"].map { verb + $0 } }

    private static let verbs: [(Act, [String])] = [
        (.send, ["saada", "saatke", "saadan", "saata", "saatma"]),
        (.post, forms("postita") + forms("avalda")),
        (.share, forms("jaga")),
        (.delete, forms("kustuta") + forms("eemalda") + ["prügikasti"]),
        (.pay, ["maksa", "makske", "maksan", "maksta", "maksma", "osta", "ostke", "ostan", "ostma", "tasun", "tasuge", "tasuma", "kassasse"]
            + forms("telli") + forms("anneta")),
        (.restart, forms("taaskäivita")),
        (.other, forms("kinnita") + forms("allkirjasta") + forms("tühjenda") + forms("asenda") + forms("vorminda") + forms("desinstalli")
            + ["hülga", "hüljake", "hülgan", "hüljata", "hülgama"]),
    ]

    /// Two words that say it only together: "Esita" alone is also "Play", "Vormista" also "Format", and "Loobu" "Cancel".
    private static let pairs: [(Act, [String])] = [
        (.submit, ["taotlus", "avaldus", "päring", "ankeet", "vorm", "deklaratsioon", "aruanne", "kaebus", "vastus", "vastused", "küsimus", "pakkumine"]
            .map { "esita \($0)" }),
        (.pay, ["esita tellimus", "kinnita tellimus", "kinnitan tellimuse", "vormista tellimus", "vormistan tellimuse", "vormista ost", "vormista ostu",
                "kinnita makse", "kinnita ost", "soorita makse", "tee makse", "tasu arve", "tasu arved", "tasu kohe", "saada raha"]),
        (.transfer, ["kanna üle", "tee ülekanne", "kinnita ülekanne"]),
        (.logOut, ["logi välja"]),
        (.other, ["kirjuta üle", "vasta kõigile", "loobu tellimusest", "loobu mustandist", "loobu muudatustest", "tühista tellimus", "lõpeta tellimus"]),
    ]

    private static let words = Dictionary(verbs.flatMap { act, words in words.map { ($0, act) } }, uniquingKeysWith: { first, _ in first })
    private static let phrases = Dictionary(pairs.flatMap { act, pairs in pairs.map { ($0, act) } }, uniquingKeysWith: { first, _ in first })
    /// The words that end a pair, so an ordinary word costs one look and no string.
    private static let pairEnds = Set(phrases.keys.compactMap { $0.split(separator: " ").last.map(String.init) })

    /// "Saada" is "send", and also "to get" after a word that takes a verb: "Soovin saada uudiskirja", "Kuidas saada abi".
    private static let getters: Set<String> = [
        "soovin", "soovid", "soovite", "soovib", "sooviks", "soovi", "tahan", "tahad", "tahate", "tahaks", "võin", "võid", "võite", "võimalik", "võimalus",
        "kuidas", "kust", "kus", "et",
    ]

    /// Everything `text` (a control's label, or a step's description of it) says such a button does.
    static func acts(in text: String?) -> [Act] {
        guard let text, !text.isEmpty else { return [] }
        var acts: [Act] = []
        var previous = "", gets = false
        // "Osta.ee" is a website.
        let named = text.utf8.contains(0x2E) ? text.split(whereSeparator: \.isWhitespace).filter { !isAddress($0) }.joined(separator: " ") : text
        _ = RiskWords.forEachLetterToken(in: named) { token in
            defer { previous = token }
            if getters.contains(token) { gets = true }
            // "Ära kustuta" keeps it. ("Saada ära" sends it.)
            guard previous != "ära", previous != "ärge" else { return false }
            if pairEnds.contains(token), let act = phrases["\(previous) \(token)"] { acts.append(act) }
            if let act = words[token], !(gets && token == "saada") { acts.append(act) }
            return false
        }
        return acts
    }

    /// What `text` says such a button does first. Nil for any other control.
    public static func act(of text: String) -> Act? { acts(in: text).first }

    /// A dot between two letters: "osta.ee", never the end of a sentence or "Saada…".
    private static func isAddress(_ word: Substring) -> Bool {
        var beforeDot = false, afterLetter = false
        for character in word {
            if character.isLetter, beforeDot { return true }
            beforeDot = character == "." && afterLetter
            afterLetter = character.isLetter
        }
        return false
    }
}
