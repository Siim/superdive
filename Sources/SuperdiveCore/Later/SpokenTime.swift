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

    /// The time at the start or the end of `text`. Nil when there is none, when it is over already, or when it stands in
    /// the middle, where it may belong to what is asked ("move the Friday meeting").
    public static func find(in text: String, now: Date = .now, calendar: Calendar = .current) -> Match? {
        let words = Word.split(text)
        guard !words.isEmpty else { return nil }
        var best: (match: Match, count: Int)?
        // The longest reading from the start, else the longest that reaches the end.
        for count in stride(from: min(words.count, maxWords), through: 1, by: -1) {
            if let read = read(words[..<count].map(\.key), now: now, calendar: calendar) {
                // Over already: not a shorter reading of the same words ("today at nine" is not "today").
                if isOver(read.when, now: now, calendar: calendar) { return nil }
                best = (Match(when: read.when, rest: rest(text, from: words[count...].first?.range.lowerBound, to: nil),
                              assumed: read.assumed), count)
                break
            }
        }
        for count in stride(from: min(words.count, maxWords), through: 1, by: -1) where count > (best?.count ?? 0) {
            let start = words.count - count
            if let read = read(words[start...].map(\.key), now: now, calendar: calendar) {
                if isOver(read.when, now: now, calendar: calendar) { return nil }
                best = (Match(when: read.when, rest: rest(text, from: nil, to: start == 0 ? text.startIndex : words[start].range.lowerBound),
                              assumed: read.assumed), count)
                break
            }
        }
        return best?.match
    }

    /// An hour said alone ("at four"): 1 to 6 are in the afternoon, 7 to 11 in the morning, 12 is noon.
    public static func assumedHour(_ hour: Int) -> Int { (1...6).contains(hour) ? hour + 12 : hour }

    private static func isOver(_ when: When, now: Date, calendar: Calendar) -> Bool {
        guard case .once(let date, let timed) = when else { return false }
        return timed ? date <= now : date < calendar.startOfDay(for: now)
    }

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

    /// A parse over the words, all of which must be read.
    private static func read(_ words: [String], now: Date, calendar: Calendar) -> (when: When, assumed: Bool)? {
        var parts = Parts()
        var index = 0
        while index < words.count {
            guard let used = parts.take(words[index...], now: now, calendar: calendar) else { return nil }
            index += used
        }
        return parts.when(now: now, calendar: calendar)
    }

    /// What the words gave so far. Each kind at most once: "Friday Monday" isn't one time.
    private struct Parts {
        var every = false
        var days: Set<Int>?
        var date: Date?
        var monthDay: Int?
        var clock: (hour: Int, minute: Int, certain: Bool)?
        /// "morning", "evening": moves an hour said alone to its half of the day.
        var partOfDay: PartOfDay?
        var delay: TimeInterval?
        var interval: Int?

        mutating func take(_ words: ArraySlice<String>, now: Date, calendar: Calendar) -> Int? {
            let word = words.first!
            let next = words.dropFirst().first
            let afterNext = words.dropFirst(2).first

            // "every", "each", "iga", "igal": the rest says what.
            if ["every", "each", "iga", "igal"].contains(word), !every, days == nil {
                every = true
                if let next, let unit = Units.minutes[next] { interval = unit; return 2 }
                if let next, let count = Numbers.value(next), let afterNext, let unit = Units.minutes[afterNext], count > 0 {
                    interval = count * unit
                    return 3
                }
                if let next, ["day", "päev", "päeval"].contains(next) { days = Set(1...7); return 2 }
                if let next, let part = PartOfDay.named[next] { days = Set(1...7); partOfDay = part; return 2 }
                return next == nil ? nil : 1
            }
            if ["daily", "igapäev", "igapäevaselt"].contains(word), !every { every = true; days = Set(1...7); return 1 }
            if ["hourly"].contains(word), !every { every = true; interval = 60; return 1 }

            // "in 20 minutes", "20 minuti pärast".
            if word == "in", delay == nil, let next {
                let half = next == "half" && afterNext == "an" && words.dropFirst(3).first == "hour"
                if half { delay = 1800; return 4 }
                if let afterNext, let count = Numbers.value(next) ?? (["a", "an"].contains(next) ? 1 : nil),
                   let unit = Units.minutes[afterNext], count > 0 {
                    delay = Double(count * unit) * 60
                    return 3
                }
                // "in the morning"
                if next == "the", let afterNext, let part = PartOfDay.named[afterNext], partOfDay == nil { partOfDay = part; return 3 }
                return nil
            }
            if delay == nil, !every, let next, let afterNext, afterNext == "pärast", let count = Numbers.value(word),
               let unit = Units.minutes[next], count > 0 {
                delay = Double(count * unit) * 60
                return 3
            }
            if delay == nil, !every, word == "tunni", next == "pärast" { delay = 3600; return 2 }
            if delay == nil, !every, word == "poole", next == "tunni", afterNext == "pärast" { delay = 1800; return 3 }

            // Days.
            if date == nil, days == nil {
                let offsets = ["today": 0, "täna": 0, "tonight": 0, "tomorrow": 1, "homme": 1, "ülehomme": 2,
                               "yesterday": -1, "eile": -1]
                if let offset = offsets[word] {
                    date = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))
                    if word == "tonight" { partOfDay = .evening }
                    return 1
                }
                if word == "day", next == "after", afterNext == "tomorrow" {
                    date = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now))
                    return 3
                }
                if ["weekday", "weekdays", "tööpäev", "tööpäeval", "tööpäeviti"].contains(word) {
                    every = true; days = Recurrence.weekdays; return 1
                }
                if ["weekend", "weekends", "nädalavahetus", "nädalavahetusel", "nädalavahetuseti"].contains(word) {
                    guard every || word.hasSuffix("s") || word.hasSuffix("ti") else { return nil }
                    every = true; days = Recurrence.weekend; return 1
                }
            }
            if ["on", "next", "this", "järgmisel", "järgmine", "sel", "see"].contains(word), let next, Days.named[next] != nil { return 1 }
            if let day = Days.named[word], date == nil {
                if Days.plural.contains(word) { every = true }
                days = (days ?? []).union([day])
                return 1
            }
            // "Monday and Thursday", "esmaspäeval ja neljapäeval"
            if ["and", "ja"].contains(word), days != nil, let next, Days.named[next] != nil { return 1 }
            // "on the 1st of every month", "iga kuu 1. kuupäeval"
            if every, ["month", "kuu"].contains(word), let next, let day = Numbers.ordinal(next), monthDay == nil {
                monthDay = day
                return ["kuupäeval", "päeval"].contains(afterNext ?? "") ? 3 : 2
            }
            if word == "on", next == "the", let afterNext, let day = Numbers.ordinal(afterNext), monthDay == nil {
                let tail = Array(words.dropFirst(3).prefix(3))
                if tail == ["of", "every", "month"] || tail == ["of", "each", "month"] { every = true; monthDay = day; return 6 }
                return nil
            }

            // The time of day.
            if let part = PartOfDay.named[word], partOfDay == nil { partOfDay = part; return 1 }
            if clock == nil {
                var used = 0
                var words = words
                let introduced = ["at", "kell", "kella", "@"].contains(word)
                if introduced { words = words.dropFirst(); used = 1 }
                if let (hour, minute, certain, count) = Clock.read(words, introduced: introduced || days != nil || date != nil || partOfDay != nil) {
                    clock = (hour, minute, certain)
                    return used + count
                }
            }
            return nil
        }

        func when(now: Date, calendar: Calendar) -> (when: When, assumed: Bool)? {
            if let delay {
                guard !every, days == nil, date == nil, clock == nil, monthDay == nil, partOfDay == nil else { return nil }
                return (.once(now.addingTimeInterval(delay), timed: true), false)
            }
            if let interval {
                guard days == nil, date == nil, clock == nil, monthDay == nil, interval >= 1 else { return nil }
                return (.every(.interval(minutes: interval)), false)
            }
            var assumed = false
            var hour = clock?.hour
            if let clock, !clock.certain {
                if let partOfDay { hour = partOfDay.hour(clock.hour) } else {
                    hour = SpokenTime.assumedHour(clock.hour)
                    assumed = (1...11).contains(clock.hour)
                }
            } else if clock == nil, let partOfDay { hour = partOfDay.usualHour }
            let minute = clock?.minute ?? 0

            if every {
                guard date == nil, let hour else { return nil }
                if let monthDay { return days == nil ? (.every(.monthly(day: monthDay, hour: hour, minute: minute)), assumed) : nil }
                guard let days else { return nil }
                return (.every(days.count == 7 ? .daily(hour: hour, minute: minute) : .weekly(days: days, hour: hour, minute: minute)), assumed)
            }
            guard monthDay == nil else { return nil }
            if let days {
                // "Friday at four": the next one, and only one day.
                guard days.count == 1, let day = days.first else { return nil }
                let from = calendar.startOfDay(for: now)
                guard let hour else {
                    return calendar.nextDate(after: from.addingTimeInterval(-1), matching: DateComponents(weekday: day), matchingPolicy: .nextTime)
                        .map { (.once(calendar.startOfDay(for: $0), timed: false), false) }
                }
                return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0, weekday: day), matchingPolicy: .nextTime)
                    .map { (.once($0, timed: true), assumed) }
            }
            if let date {
                guard let hour else { return (.once(date, timed: false), false) }
                guard let at = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: date) else { return nil }
                return (.once(at, timed: true), assumed)
            }
            guard let hour, clock != nil else { return nil }
            return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime)
                .map { (.once($0, timed: true), assumed) }
        }
    }

    private enum PartOfDay {
        case morning, noon, afternoon, evening, night

        static let named: [String: PartOfDay] = [
            "morning": .morning, "mornings": .morning, "hommikul": .morning, "hommik": .morning, "hommikuti": .morning,
            "noon": .noon, "keskpäeval": .noon, "midday": .noon,
            "afternoon": .afternoon, "pärastlõunal": .afternoon, "lõunal": .noon,
            "evening": .evening, "evenings": .evening, "õhtul": .evening, "õhtu": .evening, "õhtuti": .evening,
            "night": .night, "öösel": .night,
        ]

        var usualHour: Int {
            switch self {
            case .morning: 9
            case .noon: 12
            case .afternoon: 15
            case .evening: 19
            case .night: 22
            }
        }

        /// `hour` (as said, 1 to 12) in this part of the day.
        func hour(_ hour: Int) -> Int {
            guard (1...12).contains(hour) else { return hour }
            switch self {
            case .morning: return hour == 12 ? 0 : hour
            case .noon: return hour == 12 || hour == 11 ? hour : hour + 12
            case .afternoon, .evening: return hour == 12 ? 12 : hour + 12
            case .night: return hour == 12 ? 0 : (hour <= 5 ? hour : hour + 12)
            }
        }
    }

    private enum Units {
        static let minutes: [String: Int] = [
            "minute": 1, "minutes": 1, "min": 1, "mins": 1, "minut": 1, "minutit": 1, "minuti": 1,
            "hour": 60, "hours": 60, "tund": 60, "tundi": 60, "tunni": 60,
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
        /// "Fridays", "reedeti": every one of them.
        static let plural: Set<String> = Set(named.keys.filter { ($0.hasSuffix("days")) || $0.hasSuffix("iti") || $0 == "reedeti" })
    }

    private enum Clock {
        /// The clock time `words` start with, and how many words it took. `certain`: 24-hour time, am or pm. A bare number is
        /// a time only when something said so (`introduced`): "open tab 4" has none.
        static func read(_ words: ArraySlice<String>, introduced: Bool) -> (hour: Int, minute: Int, certain: Bool, count: Int)? {
            guard var word = words.first else { return nil }
            var rest = words.dropFirst()
            var count = 1
            if word == "noon" || word == "midday" { return (12, 0, true, 1) }
            if word == "midnight" { return (0, 0, true, 1) }
            // "half past four", "quarter to five", "pool viis" (half past four), "veerand viis" (quarter past four).
            if let next = rest.first {
                if ["half", "quarter"].contains(word) || (Numbers.value(word) != nil && ["past", "to"].contains(next)), ["past", "to"].contains(next),
                   let hourWord = rest.dropFirst().first, let hour = Numbers.value(hourWord), (1...12).contains(hour) {
                    let minutes = word == "half" ? 30 : word == "quarter" ? 15 : Numbers.value(word)!
                    guard (1...30).contains(minutes) else { return nil }
                    let half = meridiem(rest.dropFirst(2))
                    let base = next == "past" ? hour : (hour == 1 ? 12 : hour - 1)
                    let minute = next == "past" ? minutes : 60 - minutes
                    return (half.map { $0.apply(base) } ?? base, minute, half != nil, 3 + (half?.count ?? 0))
                }
                if ["pool", "veerand", "kolmveerand"].contains(word), let hour = Numbers.value(next), (1...12).contains(hour) {
                    return (hour == 1 ? 12 : hour - 1, word == "pool" ? 30 : word == "veerand" ? 15 : 45, false, 2)
                }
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
                (hour, minute, written) = (first, second, true)
            } else if let value = Numbers.value(word) {
                hour = value
                guard introduced || half != nil || meridiem(rest) != nil || rest.first == "o'clock" else { return nil }
                // "four thirty", "neli kolmkümmend"
                if let next = rest.first, let spoken = Numbers.value(next), (10...59).contains(spoken), hour <= 24 {
                    minute = spoken
                    rest = rest.dropFirst()
                    count += 1
                }
            } else { return nil }
            if rest.first == "o'clock" { rest = rest.dropFirst(); count += 1 }
            if half == nil, let said = meridiem(rest) { half = said; count += said.count }
            guard (0...59).contains(minute), (0...24).contains(hour) else { return nil }
            if let half {
                guard (1...12).contains(hour) else { return nil }
                return (half.apply(hour), minute, true, count)
            }
            // "09:30" and "16.30" are 24-hour times; "4:30" may be either.
            let certain = hour > 12 || hour == 0 || (written && word.hasPrefix("0"))
            return (hour == 24 ? 0 : hour, minute, certain, count)
        }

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
        static func value(_ word: String) -> Int? {
            if let number = Int(word), number >= 0 { return number }
            return named[word]
        }

        /// "1st", "1.", "first": a day of the month.
        static func ordinal(_ word: String) -> Int? {
            let digits = word.prefix(while: \.isNumber)
            if let number = Int(digits), (1...31).contains(number), ["", "st", "nd", "rd", "th", "."].contains(String(word.dropFirst(digits.count))) { return number }
            return ["first": 1, "last": 31, "esimesel": 1, "viimasel": 31][word]
        }

        static let named: [String: Int] = {
            var named = [
                "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
                "eleven": 11, "twelve": 12, "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40, "forty-five": 45, "fifty": 50,
                "üks": 1, "kaks": 2, "kolm": 3, "neli": 4, "viis": 5, "kuus": 6, "seitse": 7, "kaheksa": 8, "üheksa": 9,
                "kümme": 10, "üksteist": 11, "kaksteist": 12, "viisteist": 15, "kakskümmend": 20, "kolmkümmend": 30, "nelikümmend": 40,
                "viiskümmend": 50,
                // Genitive, as "kolme tunni pärast" and "kella kaheksaks" need it.
                "ühe": 1, "kahe": 2, "kolme": 3, "nelja": 4, "viie": 5, "kuue": 6, "seitsme": 7, "kümne": 10,
                "viieteistkümne": 15, "kahekümne": 20, "kolmekümne": 30, "neljakümne": 40,
            ]
            for (hour, name) in [(13, "kolmteist"), (14, "neliteist"), (16, "kuusteist"), (17, "seitseteist"), (18, "kaheksateist"), (19, "üheksateist")] { named[name] = hour }
            return named
        }()
    }
}
