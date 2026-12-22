import Foundation

/// What a request says about how long, or on which days, something that comes back is left out: "… but not on Friday",
/// "… until June", "… for two weeks". A schedule can't keep to that, and without it the task would run when the user said it
/// shouldn't. An "until" that is about each time stays part of what to do: "every night at ten turn on do not disturb until
/// seven".
extension LaterGrammar {
    static func hasALimit(_ request: LaterWords, on recurrence: Recurrence) -> Bool {
        let keys = request.keys
        guard let verb = keys.first else { return false }
        if keys.contains(where: exceptions.contains) { return true }
        // "Every hour check the mail until five" ends at five. "Every day" can't.
        let isInterval = if case .interval = recurrence { true } else { false }
        for index in keys.indices.dropFirst() {
            if excluding.contains(keys[index]), namesADay(request, after: index) { return true }
            if untils.contains(keys[index]), isInterval || index + 1 == keys.count || !SpokenTime.isAnHour(keys[(index + 1)...]) { return true }
            if SpokenTime.isUntilADay(keys, at: index) { return true }
        }
        return saysForHowLong(keys, verb: verb, isInterval: isInterval)
    }

    /// The request without the hour until which it lasts: "mute Slack | until morning", "vaigista heli | kuni hommikuni".
    static func withoutItsHour(_ request: LaterWords) -> LaterWords {
        guard let index = request.keys.lastIndex(where: untils.contains), index > 1, (1...3).contains(request.count - index - 1),
              SpokenTime.isAnHour(request.keys[(index + 1)...]) else { return request }
        return LaterWords(request.text(0..<index))
    }

    /// "But not | on Sunday", "just not | Sunday", "ainult | pühapäeviti", and not "only | the evening news".
    private static func namesADay(_ request: LaterWords, after index: Int) -> Bool {
        var next = index + 1
        while next < request.count, linking.contains(request.keys[next]) { next += 1 }
        guard next < request.count, SpokenTime.isDayOrPart(request.keys[next]) else { return false }
        // "But on Sunday open the radio"
        if ["but", "aga", "kuid"].contains(request.keys[index]) { return true }
        return next + 1 == request.count || request.pauses[next] || SpokenTime.isDayOrPart(request.keys[next + 1]) || joiners.contains(request.keys[next + 1])
    }

    /// "For two weeks", "this week", "kaks nädalat". "Show me my meetings | this week", "the weather | for the next two days"
    /// and "the plan | for next week" are what to show.
    private static func saysForHowLong(_ keys: [String], verb: String, isInterval: Bool) -> Bool {
        let shows = showing.contains(verb), last = keys.count - 1
        if last > 1, ["nädalal", "kuul", "aastal"].contains(keys[last]), ["sel", "käesoleval"].contains(keys[last - 1]) { return !shows }
        for index in keys.indices.dropFirst(2) where SpokenTime.isDays(keys, at: index) {
            if let start = keys[..<index].lastIndex(of: "for"), index - start <= 4 {
                let between = keys[(start + 1)..<index]
                guard between.contains(where: { counts($0) || ["a", "an", "few", "couple"].contains($0) }) || between.starts(with: ["the", "next"]),
                      !between.contains(where: ["last", "past"].contains) else { continue }
                return !(shows && keys[..<start].contains(where: planned.contains))
            }
            guard index == last else { continue }
            let before = keys[index - 1]
            if ["this", "see"].contains(before), !about.contains(keys[index - 2]) { return !shows }
            // "Kaks nädalat", and not "viimase kahe nädala" or "vanemad kui kaks nädalat"
            if counts(before), keys[index].hasSuffix("t") || keys[index] == "päeva", !["kui", "viimased", "viimase", "viimast", "üle", "past", "last"].contains(keys[index - 2]) { return !shows }
        }
        return isInterval && last > 0 && ["today", "tonight", "tomorrow", "täna", "homme"].contains(keys[last]) && !about.contains(keys[last - 1])
    }

    private static func counts(_ word: String) -> Bool { word.first?.isNumber == true || SpokenNumber.single(word[...]) != nil }
    private static let about: Set<String> = ["for", "from", "of", "about"]

    private static let exceptions: Set<String> = ["except", "unless", "starting", "beginning", "alates", "arvatud", "v.a", "erandiks"]
    private static let excluding: Set<String> = ["not", "only", "but", "just", "mitte", "ainult", "üksnes", "aga", "kuid"]
    private static let untils: Set<String> = ["until", "till", "til", "'til", "kuni"]
    private static let linking: Set<String> = ["on", "at", "in", "the", "during", "not", "only", "just", "every", "mitte", "ainult", "igal"]
    private static let showing: Set<String> = [
        "show", "tell", "check", "find", "search", "list", "get", "look", "give", "read", "summarize", "summarise", "näita", "ütle", "kontrolli", "vaata", "otsi", "leia", "loe",
    ]
    /// What has a next two weeks.
    private static let planned: Set<String> = [
        "weather", "forecast", "calendar", "schedule", "agenda", "meetings", "plans", "events", "ilm", "ilma", "ilmateade", "ilmateadet", "kalender", "kalendrit", "plaanid", "koosolekud",
    ]
}
