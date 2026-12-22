import Foundation

/// An event as it was read: one occurrence, when it comes back.
public struct CalendarEntry: Sendable, Equatable {
    public var title: String
    public var start: Date
    /// For an all-day event, the first moment of the day after its last.
    public var end: Date
    public var allDay: Bool
    /// Whether it takes the user's time: not a birthday, a holiday or one marked free.
    public var busy: Bool
    /// The name of its calendar.
    public var calendar: String
    /// Place, notes, link and people, only when they were asked for.
    public var details: String?

    public init(title: String, start: Date, end: Date, allDay: Bool = false, busy: Bool = true, calendar: String = "", details: String? = nil) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.busy = busy
        self.calendar = calendar
        self.details = details
    }
}

/// An open reminder as it was read.
public struct ReminderEntry: Sendable, Equatable {
    public var title: String
    public var due: Moment?
    public var list: String

    public init(title: String, due: Moment? = nil, list: String = "") {
        self.title = title
        self.due = due
        self.list = list
    }
}

/// What Superdive says about the calendar: short enough to be spoken, with every time said back, so a guess ("at four"
/// became 16:00) is heard. The facts for the Brain are here too. Pure: the time, the zone and the clock are given.
public struct CalendarAnswers: Sendable {
    public var language: CalendarCommand.Language
    public var now: Date
    public var calendar: Calendar
    /// "3 PM" for a Mac set to a 12-hour clock. Estonian always uses 24 hours.
    public var twelveHour: Bool

    public init(language: CalendarCommand.Language, now: Date, calendar: Calendar, twelveHour: Bool = false) {
        self.language = language
        self.now = now
        self.calendar = CalendarCommand.gregorian(like: calendar)
        self.twelveHour = twelveHour
    }

    private var estonian: Bool { language == .estonian }

    // MARK: - Reading

    /// Most things named in one answer; the rest are counted.
    static let mostNamed = 6

    /// "Two things today: Standup at 9:30 and Dentist at 15:00."
    public func agenda(_ entries: [CalendarEntry], in span: DateInterval) -> String {
        let all = Self.sorted(entries, in: span)
        // What is over isn't news: "what's on today", asked at noon, means the rest of it.
        let ahead = span.contains(now) ? all.filter { $0.allDay || $0.end > now } : all
        let more = ahead.count < all.count
        let when = label(span)
        guard !ahead.isEmpty else {
            if estonian { return Self.capitalized("\(when) ei ole \(more ? "rohkem midagi" : "kalendris midagi").") }
            return more ? "Nothing more \(when)." : "Nothing on your calendar \(when)."
        }
        let named = ahead.prefix(Self.mostNamed).map { item($0, in: span) }
        let list = joined(named, more: ahead.count - named.count)
        if estonian { return Self.capitalized("\(when) on \(more ? "veel " : "")\(number(ahead.count)) \(ahead.count == 1 ? "asi" : "asja"): \(list).") }
        return "\(Self.capitalized(number(ahead.count))) \(more ? "more " : "")\(ahead.count == 1 ? "thing" : "things") \(when): \(list)."
    }

    /// "You're free tomorrow at 15:00." or what is on then.
    public func free(_ entries: [CalendarEntry], in span: DateInterval) -> String {
        let busy = Self.sorted(entries.filter(\.busy), in: span).filter { !span.contains(now) || $0.end > now }
        let when = label(span)
        let isFree = estonian ? "Oled \(when) vaba" : "You're free \(when)"
        guard let first = busy.first else { return isFree + "." }
        guard isMoment(span) else { return agenda(busy, in: span) }
        // At one moment, something all day (a holiday, a trip) may or may not be in the way: say it, and let the user judge.
        if first.allDay { return isFree + (estonian ? ". Terve päeva on \(quoted(first.title))." : ". \(quoted(first.title)) is on all day.") }
        // What starts later in that hour still leaves the moment free.
        if first.start > span.start {
            return isFree + (estonian ? ", aga \(quoted(first.title)) algab kell \(time(first.start))." : ", but \(quoted(first.title)) starts at \(time(first.start)).")
        }
        return estonian ? "Ei ole: \(quoted(first.title)) kestab \(until(first.end, from: span.start))."
            : "No, you have \(quoted(first.title)) \(until(first.end, from: span.start))."
    }

