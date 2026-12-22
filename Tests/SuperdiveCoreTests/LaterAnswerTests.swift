import Foundation
import Testing
@testable import SuperdiveCore

/// What is said to a schedule that counts down. Now is Tuesday, 22 December 2026, 14:00:20.
@Suite struct LaterAnswerTests {
    private func answer(_ text: String) -> LaterAnswer? { LaterAnswer(text, now: LaterFixture.now, calendar: LaterFixture.calendar) }

    /// Not this time, and for a one-time schedule never.
    @Test(arguments: [
        "Stop.", "stop", "Cancel", "Superdive, stop", "Hey Superdive, cancel that", "No.", "no no", "No, stop.", "No, skip it", "Skip.", "skip this one, please", "no thank you", "Don’t.",
        "don't start it", "Superdive, no", "never mind", "abort", "don't do that", "Don't do that!", "no, don't do that", "no, don't", "do not start it", "not today", "skip it today", "cancel this", "cancel this one",
        "not this time", "no need", "nope", "leave it", "forget it", "drop it", "no way", "I don't want it", "I don't want to", "no, I'm busy", "Stop, I'm in a meeting", "never", "skip it, thanks", "not tonight",
        "Peata", "peata see", "Tühista.", "Ei.", "ei aitäh", "jäta vahele", "jäta see vahele, palun", "ära tee", "ära alusta", "ei, jäta vahele", "lõpeta", "katkesta", "ei ole vaja", "pole vaja",
        "Ei, ära tee.", "ei ära tee", "ära tee seda", "ei, ära tee seda", "jäta täna vahele", "jäta see täna vahele", "mitte täna", "mitte seekord", "jäta ära", "ei tee", "ma ei taha", "ei taha", "tühista see",
        "ära käivita seda", "ei, mul on koosolek", "ära tee täna",
        "Don't! Stop!", "No, don't, stop.", "stop, not today", "don't start it, skip it", "don't start it skip it", "no, I'll do it myself", "ära, jäta vahele", "ära tee jäta vahele", "ära alusta, jäta ära",
        "jäta täna ära", "ei täna", "täna ei", "ma ei jõua täna", "tänan, ei ole vaja", "pole vaja, tänan", "täna pole vaja", "seda pole vaja", "not needed", "not needed today", "no need today", "no need for it", "no need for that", "peatu", "jäta järele",
    ])
    func skips(text: String) { #expect(answer(text) == .skip, "\(text): \(String(describing: answer(text)))") }

    /// Later, and not never.
    @Test(arguments: [
        "Wait!", "wait a second", "hold on", "pause", "no wait", "Not now", "not now, thanks", "Not right now.", "no, not right now", "not just now", "not yet", "don't start now", "don't start it yet", "don't do it now",
        "Later.", "maybe later", "not now, later", "do it later", "start it later", "leave it for later", "skip it for now", "put it off", "snooze", "not at the moment", "not now, I'm in a meeting", "Not now I'm on a call",
        "sorry, not now", "I don't want it now", "later today", "not right now, sorry",
        "oota", "oota hetk", "Superdive, oota", "ei praegu", "Mitte praegu", "praegu ei", "praegu mitte", "ära praegu tee", "ära tee praegu", "ära veel alusta", "mitte veel", "Hiljem.", "tee hiljem", "tee seda hiljem",
        "not now, I'll do it myself", "stop, not now", "wait a few minutes", "oota paar minutit", "I'm busy", "I can't right now", "not a good time", "hold off", "wait a bit", "wait a little longer", "give me a moment",
        "oota natuke", "oota veel natuke", "anna mulle natuke aega", "oota, mitte praegu", "jäta praegu vahele", "praegu ei saa", "ma ei saa praegu", "praegu ei sobi", "mul pole aega", "praegu pole aega", "teeme hiljem",
        "veidi hiljem", "ei, hiljem", "mitte praegu, mul on koosolek", "lükka edasi", "lükka see edasi", "ma ei taha praegu", "võib-olla hiljem", "mitte nüüd", "ei, mitte praegu", "jäta hiljemaks", "praegu pole vaja", "ei ole praegu vaja", "praegu ei ole vaja", "not needed now", "no need right now",
    ])
    func putsOff(text: String) { #expect(answer(text) == .later(until: nil), "\(text): \(String(describing: answer(text)))") }

    /// A time that was said counts.
    @Test(arguments: [
        ("not now, in an hour", 3600.0), ("wait ten minutes", 600), ("wait for ten minutes", 600), ("no, in half an hour", 1800), ("start it in 20 minutes", 1200), ("do it in two hours", 7200),
        ("give me five minutes", 300), ("later, in an hour", 3600), ("not now, do it in an hour", 3600),
        ("oota kümme minutit", 600), ("mitte praegu, tunni pärast", 3600), ("tee poole tunni pärast", 1800), ("oota pool tundi", 1800), ("ei, tunni aja pärast", 3600), ("tee seda tunni pärast", 3600),
        ("do it tomorrow", 86400), ("not now, tomorrow", 86400), ("tee homme", 86400), ("mitte täna, tee homme", 86400),
        ("ten more minutes", 600), ("another ten minutes", 600), ("postpone it by an hour", 3600), ("snooze for ten minutes", 600), ("push it back an hour", 3600), ("ask me again in an hour", 3600),
        ("not now, remind me in an hour", 3600), ("maybe tomorrow", 86400), ("make it tomorrow", 86400), ("veel kümme minutit", 600), ("lükka kümme minutit edasi", 600), ("lükka see tunni võrra edasi", 3600),
        ("lükka homseks", 86400), ("oota homseni", 86400), ("teeme homme", 86400), ("pigem homme", 86400), ("oota kella viieni", 10780), ("oota viieni", 10780), ("lükka viieks", 10780),
        ("not now, tonight", 17980), ("mitte praegu, õhtul", 17980), ("no, wait ten minutes", 600), ("wait a couple of hours", 7200), ("oota paar tundi", 7200), ("oota tund aega", 3600),
        ("wait until five", 10780), ("start it at five", 10780), ("alusta kell viis", 10780), ("no, tomorrow at nine", 68380),
        ("wait, do it tomorrow", 86400), ("oota, tee homme", 86400),
    ])
    func putsOffUntil(text: String, seconds: Double) {
        #expect(answer(text) == .later(until: LaterFixture.now + seconds), "\(text): \(String(describing: answer(text)))")
    }

    /// "Don't skip it" is the opposite of "skip it".
    @Test(arguments: ["start now", "Do it now.", "go", "Superdive, start now", "alusta kohe", "tee kohe", "start it", "run it now", "käivita kohe",
                      "don't skip it", "Don't stop.", "no, don't cancel it", "never skip", "don't wait", "ära jäta vahele", "ära tühista", "ära peata seda", "ära peatu", "ära oota"])
    func starts(text: String) { #expect(answer(text) == .start, "\(text)") }

    /// "Tee ära" is "get it done", and "ära tee" is "don't": the word refuses only in front of what it refuses.
    @Test(arguments: [
        "tee ära", "Tee ära!", "tee see ära", "tee seda ära", "tee kohe ära", "tee see kohe ära", "tee ära kohe", "tee nüüd ära", "käivita kohe ära", "käivita see ära", "alusta kohe ära", "kohe tee ära",
        "jah, tee ära", "okei, tee ära", "palun tee see ära", "Superdive, tee ära", "tee täna ära", "ei, tee ära", "tee ära, ära oota", "tee kohe ära, palun", "teeme ära",
        "no tee ära", "tee see lihtsalt ära", "do it right now", "start it right now", "start right away", "just do it now", "now start it", "yes, start it", "yes, go", "yes, do it now", "alusta seda kohe", "käivita see kohe", "tee see kohe", "jah, alusta",
        "oota, tee ära", "oota tee ära", "olgu, tee ära", "muidugi, tee ära", "tee kõik ära", "tee need ära", "tee see töö ära", "tee ruttu ära", "tee kiiresti ära",
    ])
    func aYesInAnyOrderStarts(text: String) { #expect(answer(text) == .start, "\(text): \(String(describing: answer(text)))") }

    @Test(arguments: ["ära tee", "ära tee seda", "ära tee seda ära", "jäta ära", "jäta see ära", "ei, ära tee", "ei tee ära", "ära käivita", "ära kohe tee", "täna ära tee", "ära tee täna ära", "Ära!"])
    func inFrontItStillRefuses(text: String) {
        let answer = answer(text)
        #expect(answer != .start && answer != nil, "\(text): \(String(describing: answer))")
    }

    /// Done, but at another time.
    @Test(arguments: [("tee homme ära", 86400.0), ("oota, tee ära homme", 86400), ("tee tunni aja pärast ära", 3600), ("tee see tunni pärast ära", 3600), ("tee õhtul ära", 17980)])
    func doneAtAnotherTimeIsPutOff(text: String, seconds: Double) {
        #expect(answer(text) == .later(until: LaterFixture.now + seconds), "\(text): \(String(describing: answer(text)))")
    }

    @Test(arguments: ["tee hiljem ära", "tee see hiljem ära"])
    func doneLaterIsPutOff(text: String) { #expect(answer(text) == .later(until: nil), "\(text)") }

    /// "This week" is this time, and what isn't needed isn't wanted.
    @Test(arguments: ["skip this week", "not this week", "skip it this week", "I don't need it", "jäta sel nädalal vahele", "ei, seda ei ole vaja"])
    func thisWeekIsThisTime(text: String) { #expect(answer(text) == .skip, "\(text): \(String(describing: answer(text)))") }

    // MARK: By its name

    private func named(_ text: String, _ request: String, estonian: Bool = false) -> LaterAnswer.Named? {
        LaterAnswer.named(text, Schedule(request: request, when: .every(.weekly(days: [6], hour: 16, minute: 0)), estonian: estonian, createdAt: LaterFixture.now), now: LaterFixture.now, calendar: LaterFixture.calendar)
    }

    /// What it does names it too: "don't send it" while it is about to send something.
    @Test(arguments: [
        ("don't send it", "send the report to Anna", LaterAnswer.skip), ("don't send the report", "send the report to Anna", .skip), ("skip sending the report", "send the report to Anna", .skip), ("send it now", "send the report to Anna", .start),
        ("send the report to Anna", "send the report to Anna", .start), ("don't send it yet", "send the report to Anna", .later(until: nil)), ("don't turn off the lights", "turn off the lights", .skip), ("open Mail and reply to Anna", "open Mail and reply to Anna", .start),
        ("no report today", "do my weekly report", .skip), ("I don't need the report this week", "do my weekly report", .skip), ("skip this week's report", "do my weekly report", .skip), ("put the report off", "do my weekly report", .later(until: nil)),
        ("do the report tomorrow", "do my weekly report", .later(until: LaterFixture.now + 86400)),
        ("ära saada", "saada aruanne Annale", .skip), ("ära saada aruannet", "saada aruanne Annale", .skip), ("saada see kohe ära", "saada aruanne Annale", .start), ("jäta aruande saatmine vahele", "saada aruanne Annale", .skip), ("lükka aruanne edasi", "saada aruanne Annale", .later(until: nil)),
        ("ei, aruannet ei ole vaja", "tee nädala aruanne", .skip),
    ])
    func whatItDoesNamesItToo(text: String, request: String, meant: LaterAnswer) {
        #expect(named(text, request, estonian: request.contains("aruanne")) == .answer(meant), "\(text): \(String(describing: named(text, request, estonian: request.contains("aruanne"))))")
    }

    @Test(arguments: [("cancel the weekly report", "do my weekly report"), ("delete the report", "do my weekly report"), ("remove the report from my schedule", "do my weekly report"), ("cancel this schedule", "open Mail"), ("tühista aruanne", "tee nädala aruanne"), ("kustuta see ajastus", "ava Mail")])
    func deletedByItsName(text: String, request: String) { #expect(named(text, request, estonian: text.contains("aruanne") || text.contains("ajastus")) == .delete, "\(text)") }

    /// Something else done with it or to another, a question, and what is about every time.
    @Test(arguments: [
        ("send it to Mark", "send the report to Anna"), ("send it", "send the report to Anna"), ("send the report to Mark", "send the report to Anna"), ("don't send the invoice", "send the report to Anna"), ("what did you send", "send the report to Anna"), ("turn on the lights", "turn off the lights"),
        ("leave the lights on", "turn off the lights"), ("open the report", "do my weekly report"), ("skip the report and open Mail", "do my weekly report"), ("is the report done?", "do my weekly report"), ("no, the report", "do my weekly report"), ("skip the monthly budget", "do my weekly report"),
        ("stop doing the report every Friday", "do my weekly report"), ("delete the report from Finder", "do my weekly report"), ("don't do the report any more", "do my weekly report"), ("play some jazz", "play music"), ("ava aruanne", "tee nädala aruanne"), ("ära tee enam aruannet", "tee nädala aruanne"),
        // Checking the build doesn't start it.
        ("start the build", "check the build"), ("run the tests", "check the tests"), ("käivita ehitus", "kontrolli ehitust"),
    ])
    func moreThanItsNameIsARequest(text: String, request: String) { #expect(named(text, request, estonian: request.contains("aruanne")) == nil, "\(text): \(String(describing: named(text, request)))") }

    @Test(arguments: [("start the weekly report", "do my weekly report"), ("run the tests", "run the tests and send me the results"), ("start the report now", "send the report to Anna")])
    func startedByItsName(text: String, request: String) { #expect(named(text, request) == .answer(.start), "\(text): \(String(describing: named(text, request)))") }

    /// While it runs, "skip" with the name of one thing of several leaves out that one, which is a correction.
    @Test func skippingOneOfSeveralThingsStopsNothing() {
        func stops(_ text: String, _ request: String) -> Bool {
            LaterAnswer.stops(text, Schedule(request: request, when: .every(.daily(hour: 9, minute: 0)), estonian: request.contains("aruanne"), createdAt: LaterFixture.now), calendar: LaterFixture.calendar)
        }
        #expect(!stops("skip the tests", "run the tests and send me the results") && !stops("skip Mail", "open Mail and reply to Anna"))
        #expect(stops("stop the tests", "run the tests and send me the results") && stops("skip the report", "do my weekly report") && stops("skip the schedule", "open Mail and reply to Anna") && stops("peata aruanne", "saada aruanne Annale ja ava Mail"))
    }

    /// The word has more after or before it that makes it a request.
    @Test(arguments: ["tee kohv ära", "saada kiri ära", "tee mul arvuti korda ära", "tee aken lahti ja ära sulge", "do it", "yes", "jah", "tee seda", "yes, open Mail", "jah, ava Mail"])
    func aRequestWithThatWordIsNoAnswer(text: String) { #expect(answer(text) == nil, "\(text): \(String(describing: answer(text)))") }

    /// Anything more than an answer is a request.
    @Test(arguments: [
        "", "no, open Mail", "no problem", "stop the music", "stop watching", "stop all schedules", "cancel the meeting", "cancel the Friday report", "wait for the page to load",
        "wait until it's done, then close it", "skip to the next song", "skip the intro", "skip this song", "next", "not that one", "don't forget the milk", "don't send it to Anna",
        "now", "praegu", "go to apple.com", "go ahead and open Mail", "continue", "start the timer", "leave it open", "pause the video", "hold the shift key",
        "ei tea", "ei, ava Mail", "peata muusika", "oota kuni leht on laetud", "tühista koosolek", "jäta see meelde", "jäta meelde, et mu koer on Pontu",
        "ära kustuta seda", "lõpeta jälgimine", "yes", "open Notes", "no one called", "what's scheduled", "not bad",
        "no, I want you to open Mail", "in an hour", "tomorrow", "homme", "not tomorrow", "in an hour open Mail", "not now, open Mail instead", "what's on right now", "not today's report", "edasi", "do it", "do that again",
        "don't I have a meeting now?", "remind me later to call mum", "tuleta hiljem meelde", "mitte see", "ei see", "ära unusta piima", "stop at five past nine and go", "today", "time", "just that one", "no, the other one", "ei, teine",
        "don't stop the music", "wait for the page", "wait for me", "hold me", "oota mind", "give me the weather", "I'm in a meeting", "jäta tuled põlema", "oota kuni valmis", "on tomorrow", "mitte homme",
        "don't start the timer", "it's not now", "write it later in Notes", "jäta uks lahti", "ära ava Mail'i", "mis praegu on", "mul on seda vaja", "vaja", "I need it now", "ei ole vaja piima", "need to go",
    ])
    func othersAreRequests(text: String) { #expect(answer(text) == nil, "\(text): \(String(describing: answer(text)))") }
}
