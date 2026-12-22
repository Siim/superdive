import Foundation

/// When something comes back.
public enum Recurrence: Sendable, Equatable, Hashable, Codable {
    case daily(hour: Int, minute: Int)
    /// `days` as `Calendar` counts them: 1 is Sunday, 7 is Saturday.
    case weekly(days: Set<Int>, hour: Int, minute: Int)
    /// A month without that day (the 31st) uses its last one.
    case monthly(day: Int, hour: Int, minute: Int)
    case interval(minutes: Int)

    public static let weekdays: Set<Int> = [2, 3, 4, 5, 6]
    public static let weekend: Set<Int> = [1, 7]

    /// The first time after `date`. An hour a clock change skips moves to the next one that exists; an hour that comes
    /// twice counts once.
    public func next(after date: Date, calendar: Calendar = .current) -> Date? {
        func at(_ components: DateComponents) -> Date? {
            calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime, repeatedTimePolicy: .first)
        }
        switch self {
        case .daily(let hour, let minute):
            return at(DateComponents(hour: hour, minute: minute, second: 0))
        case .weekly(let days, let hour, let minute):
            return days.compactMap { at(DateComponents(hour: hour, minute: minute, second: 0, weekday: $0)) }.min()
        case .monthly(let day, let hour, let minute):
            for offset in 0...12 {
                guard let month = calendar.date(byAdding: .month, value: offset, to: date),
                      let start = calendar.dateInterval(of: .month, for: month)?.start,
                      let length = calendar.range(of: .day, in: .month, for: start)?.count,
                      let found = calendar.date(byAdding: .day, value: min(day, length) - 1, to: start)
                        .flatMap({ calendar.date(bySettingHour: hour, minute: minute, second: 0, of: $0) }) else { continue }
                if found > date { return found }
            }
            return nil
        case .interval(let minutes):
            return minutes > 0 ? date.addingTimeInterval(Double(minutes) * 60) : nil
        }
    }
}

/// Reads a time the user said or typed, in English or Estonian: "tomorrow at nine", "every Friday at four", "in 20
/// minutes", "homme kell üheksa", "igal reedel kell neli". Only what it reads with certainty; the rest is for the Brain.
public enum SpokenTime {
    public enum When: Sendable, Equatable {
        /// `timed`: a time of day was said. Without one, `date` is the start of that day.
        case once(Date, timed: Bool)
        case every(Recurrence)
    }

    public struct Match: Sendable, Equatable {
        public var when: When
        /// The request without the words that said when, and without the comma or "to" that joined them.
        public var rest: String
        /// The hour was said without am, pm or a part of the day, so `assumedHour` chose one: say it back to the user.
        public var assumed: Bool
    }

    /// The time at the start or the end of `text`. Nil when there is none, when it is over already, when it may be two
    /// ("tonight at four"), or when it stands in the middle, where it may belong to what is asked ("move the Friday
    /// meeting").
    public static func find(in text: String, now: Date = .now, calendar: Calendar = .current) -> Match? {
        let words = Word.split(text)
        guard !words.isEmpty else { return nil }
        let keys = words.map(\.key)
        var best: (match: Match, count: Int)?
        // The longest reading from the start, else the longest that reaches the end. One that is over, or that may be two
        // times, isn't replaced by a shorter one: "today at nine" is not "today", and "tonight at four" not "tonight".
        fromTheStart: for count in stride(from: min(words.count, maxWords), through: 1, by: -1) {
            switch read(keys[..<count], now: now, calendar: calendar) {
            case .none: continue
            case .unclear: return nil
            case .time(let when, let assumed):
                if isOver(when, now: now, calendar: calendar) || goesOn(keys, after: count) { return nil }
                best = (Match(when: when, rest: rest(text, from: words[count...].first?.range.lowerBound, to: nil), assumed: assumed), count)
                break fromTheStart
            }
        }
        toTheEnd: for count in stride(from: min(words.count, maxWords), through: 1, by: -1) where count > (best?.count ?? 0) {
            let start = words.count - count
            switch read(keys[start...], now: now, calendar: calendar) {
            case .none: continue
            case .unclear: return nil
            case .time(let when, let assumed):
                // "Read John 3:16": with nothing before it that says so, it is a time only at the very start.
                if start > 0, Clock.isBare(keys[start...]) { continue }
                if isOver(when, now: now, calendar: calendar) || startsEarlier(keys, before: start) { return nil }
                best = (Match(when: when, rest: rest(text, from: nil, to: start == 0 ? text.startIndex : words[start].range.lowerBound), assumed: assumed), count)
                break toTheEnd
            }
        }
        return best?.match
    }

    /// "17.30" and "17.00", written like a date or a version, and an hour all the same: there is no thirtieth month.
    static func isWrittenHour(_ word: String) -> Bool {
        guard let match = word.wholeMatch(of: /([0-9]{1,2})\.([0-9]{2})/), let hour = Int(match.1), let minute = Int(match.2) else { return false }
        return hour < 24 && (minute == 0 || (13...59).contains(minute))
    }

    /// The time `text` is, when all of it is one.
    static func whole(_ text: String, now: Date = .now, calendar: Calendar = .current) -> When? {
        let words = Word.split(text)
        guard words.count <= maxWords, case .time(let when, _) = read(words.map(\.key)[...], now: now, calendar: calendar),
              !isOver(when, now: now, calendar: calendar) else { return nil }
        return when
    }

    /// Which parts of a time these words say, whether or not they are a whole one: "on Friday" has a day, "at four" an hour.
    struct Said {
        /// A day, a date or "every …".
        var day: Bool
        var hour: Bool
        var partOfDay: Bool
        /// "In 20 minutes", "every hour": complete, whatever else is said.
        var isLength: Bool

        /// "Tomorrow" and "at four" are the halves of one time. "Tomorrow at nine" and "at four" are two.
        func isCompleted(by other: Said) -> Bool {
            !isLength && !other.isLength && !(day && other.day) && !(hour && other.hour) && !(partOfDay && other.partOfDay)
        }
    }

    static func said(_ text: String, now: Date = .now, calendar: Calendar = .current) -> Said? {
        let words = Word.split(text).map(\.key)
        guard words.count <= maxWords, let parts = Parts(words[...], now: now, calendar: calendar) else { return nil }
        return Said(day: parts.every || parts.days != nil || parts.date != nil || parts.onDate != nil || parts.monthDay != nil || parts.week != nil,
                    hour: parts.clock != nil, partOfDay: parts.partOfDay != nil, isLength: parts.delay != nil || parts.interval != nil)
    }

    /// "Friday" with nothing that says when: "play Manic Monday", "the tasks due Friday".
    static func isBareDay(_ text: String) -> Bool {
        let words = Word.split(text).map(\.key)
        return words.count == 1 && Days.english.contains(words[0]) && !Days.plural.contains(words[0])
    }

    /// "Send the report | at four | to Karin": an hour in the middle. "At 20 degrees" is none.
    static func saysAnHour(_ words: [String]) -> Bool {
        words.indices.dropLast().contains { index in
            guard ["at", "kell", "kella", "kl"].contains(words[index]), Clock.read(words[(index + 1)...].prefix(1), said: true, hasDay: false) != nil else { return false }
            return index + 2 == words.count || !["degrees", "percent", "%", "kraadi", "protsenti", "protsendi"].contains(words[index + 2])
        }
    }

    /// "Tomorrow open Mail | around five", "| before lunch", "| kella viieks", "| lõuna ajal": an hour, and not one that is
    /// read.
    static func saysAnUnreadHour(_ words: [String]) -> Bool {
        words.indices.dropFirst().contains { index in
            let word = words[index], before = words[index - 1]
            if isNearAnHour(words, at: index) || ["paiku", "õhtupoole", "hommikupoole", "lunchtime", "bedtime", "dinnertime"].contains(word) { return true }
            if index + 1 == words.count, ["early", "late", "later", "hiljem", "varem", "vara", "hilja"].contains(word) { return true }
            if word == "ajal", ["lõuna", "õhtusöögi", "hommikusöögi", "lõunasöögi"].contains(before) || isClock(before) { return true }
            guard ["around", "about", "by", "before", "after", "at", "past", "umbes", "enne", "pärast", "peale"].contains(before) else { return false }
            // "At nine" is read.
            return meals.contains(word) || before != "at" && (isClock(word) || isClock(word, estonian: true)) || word.hasSuffix("t") && SpokenNumber.single(word.dropLast()) != nil
        }
    }
    private static let meals: Set<String> = [
        "lunch", "dinner", "breakfast", "work", "noon", "midnight", "sunset", "sunrise", "lõunat", "lõunasööki", "õhtusööki", "hommikusööki", "tööd", "keskpäeva", "südaööd", "viit", "kuut", "seitset", "kümmet",
    ]

    /// "Viie | minuti pärast", "tunni | pärast": a word a delay may begin with.
    static func startsADelay(_ word: String) -> Bool { Numbers.value(word) != nil || Units.minutes[word] != nil || Units.days[word] != nil || ["poole", "pooleteise", "pooltunni", "veerand", "kolmveerand"].contains(word) }

    /// "In the evening", "at night", "õhtul", and not "Good Morning": only a part of the day, said so that it is when.
    static func isWhenInTheDay(_ text: String, now: Date, calendar: Calendar) -> Bool {
        let words = Word.split(text).map(\.key)
        guard let said = said(text, now: now, calendar: calendar), said.partOfDay, !said.day, !said.hour, !said.isLength else { return false }
        return words.count > 1 || words[0].hasSuffix("l")
    }

    /// The word names a day, a part of one or a part of the week.
    static func isDayOrPart(_ word: String) -> Bool {
        Days.named[word] != nil || PartOfDay.named[word] != nil || PartOfDay.habitual[word] != nil || daysOfAWeek.contains(word)
    }
    private static let daysOfAWeek: Set<String> = [
        "weekend", "weekends", "weekday", "weekdays", "workday", "workdays", "christmas", "holiday", "holidays",
        "nädalavahetus", "nädalavahetusel", "nädalavahetuseti", "nädalavahetustel", "tööpäeval", "tööpäeviti", "tööpäevadel", "argipäeval", "argipäeviti", "argipäevadel", "pühade", "pühadel",
    ]

