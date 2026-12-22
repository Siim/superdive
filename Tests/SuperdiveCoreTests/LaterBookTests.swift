import Foundation
import Testing
@testable import SuperdiveCore

private let tallinn = LaterFixture.calendar
private let now = LaterFixture.now
private func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0, year: Int = 2026, in calendar: Calendar = tallinn) -> Date {
    LaterFixture.date(month, day, hour, minute, second, year: year, in: calendar)
}
private func zone(_ name: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: name)!
    return calendar
}
private func book(_ when: LaterWhen, created: Date = now) -> (book: LaterBook, id: Schedule.ID) {
    var book = LaterBook()
    let schedule = Schedule(request: "open Calendar", when: when, createdAt: created)
    book.add(schedule)
    return (book, schedule.id)
}

@Suite struct LaterBookTests {
    private static let daily = LaterWhen.every(.daily(hour: 9, minute: 0))

    @Test func aDueTimeComesUpOnce() {
        var (book, id) = book(Self.daily)
        #expect(book.due(now: date(12, 23, 8, 59), calendar: tallinn).isEmpty)
        let due = book.due(now: date(12, 23, 9), calendar: tallinn)
        #expect(due.map(\.at) == [date(12, 23, 9)])
        book.handled(id, due: due[0].at, calendar: tallinn)
        #expect(book.due(now: date(12, 23, 9), calendar: tallinn).isEmpty)
        #expect(book.nextDue(now: date(12, 23, 9), calendar: tallinn) == date(12, 24, 9))
    }

    @Test func aOneOffIsGoneOnceDealtWith() {
        var (book, id) = book(.clock(WallTime(date(12, 23, 8), calendar: tallinn)))
        #expect(book.due(now: date(12, 23, 8, 10), calendar: tallinn).map(\.at) == [date(12, 23, 8)])
        book.handled(id, due: date(12, 23, 8), calendar: tallinn)
        #expect(book.schedules.isEmpty)
    }

    /// Put off, a one-off comes again at its new time, also when its due time was dealt with already.
    @Test func aOneOffPutOffComesAgain() {
        for isDealtWith in [false, true] {
            var book = LaterBook()
            let schedule = Schedule(request: "open it", context: "The export has finished.", when: .moment(now), estonian: true, createdAt: now)
            book.add(schedule)
            if isDealtWith { book.handled(schedule.id, due: now, calendar: tallinn) }
            book.putOff(schedule, until: now + 600, now: now)
            #expect(book.schedules.count == 1 && book.schedules[0].context == schedule.context && book.schedules[0].estonian)
            #expect(book.due(now: now + 599, calendar: tallinn).isEmpty)
            #expect(book.due(now: now + 600, calendar: tallinn).map(\.at) == [now + 600])
        }
    }

    /// The Mac was off for a week: the last one missed comes up, once, not seven of them.
    @Test func manyMissedComeUpAsOne() {
        var (book, id) = book(Self.daily)
        let monday = date(1, 4, 9, 30, year: 2027)
        #expect(book.due(now: monday, calendar: tallinn).map(\.at) == [date(1, 4, 9, year: 2027)])
        book.handled(id, due: date(1, 4, 9, year: 2027), calendar: tallinn)
        #expect(book.due(now: monday, calendar: tallinn).isEmpty)
    }

