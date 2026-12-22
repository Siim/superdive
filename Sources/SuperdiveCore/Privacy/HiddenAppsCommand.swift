import Foundation

/// "Hide Signal from Superdive", "stop hiding Signal", in English and Estonian.
///
/// Only sentences that say from whom to hide count as hiding: "hide Signal" alone is macOS's own Hide. "Stop hiding X"
/// and "unhide X" don't have to, since X must be on the list for them to mean anything. `saysSuperdive`: the sentence
/// names Superdive ("from yourself" doesn't), so it can't mean anything else; the caller lets one that doesn't go on as
/// an ordinary request when its name is no app of the user's.
public enum HiddenAppsCommand: Sendable, Equatable {
    /// Hide the app called this; nil: the app in front ("hide this app from Superdive").
    case hide(String?, saysSuperdive: Bool)
    /// Show the app called this again.
    case show(String, saysSuperdive: Bool)
    /// "Which apps are hidden from Superdive?"
    case list

    public static func parse(_ utterance: String) -> HiddenAppsCommand? {
        // Every partial that holds still comes through here: most sentences end at this check.
        let lowered = utterance.lowercased()
        guard cues.contains(where: lowered.contains) else { return nil }
        var words = lowered
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .split { $0.isWhitespace || ",!?;:\"“”„".contains($0) }
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".'")) }
            .filter { !$0.isEmpty }
        words = joiningName(words)
        words = strippingFillers(words)
        guard words.count >= 2, words.count <= 14 else { return nil }
        if lists.contains(words.joined(separator: " ")) { return .list }
        let saysSuperdive = words.contains { $0.hasPrefix("superdive") }
        for form in hideForms {
            guard let name = form.name(in: words).map(withoutAgain) else { continue }
            if pointsAtFront.contains(name) || (saysSuperdive && pronouns.contains(name)) {
                return .hide(nil, saysSuperdive: saysSuperdive)
            }
            return isName(name) ? .hide(name, saysSuperdive: saysSuperdive) : nil
        }
        for form in showForms {
            guard let name = form.name(in: words).map(withoutAgain) else { continue }
            return isName(name) ? .show(name, saysSuperdive: saysSuperdive) : nil
        }
        return nil
    }

    // MARK: Forms

    /// A sentence as words around one name: "…" stands for the name, "~" for Superdive in any form ("superdive'i"),
    /// "(x)" for a word that may be left out.
    private struct Form: Sendable {
        let parts: [Substring]
        init(_ text: String) { parts = text.split(separator: " ") }

        func name(in words: [String]) -> String? { match(parts[...], words[...]) }

        private func match(_ parts: ArraySlice<Substring>, _ words: ArraySlice<String>) -> String? {
            guard let part = parts.first else { return words.isEmpty ? "" : nil }
            let rest = parts.dropFirst()
            if part == "…" {
                // The shortest name after which the rest of the sentence fits.
                guard !words.isEmpty else { return nil }
                for length in 1...words.count where match(rest, words.dropFirst(length)) != nil {
                    return words.prefix(length).joined(separator: " ")
                }
                return nil
            }
            if part.hasPrefix("(") {
                if let first = words.first, first == part.dropFirst().dropLast(), let name = match(rest, words.dropFirst()) {
                    return name
                }
                return match(rest, words)
            }
            guard let first = words.first, part == "~" ? isSuperdive(first) : first == part else { return nil }
            return match(rest, words.dropFirst())
        }
    }

    private static let hideForms: [Form] = [
        "hide … from ~", "always hide … from ~", "keep … hidden from ~", "keep hiding … from ~",
        "never show … to ~", "don't show … to ~", "dont show … to ~", "do not show … to ~", "don't ever show … to ~",
        "stop showing … to ~", "don't let ~ see …", "dont let ~ see …", "do not let ~ see …", "never let ~ see …",
        "peida (ära) … ~ eest (ära)", "peida (ära) ~ eest (ära) …", "varja … ~ eest", "varja ~ eest …",
        "ära (enam) (kunagi) näita … ~ (enam) (kunagi)", "ära (enam) (kunagi) näita ~ …",
        "ära (enam) lase ~ … näha", "ära (enam) lase ~ näha …",
    ].map(Form.init)

    private static let showForms: [Form] = [
        "stop hiding … from ~", "stop hiding …", "don't hide … from ~ (anymore)", "dont hide … from ~ (anymore)",
        "do not hide … from ~ (anymore)", "don't hide … anymore", "dont hide … anymore", "do not hide … anymore",
        "unhide … from ~", "unhide … for ~", "unhide …",
        "show … to ~ again", "show … to ~", "let ~ see … again", "let ~ see …",
        "lõpeta … peitmine ~ eest", "lõpeta … peitmine", "lõpeta … varjamine ~ eest", "lõpeta … varjamine",
        "ära enam peida … ~ eest", "ära peida … ~ eest (enam)", "ära peida … enam ~ eest", "ära peida ~ eest (enam) …",
        "ära enam peida …", "ära peida enam …", "ära peida … enam",
        "näita … ~ (jälle) (uuesti)", "näita (jälle) (uuesti) ~ …", "luba ~ … (jälle) (uuesti) näha",
        "luba ~ (jälle) (uuesti) näha …", "lase ~ … (jälle) (uuesti) näha", "lase ~ (jälle) (uuesti) näha …",
    ].map(Form.init)

    private static let lists: Set<String> = [
        "which apps are hidden from superdive", "what apps are hidden from superdive", "what is hidden from superdive",
        "what's hidden from superdive", "which apps do i hide from superdive", "list the apps hidden from superdive",
        "list apps hidden from superdive", "which apps are hidden from you", "what apps are hidden from you",
        "millised rakendused on superdive'i eest peidetud", "mis rakendused on superdive'i eest peidetud",
        "millised äpid on superdive'i eest peidetud", "mis äpid on superdive'i eest peidetud",
        "mis on superdive'i eest peidetud", "millised rakendused on peidetud superdive'i eest",
        "millised rakendused on sinu eest peidetud", "mis rakendused on sinu eest peidetud",
    ]

    /// Each form has one of these, so any other sentence is done with after a few substring checks.
    private static let cues = ["hid", "superdive", "super dive", "superdrive", "yourself", "peida", "peitmine", "varja"]

    /// Superdive as the user calls it when talking about it or to it, in the cases the Estonian forms need. Speech
    /// recognition writes "superdive'i", "superdivei" and "superdive i"; `joiningName` has joined "super dive".
    private static func isSuperdive(_ word: String) -> Bool {
        if ["you", "yourself", "sinu", "enda", "enese", "sulle", "endale", "sul", "endal"].contains(word) { return true }
        guard word.hasPrefix("superdive") else { return false }
        return ["", "i", "il", "ile", "le", "l"].contains(word.dropFirst("superdive".count).replacingOccurrences(of: "'", with: ""))
    }

    private static func joiningName(_ words: [String]) -> [String] {
        var joined: [String] = []
        for word in words {
            if let last = joined.last, last == "super", word.hasPrefix("dive") || word.hasPrefix("drive") {
                joined[joined.count - 1] = "superdive" + word.dropFirst(word.hasPrefix("dive") ? 4 : 5)
            } else if let last = joined.last, last == "superdive", ["i", "ile", "il"].contains(word) {
                joined[joined.count - 1] = "superdive'" + word
            } else if word.hasPrefix("superdrive") {
                joined.append("superdive" + word.dropFirst("superdrive".count))
            } else {
                joined.append(word)
            }
        }
        return joined
    }

    private static let leading: Set<String> = [
        "superdive", "hey", "hi", "ok", "okay", "please", "now", "just", "and", "palun", "kuule", "hei", "nüüd", "okei",
    ]
    private static let trailing: Set<String> = [
        "please", "now", "thanks", "palun", "nüüd", "aitäh", "okei", "okay", "ok",
    ]
    private static let askingFirst = [["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["kas", "saad"],
                                      ["kas", "sa", "saad"], ["i", "want", "you", "to"]]

    private static func strippingFillers(_ words: [String]) -> [String] {
        var words = words[...]
        while true {
            if let phrase = askingFirst.first(where: { words.starts(with: $0) }) {
                words = words.dropFirst(phrase.count)
            } else if let first = words.first, leading.contains(first) {
                words = words.dropFirst()
            } else if let last = words.last, trailing.contains(last) {
                words = words.dropLast()
            } else {
                // "any more" as the forms spell it.
                if words.suffix(2).elementsEqual(["any", "more"]) { return words.dropLast(2) + ["anymore"] }
                return Array(words)
            }
        }
    }

    // MARK: Names

    /// "This app": the one in front.
    private static let pointsAtFront: Set<String> = [
        "this app", "this application", "this window", "the current app", "the front app", "the app in front",
        "see rakendus", "see äpp", "see aken", "seda rakendust", "seda äppi", "seda akent", "praegune rakendus",
        "praegust rakendust",
    ]
    /// The same, when the sentence names Superdive.
    private static let pronouns: Set<String> = ["this", "see", "seda"]

    /// Words that can't be an app's name: the sentence means something else ("hide it from you").
    private static let notNames: Set<String> = [
        "it", "that", "them", "him", "her", "me", "us", "everything", "nothing", "something", "anything", "yourself",
        "superdive", "the", "this", "see", "seda", "neid", "teda", "mind", "meid", "kõike", "kõik", "midagi", "ennast", "end",
    ]

    private static func isName(_ name: String) -> Bool { !name.isEmpty && !notNames.contains(name) }

    /// "Signalit jälle" and "jälle Signalit": the word belongs to the sentence, wherever in it people put it.
    private static func withoutAgain(_ name: String) -> String {
        let again: Set<Substring> = ["again", "jälle", "uuesti", "enam", "ära"]
        var words = name.split(separator: " ")[...]
        while let last = words.last, again.contains(last) { words.removeLast() }
        while let first = words.first, again.contains(first) { words.removeFirst() }
        return words.joined(separator: " ")
    }

    /// The names in what was said, best first: "signal" for "the signal app", and in Estonian without its case ending
    /// ("signali", "signalit", "signal'it"), since the app's own name comes without one.
    public static func spellings(of name: String) -> [String] {
        var words = name.split(separator: " ").map(String.init)
        if words.first == "the" { words.removeFirst() }
        if let last = words.last, words.count > 1, ["app", "application", "rakendus", "rakendust", "rakenduse", "äpp", "äppi", "äpi"].contains(last) {
            words.removeLast()
        }
        let base = words.joined(separator: " ")
        var found = [base]
        for ending in ["'it", "'i", "'d", "'t", "it", "i", "d", "t"] where base.hasSuffix(ending) && base.count - ending.count >= 3 {
            let stem = String(base.dropLast(ending.count))
            if !found.contains(stem) { found.append(stem) }
        }
        return found
    }

    /// "signal and whatsapp" as two names; nil when it is one.
    public static func several(_ name: String) -> [String]? {
        let words = name.split(separator: " ").map(String.init)
        let parts = words.split { ["and", "ja", "ning", "&"].contains($0) }.map { $0.joined(separator: " ") }
        return parts.count > 1 ? parts : nil
    }
}
