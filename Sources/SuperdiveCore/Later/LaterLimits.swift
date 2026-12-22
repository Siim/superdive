import Foundation

/// What a request says about how long, or on which days, something that comes back is left out: "… but not on Friday",
/// "… until June", "… for two weeks", "… from tomorrow". A schedule can't keep to that, and without it the task would run
/// when the user said it shouldn't. An "until" that is about each time stays part of what to do: "every night at ten turn on
/// do not disturb until seven".
extension LaterGrammar {
    static func hasALimit(_ request: LaterWords, on recurrence: Recurrence) -> Bool {
        let keys = request.keys
        guard let verb = keys.first else { return false }
        // "Every hour check the mail until five" ends at five. "Every day" can't.
        let step: Int? = if case .interval(let minutes) = recurrence { minutes } else { nil }
        return keys.indices.dropFirst().contains { index in
            // "How long | until my next meeting"
            leavesOutADay(request, at: index) || untils.contains(keys[index]) && !["long", "time", "left", "days", "hours", "minutes"].contains(keys[index - 1]) && (step != nil || index + 1 == keys.count || !SpokenTime.isAnHour(keys[(index + 1)...]))
                || SpokenTime.isUntilADay(keys, at: index) || isAStretchOfDays(keys, at: index) || startsOnADay(keys, at: index, on: recurrence)
        } || saysForHowLong(keys, verb: verb, isInterval: step != nil) || saysHowManyTimes(keys, verb: verb) || step.map { isOnlyAPartOfADay(request, every: $0) } ?? false
    }

    /// The request without the hour until which it lasts: "mute Slack | until morning", "vaigista heli | kuni hommikuni".
    static func withoutItsHour(_ request: LaterWords) -> LaterWords {
        guard let index = request.keys.lastIndex(where: untils.contains), index > 1, (1...3).contains(request.count - index - 1),
              SpokenTime.isAnHour(request.keys[(index + 1)...]) else { return request }
        return LaterWords(request.text(0..<index))
    }

    // MARK: Which days

    /// "But not | on Sunday", "excluding Fridays", "skip weekends", "reedeti mitte", "weekdays only", "unless I'm away". "Close
    /// everything except Mail" and "play only the evening news" leave out no day.
    private static func leavesOutADay(_ request: LaterWords, at index: Int) -> Bool {
        let keys = request.keys, key = keys[index]
        // "The starting lineup"
        if always.contains(key), keys[index - 1] != "the" { return true }
        let isExcept = excepting.contains(key) || ["apart", "aside"].contains(key) && next(keys, index) == "from" || key == "other" && next(keys, index) == "than"
        if isExcept || excluding.contains(key) {
            let start = ["apart", "aside", "other"].contains(key) ? index + 1 : index
            if let next = next(keys, start), isExcept, clauses.contains(next) { return true }
            if let day = day(in: keys, after: start) {
                // "But on Sunday open the radio", "except on Fridays when I'm off"
                return ["but", "aga", "kuid"].contains(key) || isWhole(request, at: day) || next(keys, day).map(clauses.contains) == true
            }
        }
        // "Reedel mitte", "Fridays excluded". "Turn the evening off" is no day off.
        guard names(keys[index]), let after = next(keys, index), index + 2 >= keys.count || request.pauses[index + 1] || ["arvatud", "jäta"].contains(keys[index + 2]) else { return false }
        return leftOut.contains(after) && !(["off", "välja"].contains(after) && ["turn", "switch", "put", "lülita", "keera", "pane"].contains(keys[0]))
    }

    /// The day or the part of one that `keys` name after `index`: "not | on the weekend", "ainult | pühapäeviti".
    private static func day(in keys: [String], after index: Int) -> Int? {
        var next = index + 1, isPeriod = false
        while next < keys.count, linking.contains(keys[next]) || periods.contains(keys[next]) {
            isPeriod = isPeriod || periods.contains(keys[next])
            next += 1
        }
        // "But not | next week"
        return next < keys.count && (names(keys[next]) || isPeriod && (SpokenTime.isDays(keys, at: next) || ["nädalal", "kuul", "aastal"].contains(keys[next]))) ? next : nil
    }

    /// "Friday" is all of it, and not the start of "the Friday report".
    private static func isWhole(_ request: LaterWords, at day: Int) -> Bool {
        day + 1 == request.count || request.pauses[day] || names(request.keys[day + 1]) || joiners.contains(request.keys[day + 1])
    }

    private static func names(_ word: String) -> Bool { SpokenTime.isDayOrPart(word) || SpokenTime.namesADay(word) }
    private static func next(_ keys: [String], _ index: Int) -> String? { index + 1 < keys.count ? keys[index + 1] : nil }

    /// "Open Mail | from Monday to Friday | at nine", "ava Mail | esmaspäevast reedeni | kell üheksa".
    static func saysAStretchOfDays(_ request: LaterWords) -> Bool {
        request.keys.indices.dropFirst().contains { isAStretchOfDays(request.keys, at: $0) || SpokenTime.isUntilADay(request.keys, at: $0) }
    }

