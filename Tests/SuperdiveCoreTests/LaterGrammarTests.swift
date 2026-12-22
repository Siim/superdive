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

    /// The whole of what says when, wherever it stands: a day in front and its hour behind are one time.
    @Test(arguments: [
        ("send the report this evening at eight", SpokenTime.When.once(date(12, 22, 20), timed: true), "send the report"),
        ("turn off the music this evening at ten", .once(date(12, 22, 22), timed: true), "turn off the music"),
        ("turn on Do Not Disturb at ten at night", .once(date(12, 22, 22), timed: true), "turn on Do Not Disturb"),
        ("send the report in two weeks at nine", .once(LaterFixture.date(1, 5, 9, year: 2027), timed: true), "send the report"),
        ("in three days open the invoice folder", .once(date(12, 25, 9), timed: true), "open the invoice folder"),
        ("print the tickets in two weeks", .once(LaterFixture.date(1, 5, 9, year: 2027), timed: true), "print the tickets"),
        ("tomorrow open Mail at four", .once(date(12, 23, 16), timed: true), "open Mail"),
        ("today send the report at five", .once(date(12, 22, 17), timed: true), "send the report"),
        ("at four send the report on Friday", .once(date(12, 25, 16), timed: true), "send the report"),
        ("every Friday do my weekly report at four", .every(.weekly(days: [6], hour: 16, minute: 0)), "do my weekly report"),
        ("tomorrow tell Anna that dinner is at seven", .once(date(12, 23, 9), timed: true), "tell Anna that dinner is at seven"),
        ("play music tonight at twelve", .once(date(12, 23, 0), timed: true), "play music"),
        ("every Friday night at twelve back up my notes", .every(.weekly(days: [7], hour: 0, minute: 0)), "back up my notes"),
        ("mängi muusikat sel õhtul kell kaheksa", .once(date(12, 22, 20), timed: true), "mängi muusikat"),
        ("homme ava Mail kell neli", .once(date(12, 23, 16), timed: true), "ava Mail"),
        ("täna saada aruanne kell viis", .once(date(12, 22, 17), timed: true), "saada aruanne"),
        ("igal reedel tee nädala aruanne kell neli", .every(.weekly(days: [6], hour: 16, minute: 0)), "tee nädala aruanne"),
        ("saada aruanne kahe nädala pärast kell üheksa", .once(LaterFixture.date(1, 5, 9, year: 2027), timed: true), "saada aruanne"),
        ("kolme päeva pärast ava arvete kaust", .once(date(12, 25, 9), timed: true), "ava arvete kaust"),
        ("lülita muusika välja kell kümme õhtul", .once(date(12, 22, 22), timed: true), "lülita muusika välja"),
        ("saada aruanne Annale järgmisel reedel kell neli", .once(LaterFixture.date(1, 1, 16, year: 2027), timed: true), "saada aruanne Annale"),
        ("ava kalender homme pool viis", .once(date(12, 23, 16, 30), timed: true), "ava kalender"),
        // The time is when to do it, also with a number, a name or a place before it.
        ("download Python 3.12 tomorrow at nine", .once(date(12, 23, 9), timed: true), "download Python 3.12"),
        ("print pages 5 to 10 tomorrow at nine", .once(date(12, 23, 9), timed: true), "print pages 5 to 10"),
        ("send the Friday report tomorrow at nine", .once(date(12, 23, 9), timed: true), "send the Friday report"),
        ("play my morning playlist tomorrow at 8", .once(date(12, 23, 8), timed: true), "play my morning playlist"),
        ("send the report to Anna and Bob tomorrow at nine", .once(date(12, 23, 9), timed: true), "send the report to Anna and Bob"),
        ("play music for 20 minutes tomorrow at nine", .once(date(12, 23, 9), timed: true), "play music for 20 minutes"),
        ("mute the sound at ten", .once(date(12, 23, 10), timed: true), "mute the sound"),
        ("turn the volume down at ten", .once(date(12, 23, 10), timed: true), "turn the volume down"),
        ("turn off the lights at ten", .once(date(12, 23, 10), timed: true), "turn off the lights"),
        ("start the call with Anna tomorrow at three", .once(date(12, 23, 15), timed: true), "start the call with Anna"),
        ("open Calendar tomorrow at 8", .once(date(12, 23, 8), timed: true), "open Calendar"),
        // "Mornings" and "hommikuti" are every one of them.
        ("mornings at nine open Mail", .every(.daily(hour: 9, minute: 0)), "open Mail"),
        ("open Mail in the mornings at eight", .every(.daily(hour: 8, minute: 0)), "open Mail"),
        ("Friday evenings at eight play jazz", .every(.weekly(days: [6], hour: 20, minute: 0)), "play jazz"),
        ("hommikuti kell üheksa ava Mail", .every(.daily(hour: 9, minute: 0)), "ava Mail"),
        ("lukusta arvuti õhtuti kell kümme", .every(.daily(hour: 22, minute: 0)), "lukusta arvuti"),
        ("igal õhtul kell kümme lülita muusika välja", .every(.daily(hour: 22, minute: 0)), "lülita muusika välja"),
        ("open the shared folder tomorrow at nine", .once(date(12, 23, 9), timed: true), "open the shared folder"),
        ("stop the music every night at ten", .every(.daily(hour: 22, minute: 0)), "stop the music"),
        ("stop recording in 10 minutes", .once(LaterFixture.now + 600, timed: true), "stop recording"),
        ("in 20 minutes book a taxi", .once(LaterFixture.now + 1200, timed: true), "book a taxi"),
        ("every Monday at nine book a desk", .every(.weekly(days: [2], hour: 9, minute: 0)), "book a desk"),
        ("tomorrow at nine add milk to my shopping list", .once(date(12, 23, 9), timed: true), "add milk to my shopping list"),
        ("read me the news every morning at seven", .every(.daily(hour: 7, minute: 0)), "read me the news"),
        ("start the backup a week from now at nine", .once(date(12, 29, 9), timed: true), "start the backup"),
        ("start the backup exactly at nine", .once(date(12, 23, 9), timed: true), "start the backup"),
        ("open version 2.0 at nine", .once(date(12, 23, 9), timed: true), "open version 2.0"),
        ("click Next at nine", .once(date(12, 23, 9), timed: true), "click Next"),
        ("check the weather for tomorrow every evening at eight", .every(.daily(hour: 20, minute: 0)), "check the weather for tomorrow"),
        ("taaskäivita arvuti öösel kell kolm", .once(date(12, 23, 3), timed: true), "taaskäivita arvuti"),
        ("mängi muusikat õhtul kell kaheksa", .once(date(12, 22, 20), timed: true), "mängi muusikat"),
        ("tee varukoopia see reede kell üheksa", .once(date(12, 25, 9), timed: true), "tee varukoopia"),
        ("turn the lights on at eight", .once(date(12, 23, 8), timed: true), "turn the lights on"),
        ("shut down the Mac tonight at eleven", .once(date(12, 22, 23), timed: true), "shut down the Mac"),
        ("Tomorrow at 8 open Mail. Then reply to Anna.", .once(date(12, 23, 8), timed: true), "open Mail. Then reply to Anna"),
        ("send the report to Mrs. Smith tomorrow at nine", .once(date(12, 23, 9), timed: true), "send the report to Mrs. Smith"),
        ("ava Mail reede õhtul kell kaheksa", .once(date(12, 25, 20), timed: true), "ava Mail"),
        ("esmaspäeva hommikul ava Kalender", .once(date(12, 28, 9), timed: true), "ava Kalender"),
        // A day of the year by its month.
        ("send the report on January 5 at nine", .once(LaterFixture.date(1, 5, 9, year: 2027), timed: true), "send the report"),
        ("saada aruanne 5. jaanuaril kell üheksa", .once(LaterFixture.date(1, 5, 9, year: 2027), timed: true), "saada aruanne"),
        ("mängi muusikat 5. jaanuari õhtul kell kaheksa", .once(LaterFixture.date(1, 5, 20, year: 2027), timed: true), "mängi muusikat"),
    ])
    func theWholeTimeCounts(text: String, when: SpokenTime.When, request: String) {
        guard case .schedule(let found, let time, _) = LaterFixture.parse(text) else {
            Issue.record("not a schedule: \(text)")
            return
        }
        #expect(found == request)
        #expect(time == when)
    }

    @Test(arguments: [
        ("stop the music in an hour and a half", 5400.0, "stop the music"), ("in two and a half hours open Mail", 9000, "open Mail"),
        ("close Safari in 2 hours and 15 minutes", 8100, "close Safari"), ("open Mail twenty five minutes from now", 1500, "open Mail"),
        ("in twenty five minutes check the build", 1500, "check the build"),
        ("sulge Safari veerand tunni pärast", 900, "sulge Safari"), ("sulge Safari pooleteise tunni pärast", 5400, "sulge Safari"),
        ("sulge Safari kahekümne viie minuti pärast", 1500, "sulge Safari"), ("sulge Safari kaheksa tunni pärast", 28800, "sulge Safari"),
        ("kahe ja poole tunni pärast ava Mail", 9000, "ava Mail"),
    ])
    func longerDelays(text: String, seconds: Double, request: String) {
        guard case .schedule(let found, let when, _) = LaterFixture.parse(text) else { Issue.record("not a schedule: \(text)"); return }
        #expect(found == request && when == .once(LaterFixture.now + seconds, timed: true))
    }

    /// Only the end of what says when can be read: a schedule for that would run at a time nobody asked for.
    @Test(arguments: [
        "do my weekly report every other Friday at four", "do my weekly report every second Friday at four", "send the report Monday and Thursday at ten",
        "send the report on the 5th at nine", "send the report on 24/12 at nine", "open Mail today at nine",
        "send the report next Friday at four", "send the report tonight at four", "open Mail later at nine", "send the report weekly at nine",
        "turn off the music tomorrow at midnight", "every Friday at midnight back up my notes", "in the evening open Music", "send the report the Friday after next at nine",
        "send the report by Friday at five", "send the report no later than Friday at five", "tomorrow find a train at eight", "tomorrow tell Anna dinner at seven",
        "tomorrow book a table at seven",
        "tee nädala aruanne igal teisel reedel kell neli", "saada aruanne 24.12 kell 9", "saada aruanne hiljemalt reedel kell viis",
        "saada aruanne esmaspäeval ja neljapäeval kell kümme", "sulge Safari paari tunni pärast", "sulge Safari mõne minuti pärast", "sulge Safari saja kahekümne minuti pärast",
        "ava Mail täna kell üheksa", "õhtul ava Music", "saada aruanne üle nädala reedel kell neli", "homme otsi rong kell kaheksa", "homme ütle Annale õhtusöök kell seitse",
        "ava Mail pärast lõunat kell kaks", "saada aruanne reedeks kell viieks",
        "start the backup on 25.12 at nine", "start the backup on Christmas at nine", "play jazz on my birthday at nine", "play jazz on New Year's Eve at nine",
        "tee varukoopia jõuludel kell üheksa", "tee varukoopia 1,5 tunni pärast", "saada aruanne ja ütle, et me tuleme kell üheksa",
        // Two times, or one that is only a limit.
        "at 9 open Mail and at 10 open Slack", "open Mail at 9 and Slack at 10", "every Friday at four do my weekly report and every Monday open Slack", "send the report before Friday at five",
        "send the report before lunch at nine", "tomorrow at 8 open Mail, then at nine open Slack",
        "kell üheksa ava Mail ja kell kümme ava Slack", "ava Mail kell üheksa ja Slack kell kümme", "saada aruanne enne reedet kell viis", "homme kell 8 ava Mail ja ülehomme ava Slack",
        "at 9 open Mail and at 10 Slack", "every day at nine open Mail and at five", "at nine open Mail, then in 10 minutes close it", "kell üheksa ava Mail ja kell viis",
        // One that has an end, or days it leaves out.
        "every morning at nine open Mail until June", "every day at nine open Mail except on weekends", "every Friday at four do my weekly report starting next week",
        "igal hommikul kell üheksa ava Mail kuni reedeni",
        // What isn't to be done, and what comes back no more.
        "do not open Mail at nine", "at nine do not open Mail", "stop opening Mail every morning", "lõpeta Maili avamine igal hommikul",
        // Only the last of two sentences has the time.
        "Open Mail. Open Slack at ten.", "Send the report. Turn off the music tomorrow at nine.", "Close it. Open Slack at ten.", "Ava Mail. Ava Slack kell kümme.",
        // The time something came.
        "open the link Anna sent me at nine", "play what Anna shared at nine", "ava link, mille Anna saatis kell üheksa",
    ])
    func halfATimeIsNone(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text)")
    }

    /// Pages, versions, verses, ratios and levels are no times.
    @Test(arguments: [
        "print pages 5 to 10", "print pages five to ten", "print pages 10 to 12 and 14", "download Python 3.12", "update Node to 22.11", "install macOS 15.10",
        "open chapter 5.10", "read John 3:16", "open the 16:10 wallpaper", "export the video 16:10", "save it as version 2.15", "play the video at 2:45",
        "open tab 5 to 10", "run tests 1 to 12", "download episodes 3 to 7",
        "put the volume at 20", "turn the volume at 10", "put the sound at 15", "turn the brightness at 20", "put the brightness at 20", "put the zoom at 15",
        "prindi leheküljed 5 kuni 10", "prindi lehed viis kuni kümme", "laadi alla Python 3.12", "uuenda Node versioonile 22.11", "ava peatükk 5.10", "salvesta see versioonina 2.15",
        "mängi videot 2:45", "ava Johannese 3:16", "laadi alla osad 3 kuni 7", "pane heli 20 peale",
    ])
    func numbersAreNotTimes(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text)")
    }

    /// The time may be what is written, or when people meet: the Brain reads the whole of it.
    @Test(arguments: [
        "send an email to Anna inviting her to dinner on Friday at seven", "send an email to Anna to confirm lunch tomorrow at one",
        "send an email to Anna and ask her to come on Friday at seven", "send a note to the team about the demo tomorrow at nine", "send my notes for the meeting tomorrow at nine",
        "push lunch with Anna to Friday at one", "push the launch to Friday at one", "push dinner to eight pm", "put lunch with Anna on Friday at one", "put dinner on Friday at seven",
        "put gym every Monday at six", "do lunch with Anna on Friday at one", "print the tickets for the concert on Friday at seven", "download the slides for the call tomorrow at nine",
        "open Mail and invite Anna to dinner on Friday at seven", "open Notes and write that lunch is tomorrow at one", "open the menu for dinner on Friday at seven",
        "saada kiri Annale kutsega õhtusöögile reedel kell seitse", "saada kiri Annale, et lõuna on homme kell üks", "saada aruanne ja küsi Annalt kohtumist homme kell üheksa",
        "pane lõuna Annaga reedel kell üks", "pane hambaarst reedel kell kümme", "pane trenn igal esmaspäeval kell kuus", "tee kõne Annaga homme kell kolm",
        "prindi piletid kontserdile reedel kell seitse", "laadi alla slaidid esitluse jaoks ja kutsu Anna homme kell üheksa", "ava Mail ja kutsu Anna lõunale reedel kell üks",
        "saada kutse Annale reedel kell seitse",
    ])
    func aTimeInTheMessageOrTheMeetingIsNotWhenToDoIt(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text)")
    }

    /// Something for the calendar goes there now, whichever end the time is at.
    @Test(arguments: [
        "on Friday at ten add dentist to my calendar", "tomorrow at 3 put lunch with Anna in my calendar", "tomorrow at 3 put lunch with Anna on the calendar",
        "on Friday at ten add dentist to my work calendar", "every Monday at six add gym to our family calendar", "on Friday add mum's birthday to my calendar",
        "tomorrow at nine delete dentist from my calendar", "at four add a reminder to call mum", "on Friday at one put lunch with Anna in my diary",
        "tomorrow at nine set a reminder to pay the rent",
        "reedel kell kümme lisa hambaarst kalendrisse", "homme kell kolm pane lõuna Annaga mu kalendrisse", "igal esmaspäeval kell kuus lisa trenn kalendrisse",
        "reedel lisa ema sünnipäev kalendrisse", "homme kell üheksa märgi hambaarst kalendrisse", "homme kell üheksa lisa meeldetuletus maksta üür",
        "on Friday at ten schedule dentist", "on Friday at seven book a table for two", "tomorrow at 3 put lunch with Anna", "reedel kell kümme lisa hambaarst", "homme kell kaks broneeri laud kahele",
        "reedel kell üks kanna lõuna Annaga kalendrisse", "homme pane koosolek kirja kell üheksa", "ülehomme kell 10 broneeri koosolek Annaga", "reedel kell kümme kustuta kohtumine Annaga",
    ])
    func whatGoesInTheCalendarGoesThereNow(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text)")
    }

    /// "Next Friday" on a Friday is the one a week later.
    @Test func nextFridayOnAFriday() {
        let friday = LaterFixture.date(12, 25, 9)
        func parse(_ text: String) -> LaterCommand? { LaterGrammar.parse(text, now: friday, calendar: LaterFixture.calendar) }
        let later = SpokenTime.When.once(LaterFixture.date(1, 1, 16, year: 2027), timed: true)
        #expect(parse("next Friday at four send the report") == .schedule(request: "send the report", when: later, estonian: false))
        #expect(parse("saada aruanne järgmisel reedel kell neli") == .schedule(request: "saada aruanne", when: later, estonian: true))
        #expect(parse("on Friday at four send the report") == .schedule(request: "send the report", when: .once(LaterFixture.date(12, 25, 16), timed: true), estonian: false))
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

    /// Tomorrow nobody knows what "this" was: such words are never what a schedule says.
    static let pointing = [
        "do this every morning at nine", "do that every morning at nine", "do it every day", "do it again tomorrow at nine", "do it again in an hour", "do it again tomorrow", "in an hour do it again",
        "do the same thing every Monday", "do the same every Friday at four", "the same tomorrow at nine", "do the same again tomorrow at nine", "run it every day at eight", "run it again in 20 minutes",
        "run that every weekday at nine", "every Friday do this", "every Friday at four do the same thing", "tomorrow at nine do it again", "repeat this every day at nine", "repeat that in an hour",
        "repeat it tomorrow at nine", "do the last task every day at nine", "do it one more time in an hour", "do it once more tomorrow at nine", "start it again in half an hour", "can you do this every morning at nine?",
        "please do this for me every morning at nine", "and do this every Friday too", "do these every Monday at nine", "do it this evening at eight", "do it tomorrow at nine again", "do this at one",
        "tee seda igal hommikul kell üheksa", "tee seda iga päev", "tee see homme kell üheksa", "tee sama homme kell üheksa", "tee sama asja igal esmaspäeval", "tee seda uuesti tunni aja pärast", "tee sedasama homme kell üheksa",
        "korda seda iga päev kell üheksa", "korda seda tunni pärast", "korda homme kell üheksa", "igal reedel kell neli tee seda", "homme kell üheksa korda seda", "tee homme kell üheksa seda uuesti",
        "do this every morning at nine from now on", "from now on do this every morning at nine", "every morning at nine I want you to do this", "every Friday at four can you do this", "do what you just did every morning at nine", "tee seda edaspidi igal hommikul kell üheksa",
        "käivita see iga päev kell kaheksa", "tee seda veel kord homme kell üheksa", "palun tee seda igal reedel", "sama homme kell üheksa",
        "do this automatically every morning at nine", "start doing this every morning at nine", "every morning at nine start doing this", "keep doing this every morning at nine", "do all of this every morning at nine",
        "do what you just did again tomorrow at nine", "tee see töö iga päev kell üheksa", "tee sama töö homme kell üheksa", "tee need asjad igal reedel", "tee seda automaatselt igal hommikul kell üheksa",
    ]

    @Test(arguments: pointing)
    func whatPointsBackIsNeverScheduledAsItsWords(text: String) {
        if case .schedule(let request, _, _)? = LaterFixture.parse(text) { Issue.record("\(text): “\(request)” means nothing by then") }
    }

    /// The time is read as in any other schedule, wherever it stands.
    @Test(arguments: [
        ("do this every morning at nine", SpokenTime.When.every(.daily(hour: 9, minute: 0)), nil as String?), ("do it again in an hour", .once(LaterFixture.now + 3600, timed: true), nil),
        ("do it again tomorrow", .once(date(12, 23, 9), timed: true), nil), ("do the same thing every Monday", .every(.weekly(days: [2], hour: 9, minute: 0)), nil),
        ("every Friday do this", .every(.weekly(days: [6], hour: 9, minute: 0)), nil), ("do it this evening at eight", .once(date(12, 22, 20), timed: true), nil), ("do this at one", .once(date(12, 23, 13), timed: true), nil),
        ("do it tomorrow at nine again", .once(date(12, 23, 9), timed: true), nil), ("every Friday do the same and send it to Anna", .every(.weekly(days: [6], hour: 9, minute: 0)), "and send it to Anna"),
        ("tee seda igal hommikul kell üheksa", .every(.daily(hour: 9, minute: 0)), nil), ("tee sama homme kell üheksa", .once(date(12, 23, 9), timed: true), nil), ("korda seda tunni pärast", .once(LaterFixture.now + 3600, timed: true), nil),
        ("tee homme kell üheksa seda uuesti", .once(date(12, 23, 9), timed: true), nil), ("igal reedel kell neli tee seda ja saada see Annale", .every(.weekly(days: [6], hour: 16, minute: 0)), "ja saada see Annale"),
        ("do the same thing every Friday at four and send it to Anna", .every(.weekly(days: [6], hour: 16, minute: 0)), "and send it to Anna"), ("tee sama igal reedel ja saada see Annale", .every(.weekly(days: [6], hour: 9, minute: 0)), "ja saada see Annale"),
        ("tee see homme ära", .once(date(12, 23, 9), timed: true), nil),
    ])
    func whatPointsBackIsTheLastTaskAtThatTime(text: String, when: SpokenTime.When, more: String?) {
        #expect(LaterFixture.parse(text) == .again(more: more, when: when, estonian: text.contains("tee") || text.contains("korda")), "\(text): \(String(describing: LaterFixture.parse(text)))")
    }

    @Test(arguments: LaterScheduleGrammarTests.pointing)
    func allOfThemAreTheLastTask(text: String) {
        guard case .again? = LaterFixture.parse(text) else { Issue.record("\(text): \(String(describing: LaterFixture.parse(text)))"); return }
        #expect(LaterGrammar.parse(text) != nil, "nothing is planned ahead for it")
    }

    /// The last task with something else about it. Those words mean nothing by then, and the last task isn't quite what was asked.
    static let varied = [
        "do the same for Anna every Friday", "do this for Anna every Friday at four", "every Friday do the same thing with the other file", "do the same in Numbers every Friday at nine", "every Friday do the same but send it to Mark",
        "every Friday do the same, but for Mark", "do this for all my files every Friday", "every Friday do this again for Anna",
        "tee sama Annale igal reedel", "igal reedel tee sama ka Karinile", "tee sama arvetega igal reedel", "tee sama teise failiga homme kell üheksa", "tee seda Annale igal reedel", "igal reedel tee sama, aga Karinile",
    ]

    @Test(arguments: varied)
    func whatSaysMoreOfItIsNotScheduledAsItsWords(text: String) {
        if case .schedule(let request, _, _)? = LaterFixture.parse(text) { Issue.record("\(text): “\(request)” means nothing by then") }
        #expect(LaterFixture.parse(text) == .unclear(estonian: text.contains("tee")), "\(text): it says what to say instead")
    }

    /// "Ära tee seda igal reedel" asks for the opposite of a schedule.
    @Test(arguments: ["ära tee seda igal reedel", "ära tee seda homme kell üheksa", "igal reedel ära tee seda", "ära korda seda homme kell üheksa", "ära seda igal reedel tee", "palun ära tee seda igal hommikul", "ära tee sama igal reedel",
                      "don't do this every Friday", "don't do it tomorrow at nine", "never do that every morning at nine", "every Friday don't do this"])
    func aNoInFrontOfItSchedulesNothing(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text): \(String(describing: LaterFixture.parse(text)))")
        #expect(LaterFixture.parse(text, taskRunning: true) == nil, "\(text), during a task")
    }

    /// Said now, for something else, or with a time that isn't read whole: as before.
    @Test(arguments: ["do the same for Monday", "do it for 20 minutes", "do it one more time", "do the last one", "the same tomorrow", "do this", "do it again", "repeat that", "tee seda", "korda seda", "same time tomorrow", "do it at the same time tomorrow", "do this every other Friday at four", "do it later", "is it the same tomorrow?",
                      "do it every day at nine and at five", "do this every morning at nine and every evening at six", "do it by Friday", "tee seda hiljem", "korda", "run", "again", "every Friday"])
    func withoutATimeItIsNoSchedule(text: String) { #expect(LaterFixture.parse(text) == nil, "\(text): \(String(describing: LaterFixture.parse(text)))") }

    /// During a task "it" is what the task fills in, unless it is to be done once more.
    @Test func duringATaskOnceMoreIsNoCorrection() {
        #expect(LaterFixture.parse("do it tomorrow at nine", taskRunning: true) == nil)
        for text in ["do it again tomorrow at nine", "do this every morning at nine", "in an hour do it again", "tee seda uuesti homme kell üheksa"] {
            guard case .again? = LaterFixture.parse(text, taskRunning: true) else { Issue.record("\(text)"); continue }
        }
    }

    /// The last request goes into a schedule only when it says by itself what to do.
    @Test func whatMeansNothingLaterIsNotRepeated() {
        for (request, said) in [("open Numbers and update the sales sheet", "open Numbers and update the sales sheet"), ("Hey Superdive, please open Mail.", "open Mail"), ("and open Notes", "open Notes"),
                                ("read this page to me", "read this page to me"), ("open Mail and send it to Anna", "open Mail and send it to Anna"), ("loe seda lehte", "loe seda lehte"), ("saada see kiri Annale", "saada see kiri Annale"),
                                ("what's the weather in Tallinn", "what's the weather in Tallinn")] {
            #expect(LaterGrammar.repeatable(request) == said, "\(request)")
        }
        for request in ["send it to Anna", "do it again", "turn it off", "reply to it", "click that", "put this on the left", "saada see Annale", "sulge see", "loe seda", "tee seda uuesti", ""] {
            #expect(LaterGrammar.repeatable(request) == nil, "\(request)")
        }
        // What was done before, or was asked, isn't in these either.
        for request in ["do the same for Anna", "send the same to Mark", "reply the same to Karin", "do the same thing (then: in blue)", "tee sama Karinile", "saada sama Karinile", "yes", "the second one", "no, the other one", "again", "try again", "jah", "teine"] {
            #expect(LaterGrammar.repeatable(request) == nil, "\(request)")
        }
        for request in ["open the same file", "do the same report", "louder", "next song", "open the last one from Anna", "tee sama aruanne"] { #expect(LaterGrammar.repeatable(request) == request) }
        #expect(LaterGrammar.repeatable("and open Notes", isContinuation: true) == "open Notes")
        #expect(LaterGrammar.repeatable("only the unread ones", isContinuation: true) == nil)
    }

    /// A word that points at what it names is the request's own.
    @Test(arguments: [("send this email to Anna at five", "send this email to Anna"), ("send it to Anna and Mark tomorrow at nine", "send it to Anna and Mark"), ("open this folder every morning at nine", "open this folder"),
                      ("do my weekly report every Friday", "do my weekly report"), ("run the backup every day at eight", "run the backup"), ("start the same playlist tomorrow at nine", "start the same playlist"),
                      ("run the tests again in an hour", "run the tests again"), ("play it again tomorrow at nine", "play it again"), ("tee nädala aruanne igal reedel", "tee nädala aruanne"),
                      ("saada see kiri homme kell üheksa", "saada see kiri"), ("tee see fail lahti homme kell üheksa", "tee see fail lahti"),
                      ("every Friday do this: open Mail and reply to Anna", "do this: open Mail and reply to Anna"), ("tee see korda homme kell üheksa", "tee see korda"),
                      ("do the same search every morning at nine", "do the same search"), ("send the same message every Friday", "send the same message"), ("tee sama aruanne igal reedel", "tee sama aruanne"), ("tee see lahti homme kell üheksa", "tee see lahti")])
    func whatItNamesStaysAsItWasSaid(text: String, request: String) {
        guard case .schedule(let found, _, _)? = LaterFixture.parse(text) else { Issue.record("not a schedule: \(text)"); return }
        #expect(found == request)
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
        let best = Starved.cost(rounds: 20) { for text in texts { _ = LaterFixture.parse(text); _ = LaterGrammar.mayBecome(text) } }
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

    /// Asked only to tell, Superdive does nothing else, whatever verb the words end with. A name with such a word in it stays
    /// whole.
    @Test(arguments: [
        ("tell me when the update is ready to install", "the update is ready to install"),
        ("let me know when the PR is ready to merge", "the PR is ready to merge"),
        ("let me know when the report is ready to send", "the report is ready to send"),
        ("tell me when the PR is ready to review and merge", "the PR is ready to review and merge"),
        ("tell me when it's done to install it", "it's done to install it"),
        ("notify me when the build is ready to deploy", "the build is ready to deploy"),
        ("tell me when the tests pass and merge", "the tests pass and merge"),
        ("let me know when the upload and sync finishes", "the upload and sync finishes"),
        ("tell me when the export is done and sync finishes", "the export is done and sync finishes"),
        ("let me know when the download is finished, so I can install it", "the download is finished"),
        ("tell me when the import is done but don't close it", "the import is done"),
        ("tell me when the restart is complete", "the restart is complete"),
        ("ping me when the export is ready to share", "the export is ready to share"),
        ("tell me when my online order is ready", "my online order is ready"),
        ("let me know when the failed build passes", "the failed build passes"),
        ("tell me when the finished report is ready", "the finished report is ready"),
        ("let me know when the approved order is delivered", "the approved order is delivered"),
        ("tell me when the live build is done", "the live build is done"),
        ("let me know when the completed download is ready to open", "the completed download is ready to open"),
        ("send me a notification when the build is ready to install", "the build is ready to install"),
        ("tell me when the build is done open", "the build is done open"),
        ("tell me when the tests are green and deploy started", "the tests are green and deploy started"),
        ("tell me when the update is downloaded and ready to install", "the update is downloaded and ready to install"),
        ("let me know when the backup is done and restore begins", "the backup is done and restore begins"),
        ("anna teada, kui ehitus on valmis ja test läbib", "ehitus on valmis ja test läbib"),
        ("anna teada, kui testid on valmis ja deploy tehtud", "testid on valmis ja deploy tehtud"),
        ("anna teada, kui uuendus on valmis paigaldamiseks", "uuendus on valmis paigaldamiseks"),
        ("anna teada, kui aruanne on saatmiseks valmis", "aruanne on saatmiseks valmis"),
        ("anna teada kui fail on valmis ja saada", "fail on valmis ja saada"),
        ("ütle mulle, kui leht on valmis avaldamiseks", "leht on valmis avaldamiseks"),
        ("anna teada, kui eksport on valmis, et saaksin selle saata", "eksport on valmis"),
        ("anna mulle teada, kui kinnitatud tellimus on kohal", "kinnitatud tellimus on kohal"),
        ("teavita mind, kui ebaõnnestunud ehitus on valmis", "ebaõnnestunud ehitus on valmis"),
        ("anna teada, kui allalaadimine ja kogu paigaldus on valmis", "allalaadimine ja kogu paigaldus on valmis"),
        ("anna märku, kui valmis video on üles laaditud", "valmis video on üles laaditud"),
        ("saada mulle teade, kui ehitus on valmis", "ehitus on valmis"),
        ("anna teada kohe kui eksport on valmis", "eksport on valmis"),
        ("anna teada, kui kõik allalaadimised lõppevad", "kõik allalaadimised lõppevad"),
    ])
    func askedToTellItOnlyTells(text: String, condition: String) {
        guard case .watch(let watch)? = LaterFixture.parse(text) else { Issue.record("not a watch: \(text)"); return }
        #expect(watch.condition == condition)
        #expect(watch.followUp == nil && watch.reminder == nil, "\(text): \(watch)")
    }

    /// What to be reminded of is said when the time comes. It is never done.
    @Test(arguments: [
        ("remind me when the build is done to email Anna", "the build is done", "email Anna"),
        ("remind me when the export finishes to send it to my boss", "the export finishes", "send it to my boss"),
        ("remind me when the upload is complete, to delete the old files", "the upload is complete", "delete the old files"),
        ("when the build is done, remind me to merge it", "the build is done", "merge it"),
        ("kui eksport on valmis, tuleta mulle meelde see Annale saata", "eksport on valmis", "see Annale saata"),
        ("kui ehitus on valmis tuleta meelde logi vaadata", "ehitus on valmis", "logi vaadata"),
        ("remind me once the export is done that I have to call Anna", "the export is done", "I have to call Anna"),
    ])
    func aReminderIsToldAndNotDone(text: String, condition: String, reminder: String) {
        #expect(LaterFixture.parse(text) == .watch(WatchRequest(condition: condition, reminder: reminder, estonian: text.contains("kui"))))
    }

    /// A second sentence that isn't more to do isn't part of what is waited for.
    @Test(arguments: ["Tell me when the build is done. What's the weather like?", "Open the log. Close the window when it's done.", "Anna teada, kui ehitus on valmis. Mis ilm homme on?"])
    func aSentenceThatIsNotReadIsTheBrains(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text)")
    }

    /// What to do then has a time of its own: at once would be wrong.
    @Test(arguments: [
        "when the export is done, send it to Anna tomorrow at nine", "when the build is done, open the log in 10 minutes", "tell me when the export is done and open the folder tomorrow at nine",
        "open the log tomorrow at nine when the build is done", "kui ehitus on valmis, ava logi homme kell üheksa",
    ])
    func aFollowUpWithItsOwnTimeIsTheBrains(text: String) {
        #expect(LaterFixture.parse(text) == nil, "\(text)")
    }

    /// More to do, in so many words, is done as before.
    @Test(arguments: [
        ("tell me when the export finishes and open the folder", "the export finishes", "open the folder"),
        ("tell me when the PR is ready to merge, then merge it", "the PR is ready to merge", "merge it"),
        ("tell me when the export finishes and open the finished file", "the export finishes", "open the finished file"),
        ("let me know when Anna answers and read me the reply", "Anna answers", "read me the reply"),
        ("when the PR is ready to merge, merge it", "the PR is ready to merge", "merge it"),
        ("when the online order is ready, open the receipt", "the online order is ready", "open the receipt"),
        ("when the upload is done and sync finishes, open the log", "the upload is done and sync finishes", "open the log"),
        ("when all uploads finish close Safari", "all uploads finish", "close Safari"),
        ("when the build is done, tell me and open the log", "the build is done", "open the log"),
        ("Tell me when the PR is ready to merge. Merge it then.", "the PR is ready to merge", "Merge it then"),
        ("tell me when everything is done and shut down the Mac", "everything is done", "shut down the Mac"),
        ("when everything is done shut down the Mac", "everything is done", "shut down the Mac"),
        ("when Anna replies, book a table for Friday at seven", "Anna replies", "book a table for Friday at seven"),
        ("kui ehitus on valmis, anna teada ja ava logi", "ehitus on valmis", "ava logi"),
        ("when the build is finally done open the log", "the build is finally done", "open the log"),
        ("turn on the lights when the export is done", "the export is done", "turn on the lights"),
        ("anna teada, kui eksport on valmis, ja ava kaust", "eksport on valmis", "ava kaust"),
        ("kui kogu ehitus on valmis ava logi", "kogu ehitus on valmis", "ava logi"),
        ("kui uuendus on valmis, paigalda see", "uuendus on valmis", "paigalda see"),
        ("kui allalaadimine ja kogu paigaldus on valmis, ava logi", "allalaadimine ja kogu paigaldus on valmis", "ava logi"),
    ])
    func whatElseWasAskedForIsDone(text: String, condition: String, followUp: String) {
        guard case .watch(let watch)? = LaterFixture.parse(text) else { Issue.record("not a watch: \(text)"); return }
        #expect(watch.condition == condition && watch.followUp == followUp && watch.reminder == nil, "\(text): \(watch)")
    }

    /// Questions about a time, corrections of the task, and what one task does in one go.
    @Test(arguments: [
        "tell me when the meeting is", "tell me when the shop opens", "tell me when my flight leaves", "tell me when to stop", "tell me when you're done",
        "tell me when Anna's birthday is", "let me know if you can open Mail", "let me know if it's ready", "let me know what Anna said",
        "when does the build finish", "when is the meeting done", "when will the export be ready?", "when I say so, close the window",
        "when you're done, open Notes", "when the page loads, click Sign in", "when the dialog appears, click OK", "when I snap, send the draft",
        "tell me when the movie ends", "tell me when the online shop opens", "when the failed build opens the log", "tell me a joke", "tell Anna when the export finishes", "tell me the time", "click Save when the page is loaded",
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

    /// With a task of Superdive's own running, that is what is to be done.
    static let aboutTheTask = [
        "tell me when it's done", "let me know when it's done", "tell me when it's finished", "let me know when it's finished", "tell me when it is done", "tell me when that's done", "tell me when this is ready",
        "notify me when it finishes", "ping me once it's done", "tell me when it's all done", "let me know as soon as it's done", "tell me when you're done", "let me know when you're finished", "tell me when you've finished",
        "let me know when the task is done", "let me know when done", "let me know if it fails", "when it's done, tell me", "when it's done tell me", "when you're done, let me know", "once you're finished let me know",
        "ütle mulle, kui see on valmis", "ütle, kui valmis", "anna teada, kui see on tehtud", "anna teada, kui oled valmis", "ütle mulle kui sa oled lõpetanud", "teata, kui see lõppeb", "kui see on valmis, anna teada", "kui oled valmis, ütle mulle",
        "tell me when it's done or failed", "tell me when your task is done", "anna teada, kui see läbi kukub", "anna teada, kui see on valmis või ebaõnnestus",
        "let me know when it's done, I'll be in the kitchen", "tell me when it's done, okay?", "tell me when the task is done or if it fails", "ütle mulle, kui see valmis on, ma lähen kööki",
    ]

    @Test(arguments: aboutTheTask)
    func whatIsDoneDuringATaskIsTheTask(text: String) {
        let command = LaterFixture.parse(text, taskRunning: true)
        if case .watch(let watch)? = command { Issue.record("\(text): watches a window until “\(watch.condition)”") }
        #expect(command == .tellOfTask(reminder: nil, estonian: text.contains("kui") || text.contains("teada")), "\(text): \(String(describing: command))")
    }

    /// Something else that is named, and the same words with nothing running, are a watch as before.
    @Test(arguments: [("tell me when the export finishes", true), ("tell me when it's uploaded", true), ("let me know when everything is done", true), ("anna teada, kui eksport on valmis", true), ("let me know when Anna replies", true),
                      ("tell me when it's done", false), ("let me know when it's finished", false), ("ütle mulle, kui see on valmis", false), ("when it's done, open the log", false)])
    func whatElseIsWaitedForIsWatched(text: String, taskRunning: Bool) {
        guard case .watch? = LaterFixture.parse(text, taskRunning: taskRunning) else { Issue.record("not a watch: \(text)"); return }
    }

    @Test func whatToBeRemindedOfThenIsKept() {
        #expect(LaterFixture.parse("remind me when it's done to call Anna", taskRunning: true) == .tellOfTask(reminder: "call Anna", estonian: false))
        #expect(LaterFixture.parse("when you're done, remind me to call Anna", taskRunning: true) == .tellOfTask(reminder: "call Anna", estonian: false))
        #expect(LaterFixture.parse("kui see on valmis, tuleta mulle meelde Annale helistada", taskRunning: true) == .tellOfTask(reminder: "Annale helistada", estonian: true))
    }

    /// More to do once the task is done is a correction of it.
    @Test(arguments: ["when it's done, close the window", "tell me when it's done and close the window", "tell me when it's done and how it went", "tell me when you're done, close the window", "let me know if it's done", "kui see on valmis, sulge aken", "when you're done, open Notes"])
    func moreToDoIsACorrectionOfTheTask(text: String) { #expect(LaterFixture.parse(text, taskRunning: true) == nil, "\(text)") }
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

    /// "Stop doing it every Friday" is for good. It needs a schedule that all of it fits.
    @Test(arguments: [
        ("stop doing my weekly report every Friday", 0), ("stop doing the report every Friday at four", 0), ("don't do my weekly report every Friday any more", 0), ("stop doing the weekly report", 0), ("don't do the report any more", 0), ("stop doing the report on Fridays", 0),
        ("stop opening Calendar every weekday", 1), ("stop opening Calendar every weekday at nine", 1), ("don't open Calendar every weekday morning", 1), ("Stop opening Calendar every morning.", 1), ("cancel opening Calendar every weekday", 1),
        ("ära tee enam igal reedel reporti", 0), ("ära tee reporti igal reedel", 0), ("lõpeta reporti tegemine igal reedel", 0),
    ])
    func whatComesBackIsCalledOffForGood(text: String, index: Int) {
        #expect(LaterFixture.parse(text, book: Self.book) == .cancel(schedules: [[Self.report, Self.calendarOpen][index].id], watches: [], estonian: text.contains("reporti")), "\(text): \(String(describing: LaterFixture.parse(text, book: Self.book)))")
    }

    /// "Weekly" is part of its name. Without "every" or "any more", and with "this week", it is about this time: nothing goes for good.
    @Test(arguments: ["don't do my weekly report", "don't do the weekly report", "Don't do the weekly report now.", "ära tee weekly reporti", "stop doing the weekly report this week", "stop doing my weekly report for now", "stop doing the weekly report this Friday"])
    func notDoingItByItsNameDeletesNothing(text: String) {
        for taskRunning in [false, true] { #expect(LaterFixture.parse(text, book: Self.book, taskRunning: taskRunning) == nil, "\(text): \(String(describing: LaterFixture.parse(text, book: Self.book, taskRunning: taskRunning)))") }
    }

    @Test func callingOffWhatEveryFridayHasAsksWhich() {
        #expect(LaterFixture.parse("stop doing that every Friday", book: Self.book) == .whichOne([Self.report.id, Self.notes.id], estonian: false))
    }

    /// Something else that comes back, one of another time, and something to do each time.
    @Test(arguments: ["stop opening Mail every morning", "stop doing my weekly report every Monday", "stop opening Calendar every evening", "don't open the door every Friday", "lõpeta Maili avamine igal hommikul", "ära ava Slacki igal reedel", "stop opening Notes"])
    func whatFitsNoScheduleIsTheBrains(text: String) { #expect(LaterFixture.parse(text, book: Self.book) == nil, "\(text): \(String(describing: LaterFixture.parse(text, book: Self.book)))") }

    @Test func stoppingSomethingEachTimeIsStillASchedule() {
        var book = Self.book
        book.add(Schedule(request: "play the music", when: .every(.daily(hour: 22, minute: 0)), createdAt: LaterFixture.now))
        #expect(LaterFixture.parse("stop the music every night at ten", book: book) == .schedule(request: "stop the music", when: .every(.daily(hour: 22, minute: 0)), estonian: false))
        guard case .cancel? = LaterFixture.parse("stop playing the music every night", book: book) else { Issue.record("not called off"); return }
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