    /// What an "until" ends with: an hour or a part of the day ("until seven", "until the morning", "kella seitsmeni"). An
    /// end like that is each day's. "Until June" and "until Friday" are the end of all of it.
    static func isAnHour(_ words: ArraySlice<String>) -> Bool {
        let lead: Set<String> = ["the", "next", "tomorrow", "homme", "järgmise", "kella", "kell", "kl", "at", "about", "around", "umbes"]
        let words = words.drop { lead.contains($0) }
        // "Until tomorrow"
        guard let first = words.first else { return true }
        if words.dropFirst().first.map(months.contains) == true || isWrittenDate(first) { return false }
        if first == "homseni" || PartOfDay.named[first] != nil || ["midnight", "keskööni", "keskpäevani", "lõunani", "pärastlõunani", "hommikuni", "õhtuni", "ööni", "lunch", "lunchtime", "dinner", "bedtime", "breakfast", "sunrise", "sunset"].contains(first) { return true }
        let hour = first.hasSuffix("ni") ? String(first.dropLast(2)).trimmingCharacters(in: CharacterSet(charactersIn: "-")) : first
        return Clock.read([hour], said: true, hasDay: false) != nil
    }

    /// "24.12", "until 10.01": an hour to some, and a day to most.
    private static func isWrittenDate(_ word: String) -> Bool {
        guard let match = word.wholeMatch(of: /([0-9]{1,2})\.([0-9]{1,2})\.?/), let day = Int(match.1), let month = Int(match.2) else { return false }
        return (1...31).contains(day) && (1...12).contains(month)
    }

