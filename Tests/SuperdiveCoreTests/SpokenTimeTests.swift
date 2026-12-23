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
        ("on weekdays at 9 open Calendar", .weekly(days: Recurrence.weekdays, hour: 9, minute: 0), "open Calendar"),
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

    @Test(arguments: [
        ("take my pills at ten at night", date(12, 22, 22), "take my pills"),
        ("this evening at eight open Music", date(12, 22, 20), "open Music"),
        ("this evening open Music", date(12, 22, 19), "open Music"),
        ("call mum in two days at nine", date(12, 24, 9), "call mum"),
        ("two weeks from now at 10 call the dentist", date(1, 5, 10, year: 2027), "call the dentist"),
        ("the day after tomorrow at nine open Mail", date(12, 24, 9), "open Mail"),
        ("open Mail in an hour and a half", date(12, 22, 15, 30), "open Mail"),
        ("open Mail at a quarter to five", date(12, 22, 16, 45), "open Mail"),
        ("open Mail at twenty to five", date(12, 22, 16, 40), "open Mail"),
        ("at four thirty five open Mail", date(12, 22, 16, 35), "open Mail"),
        ("call mum on Friday next week at nine", date(1, 1, 9, year: 2027), "call mum"),
        ("next week on Friday at nine call mum", date(1, 1, 9, year: 2027), "call mum"),
        ("sel õhtul kell kaheksa ava Music", date(12, 22, 20), "ava Music"),
        ("helista emale kolme päeva pärast kell üheksa", date(12, 25, 9), "helista emale"),
        ("nädala pärast kell kümme helista emale", date(12, 29, 10), "helista emale"),
        ("pooleteise tunni pärast ava Mail", date(12, 22, 15, 30), "ava Mail"),
        ("kahekümne viie minuti pärast ava Mail", date(12, 22, 14, 25), "ava Mail"),
        ("kell kakskümmend kaks sulge Safari", date(12, 22, 22), "sulge Safari"),
        ("kell neli kolmkümmend viis ava Mail", date(12, 22, 16, 35), "ava Mail"),
        ("kell kümne minuti pärast viis ava Mail", date(12, 22, 16, 50), "ava Mail"),
        ("järgmise nädala reedel kell üheksa helista emale", date(1, 1, 9, year: 2027), "helista emale"),
        ("ülejärgmisel reedel kell üheksa helista emale", date(1, 8, 9, year: 2027), "helista emale"),
    ])
    func longerTimes(text: String, date: Date, rest: String) {
        let match = find(text)
        #expect(match?.when == .once(date, timed: true), "\(text)")
        #expect(match?.rest == rest)
    }

    @Test(arguments: [
        ("call the doctor in 3 days", date(12, 25)), ("renew my passport in two weeks", date(1, 5, year: 2027)), ("cancel the trial in a month", date(1, 22, year: 2027)),
        ("renew the domain in a year", date(12, 22, year: 2027)), ("helista arstile kolme päeva pärast", date(12, 25)), ("uuenda passi kahe nädala pärast", date(1, 5, year: 2027)),
        ("tühista proov kuu aja pärast", date(1, 22, year: 2027)), ("uuenda domeeni aasta pärast", date(12, 22, year: 2027)),
    ])
    func daysAndLongerLeaveTheHourOpen(text: String, day: Date) {
        #expect(find(text)?.when == .once(day, timed: false), "\(text)")
    }

    /// A day of the year by its month, with its weekday when that is right. The next one that comes.
    @Test(arguments: [
        ("open Mail on 5 January at nine", date(1, 5, 9, year: 2027)), ("open Mail on January 5th at nine", date(1, 5, 9, year: 2027)), ("open Mail on the 5th of January at nine", date(1, 5, 9, year: 2027)),
        ("open Mail Friday, 25 December at 16:00", date(12, 25, 16)), ("on Friday 25 December at four open Mail", date(12, 25, 16)), ("open Mail on 22 December at 16:00", date(12, 22, 16)),
        ("open Mail at nine on 5 January", date(1, 5, 9, year: 2027)), ("on 5 January 2028 at nine open Mail", date(1, 5, 9, year: 2028)), ("open Mail on 1 March in the evening at eight", date(3, 1, 20, year: 2027)),
        ("ava Mail 5. jaanuaril kell üheksa", date(1, 5, 9, year: 2027)), ("reedel, 25. detsembril kell 16:00 ava Mail", date(12, 25, 16)), ("5. mail kell 9 ava Mail", date(5, 5, 9, year: 2027)),
        ("kell 9 5. jaanuaril ava Mail", date(1, 5, 9, year: 2027)), ("ava Mail 24. veebruari hommikul", date(2, 24, 9, year: 2027)), ("open Mail tomorrow at 12:00 AM", date(12, 23)),
    ])
    func aDayByItsMonth(text: String, date: Date) {
        #expect(find(text)?.when == .once(date, timed: true), "\(text)")
        #expect(["open Mail", "ava Mail"].contains(find(text)?.rest), "\(text)")
    }

    /// One that was just over, one that doesn't exist, and a weekday that is another.
    @Test(arguments: [
        "open Mail on 20 December at nine", "open Mail on 31 February at nine", "open Mail on Monday, 25 December at nine", "open the 5 May report", "open Mail on 5 January to 10 January",
        "ava Mail 20. detsembril kell üheksa", "ava Mail esmaspäeval, 25. detsembril kell üheksa", "every 5 January at nine open Mail", "open Mail last January", "open Mail in January",
    ])
    func whatIsNoDayAhead(text: String) { #expect(find(text) == nil, "\(text): \(String(describing: find(text)))") }

    /// How often, in the words people use for it.
    @Test(arguments: [
        ("iga 30 minuti järel", 30), ("iga kahe tunni tagant", 120), ("iga poole tunni tagant", 30), ("iga tunni järel", 60), ("iga tunni aja tagant", 60), ("iga pooleteise tunni järel", 90),
        ("iga veerand tunni tagant", 15), ("iga kahe ja poole tunni järel", 150), ("iga kahekümne viie minuti järel", 25), ("iga pooltund", 30), ("iga pool tundi", 30), ("iga kaks tundi", 120), ("iga tund", 60),
        ("every half hour", 30), ("every half an hour", 30), ("every hour and a half", 90), ("every two and a half hours", 150), ("every twenty five minutes", 25), ("every quarter of an hour", 15), ("every 2 hours", 120),
    ])
    func howOften(text: String, minutes: Int) {
        #expect(find(text + " ava Mail")?.when == .every(.interval(minutes: minutes)), "\(text)")
        #expect(find("open Mail " + text)?.rest == "open Mail", "\(text)")
    }

    @Test(arguments: ["iga kahe päeva tagant ava Mail", "iga paari tunni tagant ava Mail", "every couple of hours open Mail", "every other hour open Mail", "every few minutes open Mail", "iga teise tunni järel ava Mail"])
    func howOftenItIsNotSure(text: String) { #expect(find(text) == nil, "\(text)") }

    /// Now is Friday, 25 December 2026, 10:00.
    @Test func nextFridayOnAFridayIsAWeekLater() {
        let friday = Self.date(12, 25, 10)
        func when(_ text: String) -> SpokenTime.When? { SpokenTime.find(in: text, now: friday, calendar: Self.calendar)?.when }
        let later = Self.date(1, 1, year: 2027), laterAtEleven = Self.date(1, 1, 11, year: 2027)
        #expect(when("dentist next Friday at 11") == .once(laterAtEleven, timed: true))
        #expect(when("next Friday") == .once(later, timed: false))
        #expect(when("hambaarst järgmisel reedel kell 11") == .once(laterAtEleven, timed: true))
        #expect(when("järgmisel reedel") == .once(later, timed: false))
        #expect(when("dentist on Friday next week at 11") == .once(laterAtEleven, timed: true))
        for today in ["dentist on Friday at 11", "dentist this Friday at 11", "hambaarst reedel kell 11", "hambaarst sel reedel kell 11"] {
            #expect(when(today) == .once(Self.date(12, 25, 11), timed: true), "\(today)")
        }
        #expect(when("next Monday at nine") == .once(Self.date(12, 28, 9), timed: true))
        #expect(when("järgmisel esmaspäeval kell üheksa") == .once(Self.date(12, 28, 9), timed: true))
    }

    /// Now is Friday, 25 December 2026, 10:00: which days "next" and "järgmisel" are.
    @Test(arguments: [
        ("next Friday morning", date(1, 1, 9, year: 2027)), ("next Friday at noon", date(1, 1, 12, year: 2027)), ("at nine next Friday", date(1, 1, 9, year: 2027)),
        ("on next Friday at nine", date(1, 1, 9, year: 2027)), ("next Friday afternoon at three", date(1, 1, 15, year: 2027)), ("next Friday night at twelve", date(1, 2, year: 2027)),
        ("next Tuesday at nine", date(12, 29, 9)), ("next Thursday at half past four", date(12, 31, 16, 30)), ("on Friday next week at 16:00", date(1, 1, 16, year: 2027)),
        ("Monday next week at nine", date(12, 28, 9)),
        ("järgmisel reedel hommikul", date(1, 1, 9, year: 2027)), ("järgmisel reedel keskpäeval", date(1, 1, 12, year: 2027)), ("kell üheksa järgmisel reedel", date(1, 1, 9, year: 2027)),
        ("järgmine reede kell üheksa", date(1, 1, 9, year: 2027)), ("järgmisel reedel pärastlõunal kell kolm", date(1, 1, 15, year: 2027)), ("järgmisel reedel õhtul kell kaksteist", date(1, 2, year: 2027)),
        ("järgmisel teisipäeval kell üheksa", date(12, 29, 9)), ("järgmisel neljapäeval pool viis", date(12, 31, 16, 30)), ("järgmise nädala reedel kell 16", date(1, 1, 16, year: 2027)),
        ("järgmisel nädalal reedel kell üheksa", date(1, 1, 9, year: 2027)), ("ülejärgmisel reedel kell üheksa", date(1, 8, 9, year: 2027)),
    ])
    func nextIsNeverToday(text: String, date: Date) {
        let friday = Self.date(12, 25, 10)
        #expect(SpokenTime.find(in: text, now: friday, calendar: Self.calendar)?.when == .once(date, timed: true), "\(text)")
        #expect(SpokenTime.find(in: "helista emale " + text, now: friday, calendar: Self.calendar)?.when == .once(date, timed: true), "\(text)")
    }

    /// On a Tuesday "next Friday" is this week's to some and next week's to others, so nobody but the user can say. Estonian
    /// means next week's.
    @Test func nextFridayEarlierInTheWeekMayBeTwo() {
        #expect(find("next Friday at 11 call mum") == nil)
        #expect(find("call mum next Friday") == nil)
        #expect(find("next Monday at 11 call mum")?.when == .once(Self.date(12, 28, 11), timed: true))
        #expect(find("järgmisel reedel kell 11 helista emale")?.when == .once(Self.date(1, 1, 11, year: 2027), timed: true))
        #expect(find("this Friday at 11 call mum")?.when == .once(Self.date(12, 25, 11), timed: true))
        // Where weeks begin on Sunday, Sunday is the first day of one.
        var american = Self.calendar
        american.firstWeekday = 1
        let sunday = Self.date(12, 27, 10)
        #expect(SpokenTime.find(in: "next Friday at 11", now: sunday, calendar: american) == nil)
        #expect(SpokenTime.find(in: "järgmisel reedel kell 11", now: sunday, calendar: american)?.when == .once(Self.date(1, 1, 11, year: 2027), timed: true))
        #expect(SpokenTime.find(in: "Friday next week at 11", now: sunday, calendar: american)?.when == .once(Self.date(1, 8, 11, year: 2027), timed: true))
    }

    /// Twelve at night is where the day ends, not noon, and one o'clock tonight is after it.
    @Test(arguments: [9, 20])
    func midnightTonightIsTheOneThatComes(hour: Int) {
        let now = Self.date(12, 22, hour), midnight = SpokenTime.When.once(Self.date(12, 23), timed: true)
        func when(_ text: String) -> SpokenTime.When? { SpokenTime.find(in: text, now: now, calendar: Self.calendar)?.when }
        for text in ["tonight at twelve lock the door", "tonight at midnight lock the door", "this evening at twelve lock the door", "lock the door tonight at 12", "today at midnight lock the door",
                     "at midnight lock the door", "at twelve at night lock the door", "täna õhtul kell kaksteist lukusta uks", "täna öösel kell kaksteist lukusta uks", "sel õhtul kell 12 lukusta uks",
                     "täna keskööl lukusta uks", "lukusta uks täna kell 24"] {
            #expect(when(text) == midnight, "\(text)")
        }
        #expect(when("tonight at one lock the door") == .once(Self.date(12, 23, 1), timed: true))
        #expect(when("täna öösel kell kolm lukusta uks") == .once(Self.date(12, 23, 3), timed: true))
        #expect(when("tonight at 2am lock the door") == .once(Self.date(12, 23, 2), timed: true))
        #expect(when("tomorrow night at twelve lock the door") == .once(Self.date(12, 24), timed: true))
        #expect(when("Friday night at two lock the door") == .once(Self.date(12, 26, 2), timed: true))
        #expect(when("every night at twelve lock the door") == .every(.daily(hour: 0, minute: 0)))
        #expect(when("igal õhtul kell kaksteist lukusta uks") == .every(.daily(hour: 0, minute: 0)))
        #expect(when("every Friday night at one lock the door") == .every(.weekly(days: [7], hour: 1, minute: 0)))
        #expect(when("tonight at eleven lock the door") == .once(Self.date(12, 22, 23), timed: true))
    }

    @Test func tonightAtOneIsStillTonightAfterMidnight() {
        let now = Self.date(12, 23, 0, 30)
        #expect(SpokenTime.find(in: "tonight at one lock the door", now: now, calendar: Self.calendar)?.when == .once(Self.date(12, 23, 1), timed: true))
    }

    /// Every word says when, and still it could be two times, or none.
    @Test(arguments: [
        "tonight at four", "this evening at two", "tomorrow at midnight", "Friday at midnight", "Friday at 12 am", "tomorrow evening at 9 am", "Monday and Thursday at ten",
        "tomorrow morning at twelve", "every Friday at midnight", "Friday at two at night", "next week",
        "täna õhtul kell kolm", "homme keskööl", "homme kell 24", "homme hommikul kell 15", "esmaspäeval ja neljapäeval kell kümme", "järgmisel nädalal", "reedel kell kaks öösel",
    ])
    func whatMayBeTwoTimesIsNone(text: String) {
        #expect(find(text) == nil, "\(text)")
        #expect(find("lock the door " + text) == nil, "\(text)")
    }

    @Test(arguments: [
        "print pages 5 to 10", "download Python 3.12", "update Node to 22.11", "print pages five to ten", "lunch with Anna tomorrow 1 to 2", "tomorrow 1 to 2 lunch with Anna",
        "lunch tomorrow from 12 to 1pm", "read John 3:16", "open the 16:10 wallpaper", "in 999999999999999999 hours open Mail", "every 999999999999999999 hours open Mail",
        "prindi leheküljed 5 kuni 10", "laadi alla Python 3.12", "homme 1 kuni 2 lõuna Annaga", "loe Johannese 3:16", "ava Mail paari tunni pärast", "ava Mail mõne minuti pärast",
        "ava Mail saja kahekümne minuti pärast", "uuenda Node versioonile 22.11", "lõuna homme kella 12 kuni 1",
    ])
    func numbersThatAreNoTime(text: String) {
        #expect(find(text) == nil, "\(text): \(String(describing: find(text)))")
    }

    @Test func aClockTimeWithSomethingBeforeItStillReads() {
        #expect(find("at 16.30, open the report")?.when == .once(Self.date(12, 22, 16, 30), timed: true))
        #expect(find("16:30 open the report")?.when == .once(Self.date(12, 22, 16, 30), timed: true))
        #expect(find("reedel 16.30 ava aruanne")?.when == .once(Self.date(12, 25, 16, 30), timed: true))
        #expect(find("at ten to five call mum")?.when == .once(Self.date(12, 22, 16, 50), timed: true))
        #expect(find("open Mail at 4.30 pm")?.when == .once(Self.date(12, 22, 16, 30), timed: true))
        #expect(find("ten past four open Mail")?.when == .once(Self.date(12, 22, 16, 10), timed: true))
    }

    /// What is left of a request once its time was read.
    @Test func whatIsLeftMaySayMoreAboutWhen() {
        for left in ["send the report this evening", "send the report in two weeks", "do my report every other", "send it weekly", "send the report on january 5", "send it on the 5th",
                     "do my report every second", "open mail today", "send the report friday", "clean up once a week", "turn it off on friday night",
                     "saada aruanne täna", "tee aruanne igal teisel", "saada aruanne reedel", "ava mail pärast lõunat", "saada see hommikul", "saada aruanne jaanuaril", "call mum in a bit", "change the tyres in spring", "renew it next summer", "call mum half six", "call mum six ish", "call mum sixish",
                     "pay the rent on the fifth", "maksa arve viiendal", "mine jaama viieks", "mine poole viieks", "helista viie paiku", "vaheta rehvid kevadel", "osta kinke vana-aastaõhtul"] {
            #expect(SpokenTime.saysMore(left.split(separator: " ").map(String.init)), "\(left)")
        }
        for left in ["send the friday report", "do my weekly report", "play my morning playlist", "play music for 20 minutes", "start the 25 minute timer", "open the evening news", "open mail",
                     "send this", "open the january report", "search in mail", "reply to every email", "open the draft in mail", "archive the last 30 days",
                     "tee nädala aruanne", "ava reede aruanne", "saada see", "ava kahe kuu aruanne", "mängi muusikat 20 minutit", "open the spring collection", "open it in a second window", "open the fifth chapter", "rendi auto kaheks päevaks", "mine teisel korrusel",
                     "eat half a cake", "publish the polish version"] {
            #expect(!SpokenTime.saysMore(left.split(separator: " ").map(String.init)), "\(left)")
        }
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