    /// Set back an hour after nine o'clock was dealt with: nine comes again on the wall, and nothing runs again.
    @Test func aClockSetBackRunsNothingTwice() {
        var (book, id) = book(Self.daily)
        book.handled(id, due: date(12, 23, 9), calendar: tallinn)
        for minutes in 0..<120 { #expect(book.due(now: date(12, 23, 8) + Double(minutes) * 60, calendar: tallinn).isEmpty) }
        #expect(book.nextDue(now: date(12, 23, 8), calendar: tallinn) == date(12, 24, 9))
    }

    /// Dealt with at nine in Tallinn, then a flight to London, where it is seven: nine o'clock there is the same nine.
    @Test func aTimeZoneChangeRunsNothingTwice() {
        let london = zone("Europe/London")
        var (book, id) = book(Self.daily)
        book.handled(id, due: date(12, 23, 9), calendar: tallinn)
        #expect(book.due(now: date(12, 23, 9, 30, in: london), calendar: london).isEmpty)
        #expect(book.nextDue(now: date(12, 23, 8, in: london), calendar: london) == date(12, 24, 9, in: london))
    }

    @Test func aTimeOfDayFollowsTheMacAndADelayDoesNot() {
        let london = zone("Europe/London")
        let eight = book(.clock(WallTime(date(12, 23, 8), calendar: tallinn))).book
        #expect(eight.nextDue(now: now, calendar: london) == date(12, 23, 8, in: london))
        let delay = book(.moment(now + 1200)).book
        #expect(delay.nextDue(now: now, calendar: london) == now + 1200)
        // What the words mean decides which it is.
        #expect(LaterWhen(.once(now + 1200, timed: true), calendar: tallinn) == .moment(now + 1200))
        #expect(LaterWhen(.once(date(12, 23, 8), timed: true), calendar: tallinn) == .clock(WallTime(date(12, 23, 8), calendar: tallinn)))
    }

    /// Clocks go back on 31 October 2027 at 04:00: half past three comes twice, and counts once.
    @Test func anHourThatComesTwiceRunsOnce() {
        var (book, id) = book(.every(.daily(hour: 3, minute: 30)), created: date(10, 30, 12, year: 2027))
        let first = book.nextDue(now: date(10, 31, 1, year: 2027), calendar: tallinn)!
        book.handled(id, due: first, calendar: tallinn)
        #expect(book.due(now: first + 3600, calendar: tallinn).isEmpty)
        #expect(book.nextDue(now: first + 3600, calendar: tallinn) == date(11, 1, 3, 30, year: 2027))
    }

    /// Dealt with while the clock was years ahead: it doesn't wait those years.
    @Test func aWrongClockIsForgotten() {
        var (book, id) = book(Self.daily)
        book.handled(id, due: date(12, 23, 9, year: 2036), calendar: tallinn)
        #expect(book.nextDue(now: date(12, 23, 8), calendar: tallinn) == date(12, 23, 9))
    }

    @Test func anIntervalKeepsItsBeatAndCatchesUpOnce() {
        var (book, id) = book(.every(.interval(minutes: 30)))
        #expect(book.nextDue(now: now, calendar: tallinn) == now + 1800)
        let late = now + 5 * 3600 + 60
        #expect(book.due(now: late, calendar: tallinn).map(\.at) == [now + 5 * 3600])
        book.handled(id, due: now + 5 * 3600, calendar: tallinn)
        #expect(book.nextDue(now: late, calendar: tallinn) == now + 5.5 * 3600)
        // The clock went back a day: it counts from there.
        #expect(book.nextDue(now: now - 86400 + 5 * 3600, calendar: tallinn) == now - 86400 + 5.5 * 3600)
    }

    /// Counting from a later and later now, an interval would never come due until the old time has passed again.
    @Test func aClockSetBackHoldsNoIntervalUp() {
        var (book, id) = book(.every(.interval(minutes: 30)))
        book.handled(id, due: now + 5 * 3600, calendar: tallinn)
        let back = now + 3 * 3600
        let first = book.countFromNow(ifAheadOf: back, calendar: tallinn)
        #expect(first && book.nextDue(now: back, calendar: tallinn) == back + 1800)
        let second = book.countFromNow(ifAheadOf: back + 600, calendar: tallinn)
        #expect(!second, "once")
        #expect(book.due(now: back + 1799, calendar: tallinn).isEmpty)
        #expect(book.due(now: back + 1800, calendar: tallinn).map(\.at) == [back + 1800])
    }

    /// Asked with a clock that was hours fast: neither the first run nor what is left of "in 20 minutes" waits those hours.
    @Test func whatWasAskedWithAFastClockCountsFromTheRightOne() {
        let back = now - 5 * 3600
        for (when, due) in [(LaterWhen.every(.interval(minutes: 30)), back + 1800), (.moment(now + 1200), back + 1200), (.moment(now), back)] {
            var book = book(when).book
            let changed = book.countFromNow(ifAheadOf: back, calendar: tallinn)
            #expect(changed && book.nextDue(now: back, calendar: tallinn) == due)
            #expect(book.due(now: due, calendar: tallinn).map(\.at) == [due])
        }
        // A time of day is what the clock says, whichever way it was set.
        for when in [Self.daily, .clock(WallTime(date(12, 23, 8), calendar: tallinn))] {
            var book = book(when).book
            let before = book
            let changed = book.countFromNow(ifAheadOf: back, calendar: tallinn)
            #expect(!changed && book == before)
        }
    }

    @Test func whatDidNotStartIsDueAgain() {
        for when in [Self.daily, .clock(WallTime(date(12, 23, 9), calendar: tallinn))] {
            var (book, id) = book(when)
            let schedule = book.schedules[0]
            book.handled(id, due: date(12, 23, 9), calendar: tallinn)
            #expect(book.due(now: date(12, 23, 9), calendar: tallinn).isEmpty)
            book.putBack(schedule)
            #expect(book.due(now: date(12, 23, 9), calendar: tallinn).map(\.at) == [date(12, 23, 9)])
        }
        var (book, id) = book(Self.daily)
        let schedule = book.schedules[0]
        book.handled(id, due: date(12, 23, 9), calendar: tallinn)
        book.setOn(false, id, now: date(12, 23, 9), calendar: tallinn)
        book.putBack(schedule)
        #expect(!book.schedules[0].isOn, "turned off meanwhile")
        book.remove(id)
        book.putBack(schedule)
        #expect(book.schedules.isEmpty, "deleted meanwhile")
    }

    // MARK: What is kept about how it went

    @Test func deletingAScheduleDeletesHowItWent() {
        var (book, id) = book(Self.daily)
        let other = UUID()
        book.record(LaterRecord(about: id, title: "Open Calendar", text: "Done.", at: now))
        book.record(LaterRecord(about: other, title: "Report", text: "Done.", at: now))
        book.remove(id)
        #expect(book.records.map(\.about) == [other])
        book.clearRecords()
        #expect(book.records.isEmpty)
    }

    /// Deleted while it runs: nothing about it is written when it ends.
    @Test func deletedWhileItRunsNothingIsKept() {
        var (book, id) = book(Self.daily)
        book.started = LaterBook.Started(about: id, title: "Open Calendar", at: now, estonian: false)
        var deleted = book
        book.ended("Done.", at: now)
        #expect(book.started == nil && book.records == [LaterRecord(about: id, title: "Open Calendar", text: "Done.", at: now)])
        deleted.remove(id)
        deleted.ended("Done.", at: now)
        #expect(deleted.started == nil && deleted.records.isEmpty)
    }

    /// Results from before they were told apart held whole replies. They aren't read, and so are gone with the next save.
    @Test func resultsThatHeldRepliesAreDropped() throws {
        let old = Data(#"{"schedules":[],"watches":[],"records":[{"title":"Calendar","text":"One thing today: Oncology at 9:00.","at":0}]}"#.utf8)
        #expect(try JSONDecoder().decode(LaterBook.self, from: old).records.isEmpty)
    }

    @Test func turnedOnAgainItGoesOnWithTheNextTime() {
        var (book, id) = book(Self.daily)
        book.setOn(false, id, now: now, calendar: tallinn)
        #expect(book.nextDue(now: date(12, 25, 9), calendar: tallinn) == nil)
        book.setOn(true, id, now: date(12, 25, 9, 30), calendar: tallinn)
        #expect(book.nextDue(now: date(12, 25, 9, 30), calendar: tallinn) == date(12, 26, 9))
    }

    // MARK: File

    private func temporary() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)/later.json")
    }

