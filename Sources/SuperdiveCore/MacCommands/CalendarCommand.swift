import Foundation

/// Reads the calendar and the reminders, and adds to them, through EventKit. It never changes or deletes anything and
/// never invites anyone: those requests stay with the Brain and the screen.
///
/// Its words are in `CalendarPhrases.swift`, what it answers in `CalendarAnswers.swift`.
public struct CalendarCommand: Sendable, Equatable {
    public enum Ask: Sendable, Equatable {
        /// What is on in that time. `details`: with places, notes, links and people, only when the user asked for them.
        case agenda(DateInterval, details: Bool)
        /// Whether anything is on in that time.
        case free(DateInterval)
        /// The next event that has a time.
        case next
        /// The open reminders due by then (nil: all of them), overdue ones too.
        case reminders(until: Date?)
        case event(EventDraft)
        case reminder(ReminderDraft)
    }

    /// The language it answers in.
    public enum Language: String, Sendable, Equatable {
        case english = "en"
        case estonian = "et"
    }

    public var ask: Ask
    public var language: Language

    public init(_ ask: Ask, language: Language = .english) {
        self.ask = ask
        self.language = language
    }

    /// The calendar dates are written in: the user's time zone and first weekday, and always Gregorian, which is what
    /// the specs and EventKit use.
    static func gregorian(like calendar: Calendar) -> Calendar {
        guard calendar.identifier != .gregorian else { return calendar }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        gregorian.firstWeekday = calendar.firstWeekday
        gregorian.locale = calendar.locale
        return gregorian
    }

    public var summary: String {
        switch ask {
        case .agenda, .free, .next: "Look at your calendar"
        case .reminders: "Look at your reminders"
        case .event(let draft): "Add “\(draft.title)” to \(draft.calendar.map { "your \($0) calendar" } ?? "Calendar"), \(draft.time.written)"
        case .reminder(let draft): "Add “\(draft.title)” to Reminders\(draft.due.map { ", " + $0.written } ?? "")"
        }
    }

    /// The specs the Brain may write, one a line, with what each does.
    static let brainHelp = """
      agenda <from> <to>: reads the calendar ("agenda 2026-12-25 2026-12-27", both days included, or with times). \
    What is on comes in your next turn's history: set more = true and answer then. Add " details" only if the user \
    asks for places, notes, links or people.
      reminders <to>: reads the open reminders due by then ("reminders": all).
      event {"title":"Dentist","start":"2026-12-25T10:00"}: adds it. Optional: end (else an hour), place, notes, \
    calendar, alert (minutes before), repeat ("FREQ=WEEKLY;BYDAY=MO,TH"). Dates without a time are all day, end \
    included.
      reminder {"title":"Call mum","due":"2026-12-23T09:00"}: adds it. Optional: due, notes, list, repeat.
      Times are local, or with an offset. Add "language":"et" for an Estonian speaker. Leave reply null after event \
    and reminder: Superdive says what it added and what that overlaps. To change, delete or invite, or if one of \
    these is refused, use the app on screen.
    """
}

// MARK: - What is added

/// A day, whatever the time zone: what all-day events and reminders without a time have.
public struct CalendarDay: Sendable, Equatable, Hashable, Comparable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public init(_ date: Date, calendar: Calendar) {
        let parts = CalendarCommand.gregorian(like: calendar).dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// Reads "2026-12-25". Nil for a day that doesn't exist.
    public init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count <= 2, parts[2].count <= 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        self.init(year: year, month: month, day: day)
        guard DateComponents(calendar: Calendar(identifier: .gregorian), year: year, month: month, day: day).isValidDate else { return nil }
    }

    /// Its first moment, which isn't midnight where the clocks change then.
    public func start(in calendar: Calendar) -> Date {
        let calendar = CalendarCommand.gregorian(like: calendar)
        let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? .distantPast
        return calendar.startOfDay(for: date)
    }

    public func adding(_ days: Int, in calendar: Calendar) -> CalendarDay {
        let calendar = CalendarCommand.gregorian(like: calendar)
        let noon = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? .distantPast
        return CalendarDay(calendar.date(byAdding: .day, value: days, to: noon) ?? noon, calendar: calendar)
    }

    public var text: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public static func < (left: CalendarDay, right: CalendarDay) -> Bool {
        (left.year, left.month, left.day) < (right.year, right.month, right.day)
    }
}

