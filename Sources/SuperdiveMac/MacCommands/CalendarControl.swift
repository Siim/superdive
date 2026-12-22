import Foundation
import SuperdiveCore

/// What macOS lets Superdive do with the calendar or the reminders.
enum CalendarAccess: Sendable, Equatable {
    case notAsked
    /// Calendar only: new events, and nothing can be read, not even those.
    case addOnly
    case full
    case denied
}

enum CalendarKind: Sendable, Equatable {
    case events
    case reminders
}

/// A calendar or a reminders list that can be added to.
struct CalendarPlace: Sendable, Equatable {
    var id: String
    var name: String
}

/// The user's calendar and reminders. `EventKitStore`; tests use their own, so the real ones are never touched.
protocol CalendarStoring: Sendable {
    func access(to kind: CalendarKind) async -> CalendarAccess
    /// Shows macOS's question, once per kind; later calls return at once.
    func ask(for kind: CalendarKind) async throws
    /// The ones that can be added to.
    func places(_ kind: CalendarKind) async -> [CalendarPlace]
    /// Every event that touches `span`, each occurrence of one that comes back on its own.
    func events(in span: DateInterval, details: Bool) async -> [CalendarEntry]
    /// Adds to the place, or to the user's default one. Returns its ID; nil when there is nowhere to add to.
    func add(_ event: EventDraft, to place: String?) async throws -> String?
    func add(_ reminder: ReminderDraft, to place: String?) async throws -> String?
    func event(_ id: String) async -> CalendarEntry?
    func reminder(_ id: String) async -> ReminderEntry?
    /// Open reminders due by `until`, or all of them.
    func reminders(until: Date?) async throws -> [ReminderEntry]
}

