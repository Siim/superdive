import Foundation

/// What a whole sentence, said or typed on the phone, answers to the review card that waits on the Mac.
///
/// Only "approve" and "kinnita" approve, alone or with a word of courtesy around them. "Yes", "go ahead" or "sobib" are said
/// all the time, and to anyone: the phone then says what to say. A no is easy, as it is on the Mac.
enum SpokenReviewAnswer: Equatable, Sendable {
    case approve
    /// In words that are about a card: "decline", "don't approve", "keeldu".
    case decline
    /// "No", "cancel", "ei": a no that could as well be the answer to a T3 Code thread.
    case no
    /// A yes that approves nothing, or "approve?" as a question.
    case nearly

    /// Can't be meant for a T3 Code thread, while a card waits.
    var namesTheCard: Bool { self == .approve || self == .decline }

    static func parse(_ utterance: String) -> SpokenReviewAnswer? {
        let tokens = utterance
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
        var slice = tokens[...]
        while let first = slice.first, leadingFillers.contains(first), slice.count > 1 { slice = slice.dropFirst() }
        while let last = slice.last, trailingFillers.contains(last), slice.count > 1 { slice = slice.dropLast() }
        let phrase = slice.joined(separator: " ")
        if declines.contains(phrase) { return .decline }
        if noes.contains(phrase) { return .no }
        if approvals.contains(phrase) { return utterance.contains("?") ? .nearly : .approve }
        return yeses.contains(phrase) ? .nearly : nil
    }

    private static let leadingFillers: Set<String> = [
        "hey", "hi", "ok", "okay", "superdive", "superdrive", "please", "now",
        "palun", "okei", "kuule", "hei",
    ]
    private static let trailingFillers: Set<String> = [
        "please", "now", "thanks", "superdive", "superdrive",
        "palun", "kohe", "aitäh",
    ]
    /// "Approve" and "kinnita", with a yes in front or what is approved after them. Anything more is another sentence.
    private static let approvals: Set<String> = {
        let english = ["", "it", "that", "this", "this one", "step", "the step", "review", "the review", "card", "the card"]
        let estonian = ["", "see", "seda", "ära", "see ära", "samm", "kaart"]
        func phrases(_ yeses: [String], _ verb: String, _ ends: [String]) -> [String] {
            yeses.flatMap { yes in ends.map { [yes, verb, $0].filter { !$0.isEmpty }.joined(separator: " ") } }
        }
        return Set(phrases(["", "yes", "yeah"], "approve", english) + phrases(["", "jah", "jaa"], "kinnita", estonian))
    }()
    private static let declines: Set<String> = [
        "decline", "no decline", "decline it", "decline that", "decline step", "decline review", "reject", "reject it", "deny",
        "don't approve", "dont approve", "do not approve", "don't approve it", "dont approve it", "do not approve it",
        "keeldu", "ei kinnita", "ära kinnita", "ära kinnita seda",
    ]
    private static let noes: Set<String> = [
        "cancel", "no", "no no", "nope", "don't", "dont", "do not", "no don't", "no dont", "don't do it", "dont do it",
        "not", "not yet", "no thank you", "no way",
        "ei", "ei ei", "tühista", "ära tee", "ära luba", "ei taha", "mitte praegu", "mitte veel", "pole vaja", "jäta ära",
    ]
    private static let yeses: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "confirm", "confirm it", "allow", "allow it", "go ahead",
        "yes go ahead", "do it", "yes do it", "proceed", "accept", "approved",
        "kiida heaks", "jah kiida heaks",
        "jah", "jaa", "jep", "okei", "luba", "jah luba", "nõus", "olen nõus", "sobib", "jah sobib", "olgu", "tee ära", "kinnitan",
    ]
}