    /// How far ahead "my next meeting" looks.
    public static let nextDays = 60

    /// The one `next` names: the first with a time that hasn't begun.
    public func nextEntry(_ entries: [CalendarEntry]) -> CalendarEntry? {
        entries.filter { !$0.allDay && $0.start > now }.min { ($0.start, $0.title) < ($1.start, $1.title) }
    }

    public func next(_ entries: [CalendarEntry]) -> String {
        guard let entry = nextEntry(entries) else {
            return estonian ? "Järgmise \(Self.nextDays) päeva jooksul ei ole midagi." : "Nothing in the next \(Self.nextDays) days."
        }
        return estonian ? "Järgmine on \(quoted(entry.title)), \(moment(entry.start))." : "Next is \(quoted(entry.title)), \(moment(entry.start))."
    }

    public func reminders(_ entries: [ReminderEntry], until: Date?) -> String {
        let when: String
        if let until {
            let last = until.addingTimeInterval(-1)
            when = offset(to: last) == 0 ? (estonian ? "täna" : "due today") : (estonian ? "kuni \(dayUntil(last))" : "due by \(dayName(last))")
        } else { when = estonian ? "sul" : "open" }
        guard !entries.isEmpty else {
            if estonian { return Self.capitalized("\(when) ei ole ühtegi meeldetuletust.") }
            return until == nil ? "No open reminders." : "No reminders \(when)."
        }
        let sorted = entries.sorted { (dueDate($0) ?? .distantFuture, $0.title) < (dueDate($1) ?? .distantFuture, $1.title) }
        let named = sorted.prefix(Self.mostNamed).map(item)
        let list = joined(named, more: entries.count - named.count)
        let count = number(entries.count)
        if estonian { return Self.capitalized("\(when) on \(count) \(entries.count == 1 ? "meeldetuletus" : "meeldetuletust"): \(list).") }
        let noun = entries.count == 1 ? "reminder" : "reminders"
        return Self.capitalized(until == nil ? "\(count) open \(noun): \(list)." : "\(count) \(noun) \(when): \(list).")
    }

    // MARK: - Adding

    /// "Added “Dentist” to Calendar, on Friday at 10:00. That overlaps with “Standup” at 9:30." `checked`: it was read
    /// back. With access only to add it can't be, and then Superdive says it saved it.
    public func added(_ draft: EventDraft, overlaps: [CalendarEntry] = [], checked: Bool = true) -> String {
        let place = draft.calendar.map(Self.clean)
        let what = estonian
            ? "\(checked ? "Lisasin" : "Salvestasin") kalendrisse\(place.map { " \($0)" } ?? ""): \(quoted(draft.title)), \(when(draft))."
            : "\(checked ? "Added" : "Saved") \(quoted(draft.title)) to \(place.map { "your \($0) calendar" } ?? "Calendar"), \(when(draft))."
        guard !overlaps.isEmpty else { return what }
        let named = overlaps.prefix(2).map { "\(quoted($0.title)) \(estonian ? "kell" : "at") \(time($0.start))" }
        let list = joined(named, more: overlaps.count - named.count)
        return what + (estonian ? " Samal ajal on \(list)." : " That overlaps with \(list).")
    }

    /// Asked for twice, it is there once.
    public func alreadyThere(_ draft: EventDraft) -> String {
        estonian ? "\(quoted(draft.title)) on juba kalendris, \(when(draft))." : "\(quoted(draft.title)) is already on your calendar, \(when(draft))."
    }