/// An event to add.
public struct EventDraft: Sendable, Equatable {
    public enum Time: Sendable, Equatable {
        case at(start: Date, end: Date)
        /// All day, from the first to the last day.
        case days(first: CalendarDay, last: CalendarDay)

        /// The moments it takes.
        public func interval(in calendar: Calendar) -> DateInterval {
            switch self {
            case .at(let start, let end): DateInterval(start: start, end: max(start, end))
            case .days(let first, let last):
                DateInterval(start: first.start(in: calendar), end: max(first, last).adding(1, in: calendar).start(in: calendar))
            }
        }

        fileprivate var written: String {
            switch self {
            case .at(let start, _): Moment.at(start).written
            case .days(let first, let last): first == last ? first.text : "\(first.text) to \(last.text)"
            }
        }
    }

    public var title: String
    public var time: Time
    public var place: String?
    public var notes: String?
    /// The calendar's name; nil for the user's default one.
    public var calendar: String?
    /// Minutes before it starts.
    public var alert: Int?
    public var repeats: CalendarRepeat?

    public init(title: String, time: Time, place: String? = nil, notes: String? = nil, calendar: String? = nil,
                alert: Int? = nil, repeats: CalendarRepeat? = nil) {
        self.title = title
        self.time = time
        self.place = place
        self.notes = notes
        self.calendar = calendar
        self.alert = alert
        self.repeats = repeats
    }

    /// How long an event lasts when nobody said.
    public static let usualLength: TimeInterval = 3600
}

/// A reminder to add.
public struct ReminderDraft: Sendable, Equatable {
    public var title: String
    public var due: Moment?
    public var notes: String?
    /// The list's name; nil for the user's default one.
    public var list: String?
    public var repeats: CalendarRepeat?

    public init(title: String, due: Moment? = nil, notes: String? = nil, list: String? = nil, repeats: CalendarRepeat? = nil) {
        self.title = title
        self.due = due
        self.notes = notes
        self.list = list
        self.repeats = repeats
    }
}

/// A time, or a day without one.
public enum Moment: Sendable, Equatable {
    case at(Date)
    case on(CalendarDay)

    /// Reads "2026-12-25", "2026-12-25T10:00" and the same with seconds and with "Z" or an offset. Without an offset it
    /// is local to `calendar`.
    init?(_ text: String, calendar: Calendar) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let separator = text.firstIndex(where: { $0 == "T" || $0 == "t" || $0 == " " }) else {
            guard let day = CalendarDay(text) else { return nil }
            self = .on(day)
            return
        }
        guard let day = CalendarDay(String(text[..<separator])) else { return nil }
        var clock = text[text.index(after: separator)...]
        var calendar = CalendarCommand.gregorian(like: calendar)
        if clock.last == "Z" || clock.last == "z" {
            calendar.timeZone = .gmt
            clock = clock.dropLast()
        } else if let sign = clock.lastIndex(where: { $0 == "+" || $0 == "-" }) {
            let digits = clock[clock.index(after: sign)...].filter { $0 != ":" }
            guard digits.count == 4 || digits.count == 2, let hours = Int(digits.prefix(2)),
                  let minutes = digits.count == 4 ? Int(digits.suffix(2)) : 0, hours <= 14, minutes < 60,
                  let zone = TimeZone(secondsFromGMT: (clock[sign] == "-" ? -1 : 1) * (hours * 60 + minutes) * 60) else { return nil }
            calendar.timeZone = zone
            clock = clock[..<sign]
        }
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour),
              (0...59).contains(minute), let second = parts.count == 3 ? Int(parts[2].prefix(while: { $0 != "." })) : 0,
              (0...59).contains(second),
              // An hour the clock change skips becomes the next one there is.
              let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: hour,
                                                            minute: minute, second: second)) else { return nil }
        self = .at(date)
    }

    var text: String {
        switch self {
        case .at(let date): date.ISO8601Format()
        case .on(let day): day.text
        }
    }

    /// For the review card and the history, in the user's time.
    fileprivate var written: String {
        switch self {
        case .at(let date):
            let clock = CalendarCommand.gregorian(like: .current).dateComponents([.hour, .minute], from: date)
            return CalendarDay(date, calendar: .current).text + String(format: " %02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
        case .on(let day): return day.text
        }
    }
}

