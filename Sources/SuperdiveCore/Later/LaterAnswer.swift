import Foundation

/// What the user says, or types, to a schedule that is about to start. Only a sentence that is nothing else: "no, open Mail"
/// and "stop the music" are requests of their own.
public enum LaterAnswer: Sendable, Equatable {
    case start
    /// "Stop", "cancel", "skip", "no", "don't do that", "ei, ära tee": not this time.
    case skip
    /// "Wait", "not now", "not right now", "hiljem": later, and not never. `until`: when, if that was said ("not now, in an
    /// hour").
    case later(until: Date?)

    public init?(_ text: String, now: Date = .now, calendar: Calendar = .current) {
        let text = WakePhrase.request(in: text) ?? text
        // Whatever stops or pauses a task is for the schedule, as there is no task to do it to yet.
        switch SpokenControl.parse(text) {
        case .stop: self = .skip
        case .pause: self = .later(until: nil)
        case .resume: return nil
        case nil:
            // "Don't I have a meeting now?"
            guard !text.hasSuffix("?") else { return nil }
            let words = LaterWords(text.replacingOccurrences(of: "…", with: " ")).keys.filter { !Self.courtesies.contains($0) }
            guard let answer = Self.read(words[...], now: now, calendar: calendar) else { return nil }
            self = answer
        }
    }