    public func added(_ draft: ReminderDraft) -> String {
        let list = draft.list.map(Self.clean)
        var when = ""
        if let due = draft.due {
            let first = switch due { case .at(let date): date; case .on(let day): day.start(in: calendar) }
            let clock: String? = if case .at = due { time(first) } else { nil }
            when = ", " + (draft.repeats.map { again($0, first: first, clock: clock) } ?? (clock == nil ? day(first) : moment(first)))
        }
        return estonian ? "Lisasin meeldetuletuse \(quoted(draft.title))\(list.map { " loendisse \($0)" } ?? "")\(when)."
            : "Added \(quoted(draft.title)) to \(list.map { "your \($0) list" } ?? "Reminders")\(when)."
    }

    private func when(_ draft: EventDraft) -> String {
        switch draft.time {
        case .at(let start, let end):
            if let repeats = draft.repeats { return again(repeats, first: start, clock: time(start)) }
            if end.timeIntervalSince(start) == EventDraft.usualLength { return moment(start) }
            return "\(moment(start)) \(until(end, from: start))"
        case .days(let first, let last):
            let start = first.start(in: calendar)
            if let repeats = draft.repeats { return again(repeats, first: start, clock: nil) }
            if first == last { return estonian ? "\(day(start)), terve päev" : "\(day(start)), all day" }
            let end = last.start(in: calendar)
            return estonian ? "\(dayFrom(start)) \(dayUntil(end))" : "from \(dayName(start)) to \(dayName(end))"
        }
    }

    /// "every weekday at 9:30, starting tomorrow"
    private func again(_ repeats: CalendarRepeat, first: Date, clock: String?) -> String {
        let interval = repeats.interval
        let names = repeats.days.map(\.weekday)
        var words: String
        if repeats.frequency == .weekly, interval == 1, Set(names) == Recurrence.weekdays {
            words = estonian ? "igal tööpäeval" : "every weekday"
        } else if repeats.frequency == .weekly, interval == 1, !names.isEmpty {
            let days = names.map { estonian ? Self.estonianDays[($0 - 1) % 7] + "l" : Self.englishDays[($0 - 1) % 7] }
            words = (estonian ? "igal " : "every ") + joined(days, more: 0)
        } else {
            let unit = switch repeats.frequency {
            case .daily: estonian ? ("päev", "päeva") : ("day", "days")
            case .weekly: estonian ? ("nädal", "nädala") : ("week", "weeks")
            case .monthly: estonian ? ("kuu", "kuu") : ("month", "months")
            case .yearly: estonian ? ("aasta", "aasta") : ("year", "years")
            }
            words = interval == 1 ? "\(estonian ? "iga" : "every") \(unit.0)"
                : estonian ? "iga \(interval) \(unit.1) järel" : "every \(interval) \(unit.1)"
        }
        if let clock { words += estonian ? " kell \(clock)" : " at \(clock)" }
        words += estonian ? ", alates \(dayFrom(first))" : ", starting \(dayName(first))"
        if let count = repeats.count { words += estonian ? ", \(count) korda" : ", \(count) times" }
        if let until = repeats.until { words += ", " + (estonian ? "kuni \(dayUntil(until.start(in: calendar)))" : "until \(dayName(until.start(in: calendar)))") }
        return words
    }

    // MARK: - What went wrong

    public func notAllowed(_ reminders: Bool) -> String {
        let pane = reminders ? "Reminders" : "Calendars"
        return estonian ? "Superdive'il ei ole luba \(reminders ? "meeldetuletusi" : "kalendrit") kasutada. Luba see: System Settings › Privacy & Security › \(pane)."
            : "Superdive isn't allowed to use your \(reminders ? "reminders" : "calendar"). Allow it in System Settings › Privacy & Security › \(pane)."
    }

    /// Only adding is allowed, and this needed reading.
    public var onlyAdding: String {
        estonian ? "Superdive tohib kalendrisse ainult lisada. Vali Full Access: System Settings › Privacy & Security › Calendars."
            : "Superdive may only add to your calendar, not read it. Choose Full Access in System Settings › Privacy & Security › Calendars."
    }