    /// "Monday to Friday", "mon-fri", "E-R", "through Friday".
    private static func isAStretchOfDays(_ keys: [String], at index: Int) -> Bool {
        let key = keys[index]
        if ["through", "thru"].contains(key) || key == "to" && keys[index - 1] == "up" { return next(keys, index).map(SpokenTime.namesADay) == true }
        let ends = key.split(whereSeparator: { "-–".contains($0) }).map(String.init)
        if ends.count == 2, ends.allSatisfy({ SpokenTime.namesADay($0) || shortDays.contains($0) }) { return true }
        return ["to", "kuni"].contains(key) && SpokenTime.namesADay(keys[index - 1]) && next(keys, index).map(SpokenTime.namesADay) == true
    }

    /// "From tomorrow", "as of Monday", "after Christmas", "esmaspäevast". On a day of its own "from Monday" says which one it is:
    /// "every Friday open the report from Monday".
    private static func startsOnADay(_ keys: [String], at index: Int, on recurrence: Recurrence) -> Bool {
        let isOnDaysOfItsOwn = switch recurrence {
        case .weekly(let days, _, _): days != Recurrence.weekdays
        case .monthly: true
        case .daily, .interval: false
        }
        // "From next week", "järgmisest nädalast"
        func isAhead(_ word: String) -> Bool { ["next", "tomorrow", "homsest", "järgmisest"].contains(word) }
        let key = keys[index]
        switch key {
        case "from", "of", "since", "after", "before", "pärast", "enne":
            guard key != "of" || keys[index - 1] == "as", let day = next(keys, index) else { return false }
            if key != "before", key != "enne", isAhead(day) { return true }
            guard SpokenTime.namesADay(day), !["today", "täna"].contains(day) else { return false }
            return key != "from" || !isOnDaysOfItsOwn || next(keys, index + 1).map { ["on", "onwards", "onward"].contains($0) } == true
        default:
            if isAhead(key), key.hasSuffix("st") { return true }
            return key.hasSuffix("st") && key != "august" && SpokenTime.namesADay(key) && !isOnDaysOfItsOwn
        }
    }

    // MARK: How long

    /// "For two weeks", "this week", "kaks nädalat", "for the rest of the month", "kuu aega". "Show me my meetings | this week",
    /// "the weather | for the next two days" and "the plan | for next week" are what to show.
    private static func saysForHowLong(_ keys: [String], verb: String, isInterval: Bool) -> Bool {
        let shows = showing.contains(verb), last = keys.count - 1
        if last > 1, ["nädalal", "kuul", "aastal"].contains(keys[last]), ["sel", "käesoleval"].contains(keys[last - 1]) { return !shows }
        if keys.contains("senikaua") || zip(keys, keys.dropFirst()).contains(where: { $0 == "as" && $1 == "long" || ["nii", "seni"].contains($0) && $1 == "kaua" }) { return true }
        // "While I'm in Berlin", and not "while I'm cooking"
        if let index = keys.firstIndex(of: "while"), index + 2 < keys.count, ["i'm", "we're"].contains(keys[index + 1]), away.contains(keys[index + 2]) { return true }
        for index in keys.indices.dropFirst(1) where SpokenTime.isDays(keys, at: index) {
            // "Kuu aega", "kaks nädalat aega"
            if next(keys, index) == "aega" { return !shows }
            guard index > 1 else { continue }
            if let start = keys[..<index].lastIndex(of: "for"), index - start <= 5 {
                let between = keys[(start + 1)..<index]
                guard between.contains(where: { counts($0) || ["a", "an", "few", "couple", "rest", "remainder"].contains($0) }) || between.starts(with: ["the", "next"]),
                      !between.contains(where: ["last", "past"].contains) else { continue }
                // "The plan for the next week"
                if between.elementsEqual(["the", "next"]), planned.contains(keys[start - 1]) || keys[start - 1] == "plan" { continue }
                return !(shows && keys[..<start].contains(where: planned.contains))
            }
            guard index == last else { continue }
            let before = keys[index - 1]
            if ["this", "see"].contains(before), !about.contains(keys[index - 2]) { return !shows }
            if ["terve", "kogu"].contains(before) || before == "all" && keys[index] != "day" { return !shows }
            // "Kaks nädalat", and not "viimase kahe nädala" or "vanemad kui kaks nädalat"
            if counts(before), keys[index].hasSuffix("t") || keys[index] == "päeva", !["kui", "viimased", "viimase", "viimast", "üle", "past", "last"].contains(keys[index - 2]) { return !shows }
        }
        return isInterval && last > 0 && ["today", "tonight", "tomorrow", "täna", "homme"].contains(keys[last]) && !about.contains(keys[last - 1])
    }

    /// "Check the build | five times", "kümme korda". What is pressed or played is so each time.
    private static func saysHowManyTimes(_ keys: [String], verb: String) -> Bool {
        guard keys.count > 2, let last = keys.last, ["times", "korda"].contains(last), !pressing.contains(verb) else { return false }
        return counts(keys[keys.count - 2]) || ["few", "couple", "paar", "mõned"].contains(keys[keys.count - 2])
    }