/// How something added comes back: the parts of an iCalendar rule (RFC 5545) that EventKit takes as they are.
public struct CalendarRepeat: Sendable, Equatable {
    public enum Frequency: String, Sendable, Equatable {
        case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY"
    }

    public struct Day: Sendable, Equatable, Hashable {
        /// As `Calendar` counts them: 1 is Sunday.
        public var weekday: Int
        /// Which one of the month (1 the first, -1 the last), or 0 for every one.
        public var week: Int

        public init(weekday: Int, week: Int = 0) {
            self.weekday = weekday
            self.week = week
        }
    }

    public var frequency: Frequency
    public var interval: Int
    public var days: [Day]
    /// The day of the month; -1 is its last.
    public var monthDay: Int?
    public var count: Int?
    public var until: CalendarDay?

    public init(_ frequency: Frequency, interval: Int = 1, days: [Day] = [], monthDay: Int? = nil, count: Int? = nil,
                until: CalendarDay? = nil) {
        self.frequency = frequency
        self.interval = interval
        self.days = days
        self.monthDay = monthDay
        self.count = count
        self.until = until
    }

    private static let names = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
    static let weekdays = [2, 3, 4, 5, 6].map { Day(weekday: $0) }

    /// Reads "FREQ=WEEKLY;BYDAY=MO,TH" and the plain "daily", "weekdays", "weekly", "monthly" and "yearly". Nil when any
    /// part of it isn't one EventKit can keep, rather than add something that comes back on other days.
    public init?(rule text: String) {
        var text = text.uppercased().trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("RRULE:") { text.removeFirst(6) }
        if let plain = Frequency(rawValue: text) { self.init(plain); return }
        if text == "WEEKDAYS" { self.init(.weekly, days: Self.weekdays); return }

        var frequency: Frequency?
        var rule = CalendarRepeat(.daily)
        for part in text.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { return nil }
            let value = String(pair[1])
            switch pair[0] {
            case "FREQ": frequency = Frequency(rawValue: value)
            case "INTERVAL":
                guard let interval = Int(value), (1...366).contains(interval) else { return nil }
                rule.interval = interval
            case "COUNT":
                guard let count = Int(value), (1...1000).contains(count) else { return nil }
                rule.count = count
            case "UNTIL":
                let digits = Array(value.filter(\.isNumber).prefix(8))
                guard digits.count == 8, let day = CalendarDay("\(String(digits[0..<4]))-\(String(digits[4..<6]))-\(String(digits[6..<8]))") else { return nil }
                rule.until = day
            case "BYMONTHDAY":
                guard let day = Int(value), day == -1 || (1...31).contains(day) else { return nil }
                rule.monthDay = day
            case "BYDAY":
                for name in value.split(separator: ",") {
                    guard let index = Self.names.firstIndex(of: String(name.suffix(2))) else { return nil }
                    let week = name.dropLast(2)
                    guard week.isEmpty || Int(week).map({ $0 != 0 && (-5...5).contains($0) }) == true else { return nil }
                    rule.days.append(Day(weekday: index + 1, week: Int(week) ?? 0))
                }
            case "WKST": break
            default: return nil
            }
        }
        guard let frequency else { return nil }
        rule.frequency = frequency
        // "Every day, on weekdays" is weekly to EventKit.
        if frequency == .daily, !rule.days.isEmpty {
            guard rule.interval == 1 else { return nil }
            rule.frequency = .weekly
        }
        guard rule.days.allSatisfy({ $0.week == 0 }) || rule.frequency == .monthly, rule.monthDay == nil || rule.frequency == .monthly,
              rule.monthDay == nil || rule.days.isEmpty, rule.count == nil || rule.until == nil,
              rule.frequency != .yearly || rule.days.isEmpty else { return nil }
        self = rule
    }

    public var rule: String {
        var parts = ["FREQ=\(frequency.rawValue)"]
        if interval != 1 { parts.append("INTERVAL=\(interval)") }
        if !days.isEmpty {
            parts.append("BYDAY=" + days.map { ($0.week == 0 ? "" : "\($0.week)") + Self.names[max(0, min(6, $0.weekday - 1))] }.joined(separator: ","))
        }
        if let monthDay { parts.append("BYMONTHDAY=\(monthDay)") }
        if let count { parts.append("COUNT=\(count)") }
        if let until { parts.append("UNTIL=" + until.text.filter(\.isNumber)) }
        return parts.joined(separator: ";")
    }

    /// The same as a spoken time. Nil for what a calendar can't keep: every 30 minutes, or the 30th of every month
    /// (February has none, and "the last day" is another rule).
    init?(_ recurrence: Recurrence) {
        switch recurrence {
        case .daily: self.init(.daily)
        case .weekly(let days, _, _): self.init(.weekly, days: days.sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }.map { Day(weekday: $0) })
        case .monthly(let day, _, _):
            guard day <= 28 || day == 31 else { return nil }
            self.init(.monthly, monthDay: day == 31 ? -1 : day)
        case .interval: return nil
        }
    }
}