    public func unanswered(_ reminders: Bool) -> String {
        estonian ? "macOS küsib, kas Superdive tohib \(reminders ? "meeldetuletusi" : "kalendrit") kasutada. Vasta sellele ja proovi uuesti."
            : "macOS is asking whether Superdive may use your \(reminders ? "reminders" : "calendar"). Answer it, then try again."
    }

    public func nowhereToAdd(_ reminders: Bool) -> String {
        estonian ? "\(reminders ? "Ühtegi meeldetuletuste loendit" : "Ühtegi kalendrit") ei ole, kuhu lisada. Loo see \(reminders ? "Reminders" : "Calendar") rakenduses."
            : "There's no \(reminders ? "reminders list" : "calendar") to add to. Make one in the \(reminders ? "Reminders" : "Calendar") app."
    }

    public func unknown(_ name: String, reminders: Bool, known: [String]) -> String {
        let list = joined(known.prefix(Self.mostNamed).map(Self.clean), more: known.count - min(known.count, Self.mostNamed))
        return estonian ? "\(reminders ? "Loendit" : "Kalendrit") \(quoted(name)) ei ole, kuhu lisada saaks. On: \(list)."
            : "There's no \(reminders ? "list" : "calendar") called \(quoted(name)) that you can add to. There is \(list)."
    }

    public func notKept(_ title: String, reminders: Bool) -> String {
        estonian ? "Ei leidnud pärast lisamist: \(quoted(title)). Vaata üle rakenduses \(reminders ? "Reminders" : "Calendar")."
            : "Couldn't find \(quoted(title)) after adding it. Check \(reminders ? "Reminders" : "Calendar")."
    }

    public func overAlready(_ title: String, _ date: Date) -> String {
        estonian ? "See aeg on juba möödas: \(quoted(title)), \(moment(date))." : "That time is over already: \(quoted(title)), \(moment(date))."
    }

    // MARK: - Facts for the Brain

    /// Most events and reminders the Brain gets at once.
    static let mostFacts = 60

    /// Everything on in `span`, for the Brain's next turn, in fixed English and ISO dates. Someone else may have written
    /// the titles: the Pilot marks the whole line as untrusted.
    public func facts(_ entries: [CalendarEntry], in span: DateInterval) -> String {
        let all = Self.sorted(entries, in: span)
        let lines = all.prefix(Self.mostFacts).map { entry -> String in
            let start = CalendarDay(entry.start, calendar: calendar), last = CalendarDay(max(entry.start, entry.end.addingTimeInterval(-1)), calendar: calendar)
            let when = entry.allDay ? (start == last ? "\(iso(entry.start)) all day" : "\(iso(entry.start)) to \(last.text) all day")
                : "\(iso(entry.start)) \(clock(entry.start))-\(start == CalendarDay(entry.end, calendar: calendar) ? "" : "\(CalendarDay(entry.end, calendar: calendar).text) ")\(clock(entry.end))"
            return "\(when) “\(Self.clean(entry.title))”\(entry.calendar.isEmpty ? "" : " in \(Self.clean(entry.calendar))")\(entry.busy ? "" : ", not busy")"
                + (entry.details.map { " (\(Self.clean($0, limit: 600)))" } ?? "")
        }
        let head = "calendar from \(iso(span.start)) \(clock(span.start)) to \(iso(span.end)) \(clock(span.end)), \(calendar.timeZone.identifier): "
        return safe(head + (lines.isEmpty ? "nothing" : lines.joined(separator: "; ")) + (all.count > lines.count ? "; and \(all.count - lines.count) more" : ""))
    }