    @Test func theFileSurvivesARestartAndIsOnlyTheUsers() async throws {
        let url = temporary()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var (book, id) = book(Self.daily)
        book.handled(id, due: date(12, 23, 9), calendar: tallinn)
        book.add(Watch(condition: "the export finishes", place: .window(app: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 9, windowID: 4), startedAt: now, until: now + 7200))
        book.record(LaterRecord(about: id, title: "Report", text: "Done.", at: now))
        #expect(await LaterStore(fileURL: url).save(book, revision: 1))
        let read = await LaterStore(fileURL: url).load()
        #expect(read.book == book && !read.lost)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        // Written while nine o'clock was dealt with: after the restart it doesn't come up again.
        #expect(read.book.due(now: date(12, 23, 9, 5), calendar: tallinn).isEmpty)
    }

    @Test func anOlderCopyNeverReplacesANewerOne() async {
        let url = temporary()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = LaterStore(fileURL: url)
        let newer = book(Self.daily).book
        await store.save(newer, revision: 2)
        await store.save(LaterBook(), revision: 1)
        #expect(await store.load().book == newer)
    }

    @Test func aFileThatCantBeReadIsKeptAsideAndSaidSo() async throws {
        let url = temporary()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let read = await LaterStore(fileURL: url).load()
        #expect(read.lost && read.book.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appending(path: "later-unreadable.json").path))
        // Forgotten with everything else.
        #expect(await LaterStore(fileURL: url).keepsUnreadable())
        #expect(await LaterStore(fileURL: url).forgetUnreadable())
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appending(path: "later-unreadable.json").path))
    }

    /// An entry of a kind this build doesn't know doesn't take the others with it.
    @Test func oneUnknownEntryLeavesTheOthers() throws {
        let encoder = JSONEncoder()
        var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(book(Self.daily).book)) as? [String: Any])
        let schedules = try #require(object["schedules"] as? [Any])
        object["schedules"] = [["id": "?", "when": ["moonrise": [:]]]] + schedules
        let read = try JSONDecoder().decode(LaterBook.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(read.schedules.map(\.request) == ["open Calendar"])
    }

    @Test func aFourthWatchHasNoRoom() {
        var book = LaterBook()
        func watch() -> Watch { Watch(condition: "it is done", place: .downloads, startedAt: now, until: now + 60) }
        #expect((0..<3).allSatisfy { _ in book.add(watch()) })
        let fourth = book.add(watch())
        #expect(!fourth && book.watches.count == 3)
    }
}

