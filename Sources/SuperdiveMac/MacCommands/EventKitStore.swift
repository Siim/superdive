import EventKit
import Foundation
import SuperdiveCore

/// `CalendarStoring` over EventKit. Thin: what to add, and what to say about it, is decided before and after it.
actor EventKitStore: CalendarStoring {
    /// Kept, as EventKit advises, and made again when the access changes: a store from before it stays empty.
    private var opened: (store: EKEventStore, events: CalendarAccess, reminders: CalendarAccess)?

    private func store() -> EKEventStore {
        let events = access(to: .events), reminders = access(to: .reminders)
        if let opened, opened.events == events, opened.reminders == reminders { return opened.store }
        let store = EKEventStore()
        opened = (store, events, reminders)
        return store
    }

    // MARK: Permission

    func access(to kind: CalendarKind) -> CalendarAccess {
        switch EKEventStore.authorizationStatus(for: kind == .events ? .event : .reminder) {
        case .notDetermined: .notAsked
        case .fullAccess: .full
        case .writeOnly: .addOnly
        default: .denied
        }
    }

    nonisolated func ask(for kind: CalendarKind) async throws {
        // Without the usage text (the command-line tool) macOS refuses without asking anyone.
        let key = kind == .events ? "NSCalendarsFullAccessUsageDescription" : "NSRemindersFullAccessUsageDescription"
        guard Bundle.main.object(forInfoDictionaryKey: key) != nil else {
            throw SuperdiveError.refused("Only the Superdive app can ask to use your \(kind == .events ? "calendar" : "reminders").")
        }
        let store = EKEventStore()
        // Refused or failed: the access status says which, right after this.
        _ = try? await kind == .events ? store.requestFullAccessToEvents() : store.requestFullAccessToReminders()
    }

    // MARK: Reading

    func places(_ kind: CalendarKind) -> [CalendarPlace] {
        store().calendars(for: kind == .events ? .event : .reminder).filter(\.allowsContentModifications)
            .map { CalendarPlace(id: $0.calendarIdentifier, name: $0.title) }
    }

    func events(in span: DateInterval, details: Bool) -> [CalendarEntry] {
        let store = store()
        return store.events(matching: store.predicateForEvents(withStart: span.start, end: span.end, calendars: nil))
            .filter { event in
                event.status != .canceled && !(event.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
            }
            .map { Self.entry($0, details: details) }
    }

    func event(_ id: String) -> CalendarEntry? { store().event(withIdentifier: id).map { Self.entry($0, details: false) } }

    func reminder(_ id: String) -> ReminderEntry? { (store().calendarItem(withIdentifier: id) as? EKReminder).map(Self.entry) }

    func reminders(until: Date?) async throws -> [ReminderEntry] {
        let store = store()
        let open = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: until, calendars: nil)
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: open) { reminders in continuation.resume(returning: (reminders ?? []).map(Self.entry)) }
        }
    }

    private static func entry(_ event: EKEvent, details: Bool) -> CalendarEntry {
        let start: Date = event.startDate ?? .distantPast, end: Date = event.endDate ?? start
        var more: [String] = []
        if details {
            if let place = event.location, !place.isEmpty { more.append("place: \(place)") }
            let people = (event.attendees ?? []).compactMap(\.name)
            if !people.isEmpty { more.append("with: " + people.prefix(12).joined(separator: ", ")) }
            if let link = event.url { more.append("link: \(link.absoluteString)") }
            if let notes = event.notes, !notes.isEmpty { more.append("notes: \(notes)") }
        }
        return CalendarEntry(title: event.title ?? "", start: start,
                             // EventKit ends an all-day event a second before midnight, or at midnight.
                             end: event.isAllDay ? CalendarDay(max(start, end.addingTimeInterval(-1)), calendar: .current).adding(1, in: .current).start(in: .current) : end,
                             allDay: event.isAllDay,
                             // Birthdays, and the all-day ones of a calendar the user only follows (holidays), take no time.
                             busy: event.availability != .free && event.calendar?.type != .birthday && !(event.isAllDay && event.calendar?.type == .subscription),
                             calendar: event.calendar?.title ?? "", details: more.isEmpty ? nil : more.joined(separator: "; "))
    }

    private static func entry(_ reminder: EKReminder) -> ReminderEntry {
        var due: Moment?
        if let parts = reminder.dueDateComponents {
            if parts.hour == nil, let year = parts.year, let month = parts.month, let day = parts.day {
                due = .on(CalendarDay(year: year, month: month, day: day))
            } else {
                // Without a zone of its own it is due at that time wherever the user is.
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = parts.timeZone ?? .current
                due = calendar.date(from: parts).map(Moment.at)
            }
        }
        return ReminderEntry(title: reminder.title ?? "", due: due, list: reminder.calendar?.title ?? "")
    }

    // MARK: Adding

    func add(_ draft: EventDraft, to place: String?) throws -> String? {
        let store = store()
        guard let calendar = place.flatMap(store.calendar(withIdentifier:)) ?? store.defaultCalendarForNewEvents else { return nil }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = draft.title
        event.location = draft.place
        event.notes = draft.notes
        switch draft.time {
        case .at(let start, let end):
            // The user's zone, so that one that comes back keeps its hour when the clocks change.
            event.timeZone = .current
            event.startDate = start
            event.endDate = end
        case .days(let first, let last):
            event.isAllDay = true
            event.startDate = first.start(in: .current)
            event.endDate = last.start(in: .current)
        }
        if let alert = draft.alert { event.addAlarm(EKAlarm(relativeOffset: TimeInterval(-alert * 60))) }
        if let repeats = draft.repeats { event.addRecurrenceRule(Self.rule(repeats)) }
        do { try store.save(event, span: .futureEvents, commit: true) } catch { throw Self.failure(error, "Calendar") }
        return event.eventIdentifier ?? ""
    }

    func add(_ draft: ReminderDraft, to place: String?) throws -> String? {
        let store = store()
        guard let list = place.flatMap(store.calendar(withIdentifier:)) ?? store.defaultCalendarForNewReminders() else { return nil }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = draft.title
        reminder.notes = draft.notes
        // EventKit takes only Gregorian parts here, and raises an exception on others.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        switch draft.due {
        case .at(let date)?:
            var parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            parts.calendar = calendar
            parts.timeZone = calendar.timeZone
            reminder.dueDateComponents = parts
            // The due time alone shows no notification.
            reminder.addAlarm(EKAlarm(absoluteDate: date))
        case .on(let day)?:
            reminder.dueDateComponents = DateComponents(calendar: calendar, year: day.year, month: day.month, day: day.day)
        case nil: break
        }
        if let repeats = draft.repeats { reminder.addRecurrenceRule(Self.rule(repeats)) }
        do { try store.save(reminder, commit: true) } catch { throw Self.failure(error, "Reminders") }
        return reminder.calendarItemIdentifier
    }

    private static func failure(_ error: any Error, _ app: String) -> SuperdiveError {
        .refused("\(app) didn't save it: \(error.localizedDescription)")
    }

    private static func rule(_ repeats: CalendarRepeat) -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency = switch repeats.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        }
        let days = repeats.days.compactMap { day in EKWeekday(rawValue: day.weekday).map { EKRecurrenceDayOfWeek($0, weekNumber: day.week) } }
        let end: EKRecurrenceEnd? = if let count = repeats.count { EKRecurrenceEnd(occurrenceCount: count) } else {
            // The whole of the last day counts.
            repeats.until.map { EKRecurrenceEnd(end: $0.adding(1, in: .current).start(in: .current).addingTimeInterval(-1)) }
        }
        return EKRecurrenceRule(recurrenceWith: frequency, interval: repeats.interval, daysOfTheWeek: days.isEmpty ? nil : days,
                                daysOfTheMonth: repeats.monthDay.map { [NSNumber(value: $0)] }, monthsOfTheYear: nil, weeksOfTheYear: nil,
                                daysOfTheYear: nil, setPositions: nil, end: end)
    }
}
