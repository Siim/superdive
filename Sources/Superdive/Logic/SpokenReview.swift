import Foundation
import enum SuperdiveCore.ReviewHand
import enum SuperdiveCore.SpokenControl
import struct SuperdiveCore.Step
import enum SuperdiveCore.StepKind
import enum SuperdiveCore.VoiceActivity
import enum SuperdiveCore.VoiceBargeInPolicy
import enum SuperdiveCore.VoiceMode
import enum SuperdiveCore.WakePhrase

/// A review card on screen, as it can be answered by voice.
///
/// Saying no is easy and saying yes is not. A refusal in any of its usual forms declines the card. Only the card's own
/// verb ("send it") or "approve", as everything that was said, goes ahead: never "yes" or "ok", which people say all the
/// time, and never a question or a sentence with more in it. Either counts only when it was said to this card: begun once
/// the card had been up long enough to be read, while Superdive wasn't talking, and not by the computer's speakers. What
/// can't be taken back (`ReviewHand`) needs a click, and a sentence that comes close never goes ahead: the card says what
/// to say.
struct SpokenReview: Equatable, Sendable {
    /// The Guard's request number: the answer goes to that request or to none (`ReviewGate.answer(_:request:)`).
    let request: Int
    let verb: Verb
    /// Why only a click approves it. Voice can still decline it.
    let hand: ReviewHand?
    /// When the card came on screen.
    let shownAt: ContinuousClock.Instant

    /// What the card's approve button does, by the words that say it.
    enum Verb: Equatable, Sendable {
        case send, post, submit, delete, bringForward
        case click, press, type, open, drag
        /// Something with no short verb of its own (a `mac` step), or that is never approved by voice.
        case other

        /// What approves it besides "approve", in English and Estonian, lowercased. The first of each is what the card says.
        var english: [String] {
            switch self {
            case .send: ["send it", "send", "send email", "send the email", "send message", "send the message"]
            case .post: ["post it", "post"]
            case .submit: ["submit it", "submit"]
            case .delete: ["delete it", "delete"]
            case .bringForward: ["bring it forward", "bring forward"]
            case .click: ["click it"]
            case .press: ["press it"]
            case .type: ["type it"]
            case .open: ["open it"]
            case .drag: ["drag it"]
            case .other: []
            }
        }

        var estonian: [String] {
            switch self {
            case .send: ["saada ära", "saada", "saada see ära", "saada kiri ära", "saada kiri", "saada sõnum ära", "saada sõnum"]
            case .post: ["postita", "postita see"]
            case .submit: ["esita", "esita see"]
            case .delete: ["kustuta ära", "kustuta", "kustuta see", "kustuta see ära"]
            case .bringForward: ["too ette", "too see ette"]
            case .click, .press, .type, .open, .drag, .other: []
            }
        }
    }

    /// How long a card is up before an answer can be to it: less, and the words were begun before it could be read.
    static let readTime: Duration = .milliseconds(700)

    /// `summary` is what the card shows for `step`; `hand` what the Pilot knows of it. What the card itself shows adds to
    /// that, so the two never disagree on a payment, sensitive data or a call.
    init(request: Int, summary: ReviewSummary, step: Step, hand: ReviewHand?, bringsForward: Bool = false,
         place: ReviewPlace? = nil, shownAt: ContinuousClock.Instant) {
        self.request = request
        self.shownAt = shownAt
        verb = bringsForward ? .bringForward : Self.verb(summary: summary, step: step)
        self.hand = hand ?? Self.hand(summary: summary, step: step, place: place, bringsForward: bringsForward)
    }

    init(request: Int, verb: Verb, hand: ReviewHand? = nil, shownAt: ContinuousClock.Instant) {
        self.request = request
        self.verb = verb
        self.hand = hand
        self.shownAt = shownAt
    }

    private static func verb(summary: ReviewSummary, step: Step) -> Verb {
        // The button's words, which the user reads off the card.
        switch summary.approve.split(separator: " ").first?.lowercased() {
        case "send": return .send
        case "post": return .post
        case "submit": return .submit
        case "delete": return .delete
        default: break
        }
        switch step.kind {
        case .click: return .click
        case .key: return .press
        case .type: return .type
        case .openApp: return .open
        case .drag: return .drag
        default: return .other
        }
    }

    private static let callWords: Set<String> = ["call", "dial", "facetime", "helista", "videokõne"]