/// Carries out `CalendarCommand`s: reads, and adds and reads back what it added. It has no way to change or delete.
actor CalendarControl {
    static let shared = CalendarControl(store: EventKitStore())

    private let store: any CalendarStoring
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private let twelveHour: @Sendable () -> Bool
    /// How long macOS's question may stay unanswered before the task says so and ends.
    private let patience: Duration

    init(store: any CalendarStoring, now: @escaping @Sendable () -> Date = { .now },
         calendar: @escaping @Sendable () -> Calendar = { .current },
         twelveHour: @escaping @Sendable () -> Bool = { [.oneToTwelve, .zeroToEleven].contains(Locale.current.hourCycle) },
         patience: Duration = .seconds(120)) {
        self.store = store
        self.now = now
        self.calendar = calendar
        self.twelveHour = twelveHour
        self.patience = patience
    }

    func perform(_ command: CalendarCommand) async throws -> MacOutcome {
        // Asked before the clock is read: the answer may come a minute later.
        let kind: CalendarKind = switch command.ask { case .reminder, .reminders: .reminders; default: .events }
        let adds = if case .event = command.ask { true } else { false }
        let access = try await allowed(kind, adding: adds, language: command.language)
        let say = answers(command.language)

        switch command.ask {
        case .agenda(let span, let details):
            let entries = await store.events(in: span, details: details)
            return MacOutcome(said: say.agenda(entries, in: span), facts: say.facts(entries, in: span))
        case .free(let span):
            let entries = await store.events(in: span, details: false)
            return MacOutcome(said: say.free(entries, in: span), facts: say.facts(entries, in: span))
        case .next:
            let span = DateInterval(start: say.now, duration: Double(CalendarAnswers.nextDays) * 86400)
            let entries = await store.events(in: span, details: false)
            return MacOutcome(said: say.next(entries), facts: say.nextEntry(entries).map { say.facts([$0], in: span) })
        case .reminders(let until):
            let entries = try await store.reminders(until: until)
            return MacOutcome(said: say.reminders(entries, until: until), facts: say.facts(entries))
        case .event(let draft): return try await add(draft, reads: access == .full, say)
        case .reminder(let draft): return try await add(draft, say)
        }
    }

    private func answers(_ language: CalendarCommand.Language) -> CalendarAnswers {
        CalendarAnswers(language: language, now: now(), calendar: calendar(), twelveHour: twelveHour())
    }

    // MARK: Adding

    private func add(_ draft: EventDraft, reads: Bool, _ say: CalendarAnswers) async throws -> MacOutcome {
        // Choosing a calendar means reading their names.
        guard reads || draft.calendar == nil else { throw SuperdiveError.refused(say.onlyAdding) }
        let place = try await place(draft.calendar, .events, say)
        let time = draft.time.interval(in: say.calendar)
        var overlaps: [CalendarEntry] = []
        if reads {
            let there = await store.events(in: time, details: false)
            if draft.repeats == nil, there.contains(where: { Self.is($0, draft, time) }) { return MacOutcome(said: say.alreadyThere(draft)) }
            if case .at = draft.time {
                overlaps = there.filter { $0.busy && !$0.allDay && $0.start < time.end && $0.end > time.start }.sorted { $0.start < $1.start }
            }
        }
        try Task.checkCancellation()
        guard let id = try await store.add(draft, to: place) else { throw SuperdiveError.refused(say.nowhereToAdd(false)) }
        // With access only to add, a look would make macOS ask for more. The save itself went through.
        guard reads else { return MacOutcome(said: say.added(draft, checked: false)) }
        guard let kept = await store.event(id), Self.is(kept, draft, time) else {
            throw SuperdiveError.refused(say.notKept(draft.title, reminders: false))
        }
        return MacOutcome(said: say.added(draft, overlaps: overlaps))
    }

    private func add(_ draft: ReminderDraft, _ say: CalendarAnswers) async throws -> MacOutcome {
        // A time that is over would never remind anyone.
        if case .at(let due)? = draft.due, due < say.now.addingTimeInterval(-60) { throw SuperdiveError.refused(say.overAlready(draft.title, due)) }
        let place = try await place(draft.list, .reminders, say)
        try Task.checkCancellation()
        guard let id = try await store.add(draft, to: place) else { throw SuperdiveError.refused(say.nowhereToAdd(true)) }
        guard let kept = await store.reminder(id), kept.title == draft.title, Self.same(kept.due, draft.due) else {
            throw SuperdiveError.refused(say.notKept(draft.title, reminders: true))
        }
        return MacOutcome(said: say.added(draft))
    }

    private static func `is`(_ entry: CalendarEntry, _ draft: EventDraft, _ time: DateInterval) -> Bool {
        let allDay = if case .days = draft.time { true } else { false }
        return entry.title.compare(draft.title, options: .caseInsensitive) == .orderedSame && entry.allDay == allDay
            && abs(entry.start.timeIntervalSince(time.start)) < 1 && abs(entry.end.timeIntervalSince(time.end)) < 1
    }

    /// Reminders keep whole minutes.
    private static func same(_ kept: Moment?, _ due: Moment?) -> Bool {
        switch (kept, due) {
        case (.at(let kept)?, .at(let due)?): abs(kept.timeIntervalSince(due)) < 60
        case (.on(let kept)?, .on(let due)?): kept == due
        case (nil, nil): true
        default: false
        }
    }

    /// The calendar or list called `name`: exactly, or the only one whose name has it ("work" is "Work – Acme"). Nil for
    /// the default one.
    private func place(_ name: String?, _ kind: CalendarKind, _ say: CalendarAnswers) async throws -> String? {
        guard let name else { return nil }
        let places = await store.places(kind)
        if let exact = places.first(where: { $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) { return exact.id }
        let near = places.filter { $0.name.range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        if near.count == 1 { return near[0].id }
        guard !places.isEmpty else { throw SuperdiveError.refused(say.nowhereToAdd(kind == .reminders)) }
        throw SuperdiveError.refused(say.unknown(name, reminders: kind == .reminders, known: places.map(\.name)))
    }

    // MARK: Permission

    /// Asks macOS the first time it is needed. Full access also for adding, since what was added is read back and what
    /// it overlaps is said; a user who allows only adding gets just that.
    private func allowed(_ kind: CalendarKind, adding: Bool, language: CalendarCommand.Language) async throws -> CalendarAccess {
        func usable(_ access: CalendarAccess) -> Bool { access == .full || access == .addOnly && adding }
        var access = await store.access(to: kind)
        if usable(access) { return access }
        if access != .denied {
            let answered = try await ask(for: kind)
            access = await store.access(to: kind)
            if usable(access) { return access }
            if !answered { throw SuperdiveError.refused(answers(language).unanswered(kind == .reminders)) }
        }
        throw SuperdiveError.refused(access == .addOnly ? answers(language).onlyAdding : answers(language).notAllowed(kind == .reminders))
    }

    /// Waits for the user's answer to macOS's question, but not past `patience`, and not once the task is stopped: the
    /// question itself can't be taken back. False when it is still unanswered.
    private func ask(for kind: CalendarKind) async throws -> Bool {
        let (answers, answer) = AsyncThrowingStream<Bool, any Error>.makeStream()
        let store = store, patience = patience
        Task {
            do {
                try await store.ask(for: kind)
                answer.yield(true)
                answer.finish()
            } catch { answer.finish(throwing: error) }
        }
        let limit = Task {
            try await Task.sleep(for: patience)
            answer.finish()
        }
        defer { limit.cancel() }
        var answered = false
        for try await _ in answers { answered = true }
        try Task.checkCancellation()
        return answered
    }
}