// MARK: - Specs

extension CalendarCommand {
    public init?(spec: String) { self.init(spec: spec, calendar: .current) }

    init?(spec: String, calendar: Calendar) {
        let (word, rest) = spec.firstIndex(where: { $0 == " " || $0 == "{" }).map { (spec[..<$0], spec[$0...]) } ?? (spec[...], "")
        switch word.lowercased() {
        case "event", "reminder":
            let isEvent = word.lowercased() == "event"
            guard let fields = Fields(String(rest), known: isEvent
                ? ["title", "start", "end", "all_day", "allDay", "place", "notes", "calendar", "alert", "repeat", "language"]
                : ["title", "due", "notes", "list", "repeat", "language"]),
                let ask = isEvent ? Self.event(fields, calendar: calendar).map(Ask.event)
                    : Self.reminder(fields, calendar: calendar).map(Ask.reminder) else { return nil }
            self.init(ask, language: fields.language)
        case "agenda", "free", "next", "reminders":
            var words = rest.split(separator: " ").map(String.init)
            let language = words.last.flatMap(Language.init) ?? .english
            if words.last.flatMap(Language.init) != nil { words.removeLast() }
            let details = words.last?.lowercased() == "details"
            if details { words.removeLast() }
            guard let ask = Self.reading(word.lowercased(), words, details: details, calendar: calendar) else { return nil }
            self.init(ask, language: language)
        default: return nil
        }
    }

    private static func reading(_ word: String, _ words: [String], details: Bool, calendar: Calendar) -> Ask? {
        // Both ends included when they are days: "2026-12-25 2026-12-25" is that whole day.
        func from(_ text: String) -> Date? {
            switch Moment(text, calendar: calendar) {
            case .at(let date): date
            case .on(let day): day.start(in: calendar)
            case nil: nil
            }
        }
        func to(_ text: String) -> Date? {
            guard case .on(let day) = Moment(text, calendar: calendar) else { return from(text) }
            return day.adding(1, in: calendar).start(in: calendar)
        }
        switch (word, words.count) {
        case ("next", 0) where !details: return .next
        case ("reminders", 0) where !details: return .reminders(until: nil)
        case ("reminders", 1) where !details: return to(words[0]).map { .reminders(until: $0) }
        case ("agenda", 1...2), ("free", 1...2):
            guard let start = from(words[0]), let end = to(words[words.count - 1]), end > start,
                  end.timeIntervalSince(start) <= longestReading else { return nil }
            if word == "free" { return details ? nil : .free(DateInterval(start: start, end: end)) }
            return .agenda(DateInterval(start: start, end: end), details: details)
        default: return nil
        }
    }

    /// EventKit stops at four years; a year of events is already more than anyone reads out.
    private static let longestReading: TimeInterval = 370 * 86400

