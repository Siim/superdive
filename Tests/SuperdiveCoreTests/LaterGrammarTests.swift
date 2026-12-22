import Foundation
import Testing
@testable import SuperdiveCore

/// Now is Tuesday, 22 December 2026, 14:00:20 in Tallinn.
enum LaterFixture {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Tallinn")!
        return calendar
    }()
    static func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0, year: Int = 2026,
                     in calendar: Calendar = calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }
    static let now = date(12, 22, 14, 0, 20)

    static func parse(_ text: String, book: LaterBook = LaterBook(), taskRunning: Bool = false) -> LaterCommand? {
        LaterGrammar.parse(text, book: book, taskRunning: taskRunning, now: now, calendar: calendar)
    }
}

@Suite struct LaterScheduleGrammarTests {
    private static func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date { LaterFixture.date(month, day, hour, minute) }

    @Test(arguments: [
        ("every Friday at four, do my weekly report", SpokenTime.When.every(.weekly(days: [6], hour: 16, minute: 0)), "do my weekly report"),
        ("every weekday at 9 open Calendar", .every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 0)), "open Calendar"),
        ("Open Calendar every weekday at 9.", .every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 0)), "Open Calendar"),
        ("tomorrow at 8 open Mail and reply to Anna", .once(date(12, 23, 8), timed: true), "open Mail and reply to Anna"),
        ("Hey Superdive, tomorrow at 8, please open Mail.", .once(date(12, 23, 8), timed: true), "open Mail"),
        ("open Mail tomorrow at 8", .once(date(12, 23, 8), timed: true), "open Mail"),
        ("every hour check the build", .every(.interval(minutes: 60)), "check the build"),
        ("every Friday do my weekly report", .every(.weekly(days: [6], hour: 9, minute: 0)), "do my weekly report"),
        ("do my weekly report every Friday", .every(.weekly(days: [6], hour: 9, minute: 0)), "do my weekly report"),
        ("tomorrow open Mail", .once(date(12, 23, 9), timed: true), "open Mail"),
        ("send the report to Anna every Friday at four", .every(.weekly(days: [6], hour: 16, minute: 0)), "send the report to Anna"),
        ("every morning at 9 tell me what's on my calendar", .every(.daily(hour: 9, minute: 0)), "tell me what's on my calendar"),
        ("show my meetings every morning at 9", .every(.daily(hour: 9, minute: 0)), "show my meetings"),
        ("join the standup every weekday at 9:30", .every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 30)), "join the standup"),
        ("every Friday at noon I want you to back up my notes", .every(.weekly(days: [6], hour: 12, minute: 0)), "back up my notes"),
        ("every Friday at four, tell T3 code to run the tests", .every(.weekly(days: [6], hour: 16, minute: 0)), "tell T3 code to run the tests"),
        ("igal reedel kell neli tee nädala aruanne", .every(.weekly(days: [6], hour: 16, minute: 0)), "tee nädala aruanne"),
        ("igal tööpäeval kell 9 ava Kalender", .every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 0)), "ava Kalender"),
        ("homme kell 8 ava Mail ja vasta Annale", .once(date(12, 23, 8), timed: true), "ava Mail ja vasta Annale"),
        ("ava Mail homme kell 8", .once(date(12, 23, 8), timed: true), "ava Mail"),
        ("palun ava Kalender igal tööpäeval kell 9", .every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 0)), "ava Kalender"),
    ])
    func schedules(text: String, when: SpokenTime.When, request: String) {
        guard case .schedule(let found, let time, _) = LaterFixture.parse(text) else {
            Issue.record("not a schedule: \(text)")
            return
        }
        #expect(found == request)
        #expect(time == when)
    }

    @Test(arguments: [
        ("in 20 minutes check the build", 1200.0, "check the build", false),
        ("check the build in 20 minutes", 1200, "check the build", false),
        ("stop the music in half an hour", 1800, "stop the music", false),
        ("put the Mac to sleep in 20 minutes", 1200, "put the Mac to sleep", false),
        ("20 minuti pärast kontrolli ehitust", 1200, "kontrolli ehitust", true),
        ("sulge Safari 20 minuti pärast", 1200, "sulge Safari", true),
        ("tunni pärast ava Kalender", 3600, "ava Kalender", true),
    ])
    func delays(text: String, seconds: Double, request: String, estonian: Bool) {
        #expect(LaterFixture.parse(text) == .schedule(request: request, when: .once(LaterFixture.now + seconds, timed: true), estonian: estonian))
    }

    /// For the calendar, for the message being written, for the search, for right now: never a schedule.
    @Test(arguments: [
        "remind me to call mum tomorrow at nine", "remind me every Friday at four to do my weekly report", "every Friday at four remind me to water the plants",
        "add a meeting every Friday", "add a meeting every Friday at four", "tomorrow at 9 add a meeting with Anna", "schedule a call with Anna tomorrow at 3",
        "book a table on Friday at seven", "create an event tomorrow at nine", "set an alarm for tomorrow at 7", "set a timer in 20 minutes",
        "move my meeting to tomorrow at 9", "cancel my meeting tomorrow at 9", "add lunch with Anna on Friday at noon",
        "tell Anna I'm there in 20 minutes", "message Anna I'll be home in 20 minutes", "reply that I'll call tomorrow at nine",
        "send Anna a message that dinner is tomorrow at 9", "write to Anna let's meet Friday at four", "send Anna see you tomorrow at nine",
        "type: every Friday at four, do my weekly report", "type see you tomorrow at nine", "search for yoga classes every Friday at six",
        "find a train to Tartu tomorrow at 8", "show me trains tomorrow at 8", "check the trains tomorrow at 8",
        "what's on tomorrow at nine", "what do I have every Friday at four", "when is the meeting tomorrow", "do I have anything tomorrow at nine",
        "tomorrow at nine I have a meeting with Anna", "tomorrow is Anna's birthday", "at four we're meeting Anna",
        "remember that the dentist is Friday at four", "open the report from Friday", "open the email about dinner at eight",
        "open the note called lunch at noon", "open the meeting at four", "tomorrow at nine", "every Friday", "open Mail", "open tab 4", "open Mail today",
        "read the evening news", "click Save", "scroll down", "type hello", "undo", "in Mail click Send", "on the left click Settings",
        "lisa koosolek homme kell 9", "tuleta mulle homme kell 9 meelde emale helistada", "homme kell 9 lisa koosolek Annaga", "pane koosolek kirja homme kell 9",
        "kirjuta Annale et tulen homme kell 9", "homme kell 8 on mul koosolek", "mis mul homme kell 9 on", "ütle Annale et jõuan 20 minuti pärast",
        "otsi rong homme kell 8", "homme on puhkepäev",
    ])
    func othersKeepTheirMeaning(text: String) {
        #expect(LaterFixture.parse(text) == nil)
    }

    /// During a task a time at the end is mostly a correction of what it fills in.
    @Test func aTimeAtTheEndIsACorrectionDuringATask() {
        #expect(LaterFixture.parse("start it tomorrow at nine", taskRunning: true) == nil)
        #expect(LaterFixture.parse("in 20 minutes check the build", taskRunning: true) != nil)
    }

    @Test func nothingIsPlannedAheadForWordsThatMayBecomeOne() {
        for partial in ["every Friday at four", "tomorrow at 8 open Mail", "tell me when the", "let me know when", "when the build is", "anna teada, kui", "igal reedel kell neli tee"] {
            #expect(LaterGrammar.mayBecome(partial, now: LaterFixture.now, calendar: LaterFixture.calendar), "\(partial)")
        }
        for partial in ["open Mail and", "in Mail click", "tell me what", "when is my", "reply to Anna", "this is what I", "on the left"] {
            #expect(!LaterGrammar.mayBecome(partial, now: LaterFixture.now, calendar: LaterFixture.calendar), "\(partial)")
        }
    }

    /// Read on the main thread for every request, and while words are still being said.
    @Test func ordinaryRequestsAreReadInNoTime() {
        let texts = ["open Mail", "reply to Anna that I'm running late", "click Save", "open Calculator and compute 12 times 7", "scroll down",
                     "find the invoice from the hotel in Tallinn and forward it to the accountant", "ava Mail ja vasta Annale et ma jään hiljaks"]
        let clock = ContinuousClock()
        let best = (0..<20).map { _ in clock.measure { for text in texts { _ = LaterFixture.parse(text); _ = LaterGrammar.mayBecome(text) } } }.min() ?? .zero
        #expect(best / texts.count < .milliseconds(1))
    }

    /// The commands that were there before keep every one of their sentences.
    @Test(arguments: [
        "when I snap, send the draft", "when I clap in Mail, archive it", "list sound rules", "remove snap rule", "turn on voice replies", "stop talking",
        "list t3 threads", "tell t3 code to stop when the tests pass", "what did t3 say", "forget everything", "remember that I work on Fridays",
        "forget my work email", "stop", "cancel", "never mind", "continue", "go ahead", "wait a second", "stop the music", "cancel the order",
    ])
    func olderCommandsAreLeftAlone(text: String) { #expect(LaterFixture.parse(text) == nil) }
}