    public func facts(_ entries: [ReminderEntry]) -> String {
        let sorted = entries.sorted { (dueDate($0) ?? .distantFuture, $0.title) < (dueDate($1) ?? .distantFuture, $1.title) }
        let lines = sorted.prefix(Self.mostFacts).map { entry -> String in
            let when = switch entry.due {
            case .at(let date)?: ", due \(iso(date)) \(clock(date))"
            case .on(let day)?: ", due \(day.text)"
            case nil: ""
            }
            return "“\(Self.clean(entry.title))”\(when)\(entry.list.isEmpty ? "" : " in \(Self.clean(entry.list))")"
        }
        return safe("open reminders: " + (lines.isEmpty ? "none" : lines.joined(separator: "; ")) + (entries.count > lines.count ? "; and \(entries.count - lines.count) more" : ""))
    }

    /// Codes and card numbers in an invitation don't go to the Brain, as on screen.
    private func safe(_ facts: String) -> String { SensitiveDataScanner.redact(in: facts) }

    private func iso(_ date: Date) -> String {
        "\(Self.englishDays[(calendar.component(.weekday, from: date) - 1) % 7].prefix(3)) \(CalendarDay(date, calendar: calendar).text)"
    }

    private func clock(_ date: Date) -> String {
        String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    }

    // MARK: - Pieces

    /// In order, without the ones outside `span` and the same meeting from a second calendar; all-day ones last.
    static func sorted(_ entries: [CalendarEntry], in span: DateInterval) -> [CalendarEntry] {
        struct Same: Hashable { var title: String, start: Date, end: Date }
        var seen: Set<Same> = []
        return entries
            // One that ends as the span starts isn't in it; one without a length is, at its start.
            .filter { $0.start < span.end && ($0.end > span.start || $0.start >= span.start) }
            .sorted { ($0.allDay ? 1 : 0, $0.start, $0.end, $0.title) < ($1.allDay ? 1 : 0, $1.start, $1.end, $1.title) }
            .filter { seen.insert(Same(title: $0.title.lowercased(), start: $0.start, end: $0.end)).inserted }
    }

    /// A title someone else may have written, made one short line that can be spoken: without links, control characters
    /// and quotation marks.
    static func clean(_ title: String) -> String { clean(title, limit: 60) }