@Suite struct LaterQueueTests {
    private let a = LaterQueue.Item(id: UUID(), due: now)
    private let b = LaterQueue.Item(id: UUID(), due: now)

    /// Ticks once a second from `start`, until something other than nothing comes; how many seconds it took.
    private func run(_ queue: inout LaterQueue, from start: Date, due: [LaterQueue.Item], hold: LaterHold? = nil, for seconds: Int = 30) -> (LaterQueue.Step, Int) {
        for second in 0...seconds {
            let step = queue.tick(now: start + Double(second), due: due, hold: hold)
            if step != .nothing { return (step, second) }
        }
        return (.nothing, seconds)
    }

    @Test func itStartsAfterTenSeconds() {
        var queue = LaterQueue()
        #expect(queue.tick(now: now, due: [a], hold: nil) == .nothing)
        #expect(queue.showing?.left == 10)
        #expect(run(&queue, from: now + 1, due: [a]) == (.start(a), 9))
        #expect(queue.showing == nil)
    }

    @Test(arguments: [LaterHold.typing, .talking, .task])
    func itWaitsWhileTheUserIsBusy(hold: LaterHold) {
        var queue = LaterQueue()
        for second in 0..<8 { _ = queue.tick(now: now + Double(second), due: [a], hold: nil) }
        #expect(queue.showing?.left == 3)
        #expect(run(&queue, from: now + 8, due: [a], hold: hold, for: 60).0 == .nothing)
        #expect(queue.showing?.hold == hold)
        // Then never less than five seconds to see it.
        #expect(queue.tick(now: now + 70, due: [a], hold: nil) == .nothing)
        #expect(queue.showing?.left == 5)
        #expect(run(&queue, from: now + 71, due: [a]) == (.start(a), 4))
    }

    @Test func aLockedMacShowsNothingAndStartsOnceItIsOpen() {
        var queue = LaterQueue()
        #expect(queue.tick(now: now, due: [a], hold: .locked) == .nothing)
        #expect(queue.showing == nil)
        let back = now + 40 * 60
        #expect(queue.tick(now: back, due: [a], hold: nil) == .nothing)
        #expect(queue.showing?.left == 10)
        #expect(run(&queue, from: back + 1, due: [a]).0 == .start(a))
    }

    @Test func afterAnHourItIsSkippedAndSaysWhatWasInTheWay() {
        var queue = LaterQueue()
        _ = queue.tick(now: now, due: [a], hold: .locked)
        #expect(queue.tick(now: now + 3599, due: [a], hold: .locked) == .nothing)
        #expect(queue.tick(now: now + 3601, due: [a], hold: .locked) == .skip(a, hold: .locked))
        var asleep = LaterQueue()
        #expect(asleep.tick(now: now + 3601, due: [a], hold: nil) == .skip(a, hold: nil))
    }