    /// Said about every few minutes, an hour or a part of the day is when that is done: "every hour check my mail | from nine to
    /// five", "| during the day", "every ten minutes check the build | for an hour". "Every hour play music for ten minutes" is
    /// each time.
    private static func isOnlyAPartOfADay(_ request: LaterWords, every step: Int) -> Bool {
        let keys = request.keys, last = keys.count - 1
        // "Tell me the weather for the next hour"
        guard !(showing.contains(keys[0]) && keys.contains(where: planned.contains)) else { return false }
        return keys.indices.dropFirst().contains { index in
            let key = keys[index], before = keys[index - 1]
            if ["from", "between"].contains(key), next(keys, index).map({ SpokenTime.isClock($0) }) == true { return true }
            if SpokenTime.isClock(key, estonian: true) || key == "vahel" && SpokenTime.isClock(before) { return true }
            let isEnd = index == last || request.pauses[index]
            if isEnd, SpokenTime.isDayOrPart(key) || ["daytime", "päeval", "päevasel"].contains(key), !(index > 1 && about.contains(keys[index - 2])), !about.contains(before) {
                // "The evening" is one after "in" or "this". The Estonian words say when by themselves.
                return key.hasSuffix("l") || key.hasSuffix("ti") || key.hasSuffix("s") || ["this", "in", "at", "during", "on"].contains(before) || index > 1 && ["in", "during", "on"].contains(keys[index - 2])
            }
            if isEnd, key == "day", before == "the", index > 1, ["during", "in", "through", "throughout"].contains(keys[index - 2]) { return true }
            guard let unit = SpokenTime.minutes(in: key), let length = length(keys, unit: unit, at: index), length >= step,
                  !keys[max(0, index - 4)..<index].contains(where: { $0.hasPrefix("viimas") || ["last", "past", "kui", "than"].contains($0) }) else { return false }
            return keys[max(0, index - 4)..<index].contains("for") || ["aega", "jooksul"].contains(next(keys, index)) || isEnd && (counts(before) || before == "pool") && ["tundi", "minutit"].contains(key)
        }
    }

    /// "An hour", "half an hour", "two hours", "pool tundi": in minutes.
    private static func length(_ keys: [String], unit: Int, at index: Int) -> Int? {
        let before = keys[index - 1]
        if ["pool", "poole", "half"].contains(before) || index > 1 && keys[index - 2] == "half" { return unit / 2 }
        return (Int(before) ?? SpokenNumber.single(before[...]) ?? 1) * unit
    }

    private static func counts(_ word: String) -> Bool { word.first?.isNumber == true || SpokenNumber.single(word[...]) != nil }

    // MARK: Words

    private static let about: Set<String> = ["for", "from", "of", "about"]
    /// These are about when, whatever follows.
    private static let always: Set<String> = ["unless", "starting", "beginning", "alates", "erandiks"]
    private static let excepting: Set<String> = ["except", "excepting", "excluding", "besides", "without", "minus", "arvatud", "v.a", "ilma", "peale"]
    private static let excluding: Set<String> = ["not", "only", "but", "just", "never", "no", "skip", "skipping", "mitte", "ainult", "üksnes", "aga", "kuid"]
    /// "Except | when I'm away".
    private static let clauses: Set<String> = ["when", "if", "while", "during", "kui", "siis"]
    /// What follows the days that are left out, or the only ones.
    private static let leftOut: Set<String> = ["only", "excluded", "excepted", "off", "mitte", "ainult", "välja", "v.a", "vaba"]
    private static let untils: Set<String> = ["until", "till", "til", "'til", "kuni"]
    private static let away: Set<String> = ["in", "on", "at", "away", "abroad", "out", "gone", "off", "travelling", "traveling"]
    private static let linking: Set<String> = ["on", "at", "in", "the", "during", "not", "only", "just", "every", "any", "bank", "public", "mitte", "ainult", "igal"]
    private static let periods: Set<String> = ["next", "this", "järgmisel", "järgmine", "järgmise", "ülejärgmisel", "sel", "see"]
    private static let shortDays: Set<String> = ["mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun", "e", "t", "k", "n", "r", "l", "p"]
    private static let pressing: Set<String> = [
        "press", "click", "tap", "hit", "play", "ring", "refresh", "reload", "repeat", "scroll", "type", "say", "vajuta", "klõpsa", "kliki", "mängi", "värskenda", "helista", "keri", "ütle",
    ]
    private static let showing: Set<String> = [
        "show", "tell", "check", "find", "search", "list", "get", "look", "give", "read", "summarize", "summarise", "näita", "ütle", "kontrolli", "vaata", "otsi", "leia", "loe",
    ]
    /// What has a next two weeks.
    private static let planned: Set<String> = [
        "weather", "forecast", "calendar", "schedule", "agenda", "meetings", "plans", "events", "ilm", "ilma", "ilmateade", "ilmateadet", "kalender", "kalendrit", "plaanid", "koosolekud",
    ]
}
