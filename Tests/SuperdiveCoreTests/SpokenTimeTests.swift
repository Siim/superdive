import Foundation
import Testing
@testable import SuperdiveCore

/// Times as people say them, in English and Estonian. Now is Tuesday, 22 December 2026, 14:00 in Tallinn.
@Suite struct SpokenTimeTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Tallinn")!
        return calendar
    }()
    private static func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
    private static let now = date(12, 22, 14)

    private func find(_ text: String) -> SpokenTime.Match? {
        SpokenTime.find(in: text, now: Self.now, calendar: Self.calendar)
    }

    @Test(arguments: [
        ("call mum tomorrow at nine", date(12, 23, 9), "call mum"),
        ("tomorrow at 9:30 open Mail", date(12, 23, 9, 30), "open Mail"),
        ("at 16.30, open the report", date(12, 22, 16, 30), "open the report"),
        ("open Calendar at 4pm", date(12, 22, 16), "open Calendar"),
        ("open Calendar at 4 p.m.", date(12, 22, 16), "open Calendar"),
        ("in 20 minutes check the build", date(12, 22, 14, 20), "check the build"),
        ("check the build in half an hour", date(12, 22, 14, 30), "check the build"),
        ("check the build in an hour", date(12, 22, 15), "check the build"),
        ("on Friday at four send the report", date(12, 25, 16), "send the report"),
        ("tomorrow morning open Calendar", date(12, 23, 9), "open Calendar"),
        ("tomorrow at 8 in the evening open Music", date(12, 23, 20), "open Music"),
        ("at half past four open Mail", date(12, 22, 16, 30), "open Mail"),
        ("at quarter to five open Mail", date(12, 22, 16, 45), "open Mail"),
        ("tonight at eight open Music", date(12, 22, 20), "open Music"),
        ("open Mail at noon tomorrow", date(12, 23, 12), "open Mail"),
        ("helista emale homme kell üheksa", date(12, 23, 9), "helista emale"),
        ("homme kell pool viis ava Mail", date(12, 23, 16, 30), "ava Mail"),
        ("20 minuti pärast vaata üle", date(12, 22, 14, 20), "vaata üle"),
        ("tunni pärast ava Kalender", date(12, 22, 15), "ava Kalender"),
        ("reedel kell 16 saada aruanne", date(12, 25, 16), "saada aruanne"),
        ("ülehomme hommikul ava Kalender", date(12, 24, 9), "ava Kalender"),
        ("täna õhtul kell kaheksa ava Music", date(12, 22, 20), "ava Music"),
    ])
    func onceAtATime(text: String, date: Date, rest: String) {
        let match = find(text)
        #expect(match?.when == .once(date, timed: true))
        #expect(match?.rest == rest)
    }

    @Test(arguments: [
        ("every Friday at four, do my weekly report", Recurrence.weekly(days: [6], hour: 16, minute: 0), "do my weekly report"),
        ("open Calendar every weekday at 9", .weekly(days: Recurrence.weekdays, hour: 9, minute: 0), "open Calendar"),
        ("every day at 17:30 check my mail", .daily(hour: 17, minute: 30), "check my mail"),
        ("every morning open Calendar", .daily(hour: 9, minute: 0), "open Calendar"),
        ("every Monday and Thursday at 10am open Notes", .weekly(days: [2, 5], hour: 10, minute: 0), "open Notes"),
        ("Fridays at 4pm, send the report", .weekly(days: [6], hour: 16, minute: 0), "send the report"),
        ("every 30 minutes check the build", .interval(minutes: 30), "check the build"),
        ("every hour check the build", .interval(minutes: 60), "check the build"),
        ("on the 1st of every month at 9 open Numbers", .monthly(day: 1, hour: 9, minute: 0), "open Numbers"),
        ("igal reedel kell neli tee nädala aruanne", .weekly(days: [6], hour: 16, minute: 0), "tee nädala aruanne"),
        ("igal tööpäeval kell 9 ava Kalender", .weekly(days: Recurrence.weekdays, hour: 9, minute: 0), "ava Kalender"),
        ("iga päev kell 17.30 vaata posti", .daily(hour: 17, minute: 30), "vaata posti"),
        ("iga 30 minuti vaata üle", .interval(minutes: 30), "vaata üle"),
        ("esmaspäeviti kell 10 ava Notes", .weekly(days: [2], hour: 10, minute: 0), "ava Notes"),
    ])
    func again(text: String, recurrence: Recurrence, rest: String) {
        let match = find(text)
        #expect(match?.when == .every(recurrence))
        #expect(match?.rest == rest)
    }

    @Test func aDayWithoutATimeIsTheWholeDay() {
        #expect(find("buy milk tomorrow")?.when == .once(Self.date(12, 23), timed: false))
        #expect(find("osta piima reedel")?.when == .once(Self.date(12, 25), timed: false))
    }

    /// "At four" is a guess, and the user hears which one was made. "4pm" and "16:00" aren't.
    @Test func aBareHourIsMarkedAsAGuess() {
        #expect(find("every Friday at four, do it")?.assumed == true)
        #expect(find("every Friday at 4pm, do it")?.assumed == false)
        #expect(find("every Friday at 16:00, do it")?.assumed == false)
        #expect(find("tomorrow at 8 in the evening open Music")?.assumed == false)
    }

    @Test(arguments: [
        "open tab 4", "move the Friday meeting to Monday's folder", "scroll down", "open Mail", "type at", "every", "at",
        "open the May report", "click 3", "in Mail click Send", "read the evening news aloud to me please", "", "on", "press 5",
        "yesterday at nine", "open the one from last month",
    ])
    func otherWordsHaveNoTime(text: String) {
        #expect(find(text) == nil)
    }

    @Test func aTimeThatIsOverIsNotTomorrowByStealth() {
        #expect(find("today at 9am open Mail") == nil)
        // Without a day, the next one that comes.
        #expect(find("at 9am open Mail")?.when == .once(Self.date(12, 23, 9), timed: true))
    }

    // MARK: Recurrence

    @Test func theNextOneIsAlwaysLater() {
        let friday = Recurrence.weekly(days: [6], hour: 16, minute: 0)
        #expect(friday.next(after: Self.now, calendar: Self.calendar) == Self.date(12, 25, 16))
        #expect(friday.next(after: Self.date(12, 25, 16), calendar: Self.calendar) == Self.date(1, 1, 16, year: 2027))
    }

    @Test func aShortMonthUsesItsLastDay() {
        let end = Recurrence.monthly(day: 31, hour: 9, minute: 0)
        #expect(end.next(after: Self.date(1, 31, 10, year: 2027), calendar: Self.calendar) == Self.date(2, 28, 9, year: 2027))
    }

    /// Clocks go forward on 28 March 2027 at 03:00: half past three doesn't exist that night.
    @Test func anHourTheClockChangeSkipsMovesOn() {
        let night = Recurrence.daily(hour: 3, minute: 30)
        let next = night.next(after: Self.date(3, 27, 12, year: 2027), calendar: Self.calendar)
        #expect(next == Self.date(3, 28, 4, 0, year: 2027))
        #expect(next.flatMap { night.next(after: $0, calendar: Self.calendar) } == Self.date(3, 29, 3, 30, year: 2027))
    }
}