    private static func event(_ fields: Fields, calendar: Calendar) -> EventDraft? {
        guard let title = fields.text("title"), let start = fields.text("start").flatMap({ Moment($0, calendar: calendar) }) else { return nil }
        let end = fields.text("end").flatMap { Moment($0, calendar: calendar) }
        guard end != nil || !fields.has("end") else { return nil }
        let allDay = fields.flag("all_day") ?? fields.flag("allDay")
        let time: EventDraft.Time
        switch (start, end) {
        case (.on(let first), nil) where allDay != false: time = .days(first: first, last: first)
        case (.on(let first), .on(let last)?) where allDay != false && first <= last: time = .days(first: first, last: last)
        case (.at(let first), let last) where allDay == true:
            // Told to be all day, it is that day, whatever time came with it.
            let day = CalendarDay(first, calendar: calendar)
            if case .on(let end)? = last { time = .days(first: day, last: max(day, end)) }
            else if case .at(let end)? = last { time = .days(first: day, last: max(day, CalendarDay(end.addingTimeInterval(-1), calendar: calendar))) }
            else { time = .days(first: day, last: day) }
        case (.at(let start), nil): time = .at(start: start, end: start.addingTimeInterval(EventDraft.usualLength))
        case (.at(let start), .at(let end)?) where end > start: time = .at(start: start, end: end)
        default: return nil
        }
        let alert = fields.number("alert"), repeats = fields.text("repeat").flatMap(CalendarRepeat.init(rule:))
        guard alert != nil || !fields.has("alert"), (0...40320).contains(alert ?? 0), repeats != nil || !fields.has("repeat") else { return nil }
        return EventDraft(title: title, time: time, place: fields.text("place"), notes: fields.text("notes"),
                          calendar: fields.text("calendar"), alert: alert, repeats: repeats)
    }

    private static func reminder(_ fields: Fields, calendar: Calendar) -> ReminderDraft? {
        guard let title = fields.text("title") else { return nil }
        let due = fields.text("due").flatMap { Moment($0, calendar: calendar) }
        let repeats = fields.text("repeat").flatMap(CalendarRepeat.init(rule:))
        // One that comes back needs a first time.
        guard due != nil || !fields.has("due"), repeats != nil || !fields.has("repeat"), due != nil || repeats == nil else { return nil }
        return ReminderDraft(title: title, due: due, notes: fields.text("notes"), list: fields.text("list"), repeats: repeats)
    }

    public var spec: String {
        let ending = language == .english ? "" : " \(language.rawValue)"
        switch ask {
        case .agenda(let time, let details):
            return "agenda \(time.start.ISO8601Format()) \(time.end.ISO8601Format())\(details ? " details" : "")\(ending)"
        case .free(let time): return "free \(time.start.ISO8601Format()) \(time.end.ISO8601Format())\(ending)"
        case .next: return "next\(ending)"
        case .reminders(let until): return "reminders\(until.map { " " + $0.ISO8601Format() } ?? "")\(ending)"
        case .event(let draft):
            var fields: [String: Any] = ["title": draft.title]
            switch draft.time {
            case .at(let start, let end): (fields["start"], fields["end"]) = (start.ISO8601Format(), end.ISO8601Format())
            case .days(let first, let last): (fields["start"], fields["end"]) = (first.text, last.text)
            }
            fields["place"] = draft.place
            fields["notes"] = draft.notes
            fields["calendar"] = draft.calendar
            fields["alert"] = draft.alert
            fields["repeat"] = draft.repeats?.rule
            return "event " + Self.json(fields, language)
        case .reminder(let draft):
            var fields: [String: Any] = ["title": draft.title]
            fields["due"] = draft.due?.text
            fields["notes"] = draft.notes
            fields["list"] = draft.list
            fields["repeat"] = draft.repeats?.rule
            return "reminder " + Self.json(fields, language)
        }
    }

    private static func json(_ fields: [String: Any], _ language: Language) -> String {
        var fields = fields
        if language != .english { fields["language"] = language.rawValue }
        let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The JSON after "event" and "reminder". A key nobody knows ("attendees") fails the command: better the Brain
    /// tries another way than the user believes someone was invited.
    private struct Fields {
        private var values: [String: Any]

        init?(_ text: String, known: Set<String>) {
            guard let values = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
            self.values = values.filter { !($0.value is NSNull) }
            guard Set(self.values.keys).isSubset(of: known) else { return nil }
        }

        var language: Language { text("language").flatMap { Language(rawValue: $0.lowercased()) } ?? .english }

        func has(_ key: String) -> Bool { text(key) != nil || (values[key] != nil && !(values[key] is String)) }
        func flag(_ key: String) -> Bool? { values[key] as? Bool }
        func number(_ key: String) -> Int? { values[key] as? Int ?? (values[key] as? String).flatMap(Int.init) }

        /// Trimmed, and nil when empty, as a model that fills in every field leaves some.
        func text(_ key: String) -> String? {
            guard let text = (values[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return String(text.prefix(key == "notes" ? 4000 : 300))
        }
    }
}