    /// Woken with the countdown on the HUD: the time asleep wasn't shown to anyone.
    @Test func sleepDoesNotRunDownTheCountdown() {
        var queue = LaterQueue()
        _ = queue.tick(now: now, due: [a], hold: nil)
        #expect(queue.tick(now: now + 1200, due: [a], hold: nil) == .nothing)
        #expect(queue.showing?.left == 9)
    }

    @Test func severalGoOneAfterAnother() {
        var queue = LaterQueue()
        #expect(run(&queue, from: now, due: [a, b]).0 == .start(a))
        // The first one runs: the second waits for it, then counts down on its own.
        #expect(run(&queue, from: now + 11, due: [b], hold: .task, for: 100).0 == .nothing)
        #expect(queue.showing?.item == b)
        #expect(run(&queue, from: now + 120, due: [b]).0 == .start(b))
    }
}

/// Whatever Superdive says about when is said in words it reads itself: the user copies them, or says them back.
@Suite struct LaterCopyIsReadTests {
    private static let recurrences: [Recurrence] = [5, 30, 45, 60, 90, 120, 180, 1440].map { .interval(minutes: $0) } + [
        .daily(hour: 9, minute: 0), .daily(hour: 0, minute: 0), .daily(hour: 12, minute: 0), .daily(hour: 16, minute: 5), .weekly(days: [6], hour: 16, minute: 0),
        .weekly(days: [2, 5], hour: 10, minute: 30), .weekly(days: [2, 4, 6], hour: 8, minute: 0), .weekly(days: Recurrence.weekdays, hour: 9, minute: 0),
        .weekly(days: Recurrence.weekend, hour: 11, minute: 0), .weekly(days: [1], hour: 0, minute: 0),
    ] + (1...31).map { .monthly(day: $0, hour: 9, minute: 0) }
    private static let dates = [date(12, 22, 16), date(12, 22, 23, 55), date(12, 23, 0), date(12, 23, 9), date(12, 25, 16), date(12, 27, 0, 5), date(1, 5, 9, year: 2027), date(2, 28, 12, year: 2027),
                                date(5, 1, 7, 30, year: 2027), date(8, 31, 0, year: 2027)]

    @Test(arguments: [(false, false), (false, true), (true, false)])
    func everyTimeItSays(estonian: Bool, twelve: Bool) {
        let copy = LaterCopy(estonian: estonian, calendar: tallinn, twelveHours: twelve)
        for recurrence in Self.recurrences {
            let said = copy.when(.every(recurrence), now: now)
            #expect(SpokenTime.whole(said, now: now, calendar: tallinn) == .every(recurrence), "\(said)")
            #expect(SpokenTime.whole(LaterCopy.capitalized(said), now: now, calendar: tallinn) == .every(recurrence), "\(said)")
        }
        for date in Self.dates {
            let said = copy.when(.clock(WallTime(date, calendar: tallinn)), now: now)
            #expect(SpokenTime.whole(said, now: now, calendar: tallinn) == .once(date, timed: true), "\(said)")
            #expect(copy.date(date, now: now) == said)
            let putOff = copy.putOff(until: date, now: now)
            let when = putOff.dropLast().replacingOccurrences(of: estonian ? "Lükatud edasi: " : "Put off until ", with: "")
            #expect(SpokenTime.whole((estonian ? "" : "at ") + when, now: now, calendar: tallinn) == .once(date, timed: true)
                    || SpokenTime.whole(when, now: now, calendar: tallinn) == .once(date, timed: true), "\(putOff)")
        }
    }

    /// The line in the list, said again with what to do: the same schedule.
    @Test func aLineOfTheListMakesTheSameSchedule() {
        for (estonian, request) in [(false, "open Calendar"), (true, "ava Kalender")] {
            let copy = LaterCopy(estonian: estonian, calendar: tallinn, twelveHours: false)
            for recurrence in Self.recurrences {
                let schedule = Schedule(request: request, when: .every(recurrence), estonian: estonian, createdAt: now)
                let line = copy.when(schedule.when, now: now) + ": " + request + "."
                #expect(LaterGrammar.parse(line, now: now, calendar: tallinn) == .schedule(request: request, when: .every(recurrence), estonian: estonian), "\(line)")
            }
            for date in Self.dates {
                let line = copy.added(Schedule(request: request, when: .clock(WallTime(date, calendar: tallinn)), estonian: estonian, createdAt: now), now: now)
                #expect(LaterGrammar.parse(line, now: now, calendar: tallinn) == .schedule(request: request, when: .once(date, timed: true), estonian: estonian), "\(line)")
            }
        }
        for copy in [LaterCopy(estonian: false, calendar: tallinn, twelveHours: false).tooOften, LaterCopy(estonian: true, calendar: tallinn, twelveHours: false).tooOften] {
            #expect(copy.contains("every 5 minutes") || copy.contains("iga 5 minuti järel"))
        }
    }
}