    private static func read(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> LaterAnswer? {
        guard words.count > 0, words.count <= 14 else { return nil }
        if starts.contains(words.joined(separator: " ")) { return .start }
        // "I don't want it now", "ma ei taha"
        let isMine = words.count > 1 && ["i", "we", "ma", "me"].contains(words.first) && words.dropFirst().first.map { donts.contains($0) || $0 == "ei" } == true
        let words = withoutItsReason(isMine ? words.dropFirst() : words)
        if let answer = refusal(words) { return answer }
        // "Not now, in an hour", "wait ten minutes", "tee seda homme kell üheksa"
        for start in words.indices {
            guard let date = date(words[start...], now: now, calendar: calendar) else { continue }
            return putsOff(words[..<start]) ? .later(until: date) : nil
        }
        return nil
    }

    // MARK: Refusing

    /// "No", "not right now", "don't start it yet", "jäta täna vahele", from its parts: what refuses, and around it nothing but
    /// what it is about, now or later. Every word has to be one of these.
    private static func refusal(_ words: ArraySlice<String>) -> LaterAnswer? {
        let rest = words.drop(while: noes.contains)
        let saysNo = rest.count < words.count
        guard let first = rest.first else { return saysNo ? .skip : nil }
        // "No need", "no way", "ei ole vaja", "ei taha"
        if (saysNo ? needless : ["pole vaja", "pole tarvis"]).contains(rest.joined(separator: " ")) { return .skip }
        guard rest.allSatisfy(known.contains) else { return nil }
        // "Ei praegu", "ei tee seda". An English "no" ends before the rest ("no, start it now").
        let isNegative = rest.contains(where: nots.contains) || words.first == "ei" && (deeds.contains(first) || nows.contains(first)) || rest.last == "ei"
        let saysNow = rest.contains(where: nows.contains), saysToday = rest.contains(where: todays.contains)
        // "Later", "skip it for now", "put it off", "lükka edasi"
        if rest.contains(where: laters.contains) || [("for", saysNow), ("put", rest.contains("off")), ("lükka", rest.contains("edasi"))].contains(where: { rest.contains($0) && $1 }) {
            return .later(until: nil)
        }
        if rest.contains(where: skips.contains) { return .skip }
        guard isNegative else { return nil }
        // "Not that one", "mitte see" is about another. "Don't" and "ära" need nothing more.
        guard saysNow || saysToday || rest.contains(where: deeds.contains) || rest.contains(where: donts.contains) else { return nil }
        return saysNow && !saysToday ? .later(until: nil) : .skip
    }

    /// "Not now | I'm in a meeting", "mitte praegu | mul on koosolek". "No, I want you to …" is a request.
    private static func withoutItsReason(_ words: ArraySlice<String>) -> ArraySlice<String> {
        guard let index = words.indices.dropFirst().first(where: { reasons.contains(words[$0]) }), refusal(words[..<index]) != nil,
              !words[index...].contains(where: wishes.contains) else { return words }
        return words[..<index]
    }

    // MARK: When, then

    /// The time these words are: "in an hour", "ten minutes", "tunni pärast", "until five", "tomorrow" (at this hour).
    private static func date(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> Date? {
        let isUntil = words.first.map(["until", "till", "kuni"].contains) == true
        let said = (isUntil || words.first == "for" ? words.dropFirst() : words).joined(separator: " ")
        // "Wait ten minutes", "oota kümme minutit". "Give me five" isn't five o'clock.
        for text in [said, "in " + said, said + " pärast"] + (isUntil ? ["at " + said] : []) {
            guard case .once(let date, let timed)? = SpokenTime.whole(text, now: now, calendar: calendar) else { continue }
            if timed { return date }
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: date).day ?? 0
            return days > 0 ? calendar.date(byAdding: .day, value: days, to: now) : nil
        }
        return nil
    }

    /// Whether what stands before a time asks to do it then: "not now | in an hour", "do it | tomorrow", "wait | ten minutes".
    private static func putsOff(_ words: ArraySlice<String>) -> Bool {
        guard !words.isEmpty else { return false }
        if words.allSatisfy({ waits.contains($0) }) || words.allSatisfy(noes.contains) { return true }
        if case .later? = refusal(words) { return true }
        let rest = words.drop(while: noes.contains)
        // "Not now, do it | in an hour", "cancel, start it | tomorrow"
        let last = rest.lastIndex(where: deeds.contains) ?? rest.startIndex
        guard rest.indices.contains(last), deeds.contains(rest[last]), rest[last...].allSatisfy({ deeds.contains($0) || objects.contains($0) }) else { return false }
        return last == rest.startIndex || refusal(rest[..<last]) != nil && !donts.contains(rest[last - 1]) && !nots.contains(rest[last - 1])
    }

    // MARK: Words

    private static let starts: Set<String> = ["start now", "start it now", "do it now", "start", "go", "alusta", "alusta kohe", "tee kohe"]
    private static let noes: Set<String> = ["no", "nope", "nah", "ei"]
    private static let nots: Set<String> = ["not", "mitte", "don't", "dont", "never", "ära", "ärge", "pole"]
    private static let donts: Set<String> = ["don't", "dont", "never", "ära", "ärge"]
    private static let skips: Set<String> = ["skip", "stop", "cancel", "drop", "leave", "forget", "jäta", "tühista", "peata", "lõpeta", "katkesta", "loobu", "unusta"]
    private static let deeds: Set<String> = ["do", "start", "run", "begin", "launch", "want", "tee", "alusta", "käivita", "hakka", "jooksuta", "taha", "tehke"]
    private static let objects: Set<String> = ["it", "that", "this", "them", "one", "thing", "to", "seda", "see", "selle", "asja", "vahele", "pihta", "peale"]
    /// "Not now" is not never.
    private static let nows: Set<String> = ["now", "yet", "moment", "praegu", "nüüd", "veel", "hetkel", "kohe"]
    /// "Not today" is.
    private static let todays: Set<String> = ["today", "tonight", "time", "once", "täna", "seekord", "õhtul"]
    private static let laters: Set<String> = ["later", "snooze", "postpone", "hiljem", "hiljemaks", "pärast"]
    private static let around: Set<String> = ["right", "just", "at", "the", "for", "but", "and", "maybe", "perhaps", "in", "a", "bit", "lükka", "edasi", "put", "off", "aga", "ja", "vaid", "ehk", "võib-olla", "natuke", "veidi", "parem", "pigem"]
    private static let known = nots.union(noes).union(skips).union(deeds).union(objects).union(nows).union(todays).union(laters).union(around)
    private static let needless: Set<String> = ["need", "need to", "way", "ole vaja", "ole tarvis", "vaja", "tarvis", "soovi"]
    private static let waits: Set<String> = ["wait", "hold", "on", "hang", "pause", "give", "me", "another", "snooze", "for", "it", "oota", "hoia", "anna", "mulle", "veel", "lükka", "see", "seda", "edasi"]
    private static let reasons: Set<String> = ["i'm", "im", "i", "we're", "we", "because", "ma", "mul", "mina", "me", "meil", "olen", "sest"]
    private static let wishes: Set<String> = ["want", "need", "meant", "mean", "said", "instead", "but", "then", "tahan", "tahtsin", "mõtlesin", "ütlesin", "hoopis", "aga", "siis"]
    private static let courtesies: Set<String> = [
        "please", "sorry", "okay", "ok", "oh", "hey", "superdive", "thanks", "thank", "you", "well", "um", "uh", "hmm", "palun", "okei", "kuule", "aitäh", "noh", "oi", "vabandust",
    ]
}
