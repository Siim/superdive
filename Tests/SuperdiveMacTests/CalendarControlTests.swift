import Foundation
import Synchronization
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// Carrying out calendar commands against a calendar that only exists here. Now is Tuesday, 22 December 2026, 14:00 in Tallinn.
@Suite struct CalendarControlTests {
    /// Keeps what is added as Calendar would, and counts what it was asked.
    private final class FakeStore: CalendarStoring {
        struct State {
            var access: [CalendarKind: CalendarAccess] = [.events: .full, .reminders: .full]
            /// What macOS's question comes to; nil when nobody answers it.
            var answer: CalendarAccess? = .full
            var asked = 0
            var reads = 0
            var places = [CalendarPlace(id: "1", name: "Home"), CalendarPlace(id: "2", name: "Work – Acme")]
            var hasDefault = true
            var events: [CalendarEntry] = []
            var ids: [String: CalendarEntry] = [:]
            var reminders: [String: ReminderEntry] = [:]
            var addedTo: [String?] = []
            /// Changes what is kept, as a server might.
            var losesWhatIsAdded = false
        }
        let state: Mutex<State>
        let calendar: Calendar
        init(_ calendar: Calendar, _ change: (inout State) -> Void = { _ in }) {
            var state = State()
            change(&state)
            self.state = Mutex(state)
            self.calendar = calendar
        }

        func access(to kind: CalendarKind) async -> CalendarAccess { state.withLock { $0.access[kind] ?? .denied } }
        func ask(for kind: CalendarKind) async throws {
            let answer = state.withLock { state in state.asked += 1; return state.answer }
            guard let answer else { while true { try await Task.sleep(for: .seconds(60)) } }
            state.withLock { $0.access[kind] = answer }
        }
        func places(_ kind: CalendarKind) async -> [CalendarPlace] { state.withLock { $0.places } }
        func events(in span: DateInterval, details: Bool) async -> [CalendarEntry] {
            state.withLock { state in
                state.reads += 1
                return state.events.filter { $0.start < span.end && $0.end > span.start }
            }
        }
        func add(_ event: EventDraft, to place: String?) async throws -> String? {
            state.withLock { state in
                guard place != nil || state.hasDefault else { return nil }
                state.addedTo.append(place)
                let time = event.time.interval(in: calendar), id = "event \(state.addedTo.count)"
                let allDay = if case .days = event.time { true } else { false }
                let entry = CalendarEntry(title: event.title, start: time.start, end: time.end, allDay: allDay)
                if !state.losesWhatIsAdded { state.ids[id] = entry; state.events.append(entry) }
                return id
            }
        }
        func add(_ reminder: ReminderDraft, to place: String?) async throws -> String? {
            state.withLock { state in
                guard place != nil || state.hasDefault else { return nil }
                state.addedTo.append(place)
                let id = "reminder \(state.addedTo.count)"
                if !state.losesWhatIsAdded { state.reminders[id] = ReminderEntry(title: reminder.title, due: reminder.due) }
                return id
            }
        }
        func event(_ id: String) async -> CalendarEntry? { state.withLock { $0.reads += 1; return $0.ids[id] } }
        func reminder(_ id: String) async -> ReminderEntry? { state.withLock { $0.reminders[id] } }
        func reminders(until: Date?) async throws -> [ReminderEntry] { state.withLock { Array($0.reminders.values) } }
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Tallinn")!
        calendar.firstWeekday = 2
        return calendar
    }()
    private static func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
    private static let friday = CalendarDay(year: 2026, month: 12, day: 25)
    private static let dentist = EventDraft(title: "Dentist", time: .at(start: date(12, 25, 10), end: date(12, 25, 11)))

    private func control(_ store: FakeStore, now: Date = date(12, 22, 14), patience: Duration = .seconds(20)) -> CalendarControl {
        CalendarControl(store: store, now: { now }, calendar: { Self.calendar }, twelveHour: { false }, patience: patience)
    }
    private func refusal(_ store: FakeStore, _ ask: CalendarCommand.Ask, _ language: CalendarCommand.Language = .english, patience: Duration = .seconds(20)) async -> String? {
        do { _ = try await control(store, patience: patience).perform(CalendarCommand(ask, language: language)); return nil } catch { return (error as? SuperdiveError)?.description }
    }