@Suite struct LaterCopyTests {
    private func copy(estonian: Bool = false, twelve: Bool = false) -> LaterCopy { LaterCopy(estonian: estonian, calendar: tallinn, twelveHours: twelve) }

    @Test func titlesAreShort() {
        #expect(LaterCopy.title("do my weekly report") == "Weekly report")
        #expect(LaterCopy.title("tee nädala aruanne") == "Nädala aruanne")
        #expect(LaterCopy.title("open Calendar") == "Open Calendar")
        #expect(LaterCopy.title("open Mail and answer every message that came in since yesterday evening").count <= LaterCopy.titleLength + 1)
    }

    @Test func aScheduleIsSaidBackWithItsNextTime() {
        let report = Schedule(request: "do my weekly report", when: .every(.weekly(days: [6], hour: 16, minute: 0)), createdAt: now)
        #expect(copy().added(report, now: now) == "Every Friday at 16:00: do my weekly report. Next: Friday, 25 December at 16:00.")
        #expect(copy(twelve: true).added(report, now: now) == "Every Friday at 4:00 PM: do my weekly report. Next: Friday, 25 December at 4:00 PM.")
        #expect(copy(estonian: true).added(report, now: now) == "Igal reedel kell 16:00: do my weekly report. Järgmine: reedel, 25. detsembril kell 16:00.")
        let mail = Schedule(request: "open Mail", when: .clock(WallTime(date(12, 23, 8), calendar: tallinn)), createdAt: now)
        #expect(copy().added(mail, now: now) == "Tomorrow at 08:00: open Mail.")
    }

    @Test func daysReadInOrder() {
        #expect(copy().when(.every(.weekly(days: [1, 2, 5], hour: 9, minute: 0)), now: now) == "every Monday, Thursday and Sunday at 09:00")
        #expect(copy(estonian: true).when(.every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 0)), now: now) == "igal tööpäeval kell 09:00")
        #expect(copy().when(.every(.interval(minutes: 120)), now: now) == "every 2 hours")
    }

    /// "It" is what was waited for, in the user's own words.
    @Test func aFollowUpSaysWhatItIsAbout() {
        func submitted(_ condition: String, _ followUp: String, estonian: Bool = false) -> String {
            let watch = Watch(condition: condition, followUp: followUp, place: .window(app: "Final Cut Pro", bundleID: nil, pid: 1, windowID: 1),
                              estonian: estonian, startedAt: now, until: now)
            let copy = copy(estonian: estonian)
            return copy.submitted(Schedule(request: followUp, context: copy.context(for: watch), when: .moment(now), createdAt: now))
        }
        #expect(submitted("the export finishes", "open the log") == "open the log")
        #expect(submitted("the export finishes", "send it to Anna") == "The export has finished (Final Cut Pro). Now send it to Anna")
        #expect(submitted("eksport on valmis", "saada see Annale", estonian: true) == "Eksport on valmis (Final Cut Pro). Nüüd saada see Annale")
    }