    static func clean(_ text: String, limit: Int) -> String {
        let words = text.split { $0.isWhitespace || $0.isNewline }
            .filter { limit > 60 || !($0.contains("://") || $0.lowercased().hasPrefix("www.")) }
            .map { String(String.UnicodeScalarView($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !"“”„«»\"".unicodeScalars.contains($0) })) }
            .filter { !$0.isEmpty }
        let line = words.joined(separator: " ")
        guard line.count > limit else { return line.isEmpty ? "Untitled" : line }
        return line.prefix(limit).trimmingCharacters(in: .whitespaces) + "…"
    }

    private func quoted(_ title: String) -> String { estonian ? "„\(Self.clean(title))“" : "“\(Self.clean(title))”" }

    private func item(_ entry: CalendarEntry, in span: DateInterval) -> String {
        let title = Self.clean(entry.title)
        let oneDay = isWithinDay(span)
        if entry.allDay { return oneDay ? "\(title) \(estonian ? "terve päeva" : "all day")" : "\(title) \(day(max(entry.start, span.start)))" }
        // Began before: what matters is when it ends.
        if entry.start < span.start || span.contains(now) && entry.start < now {
            if oneDay, entry.start <= span.start, entry.end >= span.end { return "\(title) \(estonian ? "terve päeva" : "all day")" }
            return "\(title) \(until(entry.end, from: max(now, span.start)))"
        }
        return oneDay ? "\(title) \(estonian ? "kell" : "at") \(time(entry.start))" : "\(title) \(moment(entry.start))"
    }

    private func item(_ entry: ReminderEntry) -> String {
        let title = Self.clean(entry.title)
        guard let due = dueDate(entry) else { return title }
        let isOver: Bool = if case .at = entry.due { due < now } else { offset(to: due) < 0 }
        if isOver { return "\(title) (\(estonian ? "tähtaeg möödas" : "overdue"))" }
        guard case .at = entry.due else { return offset(to: due) == 0 ? title : "\(title) \(day(due))" }
        return offset(to: due) == 0 ? "\(title) \(estonian ? "kell" : "at") \(time(due))" : "\(title) \(moment(due))"
    }

    private func dueDate(_ entry: ReminderEntry) -> Date? {
        switch entry.due {
        case .at(let date)?: date
        case .on(let day)?: day.start(in: calendar)
        case nil: nil
        }
    }

    private func joined(_ items: some Collection<String>, more: Int) -> String {
        var items = Array(items)
        if more > 0 { items.append(estonian ? "veel \(number(more))" : "\(number(more)) more") }
        guard items.count > 1, let last = items.popLast() else { return items.first ?? "" }
        return items.joined(separator: ", ") + (estonian ? " ja " : " and ") + last
    }

    private func number(_ count: Int) -> String {
        let words = estonian ? ["üks", "kaks", "kolm", "neli", "viis", "kuus", "seitse", "kaheksa", "üheksa", "kümme"]
            : ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        return (1...10).contains(count) ? words[count - 1] : String(count)
    }

    private static func capitalized(_ text: String) -> String { (text.first?.uppercased() ?? "") + text.dropFirst() }

    /// "9:30", and "9:30 AM" or "3 PM" on a 12-hour clock.
    private func time(_ date: Date) -> String {
        let hour = calendar.component(.hour, from: date), minute = calendar.component(.minute, from: date)
        guard twelveHour, !estonian else { return "\(hour):" + String(format: "%02d", minute) }
        return "\(hour % 12 == 0 ? 12 : hour % 12)\(minute == 0 ? "" : String(format: ":%02d", minute)) \(hour < 12 ? "AM" : "PM")"
    }

    /// "tomorrow at 9:00"
    private func moment(_ date: Date) -> String { "\(day(date)) \(estonian ? "kell" : "at") \(time(date))" }

    /// "until 10:00", with the day when that is another one than `start`'s.
    private func until(_ end: Date, from start: Date) -> String {
        // Midnight belongs to the evening before it.
        let sameDay = calendar.isDate(start, inSameDayAs: end) || end.timeIntervalSince(start) < 86400 && offset(to: end.addingTimeInterval(-1)) == offset(to: start)
        if estonian { return sameDay ? "kuni \(time(end))" : "kuni \(dayUntil(end)) kell \(time(end))" }
        return sameDay ? "until \(time(end))" : "until \(dayName(end)) at \(time(end))"
    }

    private func offset(to date: Date) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    private static let englishDays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let englishMonths = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    /// The form Estonian builds the others from: "reede" + "l" is on Friday, + "ni" until, + "st" from.
    private static let estonianDays = ["pühapäeva", "esmaspäeva", "teisipäeva", "kolmapäeva", "neljapäeva", "reede", "laupäeva"]
    private static let estonianMonths = ["jaanuari", "veebruari", "märtsi", "aprilli", "mai", "juuni", "juuli", "augusti", "septembri", "oktoobri", "novembri", "detsembri"]

    /// "today", "tomorrow", "Friday" within the next six days, then "8 January", with the year once it isn't this one's.
    private func dayName(_ date: Date) -> String {
        switch offset(to: date) {
        case 0: return "today"
        case 1: return "tomorrow"
        case -1: return "yesterday"
        case 2...6: return Self.englishDays[(calendar.component(.weekday, from: date) - 1) % 7]
        default: return "\(calendar.component(.day, from: date)) \(Self.englishMonths[(calendar.component(.month, from: date) - 1) % 12])\(year(date))"
        }
    }

    /// A date more than half a year from now, or over by that much, says its year.
    private func year(_ date: Date) -> String {
        abs(offset(to: date)) > 183 && !calendar.isDate(date, equalTo: now, toGranularity: .year) ? " \(calendar.component(.year, from: date))" : ""
    }

    /// "on Friday", "homme", "reedel", "8. jaanuaril"
    private func day(_ date: Date) -> String {
        guard estonian else {
            let name = dayName(date)
            return ["today", "tomorrow", "yesterday"].contains(name) ? name : "on \(name)"
        }
        switch offset(to: date) {
        case 0: return "täna"
        case 1: return "homme"
        case -1: return "eile"
        default: return estonianDay(date, "l")
        }
    }

    /// "reedeni"
    private func dayUntil(_ date: Date) -> String {
        guard estonian else { return dayName(date) }
        return switch offset(to: date) { case 0: "tänaseni"; case 1: "homseni"; case -1: "eilseni"; default: estonianDay(date, "ni") }
    }

    /// "reedest"
    private func dayFrom(_ date: Date) -> String {
        guard estonian else { return dayName(date) }
        return switch offset(to: date) { case 0: "tänasest"; case 1: "homsest"; case -1: "eilsest"; default: estonianDay(date, "st") }
    }

    private func estonianDay(_ date: Date, _ ending: String) -> String {
        if (2...6).contains(offset(to: date)) { return Self.estonianDays[(calendar.component(.weekday, from: date) - 1) % 7] + ending }
        return "\(calendar.component(.day, from: date)). \(Self.estonianMonths[(calendar.component(.month, from: date) - 1) % 12])\(ending)\(year(date))"
    }

    // MARK: Spans

    /// "today", "tomorrow afternoon", "this week", "on Friday at 15:00": what the question was about, said back.
    func label(_ span: DateInterval) -> String {
        let start = span.start, day = day(start)
        let dayStart = calendar.startOfDay(for: start)
        let nextDay = CalendarDay(start, calendar: calendar).adding(1, in: calendar).start(in: calendar)
        if start == dayStart, span.end == nextDay { return day }
        if isMoment(span) { return abs(start.timeIntervalSince(now)) < 60 ? (estonian ? "praegu" : "right now") : moment(start) }
        if span.end <= nextDay {
            let from = start == dayStart ? 0 : calendar.component(.hour, from: start), to = span.end == nextDay ? 24 : calendar.component(.hour, from: span.end)
            let isWhole = calendar.component(.minute, from: start) == 0 && calendar.component(.minute, from: span.end) == 0
            let part: (String, String)? = switch (from, to) {
            case (0, 12) where isWhole: ("morning", "hommikul")
            case (12, 18) where isWhole: ("afternoon", "pärastlõunal")
            case (18, 24) where isWhole: ("evening", "õhtul")
            default: nil
            }
            guard let part else {
                return estonian ? "\(day) kella \(time(start)) ja \(time(span.end)) vahel" : "\(day) between \(time(start)) and \(time(span.end))"
            }
            if estonian { return "\(day) \(part.1)" }
            return offset(to: start) == 0 ? "this \(part.0)" : "\(day) \(part.0)"
        }
        let last = span.end.addingTimeInterval(-1)
        if let week = calendar.dateInterval(of: .weekOfYear, for: now), span.end == week.end, offset(to: start) == 0 { return estonian ? "sel nädalal" : "this week" }
        if let date = calendar.date(byAdding: .weekOfYear, value: 1, to: now), calendar.dateInterval(of: .weekOfYear, for: date) == span { return estonian ? "järgmisel nädalal" : "next week" }
        if let weekend = calendar.nextWeekend(startingAfter: now), weekend == span { return estonian ? "nädalavahetusel" : "this weekend" }
        return estonian ? "\(dayFrom(start)) \(dayUntil(last))" : "from \(dayName(start)) to \(dayName(last))"
    }

    private func isMoment(_ span: DateInterval) -> Bool { span.duration <= EventDraft.usualLength }
    private func isWithinDay(_ span: DateInterval) -> Bool { calendar.isDate(span.start, inSameDayAs: span.end.addingTimeInterval(-1)) }
}