    // MARK: Adding

    @Test func anEventIsAddedAndReadBack() async throws {
        let store = FakeStore(Self.calendar)
        let outcome = try await control(store).perform(CalendarCommand(.event(Self.dentist)))
        #expect(outcome == MacOutcome(said: "Added “Dentist” to Calendar, on Friday at 10:00."))
        #expect(store.state.withLock { $0.events.count } == 1)
        #expect(store.state.withLock { $0.addedTo } == [nil])
    }

    @Test func whatItOverlapsIsSaid() async throws {
        let store = FakeStore(Self.calendar) {
            $0.events = [
                CalendarEntry(title: "Standup", start: Self.date(12, 25, 9, 30), end: Self.date(12, 25, 10, 30)),
                // None of these is in the way: over by then, all day, and free.
                CalendarEntry(title: "Early", start: Self.date(12, 25, 9), end: Self.date(12, 25, 10)),
                CalendarEntry(title: "Christmas", start: Self.date(12, 25), end: Self.date(12, 26), allDay: true),
                CalendarEntry(title: "Maybe", start: Self.date(12, 25, 10), end: Self.date(12, 25, 11), busy: false),
            ]
        }
        let outcome = try await control(store).perform(CalendarCommand(.event(Self.dentist)))
        #expect(outcome.said == "Added “Dentist” to Calendar, on Friday at 10:00. That overlaps with “Standup” at 9:30.")
    }

    @Test func aNightEventOverlapsTheNextDay() async throws {
        let store = FakeStore(Self.calendar) { $0.events = [CalendarEntry(title: "Night bus", start: Self.date(12, 26, 0, 15), end: Self.date(12, 26, 3))] }
        let late = EventDraft(title: "Party", time: .at(start: Self.date(12, 25, 23, 30), end: Self.date(12, 26, 0, 30)))
        #expect(try await control(store).perform(CalendarCommand(.event(late))).said == "Added “Party” to Calendar, on Friday at 23:30. That overlaps with “Night bus” at 0:15.")
    }

    @Test func askedTwiceItIsThereOnce() async throws {
        let store = FakeStore(Self.calendar), control = control(store)
        _ = try await control.perform(CalendarCommand(.event(Self.dentist)))
        #expect(try await control.perform(CalendarCommand(.event(Self.dentist))).said == "“Dentist” is already on your calendar, on Friday at 10:00.")
        #expect(store.state.withLock { $0.addedTo.count } == 1)
    }

    /// 31 October 2027 has 25 hours in Tallinn, and its all-day event is still that day.
    @Test func allDayOnTheDayTheClocksChange() async throws {
        let day = CalendarDay(year: 2027, month: 10, day: 31), store = FakeStore(Self.calendar)
        let outcome = try await control(store, now: Self.date(10, 30, 12, year: 2027)).perform(CalendarCommand(.event(EventDraft(title: "Fair", time: .days(first: day, last: day)))))
        #expect(outcome.said == "Added “Fair” to Calendar, tomorrow, all day.")
    }

    @Test func aCalendarIsFoundByItsName() async throws {
        let store = FakeStore(Self.calendar)
        var draft = Self.dentist
        draft.calendar = "work"
        #expect(try await control(store).perform(CalendarCommand(.event(draft))).said == "Added “Dentist” to your work calendar, on Friday at 10:00.")
        #expect(store.state.withLock { $0.addedTo } == ["2"])
        draft.calendar = "Gym"
        #expect(await refusal(store, .event(draft)) == "There's no calendar called “Gym” that you can add to. There is Home and Work – Acme.")
        #expect(store.state.withLock { $0.addedTo.count } == 1)
    }