    /// A reminder is said as one, so nobody waits for Superdive to do it. A watch saved before there were any still reads.
    @Test func aReminderIsSaidWhenItHappens() throws {
        let place = Watch.Place.window(app: "Xcode", bundleID: nil, pid: 1, windowID: 1)
        let watch = Watch(condition: "the build is done", reminder: "email my boss", place: place, startedAt: now, until: now + 7200)
        #expect(copy().watchStarted(watch, hours: 2) == "Watching Xcode until the build is done, for 2 hours at most. Reminder: email your boss.")
        #expect(copy().watchEnded(watch, .happened(already: false), now: now) == "The build is done. Reminder: email your boss.")
        #expect(copy(estonian: true).watchEnded(Watch(condition: "ehitus on valmis", reminder: "Annale kirjutada", place: place, estonian: true, startedAt: now, until: now),
                                                .happened(already: false), now: now) == "Ehitus on valmis. Meeldetuletus: Annale kirjutada.")
        #expect(try JSONDecoder().decode(Watch.self, from: JSONEncoder().encode(watch)) == watch)
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(watch)) as? [String: Any])
        saved["reminder"] = nil
        #expect(try JSONDecoder().decode(Watch.self, from: JSONSerialization.data(withJSONObject: saved)).reminder == nil)
    }

    @Test(arguments: [("the export finishes", "The export has finished."), ("Anna replies", "Anna has replied."), ("Anna writes back", "Anna has written back."), ("the server comes back up", "The server has come back up."), ("the server starts back up", "The server has started back up."), ("Anna calls back", "Anna has called back."), ("the build is done", "The build is done."),
                      ("my order is ready", "Your order is ready."), ("all tests pass", "All tests have passed."), ("I get a reply from Anna", "You got a reply from Anna."),
                      ("eksport on valmis", "Eksport on valmis."), ("Anna vastab", "Anna vastas.")])
    func whatHappenedIsSaidAsAFact(condition: String, fact: String) { #expect(copy().fact(condition) == fact) }

    /// The user who is away gets the answer. What is kept says only that it was done, or why it wasn't.
    @Test func anAnswerIsToldButNotKept() {
        let answer = Outcome.done("Three things today: Oncology at 9:00.")
        #expect(copy().ended(answer) == "Three things today: Oncology at 9:00.")
        #expect(copy().kept(answer) == "Done." && copy(estonian: true).kept(answer) == "Tehtud.")
        #expect(copy().kept(.failed("Couldn't find Numbers.")) == "Couldn't find Numbers.")
        #expect(copy().kept(.stopped("")) == "Stopped." && copy().kept(nil) == "Ended.")
        #expect(!copy().kept(.failed("The card 4111 1111 1111 1111 was refused.")).contains("4111 1111 1111 1111"))
        #expect(copy().kept(.failed(String(repeating: "x", count: 900))).count == 241)
    }

    @Test func aDownloadsNameIsOnlyInWhatIsShown() {
        for (estonian, condition) in [(false, "the download finishes"), (true, "allalaadimine lõpeb")] {
            let watch = Watch(condition: condition, place: .downloads, estonian: estonian, startedAt: now, until: now + 7200)
            for already in [false, true] {
                let copy = copy(estonian: estonian), end = WatchEnd.happened(already: already)
                #expect(copy.watchEnded(watch, end, file: "Offer Jane Doe.pdf", now: now).contains("Offer Jane Doe.pdf"))
                #expect(copy.watchEnded(watch, end, now: now).hasSuffix(estonian ? "Allalaadimine lõppes." : "The download has finished."))
            }
        }
    }

    /// Nobody looked at the end, so it isn't said that nothing happened.
    @Test func whatWasNotSeenIsNotDenied() {
        let watch = Watch(condition: "the export finishes", place: .window(app: "Final Cut Pro", bundleID: nil, pid: 1, windowID: 1), startedAt: now, until: now + 7200)
        #expect(copy().watchEnded(watch, .expired, now: now) == "Stopped watching Final Cut Pro after 2 hours. It hasn't happened: the export finishes.")
        #expect(copy().watchEnded(watch, .unseen, now: now)
            == "Stopped watching Final Cut Pro after 2 hours. Superdive couldn't look at the end, so it may have happened: the export finishes.")
        #expect(!copy(estonian: true).watchEnded(watch, .unseen, now: now).contains("Seda ei juhtunud"))
        #expect(copy().watchEnded(watch, .appSensitive, now: now) == "Stopped watching Final Cut Pro: it is on the list of sensitive apps now.")
    }

    @Test func aCardWithoutAStepIsToldWithoutOne() {
        #expect(copy().needsOK("Click Send") == "Waits for your OK: Click Send")
        #expect(copy().needsOK(nil) == "Waits for your OK." && copy(estonian: true).needsOK(nil) == "Ootab sinu luba.")
    }
}