    private static func hand(summary: ReviewSummary, step: Step, place: ReviewPlace?, bringsForward: Bool) -> ReviewHand? {
        guard !bringsForward else { return nil }
        if summary.approve == "Pay" || place?.isPaymentPage == true { return .payment }
        if summary.approve == "Delete", (place?.selectedItems ?? 0) > 1 { return .severalItems }
        if !summary.sensitiveFindings.isEmpty { return .secret }
        if summary.rows.contains(where: { $0.label == "Warning" }) { return .offScope }
        // What is typed doesn't call anyone; a control does.
        if step.kind != .type, VoiceRouting.words(step.target ?? "").contains(where: callWords.contains) { return .call }
        return nil
    }

    // MARK: Answers

    /// What a sentence is to the card.
    enum Answer: Equatable, Sendable {
        case approve
        case decline
        /// Meant for the card, but not taken: the card says what to say. `holds`: it said no, or may have, so nothing goes
        /// ahead by itself any more.
        case ask(notice: String, holds: Bool)
        /// Not an answer: it goes the way it does with no card. `holds`: it speaks against going ahead ("no, change the
        /// subject first"), so the countdown ends.
        case none(holds: Bool)
    }

    /// How a sentence was heard.
    struct Hearing: Equatable, Sendable {
        var mode: VoiceMode = .openMic
        /// Talk committed it: the user pressed a key to say it.
        var explicit = false
        var said = SentenceClock.Said()
        /// Superdive was talking at some point since the sentence began.
        var superdiveSpoke = false
        /// The speakers played lately with nothing cancelling them on the microphone.
        var speakersMayEcho = false
        /// A call is on: a whole "send it" is as likely said to someone else.
        var inCall = false
        /// Sentences said before it are still being checked, or what was typed in front of it says no or wait: it isn't
        /// all that was said.
        var hasMore = false

        /// Talk was pressed for it, so nobody else's words came in by themselves.
        var asked: Bool { explicit || mode == .pushToTalk }
    }

    func answer(to sentence: String, heard: Hearing) -> Answer {
        let named = WakePhrase.request(in: sentence)
        let text = named ?? sentence
        let inTime = heard.said.began.map { $0 >= shownAt + Self.readTime } ?? false
        let counts = inTime && !heard.superdiveSpoke && (heard.asked || !heard.speakersMayEcho)
        var reading = Self.reading(of: text, verb: verb)
        // The name takes the punctuation after the words with it: "Superdive, send it?" is still a question.
        if reading == .approval, !Self.isStatement(sentence) { reading = .nearly }
        switch reading {
        case .refusal:
            if counts { return .decline }
            // "Cancel" stops the task at any moment, also when it can't be this card's answer.
            if SpokenControl.parse(text) != nil { return .none(holds: true) }
            return .ask(notice: HUDCopy.sayAgain(refusal(in: text)), holds: true)
        case .approval:
            // With the wake phrase, only what starts with the name is for Superdive.
            if heard.mode == .wakePhrase, named == nil, !heard.explicit { return .none(holds: false) }
            if let hand { return .ask(notice: HUDCopy.needsClick(hand), holds: false) }
            if heard.inCall, !heard.asked { return .ask(notice: HUDCopy.answerOnCall, holds: false) }
            guard counts, heard.said.alone || heard.asked, !heard.hasMore else {
                return .ask(notice: HUDCopy.sayAgain(approval(in: text)), holds: false)
            }
            return .approve
        case .nearly:
            if heard.mode == .wakePhrase, named == nil, !heard.explicit { return .none(holds: false) }
            return .ask(notice: hand.map(HUDCopy.needsClick) ?? HUDCopy.sayToApprove(approval(in: text)), holds: false)
        case .against: return .none(holds: true)
        case .other: return .none(holds: false)
        }
    }

    // MARK: Words

    /// The words that approve and decline it, for the card to show: in Estonian when that is the voice language.
    func words(estonian: Bool) -> (approve: String, decline: String) {
        let approve = estonian ? verb.estonian.first ?? "kinnita" : shownEnglish
        guard verb == .bringForward else { return (approve, estonian ? "ei" : "no") }
        return (approve, estonian ? "mitte praegu" : "not now")
    }

    /// "Click it" would read as a command on a card that says what is clicked: those say "approve".
    private var shownEnglish: String {
        switch verb {
        case .send, .post, .submit, .delete, .bringForward: verb.english[0]
        case .click, .press, .type, .open, .drag, .other: "approve"
        }
    }

    private func approval(in text: String) -> String { words(estonian: Self.isEstonian(text)).approve }
    private func refusal(in text: String) -> String { words(estonian: Self.isEstonian(text)).decline }

    enum Reading: Equatable, Sendable {
        case approval
        case refusal
        /// "Yes", "ok", "go ahead", "send it, please", "send it?": a yes, but not one that goes ahead.
        case nearly
        /// More than an answer, with a no, a wait or a change in it.
        case against
        case other
    }