    @Test func whatIsNotThereAfterwardsIsNotAdded() async {
        let store = FakeStore(Self.calendar) { $0.losesWhatIsAdded = true }
        #expect(await refusal(store, .event(Self.dentist)) == "Couldn't find “Dentist” after adding it. Check Calendar.")
        #expect(await refusal(store, .reminder(ReminderDraft(title: "Milk")), .estonian) == "Ei leidnud pärast lisamist: „Milk“. Vaata üle rakenduses Reminders.")
        let empty = FakeStore(Self.calendar) { $0.hasDefault = false }
        #expect(await refusal(empty, .event(Self.dentist)) == "There's no calendar to add to. Make one in the Calendar app.")
    }

    @Test func reminders() async throws {
        let store = FakeStore(Self.calendar), control = control(store)
        #expect(try await control.perform(CalendarCommand(.reminder(ReminderDraft(title: "Call mum", due: .at(Self.date(12, 23, 9)))))).said == "Added “Call mum” to Reminders, tomorrow at 9:00.")
        #expect(try await control.perform(CalendarCommand(.reminder(ReminderDraft(title: "Osta piima", due: .on(Self.friday))), language: .estonian)).said == "Lisasin meeldetuletuse „Osta piima“, reedel.")
        #expect(await refusal(store, .reminder(ReminderDraft(title: "Late", due: .at(Self.date(12, 22, 9))))) == "That time is over already: “Late”, today at 9:00.")
        let read = try await control.perform(CalendarCommand(.reminders(until: nil)))
        #expect(read.said == "Two open reminders: Call mum tomorrow at 9:00 and Osta piima on Friday.")
        #expect(read.facts?.contains("“Call mum”") == true)
    }

    // MARK: Reading