/// A schedule's risky step never goes ahead on a countdown nobody may be watching, whatever Settings say.
@Suite struct LaterReviewTests {
    @Test(arguments: [ApprovalMode.countdown(seconds: 5), .automatic, .explicit], [RequestOrigin.later, .laterOverheard, .agent])
    func riskyStepsWaitForTheUser(approval: ApprovalMode, origin: RequestOrigin) async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [Step(kind: .key, keys: "cmd+return", risky: true)])]) { $0.approval = approval }
        _ = await rig.pilot.run("send the report", origin: origin)
        #expect(rig.guardian.modes.get() == [.explicit])
    }

    @Test func theUsersOwnTaskStillCountsDown() async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [Step(kind: .key, keys: "cmd+return", risky: true)])]) { $0.approval = .countdown(seconds: 5) }
        _ = await rig.pilot.run("send the report", origin: .typed)
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
    }

    /// A correction heard by the open mic doesn't take the asking away.
    @Test func aCorrectedScheduleStillAsks() {
        #expect(RequestOrigin.later.combined(with: .typed) == .later)
        #expect(RequestOrigin.later.combined(with: .openMic).alwaysAsks && !RequestOrigin.later.combined(with: .openMic).isTrusted)
        #expect(RequestOrigin.typed.combined(with: .later).alwaysAsks)
    }

    /// It is never taken for a coding agent's, which would get none of the user's apps and nothing of what came before.
    @Test func anOverheardScheduleStaysTheUsers() {
        let all: [RequestOrigin] = [.typed, .pushToTalk, .openMic, .cli, .agent, .later, .laterOverheard]
        for other in all where other != .agent {
            for (a, b) in [(RequestOrigin.later, other), (other, .later), (.laterOverheard, other), (other, .laterOverheard)] {
                let both = a.combined(with: b)
                #expect(both.isLater && both.alwaysAsks, "\(a) with \(b)")
                #expect(both.isTrusted == (a.isTrusted && b.isTrusted), "\(a) with \(b)")
            }
        }
        for other in all { #expect(other.combined(with: .agent) == .agent && RequestOrigin.agent.combined(with: other) == .agent) }
        #expect(RequestOrigin.openMic.combined(with: .typed) == .openMic && RequestOrigin.typed.combined(with: .pushToTalk) == .typed)
    }

    private final class Sound: MacControl {
        let commands = Locked<[MacCommand]>([])
        func perform(_ command: MacCommand) async throws -> MacOutcome {
            commands.mutate { $0.append(command) }
            return MacOutcome(said: "Done.")
        }
    }

    /// "And email it to Anna" right after the scheduled report, by the open mic: the Brain hears of the report, and may use
    /// what is the user's.
    @Test func aFollowUpKnowsWhatItFollows() async throws {
        let rig = PilotRig(plans: [Plan(reply: "Exported the report.", steps: []), Plan(steps: [Step(kind: .mac, text: "volume 30")])]), mac = Sound()
        let pilot = Pilot(ports: PilotPorts(eyes: rig.eyes, accessibility: rig.ax, reflexes: rig.reflexes, brain: rig.brain, hands: rig.hands,
                                            guardian: rig.guardian, apps: FakeApps(), mac: mac))
        _ = await pilot.run("open Numbers and export the weekly report", task: 1, origin: .later)
        let outcome = await pilot.run("and email it to Anna, quietly", task: 2, origin: RequestOrigin.later.combined(with: .openMic), isContinuation: true)
        guard case .done = outcome else { return #expect(Bool(false), "\(outcome)") }
        let request = try #require(rig.brain.requests.get().last)
        #expect(request.recent.map(\.request) == ["open Numbers and export the weekly report"])
        #expect(mac.commands.get().count == 1, "the sound is the user's, and so is the task")
    }

    /// A schedule's words that reach the user's own task (they never should) take "Never ask" away from it.
    @Test(arguments: [(RequestOrigin.later, [ConfirmMode.explicit]), (.typed, [])])
    func neverAskIsForTheUsersOwnWords(added: RequestOrigin, asked: [ConfirmMode]) async {
        let ran = Gate(), goOn = Gate()
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [Step(kind: .openApp, app: "Notes"), Step(kind: .key, keys: "cmd+n")]),
                                                              Plan(steps: [Step(kind: .key, keys: "cmd+return", risky: true)])]) { $0.approval = .automatic }
        rig.eyes.onSettle.set {
            guard !ran.isOpen else { return }
            ran.open()
            await goOn.wait()
        }
        let task = Task { await rig.run("open Notes and start a new one", origin: .typed) }
        await ran.wait()
        #expect(await rig.pilot.steer("send the report", origin: added))
        goOn.open()
        _ = await task.value
        #expect(rig.guardian.modes.get() == asked)
    }
}