@Suite struct LaterWatchGrammarTests {
    @Test(arguments: [
        ("tell me when the export finishes", "the export finishes", nil as String?, false),
        ("Let me know when Anna replies.", "Anna replies", nil, false),
        ("when the build is done, open the log", "the build is done", "open the log", false),
        ("when the build is done open the log", "the build is done", "open the log", false),
        ("once the upload is complete, close Safari and open Notes", "the upload is complete", "close Safari and open Notes", false),
        ("as soon as the render finishes, send the file to Anna", "the render finishes", "send the file to Anna", false),
        ("tell me when the export finishes and open the folder", "the export finishes", "open the folder", false),
        ("open the log when the build is done", "the build is done", "open the log", false),
        ("let me know when I get a reply from Anna", "I get a reply from Anna", nil, false),
        ("notify me if the build fails", "the build fails", nil, false),
        ("when the export is ready, let me know", "the export is ready", nil, false),
        ("when it's done, open the log", "it's done", "open the log", false),
        ("tell me when my order is ready", "my order is ready", nil, false),
        ("remind me when the build is done", "the build is done", nil, false),
        ("tell me when the download finishes", "the download finishes", nil, false),
        ("anna teada, kui eksport on valmis", "eksport on valmis", nil, true),
        ("anna teada kui Anna vastab", "Anna vastab", nil, true),
        ("ütle mulle, kui ehitus on valmis", "ehitus on valmis", nil, true),
        ("kui ehitus on valmis, ava logi", "ehitus on valmis", "ava logi", true),
        ("niipea kui allalaadimine lõppeb, ava fail", "allalaadimine lõppeb", "ava fail", true),
        ("ava logi, kui ehitus on valmis", "ehitus on valmis", "ava logi", true),
    ])
    func watches(text: String, condition: String, followUp: String?, estonian: Bool) {
        #expect(LaterFixture.parse(text) == .watch(WatchRequest(condition: condition, followUp: followUp, estonian: estonian)))
    }