    /// Each occurrence of an event that comes back is there on its own day.
    @Test func eventsThatComeBackAreRead() async throws {
        let store = FakeStore(Self.calendar) { state in
            state.events = (21...25).map { CalendarEntry(title: "Standup", start: Self.date(12, $0, 9, 30), end: Self.date(12, $0, 10)) }
        }
        let week = DateInterval(start: Self.date(12, 22), end: Self.date(12, 28))
        let outcome = try await control(store).perform(CalendarCommand(.agenda(week, details: false)))
        // Today's is over at two in the afternoon.
        #expect(outcome.said == "Three more things this week: Standup tomorrow at 9:30, Standup on Thursday at 9:30 and Standup on Friday at 9:30.")
        #expect(outcome.facts?.contains("Tue 2026-12-22 09:30-10:00 “Standup”") == true)
        #expect(outcome.facts?.contains("2026-12-21") == false)
        #expect(try await control(store).perform(CalendarCommand(.next)).said == "Next is “Standup”, tomorrow at 9:30.")
        #expect(try await control(store).perform(CalendarCommand(.free(DateInterval(start: Self.date(12, 23, 9, 30), duration: 3600)), language: .estonian)).said
            == "Ei ole: „Standup“ kestab kuni 10:00.")
    }

    // MARK: Permission

    @Test func macOSIsAskedTheFirstTimeOnly() async throws {
        let store = FakeStore(Self.calendar) { $0.access = [.events: .notAsked, .reminders: .notAsked] }
        let control = control(store)
        _ = try await control.perform(CalendarCommand(.event(Self.dentist)))
        _ = try await control.perform(CalendarCommand(.next))
        #expect(store.state.withLock { $0.asked } == 1)
        // Reminders are a question of their own.
        _ = try await control.perform(CalendarCommand(.reminder(ReminderDraft(title: "Milk"))))
        #expect(store.state.withLock { $0.asked } == 2)
    }

    @Test func aRefusalSaysWhereToChangeIt() async {
        let refused = FakeStore(Self.calendar) { $0.access = [.events: .notAsked, .reminders: .denied]; $0.answer = .denied }
        #expect(await refusal(refused, .event(Self.dentist)) == "Superdive isn't allowed to use your calendar. Allow it in System Settings › Privacy & Security › Calendars.")
        #expect(await refusal(refused, .reminders(until: nil)) == "Superdive isn't allowed to use your reminders. Allow it in System Settings › Privacy & Security › Reminders.")
        #expect(await refusal(refused, .next, .estonian)?.hasPrefix("Superdive'il ei ole luba kalendrit kasutada.") == true)
        // Once refused, macOS isn't asked again.
        #expect(refused.state.withLock { $0.asked } == 1)
        #expect(refused.state.withLock { $0.addedTo.isEmpty })
    }

    /// Allowed only to add: it adds, reads nothing (a look would bring up another question), and says "Saved".
    @Test func addingWorksWithAccessOnlyToAdd() async throws {
        let store = FakeStore(Self.calendar) { $0.access[.events] = .addOnly; $0.answer = .addOnly }
        #expect(try await control(store).perform(CalendarCommand(.event(Self.dentist))).said == "Saved “Dentist” to Calendar, on Friday at 10:00.")
        #expect(store.state.withLock { $0.reads } == 0)
        #expect(store.state.withLock { $0.asked } == 0)
        // Reading asks for the rest, and says what to change when that is refused.
        #expect(await refusal(store, .next)?.contains("Choose Full Access") == true)
        #expect(store.state.withLock { $0.asked } == 1)
        var named = Self.dentist
        named.calendar = "Work"
        #expect(await refusal(store, .event(named))?.contains("Choose Full Access") == true)
    }

    @Test func aQuestionNobodyAnswersEndsTheTask() async {
        let store = FakeStore(Self.calendar) { $0.access[.events] = .notAsked; $0.answer = nil }
        #expect(await refusal(store, .next, patience: .milliseconds(30)) == "macOS is asking whether Superdive may use your calendar. Answer it, then try again.")
    }

    @Test func stopEndsTheWaitForAnAnswer() async throws {
        let store = FakeStore(Self.calendar) { $0.access[.events] = .notAsked; $0.answer = nil }
        let control = control(store, patience: .seconds(600))
        let task = Task { try await control.perform(CalendarCommand(.event(Self.dentist))) }
        while store.state.withLock({ $0.asked }) == 0 { try await Task.sleep(for: .milliseconds(2)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(store.state.withLock { $0.addedTo.isEmpty })
    }

    // MARK: The guide

    /// Every sentence the guide's calendar table promises is read here, without the Brain.
    @Test func theGuidesSentencesWork() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let guide = try String(contentsOf: root.appending(path: "docs/user-guide.md"), encoding: .utf8)
        let section = try #require(guide.components(separatedBy: "### Calendar and reminders\n").last?.components(separatedBy: "\n### ").first)
        let rows = section.split(separator: "\n").filter { $0.hasPrefix("| \"") } + guide.split(separator: "\n").filter { $0.contains("(#calendar-and-reminders)") }
        let sentences = rows.flatMap { row in row.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element) }
        #expect(sentences.count >= 18)
        for sentence in sentences {
            guard case .mac(.calendar)? = Grammar.parse(sentence, apps: ["Calendar", "Reminders"]) else { Issue.record("The guide's \"\(sentence)\" isn't read"); continue }
        }
        #expect(SpokenTime.assumedHour(4) == 16 && SpokenTime.assumedHour(6) == 18 && SpokenTime.assumedHour(7) == 7 && SpokenTime.assumedHour(11) == 11)
        for page in ["docs/safety.md", "docs/privacy.md"] {
            #expect(try String(contentsOf: root.appending(path: page), encoding: .utf8).contains("keeps no copy"), "\(page)")
        }
    }

    // MARK: The app bundle

    /// Without these macOS refuses at once and shows nothing, in a signed app with the hardened runtime.
    @Test func theAppSaysWhyItAsks() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources/Superdive")
        func plist(_ name: String) throws -> [String: Any] {
            try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: sources.appending(path: name)), format: nil) as? [String: Any])
        }
        let info = try plist("Info.plist")
        for key in ["NSCalendarsFullAccessUsageDescription", "NSCalendarsWriteOnlyAccessUsageDescription", "NSRemindersFullAccessUsageDescription"] {
            #expect((info[key] as? String)?.contains("Superdive") == true, "\(key)")
        }
        #expect(try plist("Superdive.entitlements")["com.apple.security.personal-information.calendars"] as? Bool == true)
    }
}