    /// "Nine", "9:30": the hour in "between nine and five". "Üheksast", "viieni" and "9-st" in Estonian.
    static func isClock(_ word: String, estonian: Bool = false) -> Bool {
        guard estonian else { return Clock.read([word], said: true, hasDay: false) != nil }
        guard word.hasSuffix("st") || word.hasSuffix("ni") else { return false }
        return Clock.read([String(word.dropLast(2)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))], said: true, hasDay: false) != nil
    }

    /// A day, or a time of the year: "Friday", "tomorrow", "July", "Christmas", "reedest", "nädalavahetuseta", "juulis".
    static func namesADay(_ word: String) -> Bool {
        // "Ava Mail" is the app, and hardly ever the month.
        guard !["mail", "mails"].contains(word) else { return false }
        func isNamed(_ word: String) -> Bool {
            Days.named[word] != nil || daysOfAWeek.contains(word) || holidays.contains(word) || seasons.contains(word) || months.contains(word) && !["may", "mar"].contains(word)
                || ["today", "tomorrow", "täna", "homme", "ülehomme", "nädalavahetuse", "tööpäeva", "tööpäevade", "argipäeva", "jõulude", "jõule", "jõulusid", "pühad", "pühi", "puhkus", "puhkuse"].contains(word)
        }
        return isNamed(word) || word == "homsest" || ["st", "ni", "ta", "ks", "le", "l", "s"].contains { word.count > $0.count + 2 && word.hasSuffix($0) && isNamed(String(word.dropLast($0.count))) }
    }
    private static let seasons: Set<String> = [
        "spring", "summer", "autumn", "winter", "kevad", "suvi", "sügis", "talv", "kevade", "suve", "sügise", "talve", "kevadel", "suvel", "sügisel", "talvel",
    ]

    /// "Reedeni", "juunini", "aasta lõpuni": until then, in one word.
    static func isUntilADay(_ words: [String], at index: Int) -> Bool {
        let word = words[index]
        guard word.hasSuffix("ni"), word.count > 4 else { return false }
        if word == "lõpuni" { return index > 0 && ["kuu", "nädala", "aasta", "suve", "kevade", "sügise", "talve"].contains(words[index - 1]) }
        let stem = String(word.dropLast(2))
        return Days.named[stem] != nil || months.contains(stem) || ["jõuludeni", "nädalavahetuseni", "suveni", "sügiseni", "talveni", "kevadeni"].contains(word)
    }

    /// "Weeks", "nädalat": a day or longer.
    static func isDays(_ words: [String], at index: Int) -> Bool { Units.days[words[index]] != nil }

    /// How many minutes a word like "hour" or "minutit" counts.
    static func minutes(in unit: String) -> Int? { Units.minutes[unit] }

    /// Whether the time goes on after `count` words in a way that isn't read: "tomorrow 1 | to 2", "kell kakskümmend | seitse".
    private static func goesOn(_ words: [String], after count: Int) -> Bool {
        guard count < words.count else { return false }
        let next = words[count]
        if ranges.contains(next), count + 1 < words.count { return isNumeric(words[count + 1]) || ["noon", "midnight"].contains(words[count + 1]) }
        return isNumeric(next) && isNumeric(words[count - 1])
    }

    /// Whether the words before `start` belong to the time too: "from 12 to | 1pm", "saja | kahekümne minuti pärast",
    /// "paari | tunni pärast".
    static func startsEarlier(_ words: [String], before start: Int) -> Bool {
        guard start > 0 else { return false }
        let last = words[start - 1]
        if ranges.contains(last), start > 1, isNumeric(words[start - 2]) || months.contains(words[start - 2]) { return true }
        guard Numbers.value(words[start]) != nil || Units.minutes[words[start]] != nil || Units.days[words[start]] != nil else { return false }
        // "1,5 | tunni pärast"
        return isNumeric(last) || roughly.contains(last)
    }

    private static func isNumeric(_ word: String) -> Bool { word.first?.isNumber == true || Numbers.value(word) != nil }

    private static let ranges: Set<String> = ["to", "till", "until", "through", "kuni", "-", "–", "—"]
    /// "Paari tunni pärast" is in about two hours: nobody knows when.
    private static let roughly: Set<String> = ["paari", "mõne", "mitme", "umbes", "ligikaudu", "circa", "about", "around", "teise"]

    /// An hour said alone ("at four"): 1 to 6 are in the afternoon, 7 to 11 in the morning, 12 is noon.
    public static func assumedHour(_ hour: Int) -> Int { (1...6).contains(hour) ? hour + 12 : hour }

    private static func isOver(_ when: When, now: Date, calendar: Calendar) -> Bool {
        guard case .once(let date, let timed) = when else { return false }
        return timed ? date <= now : date < calendar.startOfDay(for: now)
    }

    // MARK: What is left

    /// Whether `words`, which are what is left of a request once a time was read, still say when: "this evening", "in two
    /// weeks", "every other". The time that was read is then only the end of the one that was said. Names ("the Friday
    /// report", "my morning playlist") and how long something takes ("for 20 minutes") don't say when.
    static func saysMore(_ words: [String]) -> Bool { words.indices.contains { saysWhen(words, at: $0) } }

    /// "For two days", "kolm päeva".
    static func saysHowLong(_ words: [String]) -> Bool {
        zip(words, words.dropFirst()).contains { (Units.days[$1] != nil || Units.minutes[$1] != nil) && (isNumeric($0) || ["a", "an"].contains($0)) }
    }

    private static func saysWhen(_ words: [String], at index: Int) -> Bool {
        let word = words[index]
        let next = index + 1 < words.count ? words[index + 1] : nil
        func before(_ count: Int) -> String { index >= count ? words[index - count] : "" }
        // "The weather for tomorrow | every evening at eight"
        if ["today", "tomorrow"].contains(word), before(1) == "for" { return false }
        if always.contains(word) || dayNames.contains(where: { word.count > $0.count && word.hasSuffix($0) }) { return true }
        // "Send this" is a thing. "Send it next" isn't all there was.
        if ["next", "this", "coming", "following", "upcoming"].contains(word) {
            // "Next time I'm there"
            if word == "next", next == "time" { return true }
            // "Click Next"
            return next.map(isPeriod) ?? (word != "this" && !["click", "press", "tap", "hit"].contains(before(1)))
        }
        if ["every", "each", "iga"].contains(word) { return next.map { isPeriod($0) || isNumeric($0) || counted.contains($0) } ?? true }
        // "Send it weekly", and not "my weekly report".
        if cadences.contains(word) { return next.map(prepositions.contains) ?? true }
        // "Üle nädala" is every other week. "Kolm päeva" only says how long.
        if before(1) == "üle", Units.days[word] != nil { return true }
        if englishUnits.contains(word) {
            guard isNumeric(before(1)) || ["a", "an", "few", "couple", "several", "of"].contains(before(1)) || roughly.contains(before(1)) else { return false }
            if ["for", "last", "past"].contains(before(2)) { return false }
            // "The 25 minute timer" is its name.
            return word.hasSuffix("s") || next.map(prepositions.contains) ?? true
        }
        if PartOfDay.named[word] != nil || word == "midnight" || word == "weekend" {
            return openers.contains(before(1)) || before(1) == "the" && openers.contains(before(2))
        }
        // "The report Friday | to Karin"
        if Days.named[word] != nil { return next == nil || next == "to" || openers.contains(before(1)) || next.map { PartOfDay.named[$0] != nil } == true }
        // "In Mail" is the app: Estonian says "5. mail".
        if months.contains(word) { return isDayNumber(before(1)) || next.map(isDayNumber) == true || word != "mail" && openers.contains(before(1)) || ["early", "mid", "late"].contains(before(1)) }
        // "5. jaanuarist": from then on, or that day's
        if word.hasSuffix("st"), months.contains(String(word.dropLast(2))), isDayNumber(before(1)) { return true }
        if word.hasPrefix("mid-"), months.contains(String(word.dropFirst(4))) { return true }
        // "Jaanuari keskel", "nädala keskel", and not "ekraani keskel"
        if word == "keskel" { return Units.days[before(1)] != nil || months.contains(before(1)) || seasons.contains(before(1)) }
        // "Varakevadel", "hilissügisel"
        if ["kevadel", "suvel", "sügisel", "talvel"].contains(where: word.hasSuffix) { return true }
        // "Open Mail at 9 and Slack | at 10"
        if clockLeads.contains(before(1)), isNumeric(word) || ["noon", "midnight"].contains(word) { return true }
        // "At the latest | at nine"
        if ["latest", "earliest"].contains(word), before(1) == "the", before(2) == "at" { return true }
        // "At the end of the day", "by end of June"
        if word == "end", ["at", "by", "before"].contains(before(1)) || before(1) == "the" && ["at", "by", "before"].contains(before(2)) {
            return next == nil || next == "of" && words[(index + 2)...].prefix(3).contains { isPeriod($0) || ["business", "play", "shift", "quarter"].contains($0) }
        }
        // "On Christmas", "on my birthday", "on New Year's Eve"
        if holidays.contains(word) || word == "new" && next?.hasPrefix("year") == true {
            return openers.contains(before(1)) || ["my", "her", "his", "the"].contains(before(1)) && openers.contains(before(2))
        }
        // "In a bit", "in a while"
        if ["bit", "while", "moment", "second", "sec", "jiffy"].contains(word), before(1) == "a", before(2) == "in" { return next.map(prepositions.contains) ?? true }
        // "In spring", "next summer", "in the fall"
        if ["spring", "summer", "autumn", "fall", "winter"].contains(word) { return openers.contains(before(1)) || before(1) == "the" && openers.contains(before(2)) }
        if isNearAnHour(words, at: index) || isDayOfTheMonth(words, at: index) { return true }
        // "On the 5th", "24/12", "on 24.12", "2027-01-05"
        if word.first?.isNumber == true {
            if word.wholeMatch(of: /[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}/) != nil { return true }
            if word.contains("/") || word.contains(".") && word.last?.isNumber == true && openers.contains(before(1)) { return true }
            return word.last?.isNumber == false && isDayNumber(word) && (openers.contains(before(1)) || before(1) == "the" && openers.contains(before(2)))
        }
        return false
    }

    /// "Half six", "six-ish", "poole viieks", "viieks": an hour, and not one that is read.
    private static func isNearAnHour(_ words: [String], at index: Int) -> Bool {
        let word = words[index], before = index > 0 ? words[index - 1] : ""
        func number(_ word: some StringProtocol) -> Bool {
            let word = word.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            return Int(word).map { (0...24).contains($0) } ?? SpokenNumber.single(word[...]).map { (1...24).contains($0) } ?? false
        }
        if word == "ish" || word.hasSuffix("ish") && number(word.dropLast(3)) { return true }
        if ["half", "pool", "poole", "veerand", "kolmveerand"].contains(before), number(word) { return true }
        // "Kaheks päevaks" is how long, and "neljaks inimeseks" how many.
        guard word.hasSuffix("ks"), number(word.dropLast(2)) else { return false }
        return index + 1 == words.count || !words[index + 1].hasSuffix("ks")
    }

    /// "On the fifth", "viiendal", "24-ndal", and not "teisel korrusel".
    private static func isDayOfTheMonth(_ words: [String], at index: Int) -> Bool {
        let word = words[index], next = index + 1 < words.count ? words[index + 1] : nil
        // "The twenty fifth", "the twenty-fifth"
        if let last = word.split(separator: "-").last, englishOrdinals.contains(String(last)) {
            let start = index > 0 && ["twenty", "thirty"].contains(words[index - 1]) ? index - 1 : index
            // "Pay the rent | the fifth"
            return (next == nil || next == "of") && start > 1 && words[start - 1] == "the" && (openers.contains(words[start - 2]) || next == nil && start > 2)
        }
        guard ["esimesel", "teisel", "kolmandal"].contains(word) || word.hasSuffix("ndal") && (word.first?.isNumber == true || SpokenNumber.single(word.dropLast(4)) != nil) else { return false }
        return next?.hasSuffix("l") != true
    }
    private static let englishOrdinals: Set<String> = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth",
        "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth", "twentieth", "thirtieth",
    ]

    /// "Vana-aastaõhtul", "emadepäeval", "jaaniööl".
    private static let dayNames = ["õhtul", "hommikul", "päeval", "ööl"]

    private static func isPeriod(_ word: String) -> Bool {
        Units.days[word] != nil || Units.minutes[word] != nil || PartOfDay.named[word] != nil || Days.named[word] != nil || months.contains(word)
            || ["weekend", "weekday", "nädalavahetus"].contains(word)
    }

    /// "5", "5th", "5."
    private static func isDayNumber(_ word: String) -> Bool { word.first?.isNumber == true && word.count <= 4 && Numbers.ordinal(word) != nil }

    /// These say when wherever they stand.
    private static let always: Set<String> = [
        "today", "tonight", "tomorrow", "yesterday", "o'clock", "am", "pm", "a.m", "p.m", "before", "after", "later", "soon", "now", "afterwards", "mornings", "evenings",
        "afternoons", "weekends", "weekdays", "shortly", "eventually", "someday", "sometime", "asap", "eod",
        "täna", "tänaseks", "homme", "homseks", "ülehomme", "ülehomseks", "eile", "kell", "kella", "kl", "paiku", "pärast", "hiljem", "varsti", "peagi", "nüüd", "praegu", "kohe",
        "hommikul", "hommikuks", "hommikuti", "lõunal", "pärastlõunal", "õhtul", "õhtuks", "õhtuti", "öösel", "öösiti", "keskpäeval", "keskööl", "ajal",
        "igal", "igas", "sel", "tuleval", "tulevasel", "eeloleval", "eelseisval", "järgmisel", "järgmiseks", "ülejärgmisel", "ülejärgmiseks", "nädalal", "kuul", "aastal", "nädalas", "päevas", "ülepäeviti",
        "lõpus", "lõpuks", "alguses", "alguseks", "jooksul", "nädalavahetusel", "nädalavahetuseks", "nädalavahetuseti", "tööpäeviti", "tööpäeval", "iganädalaselt", "igakuiselt", "igapäevaselt", "igapäev",
        "õhtupoole", "hommikupoole", "pärastlõunaks", "lähipäevil", "lähiajal", "uusaastal", "kevadel", "suvel", "sügisel", "talvel", "kevadeks", "suveks", "sügiseks", "talveks",
        "hiljemalt", "alates", "enne", "reedet", "jõuludel", "jõululaupäeval", "jaanipäeval", "sünnipäeval", "aastavahetusel",
        "esmaspäeval", "teisipäeval", "kolmapäeval", "neljapäeval", "reedel", "laupäeval", "pühapäeval",
        "esmaspäevaks", "teisipäevaks", "kolmapäevaks", "neljapäevaks", "reedeks", "laupäevaks", "pühapäevaks",
        "esmaspäeviti", "teisipäeviti", "kolmapäeviti", "neljapäeviti", "reedeti", "laupäeviti", "pühapäeviti",
        "jaanuaril", "veebruaril", "märtsil", "aprillil", "juunil", "juulil", "augustil", "septembril", "oktoobril", "novembril", "detsembril",
        "jaanuaris", "veebruaris", "märtsis", "aprillis", "maikuus", "juunis", "juulis", "augustis", "septembris", "oktoobris", "novembris", "detsembris",
    ]
    private static let englishUnits: Set<String> = [
        "minute", "minutes", "min", "mins", "hour", "hours", "hr", "hrs", "day", "days", "week", "weeks", "fortnight", "month", "months", "year", "years",
    ]
    private static let cadences: Set<String> = ["daily", "weekly", "monthly", "yearly", "hourly", "nightly", "annually", "regularly"]
    private static let counted: Set<String> = ["other", "first", "second", "third", "fourth", "last", "few", "couple", "half", "quarter", "esimene", "viimane", "esimesel", "viimasel", "teine", "kolmas", "neljas", "poole", "pool"]
    private static let openers: Set<String> = [
        "in", "on", "at", "by", "until", "till", "before", "after", "since", "from", "around", "during", "over", "this", "next", "every", "each", "coming",
    ]
    private static let holidays: Set<String> = ["christmas", "xmas", "easter", "midsummer", "thanksgiving", "halloween", "birthday", "anniversary"]
    private static let clockLeads: Set<String> = ["at", "by", "around", "until", "till"]
    private static let prepositions: Set<String> = ["to", "at", "on", "for", "with", "in", "by", "from", "and", "or"]
    static let englishMonths = Set(Dates.english.keys)
    static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "jaanuar", "veebruar", "märts", "aprill", "mai", "juuni", "juuli", "oktoober", "detsember",
        "jaanuari", "veebruari", "märtsi", "aprilli", "augusti", "septembri", "oktoobri", "novembri", "detsembri",
        "jaanuaril", "veebruaril", "märtsil", "aprillil", "mail", "juunil", "juulil", "augustil", "septembril", "oktoobril", "novembril", "detsembril",
    ]

    // MARK: A control and a time

    /// Whether the words after "click" or "vajuta" name a control and also say when to click it: "publish | next Friday at
    /// nine", "send | when it has loaded", "homme kell üheksa | saada". Clicked now, that may be days early, so what only may
    /// be a time counts too. A day or a week with nothing else is a control's own name, also with "tab" or "button" after it
    /// ("next week", "the Friday tab"), and so is what stands in quotes.
    static func saysWhenToClick(_ text: Substring) -> Bool {
        if let first = text.first, let last = text.last, text.count > 1, "\"“„«".contains(first), "\"“”»".contains(last) { return false }
        var words = Word.split(String(text)).map(\.key)
        let count = words.count
        words = Array(words.drop(while: { articles.contains($0) }))
        guard words.count > 1, words.contains(where: { clickHints.contains($0) || $0.first?.isNumber == true }) else { return false }
        let hasArticle = words.count < count
        // "Remind me in an hour" is on the buttons that do that, and "not today" on those that don't.
        if remindButtons.contains(words[0]) || ["not", "mitte"].contains(words[0]) && words.count == 2 { return false }
        let isADeed = !hasArticle && (deeds.contains(words[0]) || RiskWords.isRisky(words[0]))
        // "Publish from tomorrow", "book for Friday". "The post from Friday" and "save for later" are names.
        if isADeed, words.count > 2, ["from", "for"].contains(words[1]), !["last", "past", "yesterday", "later", "now"].contains(words[2]),
           ["today", "tonight", "tomorrow"].contains(words[2]) || reads(words[2...]) { return true }
        dropWhatDescribes(&words, isAThing: hasArticle)
        let hasHour = words.contains(where: hourWords.contains)
        guard words.indices.contains(where: { isAName(words, at: $0) }) else {
            // Nothing but a time: "tomorrow at nine", "in ten minutes". "Next week" and "10:30" are on buttons, and "next
            // Friday" would find the one that says Next.
            guard words.count > 1 else { return false }
            return ["next", "järgmine", "järgmise", "järgmisel"].contains(words[0]) && Days.named[words[1]] != nil
                || hasHour && (reads(words[...]) || words.dropFirst().contains(where: hourWords.contains))
        }
        // "Watch later", "snooze until tomorrow": the button is about that time.
        if !hasHour, timedButtons.contains(words[0]) || zip(words, words.dropFirst()).contains(where: { ["later", "hiljem"].contains($1) && beforeLater.contains($0) }) { return false }

        for index in words.indices where !nowWords.contains(words[index]) && !(determiners.contains(words[index]) && index + 1 == words.count) && !isOfAThing(words, at: index) {
            let isAfterAName = words[..<index].indices.contains { isAName(words, at: $0) }
            if isAfterAName {
                if startsAClause(words, at: index) || saysHowSoon(words, at: index) || reads(words[index...]) || saysWhen(words, at: index) || alsoWhen(words, at: index)
                    || isADeed && isADate(words[index]), !isAPlace(words, at: index) {
                    // "The meeting at nine", "koosolekule kell üheksa" have the time as their own.
                    return !isItsOwnTime(words, at: index, hasArticle: hasArticle)
                }
            } else if !hasArticle, index == 0, startsWithATime(words) {
                return true
            }
        }
        return false
    }

    /// "The team meeting | at nine", "the lunch with Anna | on Friday", "lennule | kell kümme": when it is. "The booking
    /// button | on Friday" is a button, and "launch | at nine" something to do.
    private static func isItsOwnTime(_ words: [String], at index: Int, hasArticle: Bool) -> Bool {
        var end = words[..<index].firstIndex(of: "with") ?? index
        while end > 1, ["for", "on", "at"].contains(words[end - 1]) { end -= 1 }
        guard end > 0 else { return false }
        let thing = words[end - 1]
        guard !clauses.contains(words[index]) else { return false }
        if appointments.contains(thing) { return hasArticle || !englishAppointments.contains(thing) }
        guard LaterGrammar.isAnAppointment(thing), !["launch", "call", "sync", "show", "match", "date", "practice", "demo"].contains(thing) else { return false }
        return hasArticle || thing.hasSuffix("le") || thing.hasSuffix("l")
    }

    /// "In five", "in 30 seconds", "in a couple of hours", "in a moment", and not "in two columns", "in 3D" or "all in one".
    private static func saysHowSoon(_ words: [String], at index: Int) -> Bool {
        guard words[index] == "in", index + 1 < words.count else { return false }
        var end = index + 1
        if ["just", "about", "another"].contains(words[end]), end + 1 < words.count { end += 1 }
        while end < words.count, Int(words[end]) != nil || Numbers.value(words[end]) != nil || ["a", "an", "few", "couple", "several", "some", "more"].contains(words[end]) { end += 1 }
        guard end > index + 1 else { return false }
        return end == words.count && !["one", "1", "a", "an"].contains(words[end - 1]) || end < words.count && (moments.contains(words[end]) || Units.minutes[words[end]] != nil || Units.days[words[end]] != nil)
    }

    /// What only says when to do it after a name: "send | next time Anna writes", "publish | mid January", "värskenda | viie
    /// minuti järel".
    private static func alsoWhen(_ words: [String], at index: Int) -> Bool {
        let word = words[index], before = words[index - 1], next = index + 1 < words.count ? words[index + 1] : nil
        if ["lõunaks", "südaööl", "südaööks"].contains(word) { return true }
        if word == "järel" { return isPeriod(before) || moments.contains(before) }
        if ["next", "every", "each"].contains(word) { return next == "time" }
        if word == "moment" { return before == "the" && next != nil }
        // "At the start of the day", as "at the end of the day" (`saysWhen`)
        if ["start", "beginning", "middle"].contains(word) { return next == "of" && words[(index + 2)...].prefix(3).contains(where: isPeriod) }
        return months.contains(word) && ["mid", "early", "late"].contains(before)
    }

    /// "24.12", "24.12.2026"
    private static func isADate(_ word: String) -> Bool {
        let parts = word.split(separator: ".").map { Int($0) }
        guard (2...3).contains(parts.count), let day = parts[0], let month = parts[1] else { return false }
        return (1...31).contains(day) && (1...12).contains(month)
    }

    /// A word that says which one, before a thing and not a time: "järgmisel | lingil", "the post from 2 hours | ago", "luba
    /// rakenduse kasutamise | ajal", "lõpus | olev nupp".
    private static func isOfAThing(_ words: [String], at index: Int) -> Bool {
        let next = index + 1 < words.count ? words[index + 1] : nil
        switch words[index] {
        case "järgmisel", "ülejärgmisel", "sel", "igal", "igas": return next.map { !isPeriod($0) && !always.contains($0) && !["korral", "võimalusel"].contains($0) } ?? false
        case "ajal": return index > 0 && words[index - 1].hasSuffix("kasutamise")
        case "lõpus", "alguses": return next?.hasPrefix("olev") == true
        default: return next == "ago"
        }
    }

    /// "Homme kell üheksa | saada", "at nine | send", "kui see on valmis | avalda", and not "today | view".
    private static func startsWithATime(_ words: [String]) -> Bool {
        if openingClauses.contains(words[0]), words.count > 2 { return true }
        func leavesAName(_ count: Int) -> Bool { words.indices.dropFirst(count).contains { isAName(words, at: $0) && !controlNouns.contains(words[$0]) } }
        if always.contains(words[0]), !["before", "after"].contains(words[0]), !isOfAThing(words, at: 0), leavesAName(1) { return true }
        return stride(from: min(words.count - 1, maxWords), through: 2, by: -1).contains { leavesAName($0) && reads(words[..<$0]) }
    }

    private static func startsAClause(_ words: [String], at index: Int) -> Bool {
        guard index + 1 < words.count else { return false }
        let next = words[index + 1]
        if words[index] == "as" { return ["soon", "long"].contains(next) }
        // "Next once more", "Adobe After Effects", "Allow While Using App"
        return clauses.contains(words[index]) && !["more", "again", "effects", "using"].contains(next)
    }

    /// "Lehe lõpus" and "the link at the end" are where it is.
    private static func isAPlace(_ words: [String], at index: Int) -> Bool {
        if ["lõpus", "lõpuks", "alguses", "alguseks"].contains(words[index]) {
            return index == 0 || !isPeriod(words[index - 1]) && words[index - 1] != "tööpäeva"
        }
        return words[index] == "end" && index + 1 == words.count
    }

    /// "The report | from last Friday", "save | for later": what it is, not when to click it. `isAThing`: "the plan | for
    /// Friday", and not "publish for Friday".
    private static func dropWhatDescribes(_ words: inout [String], isAThing: Bool) {
        var index = 1
        while index + 1 < words.count {
            // "At the end | of the day" is when.
            guard describing.contains(words[index]), !["end", "start", "beginning", "middle", "close"].contains(words[index - 1]) else { index += 1; continue }
            let start = ["last", "past", "this", "next", "the"].contains(words[index + 1]) && index + 2 < words.count ? index + 2 : index + 1
            let end = stride(from: min(words.count, start + maxWords), to: start, by: -1).first { reads(words[start..<$0]) }
                ?? (always.contains(words[start]) || isPeriod(words[start]) ? start + 1 : nil)
            guard let end, words[index] != "for" || (isAThing || ["later", "today", "tomorrow", "now"].contains(words[start]))
                    && !words[start..<end].contains(where: { hourWords.contains($0) || isNumeric($0) }) else { index += 1; continue }
            words.removeSubrange(index..<end)
        }
    }

    /// Whether the word names something, rather than being part of a time: "next" is a button in "next on Monday", and part of
    /// one in "next week".
    private static func isAName(_ words: [String], at index: Int) -> Bool {
        let word = words[index]
        let before = index > 0 ? words[index - 1] : "", next = index + 1 < words.count ? words[index + 1] : nil
        if articles.contains(word) || always.contains(word) || nowWords.contains(word) || prepositions.contains(word) || clockLeads.contains(word) || isNumeric(word) || Days.named[word] != nil {
            return false
        }
        if determiners.contains(word) { return next.map { !isPeriod($0) } ?? true }
        if months.contains(word) { return !isDayNumber(before) && next.map(isDayNumber) != true }
        if isPeriod(word) { return !(determiners.contains(before) || isNumeric(before) || always.contains(before) || articles.contains(before) || isPeriod(before)) }
        return true
    }

    /// Whether `words` are a time, or say when in a way that may be two.
    private static func reads(_ words: ArraySlice<String>) -> Bool {
        guard !words.isEmpty, words.count <= maxWords else { return false }
        if case .none = read(words, now: .now, calendar: .current) { return false }
        return true
    }

    private static let articles: Set<String> = ["the", "a", "an", "my", "on"]
    private static let determiners: Set<String> = ["next", "this", "coming", "last", "past", "previous", "every", "each", "iga", "järgmine", "järgmise", "eelmine", "eelmise", "see"]
    /// "Buy now" and "not now" are buttons, and now is when they are clicked. What is over is no time to click either.
    private static let nowWords: Set<String> = ["now", "nüüd", "praegu", "kohe", "yesterday", "eile"]
    private static let clauses: Set<String> = [
        "when", "whenever", "once", "until", "till", "while", "during", "if", "unless", "before", "after", "kui", "kuni", "enne", "pärast", "peale", "niipea", "juhul",
    ]
    private static let openingClauses: Set<String> = ["when", "if", "unless", "kui", "niipea"]
    private static let describing: Set<String> = ["from", "of", "about", "since", "for"]
    /// With one of these a time is one to do something at, also when nothing else is named.
    private static let hourWords: Set<String> = ["at", "in", "by", "kell", "kella", "o'clock", "pärast"]
    static let remindButtons: Set<String> = ["remind", "tuleta", "meenuta"]
    private static let timedButtons: Set<String> = ["snooze", "ask"]
    private static let beforeLater: Set<String> = ["watch", "read", "maybe", "again", "me", "vaata", "loe", "proovi", "uuesti"]
    /// What is done, and so may be done at another time.
    private static let deeds: Set<String> = ["start", "book", "launch", "saada", "avalda", "postita", "osta", "maksa", "telli", "esita", "kinnita"]
    private static let moments: Set<String> = ["second", "seconds", "sec", "secs", "moment", "moments", "bit", "while", "of", "sekundi"]
    private static let englishAppointments: Set<String> = ["meeting", "event", "appointment", "slot", "booking", "reservation", "alarm", "reminder"]
    static let appointments = englishAppointments.union([
        "koosolek", "koosolekut", "koosolekule", "koosolekul", "kohtumine", "kohtumist", "kohtumisele", "kohtumisel", "sündmus", "sündmust", "sündmusele", "sündmusel",
        "üritus", "üritust", "üritusele", "üritusel", "äratus", "äratust", "äratusele", "äratusel", "meeldetuletus", "meeldetuletust", "meeldetuletusele", "meeldetuletusel",
    ])
    private static let controlNouns: Set<String> = [
        "button", "tab", "view", "link", "option", "column", "row", "cell", "slot", "section", "menu", "item", "filter", "field", "icon", "card", "checkbox",
        "nupp", "nuppu", "nupule", "vaade", "vaadet", "vaatele", "vaheleht", "vahelehte", "vahelehele", "sakk", "sakki", "sakile", "linki", "lingile", "kaart", "kaarti", "kaardile",
        "rida", "reale", "veerg", "veergu", "veerule", "valik", "valikut", "valikule", "ikoon", "ikooni", "ikoonile", "menüü", "menüüd", "väli", "välja", "väljale", "kirje", "kirjet", "kirjele",
        "nupul", "vaatel", "vahelehel", "sakil", "lingil", "kaardil", "real", "veerul", "valikul", "ikoonil", "väljal", "kirjel",
    ]
    /// Without one of these, or a digit, there is no time: a name costs one look at each word.
    private static let clickHints: Set<String> = always.union(clauses).union(determiners).union(hourWords).union(cadences).union(englishUnits).union(holidays)
        .union(Days.named.keys).union(PartOfDay.named.keys).union(PartOfDay.habitual.keys).union(["as", "end", "midnight", "midday", "weekend", "new", "on", "moment", "mid", "early", "late", "järel", "lõunaks", "südaööl", "südaööks"]).subtracting(nowWords)

    // MARK: Reading

    private static let maxWords = 12

    private static func rest(_ text: String, from: String.Index?, to: String.Index?) -> String {
        var rest = to.map { text[..<$0] } ?? (from.map { text[$0...] } ?? "")
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:–—-"))
        rest = rest.trimmingCharacters(in: edges)[...]
        return String(rest)
    }

    private struct Word {
        var key: String
        var range: Range<String.Index>

        static func split(_ text: String) -> [Word] {
            var words: [Word] = []
            var index = text.startIndex
            while index < text.endIndex {
                if text[index].isWhitespace { index = text.index(after: index); continue }
                var end = index
                while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
                let raw = text[index..<end].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;!?.\"“”"))
                if !raw.isEmpty { words.append(Word(key: raw, range: index..<end)) }
                index = end
            }
            return words
        }
    }

    private enum Reading {
        case none
        /// Every word says when, but together they aren't one time: "tonight at four", "Monday and Thursday at ten".
        case unclear
        case time(When, assumed: Bool)
    }

    /// A parse over the words, all of which must be read.
    private static func read(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> Reading {
        guard let parts = Parts(words, now: now, calendar: calendar) else { return .none }
        if let (when, assumed) = parts.when(now: now, calendar: calendar) { return .time(when, assumed: assumed) }
        return parts.saysWhen ? .unclear : .none
    }

    /// What the words gave so far. Each kind at most once: "Friday Monday" isn't one time.
    private struct Parts {
        var every = false
        var days: Set<Int>?
        var week: Week?
        var date: Date?
        /// "5 January", with a year or without.
        var onDate: Dates.Said?
        var monthDay: Int?
        var clock: ClockTime?
        /// "morning", "evening": moves an hour said alone to its half of the day.
        var partOfDay: PartOfDay?
        /// "Friday night at two" is in the night after that Friday. "Friday at two at night" may be in the one before.
        var isPartOfThatDay = false
        var delay: TimeInterval?
        var interval: Int?

        init() {}

        /// Nil unless every word says when.
        init?(_ words: ArraySlice<String>, now: Date, calendar: Calendar) {
            var index = words.startIndex
            while index < words.endIndex {
                guard let used = take(words[index...], now: now, calendar: calendar) else { return nil }
                index += used
            }
        }

        /// More than "morning" alone, which names things ("morning report").
        var saysWhen: Bool {
            clock != nil || days != nil || week != nil || date != nil || onDate != nil || monthDay != nil || delay != nil || interval != nil
        }

        mutating func take(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> Int? {
            guard let word = words.first else { return nil }
            let next = words.dropFirst().first
            let afterNext = words.dropFirst(2).first
            let today = calendar.startOfDay(for: now)

            // "every", "each", "iga", "igal": the rest says what.
            if ["every", "each", "iga", "igal"].contains(word), !every, days == nil {
                every = true
                // "Every 30 minutes", "every half hour", "iga kahe tunni tagant"
                if let (minutes, count) = Length.again(words.dropFirst()) { interval = minutes; return 1 + count }
                if let next, ["day", "päev", "päeval"].contains(next) { days = Set(1...7); return 2 }
                if let next, ["working", "business", "work"].contains(next), afterNext == "day" { days = Recurrence.weekdays; return 3 }
                if let next, let part = PartOfDay.named[next] { (days, partOfDay, isPartOfThatDay) = (Set(1...7), part, true); return 2 }
                return next == nil ? nil : 1
            }
            if ["daily", "everyday", "igapäev", "igapäevaselt"].contains(word), !every { every = true; days = Set(1...7); return 1 }
            if ["hourly"].contains(word), !every { every = true; interval = 60; return 1 }

            // "Friday, 25 December", "on the 5th of January", "5. jaanuaril". Before the hour, which "5" could be too.
            if onDate == nil, date == nil, week == nil, !every, let (said, count) = Dates.read(words) {
                onDate = said
                return count
            }

            // "in 20 minutes", "in two weeks", "20 minuti pärast".
            if delay == nil, date == nil, days == nil, !every, let (length, count) = Length.read(words) {
                switch length {
                case .minutes(let minutes): delay = Double(minutes) * 60
                case .days(let unit, let count): date = calendar.date(byAdding: unit, value: count, to: today)
                }
                return count
            }
            // "Mornings at nine", "in the evenings", "Friday mornings", "hommikuti": every one of them.
            let inThe = word == "in" && next == "the" ? 2 : 0
            if let said = inThe > 0 ? afterNext : word, let part = PartOfDay.habitual[said], partOfDay == nil, date == nil, week == nil {
                (every, days, partOfDay, isPartOfThatDay) = (true, days ?? Set(1...7), part, true)
                return inThe + 1
            }
            if word == "in" {
                // "in the morning"
                if next == "the", let afterNext, let part = PartOfDay.named[afterNext], partOfDay == nil { partOfDay = part; return 3 }
                return nil
            }

            // Days.
            if date == nil, days == nil {
                let offsets = ["today": 0, "täna": 0, "tonight": 0, "tomorrow": 1, "homme": 1, "ülehomme": 2,
                               "yesterday": -1, "eile": -1]
                if let offset = offsets[word] {
                    date = calendar.date(byAdding: .day, value: offset, to: today)
                    if word == "tonight", partOfDay == nil { (partOfDay, isPartOfThatDay) = (.tonight, true) }
                    return 1
                }
                if word == "day" || word == "the" && next == "day" {
                    let start = word == "the" ? 1 : 0
                    guard words.dropFirst(start + 1).starts(with: ["after", "tomorrow"]) else { return nil }
                    date = calendar.date(byAdding: .day, value: 2, to: today)
                    return start + 3
                }
                // "this evening", "sel õhtul"
                if ["this", "sel"].contains(word), let next, let part = PartOfDay.named[next], partOfDay == nil {
                    (date, partOfDay, isPartOfThatDay) = (today, part, true)
                    return 2
                }
                if ["weekday", "weekdays", "workday", "workdays", "tööpäev", "tööpäeva", "tööpäeval", "tööpäevadel", "tööpäeviti", "argipäev", "argipäeva", "argipäeval", "argipäevadel", "argipäeviti"].contains(word) {
                    every = true; days = Recurrence.weekdays; return 1
                }
                if ["weekend", "weekends", "nädalavahetus", "nädalavahetusel", "nädalavahetuseti"].contains(word) {
                    guard every || word.hasSuffix("s") || word.hasSuffix("ti") else { return nil }
                    every = true; days = Recurrence.weekend; return 1
                }
            }
            if week == nil, date == nil, !every, let (week, count) = Week.read(words, calendar: calendar) {
                self.week = week
                return count
            }
            // "Õhtusöök on reedel": there "on" is "is".
            if word == "on", let next, Days.english.contains(next) { return 1 }
            if ["this", "sel", "see"].contains(word), let next, Days.named[next] != nil { return 1 }
            if word == "on", ["weekdays", "workdays", "weekends"].contains(next) { return 1 }
            if word == "on", next == "next", let afterNext, Days.named[afterNext] != nil { return 1 }
            if let day = Days.named[word], date == nil {
                if Days.plural.contains(word) { every = true }
                days = (days ?? []).union([day])
                return 1
            }
            // "Monday and Thursday", "esmaspäeval ja neljapäeval"
            if ["and", "ja"].contains(word), days != nil, let next, Days.named[next] != nil { return 1 }
            // "on the 1st of every month", "iga kuu 1. kuupäeval"
            // "Every week on Friday", "iga nädala reedel"
            if every, days == nil, ["week", "nädal", "nädala"].contains(word), let next, next == "on" || Days.named[next] != nil { return 1 }
            if every, ["month", "kuu", "kuul"].contains(word), monthDay == nil {
                // "Every month on the 5th", "every month on day 5"
                let day = words.dropFirst().drop { ["on", "the", "day"].contains($0) }
                if let said = day.first, let number = Numbers.ordinal(said) {
                    monthDay = number
                    return day.startIndex - words.startIndex + (["kuupäeval", "päeval", "day"].contains(day.dropFirst().first ?? "") ? 2 : 1)
                }
            }
            if word == "on", next == "the", let afterNext, let day = Numbers.ordinal(afterNext), monthDay == nil {
                let tail = Array(words.dropFirst(3).prefix(3))
                if tail == ["of", "every", "month"] || tail == ["of", "each", "month"] { every = true; monthDay = day; return 6 }
                return nil
            }

            // The time of day.
            let isAtNight = word == "at" && next == "night"
            if let part = isAtNight ? .night : PartOfDay.named[word], partOfDay == nil {
                partOfDay = part
                isPartOfThatDay = clock == nil && (date != nil || days != nil || onDate != nil)
                return isAtNight ? 2 : 1
            }
            if clock == nil {
                let said = ["at", "kell", "kella", "kl", "@"].contains(word)
                let hasDay = days != nil || date != nil || onDate != nil || partOfDay != nil
                if let (time, count) = Clock.read(said ? words.dropFirst() : words, said: said, hasDay: hasDay) {
                    clock = time
                    return count + (said ? 1 : 0)
                }
            }
            return nil
        }

        func when(now: Date, calendar: Calendar) -> (when: When, assumed: Bool)? {
            if let delay {
                guard !every, days == nil, week == nil, date == nil, onDate == nil, clock == nil, monthDay == nil, partOfDay == nil else { return nil }
                return (.once(now.addingTimeInterval(delay), timed: true), false)
            }
            if let interval {
                guard days == nil, week == nil, date == nil, clock == nil, monthDay == nil, interval >= 1 else { return nil }
                return (.every(.interval(minutes: interval)), false)
            }
            let today = calendar.startOfDay(for: now)
            var date = date
            if let onDate {
                // "Friday, 25 December" is one day, when that is a Friday.
                guard !every, date == nil, week == nil, let day = onDate.next(from: today, calendar: calendar),
                      days.map({ $0 == [calendar.component(.weekday, from: day)] }) ?? true else { return nil }
                date = day
            }
            var time: TimeOfDay?
            switch timeOfDay(isToday: date == today) {
            case .unsaid: break
            case .unclear: return nil
            case .at(let said): time = said
            }

            if every {
                guard date == nil, week == nil, let time else { return nil }
                if let monthDay {
                    guard days == nil, !time.isNextDay else { return nil }
                    return (.every(.monthly(day: monthDay, hour: time.hour, minute: time.minute)), time.assumed)
                }
                guard let days else { return nil }
                if days.count == 7 { return (.every(.daily(hour: time.hour, minute: time.minute)), time.assumed) }
                // "Every Friday night at two" is on Saturdays.
                let on = time.isNextDay ? Set(days.map { $0 % 7 + 1 }) : days
                return (.every(.weekly(days: on, hour: time.hour, minute: time.minute)), time.assumed)
            }
            guard monthDay == nil else { return nil }
            func at(_ day: Date?, _ time: TimeOfDay) -> Date? {
                day.flatMap { calendar.date(byAdding: .day, value: time.isNextDay ? 1 : 0, to: $0) }
                    .flatMap { calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: $0) }
            }
            func next(_ time: TimeOfDay) -> Date? {
                calendar.nextDate(after: now, matching: DateComponents(hour: time.hour, minute: time.minute, second: 0), matchingPolicy: .nextTime)
            }
            if let days, onDate == nil {
                // "Friday at four": the next one, and only one day.
                guard days.count == 1, let day = days.first,
                      let ahead = Week.days(to: day, in: week, from: calendar.component(.weekday, from: now), firstWeekday: calendar.firstWeekday),
                      let date = calendar.date(byAdding: .day, value: ahead, to: today) else { return nil }
                guard let time else { return (.once(date, timed: false), false) }
                guard let found = at(date, time) else { return nil }
                if week == nil, found <= now { return at(calendar.date(byAdding: .day, value: 7, to: date), time).map { (.once($0, timed: true), time.assumed) } }
                return (.once(found, timed: true), time.assumed)
            }
            guard week == nil else { return nil }
            if let date {
                guard let time else { return (.once(date, timed: false), false) }
                // The night is still the same day to whoever says "tonight at one", also after midnight.
                return (date == today && time.isNextDay ? next(time) : at(date, time)).map { (.once($0, timed: true), time.assumed) }
            }
            guard clock != nil, let time else { return nil }
            return next(time).map { (.once($0, timed: true), time.assumed) }
        }

        private struct TimeOfDay {
            var hour: Int
            var minute = 0
            /// It is in the night after the day that was named: "Friday night at two", "tonight at twelve".
            var isNextDay = false
            var assumed = false
        }

        private enum SaidTime {
            case unsaid, unclear, at(TimeOfDay)
        }

        private func timeOfDay(isToday: Bool) -> SaidTime {
            guard let clock else { return partOfDay.map { .at(TimeOfDay(hour: $0.usualHour)) } ?? .unsaid }
            let hasOneDay = !isToday && (date != nil || onDate != nil || monthDay != nil || (days.map { $0.count < 7 } ?? false))
            guard let partOfDay else {
                // "Friday at midnight" is how that day begins to some, and how it ends to others.
                if clock.isMidnight, hasOneDay { return .unclear }
                let hour = clock.isCertain ? clock.hour : SpokenTime.assumedHour(clock.hour)
                return .at(TimeOfDay(hour: hour, minute: clock.minute, isNextDay: isToday && hour == 0,
                                     assumed: !clock.isCertain && (1...11).contains(clock.hour)))
            }
            guard let (hour, isNextDay) = partOfDay.hour(clock.hour, isCertain: clock.isCertain) else { return .unclear }
            if isNextDay, hasOneDay, !isPartOfThatDay { return .unclear }
            return .at(TimeOfDay(hour: hour, minute: clock.minute, isNextDay: isNextDay))
        }
    }

    /// Which week the day is in, when the words say more than its name.
    private enum Week {
        /// "Next Friday": never today, and this week's to some, next week's to others.
        case next
        /// "Friday next week", "järgmisel reedel": in the calendar week `count` weeks on. `firstDay`: the one weeks begin with.
        case later(count: Int, firstDay: Int)

        static func read(_ words: ArraySlice<String>, calendar: Calendar) -> (Week, count: Int)? {
            guard let word = words.first, let next = words.dropFirst().first else { return nil }
            switch word {
            case "next" where next == "week": return (.later(count: 1, firstDay: calendar.firstWeekday), 2)
            case "of" where words.dropFirst().starts(with: ["next", "week"]): return (.later(count: 1, firstDay: calendar.firstWeekday), 3)
            case "next" where Days.named[next] != nil: return (.next, 1)
            case "järgmisel", "järgmise", "järgmine":
                if ["nädalal", "nädala"].contains(next) { return (.later(count: 1, firstDay: 2), 2) }
                return Days.named[next] != nil ? (.later(count: 1, firstDay: 2), 1) : nil
            case "ülejärgmisel", "ülejärgmise", "ülejärgmine":
                if ["nädalal", "nädala"].contains(next) { return (.later(count: 2, firstDay: 2), 2) }
                return Days.named[next] != nil ? (.later(count: 2, firstDay: 2), 1) : nil
            default: return nil
            }
        }

        /// How many days from today (`today` as `Calendar` counts weekdays) it is to `day`. Nil: people mean two different
        /// ones ("next Friday" on a Tuesday), so nobody but the user can say which.
        static func days(to day: Int, in week: Week?, from today: Int, firstWeekday: Int) -> Int? {
            let ahead = (day - today + 7) % 7
            switch week {
            case nil: return ahead
            case .next:
                let coming = ahead == 0 ? 7 : ahead
                let leftOfThisWeek = 6 - (today - firstWeekday + 7) % 7
                return coming > leftOfThisWeek ? coming : nil
            case .later(let count, let firstDay):
                return 7 * count - (today - firstDay + 7) % 7 + (day - firstDay + 7) % 7
            }
        }
    }

    /// A day of the year by its month: "5 January", "January 5th", "the 5th of January", "5. jaanuaril".
    private enum Dates {
        struct Said {
            var day: Int
            var month: Int
            var year: Int?

            /// The next one from `today` on. Nil for one that isn't in the calendar, and for one that was just over: whoever
            /// says "20 December" on the 22nd hardly means next year.
            func next(from today: Date, calendar: Calendar) -> Date? {
                func date(in year: Int) -> Date? {
                    calendar.date(from: DateComponents(year: year, month: month, day: day)).flatMap { calendar.component(.day, from: $0) == day ? $0 : nil }
                }
                if let year { return date(in: year) }
                let thisYear = calendar.component(.year, from: today)
                guard let first = date(in: thisYear) else { return nil }
                if first >= today { return first }
                return today.timeIntervalSince(first) > 60 * 86400 ? date(in: thisYear + 1) : nil
            }
        }

        static func read(_ words: ArraySlice<String>) -> (Said, count: Int)? {
            var rest = words
            if rest.first == "on" { rest = rest.dropFirst() }
            if rest.first == "the" { rest = rest.dropFirst() }
            var said: Said?
            if let word = rest.first, let day = day(word) {
                rest = rest.dropFirst()
                if rest.first == "of" { rest = rest.dropFirst() }
                guard let name = rest.first, let month = english[name] ?? estonian[name] else { return nil }
                // "5. jaanuari hommikul" says when. "5. jaanuari | arve" is that day's.
                if genitives.contains(name), rest.count == 1 { return nil }
                said = Said(day: day, month: month)
            } else if let month = rest.first.flatMap({ english[$0] }) {
                rest = rest.dropFirst()
                if rest.first == "the" { rest = rest.dropFirst() }
                guard let day = rest.first.flatMap(day) else { return nil }
                said = Said(day: day, month: month)
            }
            guard var said else { return nil }
            rest = rest.dropFirst()
            if let year = rest.first.flatMap({ Int($0) }), (2000...2199).contains(year) {
                said.year = year
                rest = rest.dropFirst()
            }
            return (said, rest.startIndex - words.startIndex)
        }

        /// "5", "5th", "first": and not the "last" one of a month.
        private static func day(_ word: String) -> Int? { ["last", "viimasel"].contains(word) ? nil : Numbers.ordinal(word) }

        static let english: [String: Int] = {
            let names = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
            var months = ["sept": 9]
            for (index, name) in names.enumerated() { months[name] = index + 1; months[String(name.prefix(3))] = index + 1 }
            return months
        }()
        private static let genitives: Set<String> = ["jaanuari", "veebruari", "märtsi", "aprilli", "augusti", "septembri", "oktoobri", "novembri", "detsembri"]
        private static let estonian: [String: Int] = {
            let names = ["jaanuar", "veebruar", "märts", "aprill", "mai", "juuni", "juuli", "august", "september", "oktoober", "november", "detsember"]
            let stems = ["jaanuari", "veebruari", "märtsi", "aprilli", "mai", "juuni", "juuli", "augusti", "septembri", "oktoobri", "novembri", "detsembri"]
            var months = ["mail": 5]
            for (index, name) in names.enumerated() {
                for form in [name, stems[index], stems[index] + "l"] where form != "mail" { months[form] = index + 1 }
            }
            return months
        }()
    }

    /// How long it is until then: "in 20 minutes", "in two and a half hours", "in two weeks", "two weeks from now", "kolme
    /// päeva pärast". Days and longer move the date, and leave the hour open ("in two weeks at nine").
    private enum Length {
        case minutes(Int)
        case days(Calendar.Component, Int)

        static func read(_ words: ArraySlice<String>) -> (Length, count: Int)? {
            guard let first = words.first else { return nil }
            if first == "in" {
                guard let (length, count) = english(words.dropFirst()) else { return nil }
                return (length, 1 + count + (words.dropFirst(1 + count).starts(with: ["from", "now"]) ? 2 : 0))
            }
            guard words.count > 1 else { return nil }
            if let end = words.prefix(7).firstIndex(of: "pärast") {
                var said = words[..<end]
                // "tunni aja pärast"
                if said.last == "aja" { said = said.dropLast() }
                return estonian(said).map { ($0, end - words.startIndex + 1) }
            }
            guard words.contains("now"), let (length, count) = english(words),
                  words.dropFirst(count).starts(with: ["from", "now"]) else { return nil }
            return (length, count + 2)
        }

        /// How often, after "every": "hour", "30 minutes", "half hour", "two and a half hours", "30 minuti järel", "poole tunni
        /// tagant". Every few days isn't one: that has an hour, too.
        static func again(_ words: ArraySlice<String>) -> (minutes: Int, count: Int)? {
            if let end = words.prefix(7).firstIndex(where: { ["järel", "tagant"].contains($0) }) {
                var said = words[..<end]
                // "Iga tunni aja tagant"
                if said.last == "aja" { said = said.dropLast() }
                guard case .minutes(let minutes)? = estonian(said) else { return nil }
                return (minutes, end - words.startIndex + 1)
            }
            for (said, minutes) in fractions where words.starts(with: said) { return (minutes, said.count) }
            if let minutes = words.first.flatMap({ Units.minutes[$0] }) {
                return minutes == 60 && words.dropFirst().starts(with: ["and", "a", "half"]) ? (90, 4) : (minutes, 1)
            }
            guard case (.minutes(let minutes), let count)? = english(words) else { return nil }
            return (minutes, count)
        }

        private static let fractions: [([String], Int)] = [
            (["half", "hour"], 30), (["half", "an", "hour"], 30), (["quarter", "hour"], 15), (["quarter", "of", "an", "hour"], 15), (["pool", "tundi"], 30),
            (["pooltund"], 30), (["veerand", "tundi"], 15), (["veerandtund"], 15), (["kolmveerand", "tundi"], 45), (["poolteist", "tundi"], 90),
        ]

        private static func english(_ words: ArraySlice<String>) -> (Length, count: Int)? {
            if words.starts(with: ["half", "an", "hour"]) || words.starts(with: ["a", "half", "hour"]) { return (.minutes(30), 3) }
            let half = ["and", "a", "half"]
            let isOne = ["a", "an"].contains(words.first)
            guard let (amount, used) = isOne ? (1, 1) : Numbers.read(words), amount > 0 else { return nil }
            var count = used
            var more = 0
            if words.dropFirst(count).starts(with: half) { more = 30; count += 3 }
            guard let unit = words.dropFirst(count).first else { return nil }
            count += 1
            guard let minutes = Units.minutes[unit] else {
                guard more == 0, let (component, each) = Units.days[unit], !words.dropFirst(count).starts(with: half) else { return nil }
                return (.days(component, amount * each), count)
            }
            guard minutes == 60 else { return more == 0 ? (.minutes(amount * minutes), count) : nil }
            if more == 0 {
                let rest = words.dropFirst(count)
                let joined = rest.first == "and" ? 1 : 0
                if rest.starts(with: half) {
                    (more, count) = (30, count + 3)
                } else if let (extra, used) = Numbers.read(rest.dropFirst(joined)), let unit = rest.dropFirst(joined + used).first, Units.minutes[unit] == 1 {
                    (more, count) = (extra, count + joined + used + 1)
                }
            }
            return (.minutes(amount * 60 + more), count)
        }

        /// All of `words`, which stand before "pärast".
        private static func estonian(_ words: ArraySlice<String>) -> Length? {
            guard let first = words.first, let last = words.last else { return nil }
            if words.count == 1, let minutes = ["pooltunni": 30, "veerandtunni": 15][first] { return .minutes(minutes) }
            if words.count == 2, let minutes = parts[first] { return Units.minutes[last] == 60 ? .minutes(minutes) : nil }
            let (amount, used) = Numbers.read(words) ?? (1, 0)
            var rest = words.dropFirst(used)
            var more = 0
            if used > 0, rest.starts(with: ["ja", "poole"]) { more = 30; rest = rest.dropFirst(2) }
            guard amount > 0, let unit = rest.popFirst() else { return nil }
            guard let minutes = Units.minutes[unit] else {
                guard more == 0, rest.isEmpty, let (component, each) = Units.days[unit] else { return nil }
                return .days(component, amount * each)
            }
            if minutes == 60, more == 0, rest.first == "ja", let (extra, used) = Numbers.read(rest.dropFirst()), rest.count == used + 2, Units.minutes[last] == 1 {
                return .minutes(amount * 60 + extra)
            }
            return rest.isEmpty && (more == 0 || minutes == 60) ? .minutes(amount * minutes + more) : nil
        }

        private static let parts = ["veerand": 15, "pool": 30, "poole": 30, "kolmveerand": 45, "poolteist": 90, "pooleteise": 90]
    }

    private enum PartOfDay {
        case morning, noon, afternoon, evening, tonight, night

        static let named: [String: PartOfDay] = [
            "morning": .morning, "hommikul": .morning, "hommik": .morning,
            "noon": .noon, "keskpäeval": .noon, "midday": .noon,
            "afternoon": .afternoon, "pärastlõunal": .afternoon, "lõunal": .noon,
            "evening": .evening, "õhtul": .evening, "õhtu": .evening,
            "night": .night, "öösel": .night,
        ]
        static let habitual: [String: PartOfDay] = [
            "mornings": .morning, "afternoons": .afternoon, "evenings": .evening, "nights": .night,
            "hommikuti": .morning, "õhtuti": .evening, "öösiti": .night,
        ]

        var usualHour: Int {
            switch self {
            case .morning: 9
            case .noon: 12
            case .afternoon: 15
            case .evening, .tonight: 19
            case .night: 22
            }
        }

        /// `hour`, as it was said, in this part of the day, and whether that is after midnight, when the next day has begun.
        /// Nil when the two don't go together ("this evening at nine am") or may mean two times ("tonight at four").
        func hour(_ hour: Int, isCertain: Bool) -> (hour: Int, isNextDay: Bool)? {
            if isCertain {
                switch self {
                case .morning: return hour < 12 ? (hour, false) : nil
                case .noon: return (11...14).contains(hour) ? (hour, false) : nil
                case .afternoon: return (12...18).contains(hour) ? (hour, false) : nil
                case .evening, .tonight, .night: return hour <= 5 ? (hour, true) : hour >= 16 ? (hour, false) : nil
                }
            }
            switch (self, hour) {
            case (.morning, 12): return nil
            case (.morning, _): return (hour, false)
            case (.noon, 11...12), (.afternoon, 12): return (hour, false)
            case (.noon, 4...), (.afternoon, 8...): return nil
            case (.evening, 12), (.tonight, 12), (.night, 12): return (0, true)
            case (.evening, ...3), (.tonight, 4...5): return nil
            case (.tonight, ...3), (.night, ...5): return (hour, true)
            default: return (hour + 12, false)
            }
        }
    }

    private enum Units {
        static let minutes: [String: Int] = [
            "minute": 1, "minutes": 1, "min": 1, "mins": 1, "minut": 1, "minutit": 1, "minuti": 1,
            "hour": 60, "hours": 60, "hr": 60, "hrs": 60, "tund": 60, "tundi": 60, "tunni": 60,
        ]
        static let days: [String: (Calendar.Component, Int)] = [
            "day": (.day, 1), "days": (.day, 1), "päev": (.day, 1), "päeva": (.day, 1),
            "week": (.day, 7), "weeks": (.day, 7), "fortnight": (.day, 14), "nädal": (.day, 7), "nädalat": (.day, 7), "nädala": (.day, 7),
            "month": (.month, 1), "months": (.month, 1), "kuu": (.month, 1), "kuud": (.month, 1),
            "year": (.year, 1), "years": (.year, 1), "aasta": (.year, 1), "aastat": (.year, 1),
        ]
    }

    private enum Days {
        static let named: [String: Int] = {
            let english = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
            let estonian = ["pühapäev", "esmaspäev", "teisipäev", "kolmapäev", "neljapäev", "reede", "laupäev"]
            var named: [String: Int] = [:]
            for (index, name) in english.enumerated() { named[name] = index + 1; named[name + "s"] = index + 1 }
            for (index, name) in estonian.enumerated() {
                let stem = name == "reede" ? "reede" : name + "a"
                for form in [name, name == "reede" ? "reedel" : name + "al", stem, name == "reede" ? "reedeti" : name + "iti"] { named[form] = index + 1 }
            }
            return named
        }()
        static let english: Set<String> = Set(named.keys.filter { $0.hasSuffix("day") || $0.hasSuffix("days") })
        /// "Fridays", "reedeti": every one of them.
        static let plural: Set<String> = Set(named.keys.filter { ($0.hasSuffix("days")) || $0.hasSuffix("iti") || $0 == "reedeti" })
    }

    private struct ClockTime {
        var hour: Int
        var minute: Int
        /// 24-hour time, am or pm.
        var isCertain: Bool
        /// "Midnight", "12 am", "kell 24": where one day ends and the next begins.
        var isMidnight = false
    }

    private enum Clock {
        /// The clock time `words` start with, and how many words it took. `said`: "at" or "kell" stands before it. `hasDay`: a
        /// day or a part of one was said. A bare number is a time only after one of these: "open tab 4" has none, and
        /// neither has "Python 3.12".
        static func read(_ words: ArraySlice<String>, said: Bool, hasDay: Bool) -> (ClockTime, count: Int)? {
            guard var word = words.first else { return nil }
            let introduced = said || hasDay
            var rest = words.dropFirst()
            var count = 1
            if word == "noon" || word == "midday" { return (ClockTime(hour: 12, minute: 0, isCertain: true), 1) }
            if ["midnight", "keskööl", "südaööl"].contains(word) { return (ClockTime(hour: 0, minute: 0, isCertain: true, isMidnight: true), 1) }
            if let (hour, minute, count) = relative(words, said: said) {
                guard let half = meridiem(words.dropFirst(count)) else { return (ClockTime(hour: hour, minute: minute, isCertain: false), count) }
                return (ClockTime(hour: half.apply(hour), minute: minute, isCertain: true), count + half.count)
            }
            // "4pm", "4:30pm"
            var half: Meridiem?
            for suffix in ["am", "pm"] where word.hasSuffix(suffix) && word.first?.isNumber == true {
                half = Meridiem(pm: suffix == "pm", count: 0)
                word = String(word.dropLast(2))
            }
            let pieces = word.split(whereSeparator: { $0 == ":" || $0 == "." })
            var hour: Int
            var minute = 0
            var written = false
            if pieces.count == 2, let first = Int(pieces[0]), pieces[1].count == 2, let second = Int(pieces[1]) {
                // "3.12" and "22.11" are versions and dates too.
                guard introduced || half != nil || meridiem(rest) != nil || word.contains(":") else { return nil }
                (hour, minute, written) = (first, second, true)
            } else if let value = Numbers.value(word) {
                hour = value
                guard introduced || half != nil || meridiem(rest) != nil || rest.first == "o'clock" else { return nil }
                // "kakskümmend kaks" is 22, "four thirty" and "neli kolmkümmend viis" have their minutes after them.
                if hour == 20, let (both, used) = Numbers.read(words), used == 2, both <= 24 {
                    hour = both
                    rest = rest.dropFirst()
                    count += 1
                }
                // "At nine 25 December": the number is the day's.
                if let (spoken, used) = Numbers.read(rest), (10...59).contains(spoken), hour <= 24, rest.dropFirst(used).first.map(SpokenTime.months.contains) != true {
                    minute = spoken
                    rest = rest.dropFirst(used)
                    count += used
                }
            } else { return nil }
            if rest.first == "o'clock" { rest = rest.dropFirst(); count += 1 }
            if half == nil, let said = meridiem(rest) { half = said; count += said.count }
            guard (0...59).contains(minute), (0...24).contains(hour) else { return nil }
            if let half {
                guard (1...12).contains(hour) else { return nil }
                // "12:00 AM", as a clock shows it, begins the day it is said with. "12 am" may be either end of it.
                return (ClockTime(hour: half.apply(hour), minute: minute, isCertain: true, isMidnight: hour == 12 && !half.pm && minute == 0 && !written), count)
            }
            // "09:30" and "16.30" are 24-hour times; "4:30" may be either.
            let certain = hour > 12 || hour == 0 || (written && word.hasPrefix("0"))
            return (ClockTime(hour: hour == 24 ? 0 : hour, minute: minute, isCertain: certain, isMidnight: hour == 24 && minute == 0), count)
        }

        /// "3:16" with nothing around it that makes it a time.
        static func isBare(_ words: ArraySlice<String>) -> Bool {
            guard let word = words.first, word.contains(":"), word.last?.isNumber == true else { return false }
            return meridiem(words.dropFirst()) == nil
        }

        /// "Half past four", "quarter to five", "pool viis" (half past four), "kümne minuti pärast viis" (ten to five).
        private static func relative(_ words: ArraySlice<String>, said: Bool) -> (hour: Int, minute: Int, count: Int)? {
            guard let word = words.first else { return nil }
            func hour(_ word: String?) -> Int? { word.flatMap(Numbers.value).flatMap { (1...12).contains($0) ? $0 : nil } }
            func before(_ hour: Int) -> Int { hour == 1 ? 12 : hour - 1 }
            if let minute = parts[word], let next = hour(words.dropFirst().first) { return (before(next), minute, 2) }
            let isNamed = word == "half" || word == "quarter" || word == "a" && words.dropFirst().first == "quarter"
            guard let (minutes, used) = isNamed ? (word == "half" ? 30 : 15, word == "a" ? 2 : 1) : Numbers.read(words), (1...30).contains(minutes) else { return nil }
            let rest = words.dropFirst(used)
            // "viis minutit neli läbi", "kümne minuti pärast viis"
            if said, rest.starts(with: ["minuti", "pärast"]), let next = hour(rest.dropFirst(2).first) { return (before(next), 60 - minutes, used + 3) }
            if said, rest.first == "minutit", let past = hour(rest.dropFirst().first), rest.dropFirst(2).first == "läbi" { return (past, minutes, used + 3) }
            guard let joint = rest.first, let named = hour(rest.dropFirst().first) else { return nil }
            switch joint {
            case "past": return (named, minutes, used + 2)
            // "Pages 5 to 10" and "tomorrow 1 to 2" are from one to the other. "At ten to five" is a time.
            case "to" where word != "half" && (isNamed || said && [5, 10, 20, 25].contains(minutes)): return (before(named), 60 - minutes, used + 2)
            default: return nil
            }
        }

        private static let parts = ["pool": 30, "veerand": 15, "kolmveerand": 45]

        struct Meridiem {
            var pm: Bool
            var count: Int
            func apply(_ hour: Int) -> Int { pm ? (hour == 12 ? 12 : hour + 12) : (hour == 12 ? 0 : hour) }
        }

        static func meridiem(_ words: ArraySlice<String>) -> Meridiem? {
            guard let first = words.first else { return nil }
            switch first {
            case "am", "a.m": return Meridiem(pm: false, count: 1)
            case "pm", "p.m": return Meridiem(pm: true, count: 1)
            default: return nil
            }
        }
    }

    private enum Numbers {
        /// One word, or the number in digits.
        static func value(_ word: String) -> Int? {
            if word.first?.isNumber == true { return Int(word).flatMap { (0...most).contains($0) ? $0 : nil } }
            // "Kella kümnele" is where something is moved to.
            return word.hasSuffix("le") ? nil : SpokenNumber.single(word[...])
        }

        /// The number `words` start with, and how many of them it took: "25", "twenty five", "kahekümne viie".
        static func read(_ words: ArraySlice<String>) -> (value: Int, count: Int)? {
            guard let first = words.first, let value = value(first) else { return nil }
            guard first.first?.isNumber != true, let second = words.dropFirst().first, !second.hasSuffix("le"),
                  let both = SpokenNumber.read([first[...], second[...]]), both.count == 2 else { return (value, 1) }
            return both
        }

        private static let most = 9999

        /// "1st", "1.", "first": a day of the month.
        static func ordinal(_ word: String) -> Int? {
            let digits = word.prefix(while: \.isNumber)
            if let number = Int(digits), (1...31).contains(number), ["", "st", "nd", "rd", "th", "."].contains(String(word.dropFirst(digits.count))) { return number }
            return ["first": 1, "last": 31, "esimesel": 1, "viimasel": 31][word]
        }
    }
}