    /// Questions about a time, corrections of the task, and what one task does in one go.
    @Test(arguments: [
        "tell me when the meeting is", "tell me when the shop opens", "tell me when my flight leaves", "tell me when to stop", "tell me when you're done",
        "tell me when Anna's birthday is", "let me know if you can open Mail", "let me know if it's ready", "let me know what Anna said",
        "when does the build finish", "when is the meeting done", "when will the export be ready?", "when I say so, close the window",
        "when you're done, open Notes", "when the page loads, click Sign in", "when the dialog appears, click OK", "when I snap, send the draft",
        "tell me when the movie ends", "tell me a joke", "tell Anna when the export finishes", "tell me the time", "click Save when the page is loaded",
        "write to Anna that I'll call when the build is done", "type when it's done", "remind me when the meeting starts",
        "kui palju see maksab", "kui kaua see aega võtab", "anna teada, kui kaua see võtab", "kui oled valmis, sulge aken", "ütle mulle, millal koosolek on",
        "kui leht on laetud, vajuta Logi sisse", "ütle Annale tere",
    ])
    func othersKeepTheirMeaning(text: String) {
        #expect(LaterFixture.parse(text) == nil)
    }

    @Test func aWhenDuringATaskIsAboutThatTask() {
        #expect(LaterFixture.parse("when it's done, open the log", taskRunning: true) == nil)
        #expect(LaterFixture.parse("click Save when the upload is done", taskRunning: true) == nil)
        #expect(LaterFixture.parse("tell me when the export finishes", taskRunning: true) != nil)
    }
}

