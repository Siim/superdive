import Foundation

/// What the user says, or types, to a schedule that is about to start. Only a sentence that is nothing else: "no, open Mail"
/// and "stop the music" are requests of their own.
public enum LaterAnswer: Sendable, Equatable {
    case start
    /// "Stop", "cancel", "skip", "no", "don't do that", "ei, ära tee": not this time.
    case skip
    /// "Wait", "not now", "not right now", "I'm busy", "hiljem": later, and not never. `until`: when, if that was said ("not
    /// now, in an hour").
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
            let whole = LaterWords(text.replacingOccurrences(of: "…", with: " ")), said = Self.withoutItsEnd(whole)
            let words = Self.once(said.keys.filter { !Self.courtesies.contains($0) })
            if Self.wantsItAllTheSame(said) || Self.isAYes(said, isEnded: said.count < whole.count) {
                self = .start
            } else if let answer = Self.read(words[...], now: now, calendar: calendar) {
                self = answer
            } else { return nil }
        }
    }

    /// What a sentence that calls the schedule by its name asks of it.
    public enum Named: Sendable, Equatable {
        case answer(LaterAnswer)
        /// "Cancel the weekly report", "delete this schedule": it goes, and not only this time.
        case delete
    }

    /// The name is what the HUD shows: "skip the weekly report", "don't send it to Anna", "tee aruanne ära". Nil for a sentence
    /// about anything else ("skip this song"), and for one about every time ("stop doing the report every Friday").
    public static func named(_ text: String, _ schedule: Schedule, now: Date = .now, calendar: Calendar = .current) -> Named? {
        let text = WakePhrase.request(in: text) ?? text
        guard let said = LaterGrammar.withoutItsName(text, schedule, calendar: calendar) else { return nil }
        let request = LaterWords(schedule.request).keys, whole = LaterWords(said.text), all = whole.keys.filter { !courtesies.contains($0) }
        let words = all.drop(while: noes.contains), it: Set<String> = ["it", "seda"]
        // "Cancel the report for today" is only today's.
        if let first = words.first, deletes.contains(first), words.count > 1, words.dropFirst().allSatisfy({ it.contains($0) || $0 == "from" }) { return .delete }
        // "Do the report", and all of what the schedule says: it is about to be done, and once is enough.
        if words.count == 2, let first = words.first, ["do", "tee"].contains(first), it.contains(words.last ?? ""), said.isWhole || request.first == first { return .answer(.start) }
        if LaterWords(text).keys.filter({ !courtesies.contains($0) }) == request { return .answer(.start) }
        // "Start the build" while "check the build" counts down is something else. "Start the report now" isn't.
        if words.count == 2, let first = words.first, starting.contains(first), it.contains(words.last ?? ""), request.first.map(starting.contains) != true { return nil }
        // "No report today". "No, the report" isn't clear.
        if all.count > 1, all[0] == "no", all[1] == "it", !whole.pauses[0], once(all).dropFirst(2).allSatisfy(todays.contains) { return .answer(.skip) }
        return LaterAnswer(said.text, now: now, calendar: calendar).map(Named.answer)
    }

    /// "Stop the weekly report", "skip the report" while it is being done.
    public static func stops(_ text: String, _ schedule: Schedule, calendar: Calendar = .current) -> Bool {
        guard let said = LaterGrammar.withoutItsName(WakePhrase.request(in: text) ?? text, schedule, calendar: calendar) else { return false }
        let words = LaterWords(said.text).keys.filter { !courtesies.contains($0) }.drop(while: noes.contains)
        guard words.count == 2, let first = words.first, ["stop", "skip", "peata", "lõpeta", "katkesta"].contains(first), ["it", "seda"].contains(words.last) else { return false }
        // "Skip the tests", with the results still to be sent, corrects it.
        let isOfSeveral = LaterWords(schedule.request).keys.contains(where: LaterGrammar.joiners.contains)
        return first != "skip" || !isOfSeveral || said.isWhole || LaterWords(text).keys.contains("schedule")
    }

    /// "I'm busy", "pole aega": as likely said to somebody in the room. Without the name, whom it was meant for is asked first,
    /// as for any sentence.
    public static func mayBeForOthers(_ text: String) -> Bool {
        busy.contains(LaterWords(text).keys.filter { !courtesies.contains($0) }.joined(separator: " "))
    }

    private static func read(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> LaterAnswer? {
        guard words.count > 0, words.count <= 14 else { return nil }
        let said = words.joined(separator: " ")
        if starts.contains(said) { return .start }
        // "Wait ten minutes" says for how long; "wait a bit" and "anna mulle natuke aega" don't.
        // "Wait for me" is for somebody else.
        let saysABit = words.contains(where: aBit.contains), waiting: Set<String> = ["wait", "hold", "hang", "oota", "hoia"], giving: Set<String> = ["for", "it", "give", "me", "anna", "mulle"]
        let isToWait = words.contains(where: waiting.contains) || saysABit && words.contains(where: ["give", "anna"].contains)
        if busy.contains(said) || isToWait && words.allSatisfy({ word in
            waiting.contains(word) || aBit.contains(word) || ["on", "off", "a", "more", "longer", "veel", "aega", "praegu"].contains(word) || saysABit && giving.contains(word)
        }) { return .later(until: nil) }
        // "I don't want it now", "ma ei taha"
        let isMine = words.count > 1 && ["i", "we", "ma", "me"].contains(words.first) && words.dropFirst().first.map { donts.contains($0) || $0 == "ei" } == true
        let words = withoutItsReason(isMine ? words.dropFirst() : words)
        // "Not now, tonight" says when, and so does "tee õhtul ära". "Not tonight" doesn't.
        if let last = words.last, ["tonight", "õhtul"].contains(last), saysWhenNow(words.dropLast()), let date = date(words.suffix(1), now: now, calendar: calendar) ?? date(["sel", "õhtul"], now: now, calendar: calendar) {
            return .later(until: date)
        }
        if let answer = refusal(words) { return answer }
        // "Wait a few minutes", "oota paar tundi"
        if let few = words.firstIndex(where: ["few", "couple", "paar", "mõni", "mõned"].contains), let unit = words.last.flatMap({ SpokenTime.minutes(in: $0) }), putsOff(words[..<few].filter { $0 != "a" }[...]) {
            return .later(until: unit == 60 ? now + 7200 : nil)
        }
        // "Ten more minutes"
        if words.count == 3, words[words.startIndex + 1] == "more", let date = date([words[words.startIndex], words[words.startIndex + 2]], now: now, calendar: calendar) { return .later(until: date) }
        // "Not now, in an hour", "wait ten minutes", "tee seda homme kell üheksa"
        for start in words.indices {
            guard let date = date(words[start...], now: now, calendar: calendar) else { continue }
            return putsOff(words[..<start]) ? .later(until: date) : nil
        }
        return nil
    }

    /// "Don't skip it", "ära jäta vahele", "don't wait": what stops it, and a "don't" right before that. "Don't! Stop!" is
    /// two words for the same.
    private static func wantsItAllTheSame(_ said: LaterWords) -> Bool {
        let keys = said.keys
        guard keys.count <= 8, keys.allSatisfy({ known.contains($0) || courtesies.contains($0) || ["wait", "oota"].contains($0) }),
              let dont = keys.firstIndex(where: donts.contains), let next = keys[(dont + 1)...].firstIndex(where: { !objects.contains($0) && !courtesies.contains($0) }) else { return false }
        return !said.pauses[dont..<next].contains(true) && (skips.contains(keys[next]) || ["wait", "oota"].contains(keys[next])) && !["forget", "unusta"].contains(keys[next])
    }

    private static func saysWhenNow(_ words: ArraySlice<String>) -> Bool {
        if case .later(nil)? = refusal(words) { return true }
        return words.contains(where: deeds.contains) && putsOff(words)
    }

    /// "Skip it this week" is this time, and "I don't need it" is "I don't want it".
    private static func once(_ words: [String]) -> [String] {
        var words = words
        for (said, meant) in [(["this", "week"], "today"), (["this", "week's"], "today"), (["sel", "nädalal"], "täna"), (["selle", "nädala"], "täna"), (["don't", "need"], "don't want"), (["dont", "need"], "don't want")] {
            guard let index = words.indices.dropLast().first(where: { Array(words[$0...$0 + 1]) == said }), !words.contains(where: laters.contains) else { continue }
            words.replaceSubrange(index...index + 1, with: meant.split(separator: " ").map(String.init))
        }
        return words
    }

    // MARK: Starting

    /// "Tee | ära", "tee see kohe | ära": after the verb the word says to get it done. In front of what it refuses ("ära tee",
    /// "tee kohv, ära alusta") it stays.
    private static func withoutItsEnd(_ said: LaterWords) -> LaterWords {
        let ends = Set(said.keys.indices.filter { index in
            guard said.keys[index] == "ära", said.keys[..<index].contains(where: starting.contains) else { return false }
            return said.keys.dropFirst(index + 1).first.map { deeds.contains($0) || skips.contains($0) || $0 == "oota" } != true
        })
        guard !ends.isEmpty else { return said }
        return LaterWords(said.keys.indices.filter { !ends.contains($0) }.map { String(said.text[said.ranges[$0]]) }.joined(separator: " "))
    }

    /// "Start it right now", "tee see kohe", "jah, alusta", and with `isEnded` ("tee ära") no more than what to do: nothing in
    /// it but that, in any order.
    private static func isAYes(_ said: LaterWords, isEnded: Bool) -> Bool {
        let keys = said.keys.filter { !courtesies.contains($0) }
        var rest = keys.drop(while: yeses.contains)
        let saysYes = rest.count < keys.count
        // "Ei, tee ära" and "oota, tee ära" speak against something else. "Ei tee ära" doesn't do it. "No tee ära" is "well, do it".
        if isEnded, let first = rest.first, ["no", "oota"].contains(first) || first == "ei" && said.keys.firstIndex(of: "ei").map({ said.pauses[$0] }) == true { rest = rest.dropFirst() }
        if saysYes, starts.contains(rest.joined(separator: " ")) { return true }
        guard rest.contains(where: starting.contains), rest.allSatisfy({ starting.contains($0) || pointing.contains($0) || straightAway.contains($0) || ["right", "just", "lihtsalt"].contains($0) || isEnded && ["täna", "seekord"].contains($0) }) else { return false }
        return isEnded || saysYes || rest.contains(where: straightAway.contains)
    }

    // MARK: Refusing

    /// "No", "not right now", "don't start it yet", "jäta täna vahele", from its parts: what refuses, and around it nothing but
    /// what it is about, now or later. Every word has to be one of these.
    private static func refusal(_ words: ArraySlice<String>) -> LaterAnswer? {
        // "Oota, mitte praegu"
        if words.count > 1, let first = words.first, ["wait", "oota"].contains(first), refusal(words.dropFirst()) != nil { return .later(until: nil) }
        let rest = words.drop(while: noes.contains)
        let saysNo = rest.count < words.count
        guard let first = rest.first else { return saysNo ? .skip : nil }
        // "No need", "no way", "ei ole vaja", "ei taha", and "praegu pole vaja", which is not never
        let need = rest.filter { !nows.contains($0) && !todays.contains($0) && !["right", "for", "it", "that", "seda"].contains($0) }.joined(separator: " ")
        if saysNo && needless.contains(need) || ["pole vaja", "pole tarvis", "ei ole vaja", "ei ole tarvis", "not needed", "not necessary"].contains(need) {
            return rest.contains(where: nows.contains) && !rest.contains(where: todays.contains) ? .later(until: nil) : .skip
        }
        guard rest.allSatisfy(known.contains) else { return nil }
        // "Ei praegu", "ei tee seda". An English "no" ends before the rest ("no, start it now").
        let isNegative = rest.contains(where: nots.contains) || words.first == "ei" && (deeds.contains(first) || nows.contains(first) || todays.contains(first)) || rest.contains("ei")
        let saysNow = rest.contains(where: nows.contains), saysToday = rest.contains(where: todays.contains)
        // "Later", "skip it for now", "put it off", "lükka edasi"
        if rest.contains(where: laters.contains) || [("for", saysNow), ("jäta", rest.contains("praegu") && !saysToday), ("put", rest.contains("off")), ("lükka", rest.contains("edasi"))].contains(where: { rest.contains($0) && $1 }) {
            return .later(until: nil)
        }
        if let skip = rest.lastIndex(where: skips.contains) {
            // "Stop, not now"
            return isNegative && rest[skip...].contains(where: nots.contains) && rest[skip...].contains(where: nows.contains) && !saysToday && !rest[skip...].contains("ära") ? .later(until: nil) : .skip
        }
        guard isNegative else { return nil }
        // "Not that one", "mitte see" is about another. "Don't" and "ära" need nothing more.
        guard saysNow || saysToday || rest.contains(where: deeds.contains) || rest.contains(where: donts.contains) else { return nil }
        return saysNow && !saysToday ? .later(until: nil) : .skip
    }

    /// "Not now | I'm in a meeting", "mitte praegu | mul on koosolek". "No, I want you to …" is a request.
    private static func withoutItsReason(_ words: ArraySlice<String>) -> ArraySlice<String> {
        guard let index = words.indices.dropFirst().first(where: { reasons.contains(words[$0]) && refusal(words[..<$0]) != nil }),
              !words[index...].contains(where: wishes.contains) else { return words }
        return words[..<index]
    }

    // MARK: When, then

    /// The time these words are: "in an hour", "ten minutes", "tunni pärast", "until five", "tomorrow" (at this hour).
    private static func date(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> Date? {
        let isUntil = words.first.map(["until", "till", "kuni"].contains) == true
        var words = isUntil || words.first == "for" ? words.dropFirst() : words
        // "Lükka kümme minutit | edasi", "tunni | võrra edasi"
        while words.count > 1, ["edasi", "võrra", "aega"].contains(words.last) { words = words.dropLast() }
        // "Homseni", "homseks", "viieni", "viieks"
        if let last = words.last {
            let stem = String(last.dropLast(2))
            if ["homseni", "homseks"].contains(last) {
                words = words.dropLast() + ["homme"]
            } else if ["ni", "ks"].contains(where: last.hasSuffix), SpokenNumber.single(stem[...]) != nil {
                words = (words.dropLast().filter { !["kell", "kella", "kl"].contains($0) } + ["kell", stem])[...]
            }
        }
        let said = words.joined(separator: " ")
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
        // "No, wait | ten minutes", "wait, do it | tomorrow"
        if let first = words.first, noes.contains(first) || ["wait", "oota"].contains(first), words.count > 1, putsOff(words.dropFirst()) { return true }
        if words.allSatisfy(waits.contains) && !words.allSatisfy(["on", "off", "to", "it", "me", "for", "by", "back", "see", "seda", "mulle"].contains) || words.allSatisfy(noes.contains) || words.allSatisfy(rather.contains) { return true }
        // "Ask me again | in an hour", "not now, remind me | in an hour"
        for phrase in again where words.count >= phrase.count && Array(words.suffix(phrase.count)) == phrase {
            return words.count == phrase.count || refusal(words.dropLast(phrase.count)) != nil
        }
        if case .later? = refusal(words) { return true }
        let rest = words.drop(while: noes.contains)
        // "Not now, do it | in an hour", "cancel, start it | tomorrow"
        let last = rest.lastIndex(where: deeds.contains) ?? rest.startIndex
        guard rest.indices.contains(last), deeds.contains(rest[last]), rest[last...].allSatisfy({ deeds.contains($0) || objects.contains($0) }) else { return false }
        return last == rest.startIndex || refusal(rest[..<last]) != nil && !donts.contains(rest[last - 1]) && !nots.contains(rest[last - 1])
    }

    // MARK: Words

    private static let starts: Set<String> = [
        "start now", "start it now", "do it now", "start", "start it", "run it", "run it now", "go", "alusta", "alusta kohe", "alusta seda", "alusta nüüd", "käivita", "käivita kohe", "käivita see", "tee kohe",
    ]
    private static let starting: Set<String> = ["do", "start", "run", "begin", "launch", "tee", "teeme", "tehke", "alusta", "alustame", "käivita", "jooksuta"]
    private static let straightAway: Set<String> = ["now", "already", "away", "immediately", "quickly", "kohe", "nüüd", "praegu", "juba", "ruttu", "kiiresti"]
    private static let pointing: Set<String> = ["it", "that", "this", "them", "all", "see", "seda", "selle", "asi", "asja", "need", "neid", "töö", "kõik"]
    private static let yeses: Set<String> = ["yes", "yeah", "yep", "sure", "jah", "jaa", "jep", "olgu", "muidugi", "kindlasti", "hästi"]
    private static let deletes: Set<String> = ["cancel", "delete", "remove", "tühista", "kustuta", "eemalda"]
    private static let noes: Set<String> = ["no", "nope", "nah", "ei"]
    private static let nots: Set<String> = ["not", "mitte", "don't", "dont", "can't", "cannot", "cant", "never", "ära", "ärge", "pole"]
    private static let donts: Set<String> = ["don't", "dont", "never", "ära", "ärge"]
    private static let skips: Set<String> = ["skip", "stop", "cancel", "drop", "leave", "forget", "jäta", "tühista", "peata", "lõpeta", "katkesta", "loobu", "unusta", "peatu"]
    private static let deeds: Set<String> = ["do", "start", "run", "begin", "launch", "want", "make", "tee", "teeme", "alusta", "käivita", "hakka", "jooksuta", "taha", "tehke", "saa", "jõua", "sobi"]
    private static let objects: Set<String> = ["it", "that", "this", "them", "one", "thing", "to", "seda", "see", "selle", "asja", "vahele", "pihta", "peale", "järele"]
    /// "Not now" is not never.
    private static let nows: Set<String> = ["now", "yet", "moment", "praegu", "nüüd", "veel", "hetkel", "kohe"]
    /// "Not today" is.
    private static let todays: Set<String> = ["today", "tonight", "time", "once", "täna", "seekord", "õhtul"]
    private static let laters: Set<String> = ["later", "snooze", "postpone", "hiljem", "hiljemaks", "pärast"]
    /// Said alone they are no "no", and still mean that this is no time for it.
    private static let busy: Set<String> = [
        "i'm busy", "i'm busy now", "i'm busy right now", "busy", "not a good time", "not a good moment", "this is not a good time", "it's not a good time", "bad time", "no time", "no time now", "i have no time",
        "i don't have time", "i don't have time now", "i can't", "i can't now", "i can't right now",
        "mul on kiire", "praegu on kiire", "mul on praegu kiire", "pole aega", "mul pole aega", "praegu pole aega", "mul pole praegu aega", "ei ole aega", "mul ei ole aega", "mul ei ole praegu aega",
        "ei ole hea aeg", "praegu ei ole hea aeg", "praegu pole hea aeg", "pole hea aeg", "halb aeg", "ma ei saa", "ma ei jõua",
    ]
    private static let around: Set<String> = ["right", "just", "absolutely", "definitely", "at", "the", "for", "but", "and", "maybe", "perhaps", "in", "a", "bit", "lükka", "edasi", "put", "off", "aga", "ja", "vaid", "ehk", "võib-olla", "natuke", "veidi", "parem", "pigem"]
    private static let known = nots.union(noes).union(skips).union(deeds).union(objects).union(nows).union(todays).union(laters).union(around)
    private static let needless: Set<String> = ["need", "need to", "way", "ole vaja", "ole tarvis", "vaja", "tarvis", "soovi"]
    private static let waits: Set<String> = [
        "wait", "hold", "on", "off", "hang", "pause", "give", "me", "another", "snooze", "postpone", "delay", "push", "back", "by", "to", "for", "it", "oota", "hoia", "anna", "mulle", "veel", "lükka", "see", "seda",
        "edasi", "jäta",
    ]
    private static let aBit: Set<String> = ["bit", "little", "while", "moment", "natuke", "natukene", "veidi", "pisut", "hetke", "hetk", "korra"]
    private static let rather: Set<String> = ["maybe", "perhaps", "rather", "better", "ehk", "võib-olla", "pigem", "parem", "hoopis"]
    private static let again: [[String]] = [
        ["ask", "me", "again"], ["ask", "again"], ["remind", "me"], ["remind", "me", "again"], ["try", "again"], ["come", "back"], ["küsi", "uuesti"], ["proovi", "uuesti"], ["tuleta", "meelde"],
        ["tuleta", "mulle", "meelde"], ["tule", "tagasi"],
    ]
    private static let reasons: Set<String> = ["i'm", "im", "i'll", "i've", "i", "we're", "we", "because", "ma", "mul", "mina", "me", "meil", "olen", "sest"]
    private static let wishes: Set<String> = ["want", "need", "meant", "mean", "said", "instead", "but", "then", "tahan", "tahtsin", "mõtlesin", "ütlesin", "hoopis", "aga", "siis"]
    private static let courtesies: Set<String> = [
        "please", "sorry", "okay", "ok", "oh", "hey", "superdive", "thanks", "thank", "you", "well", "um", "uh", "hmm", "palun", "okei", "kuule", "aitäh", "tänan", "noh", "oi", "vabandust",
    ]
}