    /// Whether `text` is a no and nothing else, to whichever card.
    static func refuses(_ text: String) -> Bool { reading(of: text, verb: .other) == .refusal }

    /// What `text` says to a card for `verb`, whole sentence only.
    static func reading(of text: String, verb: Verb) -> Reading {
        // A sound tag ("(laughs)") is no word, but only a no may come with one.
        let words = words(text), spoken = Self.words(VoiceBargeInPolicy.stripNonSpeechAnnotations(text))
        guard !spoken.isEmpty else { return .other }
        if isRefusal(spoken) { return .refusal }
        let approvals = Set(["approve", "kinnita", "kiida heaks"] + verb.english + verb.estonian)
        let phrase = words.joined(separator: " ")
        let clauses = clauses(text)
        if approvals.contains(phrase), clauses.count == 1 { return isStatement(text) ? .approval : .nearly }
        // "Saada, ära": "send, don't", not "saada ära".
        if clauses.count > 1, clauses.last == ["ära"] { return .against }
        let rest = spoken.filter { !courtesies.contains($0) }.joined(separator: " ")
        if approvals.contains(rest) || nearlies.contains(rest) { return .nearly }
        if !Set(spoken).isDisjoint(with: against) { return .against }
        // "Thanks" is no yes; "ok" is.
        return rest.isEmpty && !Set(spoken).isDisjoint(with: ["ok", "okay", "okei"]) ? .nearly : .other
    }

    /// The parts a pause in it, written as punctuation, divides `text` into.
    private static func clauses(_ text: String) -> [[String]] {
        text.split { !$0.isLetter && !$0.isNumber && !$0.isWhitespace && !"'\u{2019}\u{2018}".contains($0) }
            .map { words(String($0)) }.filter { !$0.isEmpty }
    }

    /// Whether what may be the speakers' words, or Superdive's own, says no: nothing goes ahead by itself after it.
    static func mayRefuse(_ text: String) -> Bool {
        let words = words(text)
        return isRefusal(words) || !Set(words).isDisjoint(with: against)
    }

    /// Lowercased words. "Don’t" is one word, however its apostrophe is written.
    private static func words(_ text: String) -> [String] {
        VoiceRouting.words(text.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'"))
    }

    /// Said as a whole statement: not asked, and not trailing off into more ("Send it…").
    private static func isStatement(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, last.isLetter || last == "." || last == "!" else { return false }
        return !trimmed.contains("?") && !trimmed.contains("…") && !trimmed.contains("..")
    }

    private static func isRefusal(_ words: [String]) -> Bool {
        let core = words.filter { !courtesies.contains($0) || $0 == "now" || $0 == "nüüd" }
        guard !core.isEmpty else { return false }
        if refusals.contains(core.joined(separator: " ")) { return true }
        // "No, no, don't send it yet": noes, then maybe one thing not to do.
        var rest = core[...]
        while let first = rest.first, noes.contains(first) { rest = rest.dropFirst() }
        if rest.isEmpty || refusals.contains(rest.joined(separator: " ")) { return true }
        if rest.count >= 2, rest.prefix(2).elementsEqual(["do", "not"]) {
            rest = rest.dropFirst(2)
        } else if let first = rest.first, donts.contains(first) {
            rest = rest.dropFirst()
        } else if let first = rest.first, cancels.contains(first) {
            return rest.dropFirst().allSatisfy(objects.contains)
        } else {
            // "Ei saada" ("not sending") has its verb right after the no.
            return core.first == "ei" && core.count == 2 && deeds.contains(core[1])
        }
        guard let deed = rest.first else { return true }
        return deeds.contains(deed) && rest.dropFirst().allSatisfy(objects.contains)
    }

    private static let noes: Set<String> = ["no", "nope", "nah", "ei"]
    private static let donts: Set<String> = ["don't", "dont", "never", "ära", "ärge"]
    private static let cancels: Set<String> = ["cancel", "decline", "reject", "tühista", "keeldu", "loobu"]
    private static let refusals: Set<String> = [
        "no thanks", "no thank you", "no way", "not now", "not yet", "absolutely not", "leave it", "skip it",
        "ei aitäh", "ei taha", "ei ole vaja", "pole vaja", "mitte praegu", "mitte veel", "mitte nüüd", "jäta", "jäta ära",
        "jäta see", "jäta vahele",
    ]
    /// What a card's step may do, for "don't … it".
    private static let deeds: Set<String> = [
        "send", "post", "submit", "delete", "remove", "pay", "buy", "order", "click", "press", "type", "open", "drag", "do",
        "bring", "approve", "confirm", "call", "share", "publish", "go",
        "saada", "postita", "esita", "kustuta", "eemalda", "maksa", "osta", "telli", "klõpsa", "kliki", "vajuta", "trüki",
        "tipi", "ava", "lohista", "tee", "too", "kinnita", "helista", "jaga", "avalda",
    ]
    private static let objects: Set<String> = [
        "it", "that", "this", "them", "the", "email", "mail", "message", "post", "file", "anything", "yet", "now", "forward",
        "ahead", "to", "front",
        "seda", "see", "neid", "midagi", "kirja", "kiri", "meili", "sõnumit", "sõnum", "faili", "fail", "veel", "praegu", "nüüd",
        "ära", "ette",
    ]
    /// Said around an answer without changing it.
    private static let courtesies: Set<String> = [
        "please", "now", "just", "oh", "um", "uh", "well", "so", "then", "okay", "ok", "hey", "superdive", "thanks", "you",
        "thank",
        "palun", "nüüd", "siis", "noh", "oi", "okei", "kuule", "aitäh",
    ]
    /// With one of these in it, a sentence that isn't an answer is no reason to go ahead either.
    private static let against: Set<String> = [
        "no", "nope", "not", "don't", "dont", "never", "wait", "stop", "hold", "cancel", "change", "instead", "actually",
        "wrong", "before", "first",
        "ei", "ära", "ärge", "mitte", "oota", "peata", "tühista", "muuda", "hoopis", "tegelikult", "vale", "enne",
    ]
    private static let nearlies: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "right", "fine", "do it", "yes do it", "go", "go ahead", "go on", "go for it",
        "yes go ahead", "continue", "proceed", "confirm", "confirm it", "accept", "allow", "allow it", "approve it", "approved",
        "yes send it", "yes post it", "yes delete it", "yes approve", "sounds good", "looks good", "looks good send it",
        "jah", "jaa", "jep", "tee ära", "tee seda", "jätka", "lase käia", "mine edasi", "luba", "luba see", "nõus", "olen nõus", "sobib",
        "olgu", "hästi", "jah saada", "jah saada ära", "jah kustuta", "jah kinnita", "kinnitan",
    ]