@Suite struct LaterManageGrammarTests {
    private static let report = Schedule(request: "do my weekly report", when: .every(.weekly(days: [6], hour: 16, minute: 0)), createdAt: LaterFixture.now)
    private static let calendarOpen = Schedule(request: "open Calendar", when: .every(.weekly(days: Recurrence.weekdays, hour: 9, minute: 0)), createdAt: LaterFixture.now)
    private static let notes = Schedule(request: "open Notes", when: .every(.weekly(days: [6], hour: 10, minute: 0)), createdAt: LaterFixture.now)
    private static let watch = Watch(condition: "the export finishes", place: .window(app: "Final Cut Pro", bundleID: nil, pid: 1, windowID: 1),
                                     startedAt: LaterFixture.now, until: LaterFixture.now + 7200)
    private static let book: LaterBook = {
        var book = LaterBook()
        for schedule in [report, calendarOpen, notes] { book.add(schedule) }
        book.add(watch)
        return book
    }()

    @Test(arguments: ["what's scheduled", "What's scheduled?", "what have you scheduled", "show my schedules", "what are you watching", "mis on ajastatud?", "mida sa jälgid"])
    func lists(text: String) {
        guard case .list = LaterFixture.parse(text) else { Issue.record("\(text)"); return }
    }

    @Test(arguments: ["cancel the Friday report", "cancel the weekly report", "stop the Friday report", "delete the report schedule", "tühista reedene report"])
    func cancelsByName(text: String) {
        guard case .cancel(let schedules, let watches, _) = LaterFixture.parse(text, book: Self.book) else { Issue.record("\(text)"); return }
        #expect(schedules == [Self.report.id] && watches.isEmpty)
    }

    /// What is scheduled about a thing isn't the thing.
    @Test func theThingItselfIsNotItsSchedule() {
        var book = Self.book
        let music = Schedule(request: "stop the music", when: .moment(LaterFixture.now + 1800), createdAt: LaterFixture.now)
        let notes = Schedule(request: "open the meeting notes", when: .every(.weekly(days: [2], hour: 10, minute: 0)), createdAt: LaterFixture.now)
        for schedule in [music, notes] { book.add(schedule) }
        for text in ["stop the music", "pause the music", "delete the report", "remove the notes", "forget the report", "cancel the meeting", "cancel the Monday meeting", "peata muusika"] {
            #expect(LaterFixture.parse(text, book: book) == nil, "\(text)")
        }
        #expect(LaterFixture.parse("cancel the music", book: book) == .cancel(schedules: [music.id], watches: [], estonian: false))
        #expect(LaterFixture.parse("cancel the scheduled meeting notes", book: book) == .cancel(schedules: [notes.id], watches: [], estonian: false))
        #expect(LaterFixture.parse("stop the weekly report", book: book) == .cancel(schedules: [Self.report.id], watches: [], estonian: false))
        // While the report is being done, it is the task that is called off.
        #expect(LaterFixture.parse("cancel the report", book: book, taskRunning: true) == nil)
        #expect(LaterFixture.parse("cancel the Friday report", book: book, taskRunning: true) == .cancel(schedules: [Self.report.id], watches: [], estonian: false))
    }

    @Test func severalThatFitAreAskedAbout() {
        #expect(LaterFixture.parse("cancel the Friday schedule", book: Self.book) == .whichOne([Self.report.id, Self.notes.id], estonian: false))
    }

    @Test(arguments: [("stop all schedules", false), ("turn off all schedules", false), ("start all schedules", true), ("turn on my schedules", true),
                      ("peata kõik ajastused", false), ("lülita kõik ajastused sisse", true)])
    func turnsAll(text: String, on: Bool) {
        guard case .turnAll(let isOn, _) = LaterFixture.parse(text, book: Self.book) else { Issue.record("\(text)"); return }
        #expect(isOn == on)
    }

    @Test func watchesStopByNameOrAll() {
        #expect(LaterFixture.parse("stop watching", book: Self.book) == .stopWatching(estonian: false))
        #expect(LaterFixture.parse("stop watching Final Cut", book: Self.book) == .cancel(schedules: [], watches: [Self.watch.id], estonian: false))
        #expect(LaterFixture.parse("lõpeta jälgimine", book: Self.book) == .stopWatching(estonian: true))
    }

    /// Nothing with that name is scheduled, so it is something else the user wants done.
    @Test(arguments: ["cancel the Friday meeting", "cancel the order", "stop the music", "delete the file", "turn off the lights", "start the report", "show my schedule",
                      "what's on my schedule", "what's scheduled for tomorrow", "cancel my subscription", "delete the last report from Finder", "turn on Wi-Fi"])
    func othersKeepTheirMeaning(text: String) {
        #expect(LaterFixture.parse(text, book: Self.book) == nil)
    }
}