    private static func isEstonian(_ text: String) -> Bool {
        let spoken = Set(words(text))
        return !spoken.isDisjoint(with: estonianWords)
    }

    private static let estonianWords: Set<String> = [
        "ei", "ära", "ärge", "jah", "jaa", "jep", "saada", "postita", "esita", "kustuta", "kinnita", "kinnitan", "kiida", "too",
        "tühista", "mitte", "jäta", "pole", "tee", "luba", "nõus", "sobib", "olgu", "hästi", "okei", "palun", "jätka", "keeldu",
        "loobu", "lase", "mine",
    ]
}

/// When the sentence being said began, from the microphone's voice activity (`Ears.voice`) and the commits: a review card's
/// answer only counts when it was begun after the card came up. Unknown is nil, which never counts.
struct SentenceClock: Equatable, Sendable {
    struct Said: Equatable, Sendable {
        /// The onset of its first word.
        var began: ContinuousClock.Instant?
        /// Nothing was said just before it: it isn't the end of a sentence cut in two by a pause ("I wouldn't … send it").
        var alone = false
    }

    /// Voices this far apart with no words between them are two sentences: a cough before it doesn't begin one.
    static let gap: Duration = .seconds(1)
    /// Scribe ends a turn after this much silence at the latest, so a sentence this long after another isn't its end.
    static let standsAlone: Duration = .milliseconds(1500)

    private var began: ContinuousClock.Instant?
    private var lastStart: ContinuousClock.Instant?
    private var lastStop: ContinuousClock.Instant?
    private var speaking = false
    /// When the last sentence's voice ended.
    private(set) var previousEnd: ContinuousClock.Instant?

    mutating func heard(_ event: VoiceActivity, wordsShowing: Bool) {
        switch event {
        case .speechStarted(let at):
            speaking = true
            lastStart = at
            let rested = lastStop.map { $0.duration(to: at) >= Self.gap } ?? false
            if began == nil || (rested && !wordsShowing) { began = at }
        case .speechStopped(let at):
            speaking = false
            lastStop = at
        case .gateOpened, .gateClosed:
            break
        }
    }

    /// The sentence was committed, or its words were lost: when it began. What is still being said is the next one's, begun
    /// no later than the voice last came on.
    mutating func finished() -> Said {
        let alone = began.map { began in previousEnd.map { $0.duration(to: began) >= Self.standsAlone } ?? true } ?? false
        let said = Said(began: began, alone: alone)
        previousEnd = speaking ? lastStart : lastStop
        began = speaking ? lastStart : nil
        return said
    }
}
