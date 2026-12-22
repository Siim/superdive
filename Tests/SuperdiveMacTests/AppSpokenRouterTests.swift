import Foundation
import Synchronization
import Testing
import SuperdiveCore

// What committed sentences do to the task (G7, G16), end to end through `SpokenRouter` with a scripted Jev and a host
// that plays the session. Compiled in through AppUISharedSpokenRouter.swift.

/// Jev's addressee check, answering from a table. `hold` keeps every answer back until `release`.
private actor FakeJev {
    private let scores: [String: Double]
    private(set) var asked: [String] = []
    private(set) var contexts: [AddressContext] = []
    private var holding = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ scores: [String: Double]) { self.scores = scores }

    func hold() { holding = true }

    func release() {
        holding = false
        waiters.forEach { $0.resume() }
        waiters = []
    }

    /// The score for the utterance; nil (Jev couldn't answer) for one the table doesn't have.
    func answer(_ context: AddressContext) async -> Double? {
        asked.append(context.utterance)
        contexts.append(context)
        if holding { await withCheckedContinuation { waiters.append($0) } }
        return scores[context.utterance]
    }
}

private final class TestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

/// Plays the session: a request starts a task, and the test ends it.
@MainActor
private final class FakeHost: SpokenRouterHost {
    var taskRunning = false
    var noTask = true
    var taskPaused = false
    var reviewWaiting = false
    var agentTaskRunning = false
    var speakersMayEcho = false
    var filtersSideTalk = true
    var inCall = false
    var lastRequest: String?
    var lastAnswer: VoiceRouting.ShownAnswer?
    var micStaysOpen = true
    var wordsShowing = ""
    var addressee: (@Sendable (AddressContext) async -> Double?)?
    var runs: [SpokenRun] = []
    var origins: [RequestOrigin] = []
    var calls: [String] = []
    var gateEvents: [(result: DiagnosticVoiceGateResult, probability: Double?)] = []
    /// The card on screen, when voice can answer it.
    var spokenReview: SpokenReview? { didSet { reviewWaiting = spokenReview != nil } }
    var speakersUnprotected = false
    /// A schedule counts down.
    var scheduleStarts = false
    /// The schedule that counts down, for a sentence that names it.
    var schedule: Schedule?
    func answerToSchedule(_ words: String) -> LaterAnswer? {
        if let answer = LaterAnswer(words) { return answer }
        guard let schedule, case .answer(let answer)? = LaterAnswer.named(words, schedule) else { return nil }
        return answer
    }
    /// When Superdive last stopped talking.
    var spokeUntil: ContinuousClock.Instant?
    var answers: [String] = []

    init(jev: FakeJev?) {
        if let jev { addressee = { context in await jev.answer(context) } }
    }

    func addressContext(_ text: String) -> AddressContext { AddressContext(utterance: text, inCall: inCall) }
    func recordVoiceGate(result: DiagnosticVoiceGateResult, probability: Double?, context: AddressContext) {
        gateEvents.append((result, probability))
    }

    func superdiveSpoke(since began: ContinuousClock.Instant) -> Bool { spokeUntil.map { $0 >= began } ?? false }
    func answerReview(_ approved: Bool, request: Int) {
        answers.append("\(approved) \(request)")
        spokenReview = nil
    }
    func stopCountdown() { calls.append("stopCountdown") }
    func skipSchedule() {
        calls.append("skipSchedule")
        scheduleStarts = false
    }
    func putOffSchedule(_ words: String) {
        calls.append("putOffSchedule \(words)")
        scheduleStarts = false
    }

    func stopTask() { calls.append("stopTask") }
    func pauseTask() { calls.append("pauseTask") }
    func resumeTask() { calls.append("resumeTask") }
    func nudgeTask(origin: RequestOrigin) { calls.append("nudgeTask") }
    func heardAddressed() { calls.append("addressed") }
    func discardSpeech() { calls.append("discardSpeech") }
    func closeMic() { calls.append("closeMic") }
    func prepareAhead(_ words: String) { calls.append("prepare \(words)") }
    func dropUnusedPlanAhead() { calls.append("dropPlan") }
    func showNotice(_ message: String) { calls.append("notice \(message)") }
    /// The closed text field, and everything that came back to it.
    var field = ""
    var returned: [String] = []
    func giveBackTyping(_ typed: String) {
        field = typed
        returned.append(typed)
    }
    func takeTypingAgain(_ typed: String) -> Bool {
        guard field == typed else { return false }
        field = ""
        return true
    }

    func runSpoken(_ run: SpokenRun, origin: RequestOrigin) {
        runs.append(run)
        origins.append(origin)
        if case .newTask(let words) = run {
            taskRunning = true
            noTask = false
            lastRequest = words
        }
    }

    /// The task finished by itself.
    func taskDone() {
        taskRunning = false
        noTask = true
    }
}

@MainActor
private func until(_ condition: () async -> Bool) async {
    _ = await Starved.eventually(condition)
}

@MainActor
@Suite struct SpokenRouterTests {
    private let clock = TestClock()
    private let jev = FakeJev([
        "Open Notes.": 0.92,
        "What time is dinner?": 0.12,
        "Press command W.": 0.3,
        "actually make it about snow": 0.9,
        "And make a new note called groceries.": 0.88,
        "open safari and go to apple.com": 0.9,
        "go to apple.com": 0.9,
        "we should ship this on friday": 0.2,
        "open Numbers": 0.92,
    ])
    private let host: FakeHost
    private let router: SpokenRouter

    init() {
        host = FakeHost(jev: jev)
        router = SpokenRouter(now: { [clock] in clock.now })
        router.host = host
    }

    private func say(_ sentence: String, explicit: Bool = false, mode: VoiceMode = .openMic) async {
        router.heard(sentence, explicit: explicit, mode: mode)
        await router.settled()
    }

    @Test func speechToSomeoneElseNeverRuns() async {
        await say("What time is dinner?")
        await say("Press command W.")
        #expect(host.runs.isEmpty, "side talk and a video are ignored")
        #expect(await jev.asked == ["What time is dinner?", "Press command W."])
        await say("Open Notes.")
        #expect(host.runs == [.newTask("Open Notes.")])
    }

    @Test func aSentenceJevCouldntAnswerForIsDroppedWithANotice() async {
        await say("Something Jev never heard of.")
        #expect(host.runs.isEmpty)
        #expect(host.calls.contains("notice \(VoiceRouting.uncheckedNotice)"))
        #expect(!host.calls.contains("notice \(VoiceRouting.needsNameNotice)"), "with a key, nothing says it is missing")
    }

    // MARK: Without a Jev key

    /// Nobody can say whether it was meant for Superdive: what a room says mustn't run. Commands are in here too, as
    /// nothing tells one meant for a colleague, or said by a video, from one meant for Superdive.
    @Test func withoutAJevKeyNothingSaidInTheRoomRuns() async {
        host.addressee = nil
        let room = [
            "What time is dinner?", "Press command W.", "Open Notes.", "we should ship this on friday", "close the door",
            "send it to Anna tomorrow", "delete that file", "go ahead and open Mail", "can you scroll down", "yes",
            "yes approve", "okay", "no, the other one", "I like Superdive", "the superdiver came up", "super, dive in",
            "I told Superdive to do it", "Paneme koosoleku kinni", "ava uks", "mis kell on", "jah", "ei, teine",
            "saada see Annale", "kustuta see ära", "kerime alla", "and then we went home", "actually make it about snow",
            "stop the car", "wait for me outside", "continue to checkout", "resume the video",
        ]
        for sentence in room {
            await say(sentence)
            #expect(host.runs.isEmpty, "\(sentence)")
            host.runs = []
        }
        #expect(host.calls.filter { $0 == "notice \(VoiceRouting.needsNameNotice)" }.count == 1, "says why, once")
        #expect(host.calls.filter { $0.hasPrefix("notice") }.count == 1)
        #expect(host.gateEvents.map(\.result) == Array(repeating: .droppedUnchecked, count: room.count))
        #expect(await jev.asked.isEmpty)

        // The next time the mic opens, it says so again.
        router.stopPressed()
        clock.advance(.seconds(2))
        await say("Press command W.")
        #expect(host.calls.filter { $0 == "notice \(VoiceRouting.needsNameNotice)" }.count == 2)
    }

    @Test func withoutAJevKeyTheNameStopWaitAndResumeStillWork() async {
        host.addressee = nil
        await say("Superdive, open Notes")
        #expect(host.runs == [.newTask("open Notes")])
        #expect(!host.calls.contains { $0.hasPrefix("notice") })
        await say("wait")
        #expect(host.calls.contains("pauseTask"))
        host.taskPaused = true
        await say("jätka")
        #expect(host.calls.filter { $0 == "resumeTask" }.count == 1)
        await say("continue")
        #expect(host.calls.filter { $0 == "resumeTask" }.count == 2)
        await say("stop")
        #expect(host.calls.contains("stopTask"))
        #expect(host.runs.count == 1)

        // Told that the name is needed, the name alone runs what it was about.
        host.taskDone()
        host.taskPaused = false
        await say("close this tab")
        #expect(host.runs.count == 1)
        await say("Superdive.")
        #expect(host.runs.last == .newTask("close this tab"))
        // What the user sends with Talk again runs as before.
        host.taskDone()
        await say("scroll down", explicit: true)
        #expect(host.runs.last == .newTask("scroll down"))
    }

    @Test func withoutAJevKeyAFollowUpToWhatWasJustShownRuns() async {
        host.addressee = nil
        host.lastAnswer = ("It is 21 degrees.", clock.now)
        clock.advance(.seconds(4))
        await say("And in Fahrenheit?")
        #expect(host.runs == [.newTask("And in Fahrenheit?")])
        #expect(host.gateEvents.last?.result == .accepted)
        #expect(host.gateEvents.last?.probability == nil)
        host.taskDone()

        clock.advance(.seconds(30))
        await say("And tomorrow?")
        #expect(host.runs.count == 1, "long after, it may be about anything")

        host.lastAnswer = ("Which Anna do you mean?", clock.now)
        clock.advance(.seconds(15))
        await say("Anna Tamm")
        #expect(host.runs.last == .newTask("Anna Tamm"))
        host.taskDone()

        host.lastAnswer = ("Which Anna do you mean?", clock.now)
        host.inCall = true
        await say("the other one")
        #expect(host.runs.count == 2, "never on a call")
        host.inCall = false
        host.speakersMayEcho = true
        await say("the other one")
        #expect(host.runs.count == 2, "nor while a video may be saying it")
    }

    @Test func withoutAJevKeyNothingIsPlannedAheadForTheRoom() async {
        host.addressee = nil
        host.wordsShowing = "open safari and go to apple.com"
        router.steady("open safari and go to apple.com", mode: .openMic)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!host.calls.contains { $0.hasPrefix("prepare") }, "no capture and no Brain for words nobody checked")
        // With the check turned off everything is planned and run, as with a key.
        host.filtersSideTalk = false
        router.steady("open safari and go to apple.com", mode: .openMic)
        #expect(host.calls.contains("prepare open safari and go to apple.com"))
        await say("open safari and go to apple.com")
        #expect(host.runs == [.newTask("open safari and go to apple.com")])
    }

    // MARK: A schedule that counts down

    /// No task runs yet, so there is nothing to stop but the schedule: at once, in every mode, with a Jev key and without.
    @Test func stopAndNoSkipAScheduleThatCountsDown() async {
        let words = ["Stop.", "Cancel", "No.", "Skip", "Superdive, stop", "Don't do that.", "peata", "tühista", "ei", "Ei, ära tee.", "jäta vahele"]
        let later = ["Wait", "Not now.", "Not right now.", "oota", "mitte praegu", "Superdive, not now", "Not now, in an hour."]
        for mode in [VoiceMode.openMic, .wakePhrase, .pushToTalk] {
            for word in words {
                host.scheduleStarts = true
                host.calls = []
                await say(word, mode: mode)
                #expect(host.calls.contains("skipSchedule") && host.calls.contains("addressed"), "\(word) in \(mode)")
            }
            for word in later {
                host.scheduleStarts = true
                host.calls = []
                await say(word, mode: mode)
                #expect(host.calls.contains("putOffSchedule \(word)") && !host.calls.contains("skipSchedule"), "\(word) in \(mode)")
            }
        }
        #expect(host.runs.isEmpty)
        #expect(await jev.asked.isEmpty, "nobody has to say whom it was meant for")
        host.calls = []
        for word in ["Stop.", "Cancel"] { await say(word) }
        #expect(!host.calls.contains("skipSchedule"), "nothing counts down any more")
    }

    /// Called by the name the HUD shows, it is answered as fast. Another name is a request, and a yes goes the way of one.
    @Test func itsNameAnswersAsFast() async {
        host.schedule = Schedule(request: "do my weekly report", when: .every(.weekly(days: [6], hour: 16, minute: 0)), createdAt: .now)
        for mode in [VoiceMode.openMic, .wakePhrase, .pushToTalk] {
            host.scheduleStarts = true
            host.calls = []
            await say("Skip the weekly report.", mode: mode)
            #expect(host.calls.contains("skipSchedule"), "\(mode)")
            host.scheduleStarts = true
            host.calls = []
            await say("Do the report later.", mode: mode)
            #expect(host.calls.contains("putOffSchedule Do the report later."), "\(mode)")
        }
        #expect(await jev.asked.isEmpty && host.runs.isEmpty)
        host.scheduleStarts = true
        host.calls = []
        for sentence in ["Skip the intro.", "Do the report now."] { await say(sentence, mode: .pushToTalk) }
        #expect(!host.calls.contains("skipSchedule"))
        #expect(host.runs.first == .newTask("Skip the intro."))
    }

    /// "I'm busy" may be for a colleague: whom it was meant for is asked first. With the name, or in push to talk, it is not.
    @Test func whyNotNowIsCheckedFirst() async {
        host.scheduleStarts = true
        await say("I'm busy.")
        #expect(!host.calls.contains { $0.hasPrefix("putOffSchedule") } && host.scheduleStarts)
        #expect(await jev.asked.count == 1)
        for (word, mode) in [("Superdive, I'm busy", VoiceMode.openMic), ("mul pole aega", .pushToTalk)] {
            host.scheduleStarts = true
            host.calls = []
            await say(word, mode: mode)
            #expect(host.calls.contains("putOffSchedule \(word)"), "\(word)")
        }
    }

    /// Everything else goes where it always goes, and the schedule waits for it by itself.
    @Test func otherWordsDuringACountdownAreNoAnswer() async {
        host.scheduleStarts = true
        await say("Open Notes.")
        #expect(host.runs == [.newTask("Open Notes.")])
        host.taskDone()
        for sentence in ["What time is dinner?", "stop the car", "no, the other one", "wait for me outside", "ei, teine"] { await say(sentence) }
        #expect(!host.calls.contains("skipSchedule") && host.runs.count == 1)
        // With a task running, "stop" is for the task.
        host.taskRunning = true
        host.noTask = false
        await say("Stop.")
        #expect(host.calls.contains("stopTask") && !host.calls.contains("skipSchedule"))
    }

    /// A film on the speakers says "no" all the time. "Stop" counts whoever says it, as it does for a task.
    @Test func aNoThatMayBeTheSpeakersIsNotTaken() async {
        host.scheduleStarts = true
        host.speakersMayEcho = true
        await say("No.")
        #expect(!host.calls.contains("skipSchedule") && host.calls.contains("notice \(VoiceRouting.speakersNotice)"))
        await say("Superdive, no")
        #expect(host.calls.contains("skipSchedule"))
        for (word, explicit, mode) in [("Stop.", false, VoiceMode.openMic), ("No.", true, .openMic), ("No.", false, .pushToTalk)] {
            host.scheduleStarts = true
            host.calls = []
            await say(word, explicit: explicit, mode: mode)
            #expect(host.calls.contains("skipSchedule"), "\(word) \(mode)")
        }
    }

    /// "Open Notes." is still with Jev when "stop" comes: neither runs.
    @Test func stopDuringACountdownDropsWhatIsStillChecked() async {
        await jev.hold()
        host.scheduleStarts = true
        router.heard("Open Notes.", explicit: false, mode: .openMic)
        router.heard("Stop.", explicit: false, mode: .openMic)
        await jev.release()
        await router.settled()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(host.calls.contains("skipSchedule") && host.runs.isEmpty)
    }

    // MARK: "Resume" to a paused task

    /// A paused task in open-mic mode, with a Jev that scores the resume words as given.
    private func paused(_ scores: [String: Double]) async -> (host: FakeHost, router: SpokenRouter, jev: FakeJev) {
        let jev = FakeJev(scores)
        let host = FakeHost(jev: jev)
        host.taskRunning = true
        host.noTask = false
        host.taskPaused = true
        host.lastRequest = "reply to Anna"
        let router = SpokenRouter(now: { [clock] in clock.now })
        router.host = host
        return (host, router, jev)
    }

    @Test func aColleaguesGoAheadDoesntRestartThePausedTask() async {
        let (host, router, jev) = await paused(["go ahead": 0.1, "continue": 0.4, "resume": 0.9, "jätka": 0.95])
        func say(_ words: String) async {
            router.heard(words, explicit: false, mode: .openMic)
            await router.settled()
        }
        await say("go ahead")
        #expect(!host.calls.contains("resumeTask"))
        #expect(host.calls.contains("notice \(VoiceRouting.notAddressedNotice)"), "the user may be waiting for it")
        await say("continue")
        await say("carry on") // Jev couldn't answer.
        #expect(!host.calls.contains("resumeTask"))
        #expect(host.calls.contains("notice \(VoiceRouting.uncheckedNotice)"))
        #expect(host.runs.isEmpty, "and none of them becomes a correction")

        // Said to Superdive it goes on. Jev was told which task waits.
        clock.advance(AddressPolicy.conversationWindow + .seconds(1))
        await say("resume")
        await say("jätka")
        #expect(host.calls.filter { $0 == "resumeTask" }.count == 2)
        let contexts = await jev.contexts
        #expect(contexts.map(\.utterance) == ["go ahead", "continue", "carry on", "resume", "jätka"])
        #expect(contexts.allSatisfy { $0.activeTask == "reply to Anna" && $0.resumesTask })
        #expect(contexts.map(\.amidSideTalk) == [false, true, true, false, false])
    }

    @Test func amidAConversationABareResumeNeedsACertainJev() async {
        let (host, router, _) = await paused(["what time is dinner": 0.05, "go ahead": 0.7, "jätka": 0.95])
        func say(_ words: String) async {
            router.heard(words, explicit: false, mode: .openMic)
            await router.settled()
        }
        await say("what time is dinner")
        clock.advance(.seconds(5))
        await say("go ahead")
        #expect(!host.calls.contains("resumeTask"))
        await say("jätka")
        #expect(host.calls.filter { $0 == "resumeTask" }.count == 1)
        clock.advance(AddressPolicy.conversationWindow + .seconds(1))
        await say("go ahead")
        #expect(host.calls.filter { $0 == "resumeTask" }.count == 2, "the conversation is over")
    }

    @Test func withTheNameOrSentByTheUserResumeIsInstant() async {
        for (words, explicit, mode) in [("Superdive, continue", false, VoiceMode.openMic), ("Superdive, jätka", false, .openMic),
                                        ("continue", true, .openMic), ("continue", false, .pushToTalk),
                                        ("jätka", false, .pushToTalk), ("Superdive, go ahead", false, .wakePhrase)] {
            let (host, router, jev) = await paused([:])
            router.heard(words, explicit: explicit, mode: mode)
            #expect(host.calls.contains("resumeTask"), "\(words): before anything is awaited")
            #expect(await jev.asked.isEmpty, "\(words)")
        }
        // Dropped, the name alone resumes; it never runs "go ahead" as a request.
        let (host, router, _) = await paused(["go ahead": 0.3])
        router.heard("go ahead", explicit: false, mode: .openMic)
        await router.settled()
        #expect(!host.calls.contains("resumeTask"))
        router.heard("Superdive.", explicit: false, mode: .openMic)
        #expect(host.calls.contains("resumeTask"))
        #expect(host.runs.isEmpty)
    }

    @Test func whatHappensWhileJevIsAskedAboutAResumeWins() async {
        func asked(_ meanwhile: (FakeHost, SpokenRouter) -> Void) async -> FakeHost {
            let (host, router, jev) = await paused(["resume": 0.95])
            await jev.hold()
            router.heard("resume", explicit: false, mode: .openMic)
            await until { await jev.asked.count == 1 }
            #expect(!host.calls.contains("resumeTask"))
            meanwhile(host, router)
            await jev.release()
            await router.settled()
            try? await Task.sleep(for: .milliseconds(10))
            return host
        }
        #expect(await asked { _, _ in }.calls.contains("resumeTask"))
        #expect(await !asked { _, router in router.heard("wait", explicit: false, mode: .openMic) }.calls.contains("resumeTask"))
        #expect(await !asked { _, router in router.stopPressed() }.calls.contains("resumeTask"))
        #expect(await !asked { host, _ in host.reviewWaiting = true }.calls.contains("resumeTask"))
        #expect(await !asked { host, _ in host.taskDone() }.calls.contains("resumeTask"))
        #expect(await !asked { host, _ in host.taskPaused = false }.calls.contains("resumeTask"), "resumed already")
    }

    @Test func aResumeIsNotTakenFromTheSpeakersAndNeedsNoCheckWithTheFilterOff() async {
        let (host, router, jev) = await paused(["resume": 0.95])
        host.speakersMayEcho = true
        router.heard("resume", explicit: false, mode: .openMic)
        await router.settled()
        #expect(!host.calls.contains("resumeTask"))
        #expect(host.calls.contains("notice \(VoiceRouting.speakersNotice)"))
        host.speakersMayEcho = false
        host.filtersSideTalk = false
        router.heard("resume", explicit: false, mode: .openMic)
        #expect(host.calls.contains("resumeTask"))
        #expect(await jev.asked.isEmpty)
    }

    @Test func aFollowUpDuringATaskCorrectsItAndKeepsTheRequest() async {
        await say("Open Notes.")
        #expect(host.runs == [.newTask("Open Notes.")])
        await say("actually make it about snow")
        #expect(host.runs.last == .correct("actually make it about snow"), "a correction, not a fresh task")
        host.taskPaused = true
        await say("actually make it about snow")
        #expect(host.runs.last == .correctPaused("actually make it about snow"), "thinking aloud doesn't resume it")
        host.taskPaused = false
        host.reviewWaiting = true
        await say("actually make it about snow")
        #expect(host.runs.count == 3, "a sentence never answers or declines a review card")
        #expect(host.calls.contains("notice \(VoiceRouting.reviewWaitingNotice)"))
    }

    @Test func whatIsSaidDuringAnAgentsTaskIsARequestOfItsOwn() async {
        host.taskRunning = true
        host.noTask = false
        host.agentTaskRunning = true
        for (paused, waits) in [(false, false), (true, false), (false, true)] {
            host.taskRunning = true
            host.taskPaused = paused
            host.reviewWaiting = waits
            host.runs = []
            await say("Open Notes.")
            #expect(host.runs == [.newTask("Open Notes.")], "an agent's card doesn't hold it up either")
        }
        #expect(!host.calls.contains { $0.hasPrefix("notice") })
    }

    @Test func openNotesThenAPauseThenAndMakeANoteIsOneTask() async {
        // The live G7 phrase, split in two by the commit: the second half carries the first task on.
        await say("Open Notes.")
        host.taskDone()
        router.taskEnded(.done("Done."), stopping: false)
        clock.advance(.seconds(2))
        await say("And make a new note called groceries.")
        #expect(host.runs == [.newTask("Open Notes."), .continueLast("And make a new note called groceries.")])
        if case .continueLast(let words) = host.runs.last {
            #expect(Correction.continuation(words) == "And make a new note called groceries.",
                    "continuation sends only the follow-up words, never duplicating the original request")
        }

        // Said while the first half still runs, it is a correction of it.
        let other = FakeHost(jev: jev)
        router.host = other
        await say("Open Notes.")
        await say("And make a new note called groceries.")
        #expect(other.runs == [.newTask("Open Notes."), .correct("And make a new note called groceries.")])
    }

    @Test func nothingCarriesOnATaskThatWasStopped() async {
        await say("Open Notes.")
        host.taskDone()
        router.taskEnded(.done("Done."), stopping: true)
        clock.advance(.seconds(2))
        await say("And make a new note called groceries.")
        #expect(host.runs.last == .newTask("And make a new note called groceries."))
    }

    @Test func stopKeepsTheOpenMicWhenThereIsATaskToStop() {
        host.taskRunning = true
        router.stopPressed()
        #expect(host.calls == ["discardSpeech"], "Stop is for the task; the open mic listens on")
        host.calls = []
        host.taskRunning = false
        router.stopPressed()
        #expect(host.calls == ["closeMic"], "with nothing to stop, Stop closes the mic")
        host.calls = []
        host.taskRunning = true
        host.micStaysOpen = false
        router.stopPressed()
        #expect(host.calls == ["closeMic"], "push to talk")
    }

    @Test func aSentenceCommittedJustAfterStopWasSaidBeforeIt() async {
        router.stopPressed()
        clock.advance(.milliseconds(200))
        await say("Open Notes.", explicit: true)
        #expect(host.runs.isEmpty)
        clock.advance(.milliseconds(500))
        await say("Open Notes.", explicit: true)
        #expect(host.runs == [.newTask("Open Notes.")])
    }

    @Test func stopDropsSentencesStillBeingChecked() async {
        await jev.hold()
        router.heard("Open Notes.", explicit: false, mode: .openMic)
        await until { await jev.asked.count == 1 }
        router.stopPressed()
        await jev.release()
        await router.settled()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(host.runs.isEmpty, "nothing said before Stop acts after it")
    }

    @Test func aSentenceSentWithTalkAgainWaitsForTheOnesBeforeIt() async {
        await jev.hold()
        router.heard("Open Notes.", explicit: false, mode: .openMic)
        await until { await jev.asked.count == 1 }
        router.heard("and make a list called groceries", explicit: true, mode: .openMic)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(host.runs.isEmpty, "it doesn't overtake the sentence being checked")
        await jev.release()
        await router.settled()
        #expect(host.runs == [.newTask("Open Notes."), .correct("and make a list called groceries")])
        #expect(await jev.asked == ["Open Notes."], "what the user sent isn't checked")
    }

    @Test func theModeOfTheSessionDecides() async {
        await say("we should ship this on friday", mode: .pushToTalk)
        #expect(host.runs == [.newTask("we should ship this on friday")], "push to talk runs what was said")
        #expect(await jev.asked.isEmpty)
        let other = FakeHost(jev: jev)
        router.host = other
        await say("we should ship this on friday", mode: .openMic)
        #expect(other.runs.isEmpty, "the open mic checks it first")
    }

    @Test func theOpenMicPlansAheadOnlyForWordsSaidToSuperdive() async {
        host.wordsShowing = "we should ship this on friday"
        router.steady("we should ship this on friday", mode: .openMic)
        await until { await jev.asked.count == 1 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!host.calls.contains { $0.hasPrefix("prepare") }, "side talk never starts capture or the Brain")

        await jev.hold()
        host.wordsShowing = "open safari and go to apple.com"
        router.steady("open safari and go to apple.com", mode: .openMic)
        await until { await jev.asked.count == 2 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!host.calls.contains { $0.hasPrefix("prepare") }, "not before Jev has answered")
        await jev.release()
        await until { host.calls.contains("prepare open safari and go to apple.com") }
        #expect(host.calls.contains("prepare open safari and go to apple.com"))

        // Push to talk plans at once.
        router.steady("open notes and make a note", mode: .pushToTalk)
        #expect(host.calls.last == "prepare open notes and make a note")
    }

    @Test func theOpenMicPreparesAStablePrefixEvenAsTheUserKeepsExtendingIt() async {
        await jev.hold()
        host.wordsShowing = "open Numbers"
        router.steady("open Numbers", mode: .openMic)
        await until { await jev.asked.count == 1 }
        // User kept speaking while Jev answered: still extends the prefix, so prepareAhead still fires.
        host.wordsShowing = "open Numbers and make a table"
        await jev.release()
        await until { host.calls.contains("prepare open Numbers") }
        #expect(host.calls.contains("prepare open Numbers"))

        // If speech contradicted the prefix while Jev answered, prepareAhead must not fire.
        router.wordsLost()
        host.calls = []
        await jev.hold()
        host.wordsShowing = "open Numbers"
        router.steady("open Numbers", mode: .openMic)
        await until { await jev.asked.count == 2 }
        host.wordsShowing = "open Notes instead"
        await jev.release()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!host.calls.contains { $0.hasPrefix("prepare") })

        // Explicit live contradiction drops any unused plan made ahead.
        router.speculationContradicted()
        #expect(host.calls.contains("dropPlan"))
    }

    @Test func aDraftCarriedIntoVoiceGoesInFrontOrComesBackUnused() async {
        router.carry("reply to Anna")
        #expect(router.draft == "reply to Anna")
        await say("that I'll be ten minutes late", explicit: true)
        #expect(host.runs == [.newTask("reply to Anna that I'll be ten minutes late")])
        #expect(router.sessionEnded() == nil, "used up")

        router.carry("reply to Anna")
        #expect(router.sessionEnded() == "reply to Anna", "the mic failed or closed for silence: back to the field")
        #expect(router.sessionEnded() == nil)

        router.carry("reply to Anna")
        router.stopPressed()
        #expect(router.sessionEnded() == nil, "Stop drops it")
        router.carry("reply to Anna")
        router.cutOff()
        #expect(router.sessionEnded() == nil, "so do mute and the screen locking")
    }

    @Test func aSentenceStillBeingCheckedWhenItsDraftComesBackDoesntRun() async {
        router.carry("open safari and")
        await jev.hold()
        router.heard("go to apple.com", explicit: false, mode: .openMic)
        await until { await jev.asked.count == 1 }
        // The session ends on its own (it failed, or closed for silence) before Jev answers.
        #expect(router.sessionEnded() == "open safari and")
        await jev.release()
        await router.settled()
        #expect(host.runs.isEmpty, "not the words without the draft that went back to the field")
    }

    /// What was typed before Talk goes with the sentence after it. One that isn't taken, or is for something else, leaves it
    /// to the text field, and the next one runs without it.
    @Test func aDraftNeverGoesWithALaterSentence() async {
        let cases: [(sentence: String, mode: VoiceMode, set: @MainActor (FakeHost) -> Void)] = [
            ("What time is dinner?", .openMic, { _ in }), ("Press command W.", .openMic, { _ in }),
            ("Something Jev never heard of.", .openMic, { _ in }), ("Open Notes.", .openMic, { $0.speakersMayEcho = true }),
            ("that I'm late", .openMic, { $0.addressee = nil }), ("Stop.", .openMic, { _ in }),
            ("that I'm late", .wakePhrase, { _ in }), ("Open Notes.", .openMic, { $0.taskRunning = true; $0.reviewWaiting = true }),
            ("wait", .pushToTalk, { $0.taskRunning = true }), ("oota", .openMic, { $0.taskRunning = true }),
            ("resume", .pushToTalk, { $0.taskRunning = true; $0.taskPaused = true }),
            ("continue", .pushToTalk, { $0.taskRunning = true }), ("Stop.", .openMic, { $0.scheduleStarts = true }),
        ]
        for (sentence, mode, set) in cases {
            let host = FakeHost(jev: jev), router = SpokenRouter(now: { [clock] in clock.now })
            router.host = host
            set(host)
            router.carry("reply to Anna")
            router.heard(sentence, explicit: false, mode: mode)
            await router.settled()
            #expect(host.runs.isEmpty && router.draft.isEmpty && host.returned == ["reply to Anna"], "\(sentence) in \(mode)")
            host.taskDone()
            host.taskPaused = false
            host.reviewWaiting = false
            router.heard("open Safari", explicit: true, mode: .pushToTalk)
            await router.settled()
            #expect(host.runs == [.newTask("open Safari")], "after \(sentence)")
        }
    }

    /// While Jev is asked about the sentence it was typed for, the draft is still that one's: not the next one's, nor lost
    /// with a check that is called off.
    @Test func aDraftStaysWithTheSentenceBeingChecked() async {
        for cancels in [false, true] {
            let host = FakeHost(jev: jev), router = SpokenRouter(now: { [clock] in clock.now })
            router.host = host
            let before = await jev.asked.count
            await jev.hold()
            router.carry("reply to Anna")
            router.heard("What time is dinner?", explicit: false, mode: .openMic)
            await until { await jev.asked.count > before }
            #expect(router.draft == "reply to Anna" && host.returned.isEmpty)
            router.heard(cancels ? "stop" : "open Safari", explicit: true, mode: .openMic)
            await jev.release()
            await router.settled()
            #expect(host.returned == ["reply to Anna"] && host.runs == (cancels ? [] : [.newTask("open Safari")]))
        }
    }

    /// "Superdive" runs the sentence it had ignored as it was meant, with what was typed for it. Not once that has changed.
    @Test func theNameRunsAnIgnoredSentenceWithItsDraft() async {
        for changes in [false, true] {
            let host = FakeHost(jev: jev), router = SpokenRouter(now: { [clock] in clock.now })
            router.host = host
            router.carry("reply to Anna")
            router.heard("Press command W.", explicit: false, mode: .openMic)
            await router.settled()
            #expect(host.field == "reply to Anna")
            if changes { host.field = "reply to Mart" }
            router.heard("Superdive.", explicit: false, mode: .openMic)
            await router.settled()
            #expect(host.runs == [.newTask(changes ? "Press command W." : "reply to Anna Press command W.")])
            #expect(host.field == (changes ? "reply to Mart" : ""), "gone with what was sent")
        }
    }

    /// "No" and "I'm busy" can be the end of what was typed. "Stop" and "wait" never are.
    @Test func aDraftTakesANoDuringACountdown() async {
        for (words, runs, call) in [("no", true, ""), ("I'm busy", true, ""), ("stop", false, "skipSchedule"), ("oota", false, "putOffSchedule oota")] {
            let host = FakeHost(jev: jev), router = SpokenRouter(now: { [clock] in clock.now })
            router.host = host
            host.scheduleStarts = true
            router.carry("tell Anna")
            router.heard(words, explicit: false, mode: .pushToTalk)
            await router.settled()
            #expect(host.runs == (runs ? [.newTask("tell Anna \(words)")] : []), "\(words)")
            #expect(host.returned == (runs ? [] : ["tell Anna"]) && (call.isEmpty || host.calls.contains(call)), "\(words)")
        }
    }

    @Test func aSentenceSaidWhileAReviewWaitedNeverRunsEvenOnceTheReviewIsDeclined() async {
        await say("Open Notes.")
        host.reviewWaiting = true
        await jev.hold()
        router.heard("actually make it about snow", explicit: false, mode: .openMic)
        await until { await jev.asked.count == 2 }
        // The user declines the review, which ends the task, before Jev answers.
        host.reviewWaiting = false
        host.taskDone()
        router.taskEnded(.stopped("Stopped."), stopping: false)
        await jev.release()
        await router.settled()
        #expect(host.runs == [.newTask("Open Notes.")], "it never becomes a fresh task")
        #expect(host.calls.contains("notice \(VoiceRouting.reviewWaitingNotice)"))
    }

    @Test func whileTheSpeakersPlayUnprotectedTheOpenMicTakesNothingOnItsOwn() async {
        host.speakersMayEcho = true
        await say("Open Notes.")
        #expect(host.runs.isEmpty, "a video saying it on the speakers mustn't start a task")
        #expect(host.calls.contains("notice \(VoiceRouting.speakersNotice)"))
        #expect(await jev.asked.isEmpty)
        await say("Open Notes.", explicit: true)
        #expect(host.runs == [.newTask("Open Notes.")], "what the user sends still runs")
    }

    @Test func whileTheSpeakersPlayUnprotectedNothingIsPlannedAhead() async {
        host.speakersMayEcho = true
        host.wordsShowing = "open safari and go to apple.com"
        router.steady("open safari and go to apple.com", mode: .openMic)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await jev.asked.isEmpty, "words that won't run on their own aren't checked ahead")

        // The speakers start while Jev answers: the screen isn't captured for them either.
        host.speakersMayEcho = false
        await jev.hold()
        router.steady("open safari and go to apple.com", mode: .openMic)
        await until { await jev.asked.count == 1 }
        host.speakersMayEcho = true
        await jev.release()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!host.calls.contains { $0.hasPrefix("prepare") }, "a video never starts capture or the Brain")
    }

    @Test func voiceProvenanceSeparatesPushToTalkFromOpenMicAndWakePhrase() async {
        await say("Open Notes.", mode: .pushToTalk)
        host.taskDone()
        await say("Open Notes.", mode: .openMic)
        host.taskDone()
        await say("Open Notes.", explicit: true, mode: .openMic)
        host.taskDone()
        await say("Superdive, open Notes", mode: .wakePhrase)
        #expect(host.origins == [.pushToTalk, .openMic, .openMic, .openMic])
        #expect(VoiceRouting.origin(for: .pushToTalk) == .pushToTalk)
        #expect(VoiceRouting.origin(for: .openMic) == .openMic)
        #expect(VoiceRouting.origin(for: .wakePhrase) == .openMic)
    }

    @Test func forgettingRecentTasksStopsContinuationOfTheLastTask() async {
        await say("Open Notes.")
        host.taskDone()
        router.taskEnded(.done("Done."), stopping: false)
        clock.advance(.seconds(2))
        router.forgetRecentTasks()
        await say("And make a new note called groceries.")
        #expect(host.runs.last == .newTask("And make a new note called groceries."),
                "forgotten task is never continued")
    }

    @Test func openMicWakePhraseRunsWithoutJevAndBorderlineDropShowsNotice() async {
        // Explicit wake phrase in open-mic mode runs directly without waiting on Jev.
        let askedBefore = await jev.asked.count
        await say("Hey Superdive, open Notes", mode: .openMic)
        #expect(host.runs.last == .newTask("open Notes"))
        #expect(await jev.asked.count == askedBefore)

        // Borderline addressee rejection (>= 0.25, below the bar) surfaces a helpful notice instead of silently vanishing.
        let borderlineJev = FakeJev(["scroll down a bit": 0.42, "passing background chat": 0.14])
        let otherHost = FakeHost(jev: borderlineJev)
        let otherRouter = SpokenRouter(now: { [clock] in clock.now })
        otherRouter.host = otherHost

        otherRouter.heard("passing background chat", explicit: false, mode: .openMic)
        await otherRouter.settled()
        #expect(!otherHost.calls.contains("notice \(VoiceRouting.notAddressedNotice)"), "low chatter stays quiet")

        otherRouter.heard("scroll down a bit", explicit: false, mode: .openMic)
        await otherRouter.settled()
        #expect(otherHost.runs.isEmpty)
        #expect(otherHost.calls.contains("notice \(VoiceRouting.notAddressedNotice)"),
                "borderline rejection explains why it didn't run")
    }

    @Test func theNameAloneRunsTheSentenceJustIgnored() async {
        let jev = FakeJev(["scroll down a bit": 0.42, "passing background chat": 0.14, "Superdive.": 0.2])
        let host = FakeHost(jev: jev)
        let router = SpokenRouter(now: { [clock] in clock.now })
        router.host = host
        func say(_ sentence: String) async {
            router.heard(sentence, explicit: false, mode: .openMic)
            await router.settled()
        }
        await say("scroll down a bit")
        #expect(host.runs.isEmpty)
        await say("Hey Super dive.")
        #expect(host.runs == [.newTask("scroll down a bit")])
        #expect(await jev.asked == ["scroll down a bit"], "the name alone needs no check")
        host.taskDone()

        // Once only, not for a sentence that went by without a notice, nor long after, nor after Stop.
        await say("Superdive.")
        await say("passing background chat")
        await say("Superdive.")
        await say("scroll down a bit")
        clock.advance(VoiceRouting.ignoredSentenceWindow + .seconds(1))
        await say("Superdive.")
        await say("scroll down a bit")
        router.stopPressed()
        clock.advance(.seconds(2))
        await say("Superdive.")
        // The speakers may have said the name.
        await say("scroll down a bit")
        host.speakersMayEcho = true
        await say("Superdive.")
        #expect(host.runs.count == 1)
    }

    @Test func jevKnowsTheLastRequestAlsoOnceItsTaskHasEnded() async {
        await say("Open Notes.")
        await say("What time is dinner?")
        host.taskDone()
        await say("What time is dinner?")
        router.forgetRecentTasks()
        await say("What time is dinner?")
        let contexts = await jev.contexts
        #expect(contexts.map(\.activeTask) == [nil, "Open Notes.", nil, nil])
        #expect(contexts.map(\.lastRequest) == [nil, "Open Notes.", "Open Notes.", nil], "until recent tasks are cleared")
    }

    @Test func onlyTheNameItselfCountsAsTheNameAlone() {
        for name in ["Superdive", "superdive!", "Hey Superdive.", "Okay, super dive"] { #expect(WakePhrase.isNameAlone(name)) }
        for other in ["Superdive, open Notes", "Superdiver", "hey", "", "I like Superdive"] { #expect(!WakePhrase.isNameAlone(other)) }
    }

    @Test func failedOrUnstartedTaskDoesNotContinueIntoFollowUp() async {
        #expect(!VoiceRouting.canContinue(after: .failed("No such app."), stopping: false))
        #expect(!VoiceRouting.canContinue(after: .stopped("Stopped."), stopping: false))
        #expect(!VoiceRouting.canContinue(after: nil, stopping: false))
        #expect(!VoiceRouting.canContinue(after: .done("Done."), stopping: true))
        #expect(VoiceRouting.canContinue(after: .done("Done."), stopping: false))

        await say("Open Notes.")
        host.taskDone()
        router.taskEnded(.failed("Notes didn't come to the front."), stopping: false)
        clock.advance(.seconds(2))
        await say("And make a new note called groceries.")
        #expect(host.runs.last == .newTask("And make a new note called groceries."),
                "a failed task has no warm session to continue and must not force continuation")

        host.taskDone()
        router.taskEnded(nil, stopping: false)
        clock.advance(.seconds(2))
        await say("And make a new note called groceries.")
        #expect(host.runs.last == .newTask("And make a new note called groceries."),
                "an unstarted task must not force continuation")
    }

    @Test func standaloneCommandCheckedWhilePreviousTaskFinishesRunsAsNewTaskNotContinuation() async {
        let localJev = FakeJev([
            "Open Notes.": 0.92,
            "Open T3 Code": 0.95,
            "Click the Send button": 0.93,
            "actually make it about snow": 0.90,
        ])
        let localHost = FakeHost(jev: localJev)
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        // 1. Standalone "Open T3 Code" checked while "Open Notes." is finishing runs as .newTask (keeps Grammar fast path).
        localRouter.heard("Open Notes.", explicit: false, mode: .openMic)
        await localRouter.settled()
        await localJev.hold()
        localRouter.heard("Open T3 Code", explicit: false, mode: .openMic)
        await until { await localJev.asked.count == 2 }
        localHost.taskDone()
        localRouter.taskEnded(.done("Done."), stopping: false)
        await localJev.release()
        await localRouter.settled()
        #expect(localHost.runs == [.newTask("Open Notes."), .newTask("Open T3 Code")])

        // 2. Standalone "Click the Send button" checked while previous task finishes also runs as .newTask.
        await localJev.hold()
        localRouter.heard("Click the Send button", explicit: false, mode: .openMic)
        await until { await localJev.asked.count == 3 }
        localHost.taskDone()
        localRouter.taskEnded(.done("Done."), stopping: false)
        await localJev.release()
        await localRouter.settled()
        #expect(localHost.runs.last == .newTask("Click the Send button"))

        // 3. Repeating the exact same command while it finishes runs as .newTask, never .continueLast.
        await localJev.hold()
        localRouter.heard("Click the Send button", explicit: false, mode: .openMic)
        await until { await localJev.asked.count == 4 }
        localHost.taskDone()
        localRouter.taskEnded(.done("Done."), stopping: false)
        await localJev.release()
        await localRouter.settled()
        #expect(localHost.runs.last == .newTask("Click the Send button"))

        // 4. A real non-standalone correction checked while a task finishes still continues cleanly.
        await localJev.hold()
        localRouter.heard("actually make it about snow", explicit: false, mode: .openMic)
        await until { await localJev.asked.count == 5 }
        localHost.taskDone()
        localRouter.taskEnded(.done("Done."), stopping: false)
        await localJev.release()
        await localRouter.settled()
        #expect(localHost.runs.last == .continueLast("actually make it about snow"))
    }

    @Test func carriedDraftWithJoiningWordRunsAsNewTaskNotContinuation() async {
        let localJev = FakeJev(["Open Notes.": 0.92, "and go to apple.com": 0.90])
        let localHost = FakeHost(jev: localJev)
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        localRouter.heard("Open Notes.", explicit: false, mode: .openMic)
        await localRouter.settled()
        localHost.taskDone()
        localRouter.taskEnded(.done("Done."), stopping: false)
        clock.advance(.seconds(2))

        localRouter.carry("open Safari")
        localRouter.heard("and go to apple.com", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs.last == .newTask("open Safari and go to apple.com"))
    }

    @Test func reviewWaitingNoticeIsActionableAndBorderlineSpeechDuringReviewExplainsReview() async {
        #expect(VoiceRouting.reviewWaitingNotice.localizedCaseInsensitiveContains("click"))
        #expect(VoiceRouting.reviewWaitingNotice.localizedCaseInsensitiveContains("escape"))
        #expect(!VoiceRouting.reviewWaitingNotice.localizedCaseInsensitiveContains("return"),
                "Return never approves a review card")

        let localJev = FakeJev([
            "Open Notes.": 0.92,
            "yes approve": 0.48,
            "passing background chat": 0.14,
        ])
        let localHost = FakeHost(jev: localJev)
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        localRouter.heard("Open Notes.", explicit: false, mode: .openMic)
        await localRouter.settled()
        localHost.reviewWaiting = true

        // Low chatter stays quiet even while a review card waits.
        localRouter.heard("passing background chat", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(!localHost.calls.contains("notice \(VoiceRouting.reviewWaitingNotice)"))

        // Borderline utterance while a review card waits tells the user how to answer the card (never auto-approves).
        localRouter.heard("yes approve", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs == [.newTask("Open Notes.")], "never auto-approves or starts a new task")
        #expect(localHost.calls.contains("notice \(VoiceRouting.reviewWaitingNotice)"))
    }

    @Test func spokenResumeControlParsesStandalonePhrasesWithoutCollidingWithRequests() {
        for phrase in ["resume", "Continue.", "go ahead", "keep going", "carry on", "resume task", "keep working",
                       "Okay, resume", "please go ahead", "Superdive, keep going", "Hey Superdive, carry on",
                       "resume please", "continue now"] {
            #expect(SpokenControl.parse(phrase) == .resume, "\(phrase)")
        }
        for nonControl in ["continue to checkout", "go ahead and open Mail", "go ahead open Mail",
                           "resume playback", "resume the video", "keep going down", "continue reading",
                           "okay", "please", "no, continue", "stop, resume", "okay please go ahead now please"] {
            #expect(SpokenControl.parse(nonControl) == nil, "\(nonControl)")
        }
    }

    @Test func spokenResumeRoutesOnlyWhenPausedAndNoReviewWaits() async {
        // Pure VoiceRouting.heard checks across modes and states.
        #expect(VoiceRouting.heard("resume", mode: .openMic, taskRunning: true, checking: false,
                                   taskPaused: true, reviewWaiting: false) == .checkResume("resume"),
                "it may have been said to someone in the room")
        #expect(VoiceRouting.heard("Superdive, resume", mode: .openMic, taskRunning: true, checking: false,
                                   taskPaused: true, reviewWaiting: false) == .resumeTask)
        #expect(VoiceRouting.heard("resume", mode: .openMic, taskRunning: true, checking: false,
                                   explicit: true, taskPaused: true, reviewWaiting: false) == .resumeTask)
        #expect(VoiceRouting.heard("go ahead", mode: .wakePhrase, taskRunning: true, checking: false,
                                   taskPaused: true, reviewWaiting: false) == .ignore, "this mode needs the name")
        #expect(VoiceRouting.heard("Superdive, go ahead", mode: .wakePhrase, taskRunning: true, checking: false,
                                   taskPaused: true, reviewWaiting: false) == .resumeTask)
        #expect(VoiceRouting.heard("continue", mode: .pushToTalk, taskRunning: true, checking: false,
                                   taskPaused: true, reviewWaiting: false) == .resumeTask)
        #expect(VoiceRouting.heard("keep going", mode: .openMic, taskRunning: true, checking: false,
                                   taskPaused: false, reviewWaiting: false) == .nudgeTask,
                "an active unpaused task is nudged (or says it is still working), never ignored without a word")
        #expect(VoiceRouting.heard("go ahead", mode: .openMic, taskRunning: true, checking: false,
                                   taskPaused: true, reviewWaiting: true) == .ignore,
                "never approves or resumes past a visible review card")
        #expect(VoiceRouting.heard("continue", mode: .openMic, taskRunning: true, checking: false,
                                   taskPaused: false, reviewWaiting: true) == .ignore)
        #expect(VoiceRouting.heard("go ahead", mode: .openMic, taskRunning: false, checking: true,
                                   taskPaused: false, reviewWaiting: false) == .ignore,
                "never cancels pending checks when idle")

        // End-to-end through SpokenRouter: calls resumeTask() only when paused without a waiting review.
        let localJev = FakeJev(["Open Notes.": 0.92, "continue to checkout": 0.91, "go ahead": 0.9])
        let localHost = FakeHost(jev: localJev)
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        localRouter.heard("Open Notes.", explicit: false, mode: .openMic)
        await localRouter.settled()
        let askedAfterStart = await localJev.asked.count

        // While actively running, "keep going" nudges the task (the host decides: re-plan when quiet, else "still
        // working"), never resumes, never runs as a request, and never asks Jev.
        localRouter.heard("keep going", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(!localHost.calls.contains("resumeTask"))
        #expect(localHost.calls.contains("nudgeTask"))
        #expect(localHost.runs == [.newTask("Open Notes.")])
        #expect(await localJev.asked.count == askedAfterStart)

        // While paused with no waiting review, "go ahead" said to Superdive calls resumeTask().
        localHost.taskPaused = true
        localRouter.heard("go ahead", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.calls.contains("resumeTask"))
        #expect(localHost.runs == [.newTask("Open Notes.")], "resumes instead of spawning a correction")
        #expect(await localJev.asked.count == askedAfterStart + 1)

        // While a review card is visible, "resume" / "go ahead" never calls resumeTask().
        localHost.calls.removeAll()
        localHost.reviewWaiting = true
        localRouter.heard("resume", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(!localHost.calls.contains("resumeTask"))
        #expect(localHost.runs == [.newTask("Open Notes.")])

        // Non-control phrase starting with "continue" still routes normally as a correction.
        localHost.reviewWaiting = false
        localRouter.heard("continue to checkout", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs.last == .correctPaused("continue to checkout"))
    }

    @Test func repeatDedupAndSameAppPausedCorrectionDecisions() {
        #expect(VoiceRouting.isRepeat("open safari", request: "Open Safari.", lastCorrection: nil))
        #expect(VoiceRouting.isRepeat("use chrome instead", request: "Open Safari.", lastCorrection: "Use Chrome instead!"))
        #expect(!VoiceRouting.isRepeat("open Mail", request: "Open Safari.", lastCorrection: "Use Chrome instead!"))

        #expect(VoiceRouting.activeRepeat(paused: true, reviewWaiting: false, reviewHeld: false) == .resume)
        #expect(VoiceRouting.activeRepeat(paused: false, reviewWaiting: false, reviewHeld: false) == .stillWorking)
        #expect(VoiceRouting.activeRepeat(paused: true, reviewWaiting: true, reviewHeld: false) == .holdForReview)
        #expect(VoiceRouting.activeRepeat(paused: true, reviewWaiting: false, reviewHeld: true) == .holdForReview)
        #expect(VoiceRouting.activeRepeat(paused: false, reviewWaiting: true, reviewHeld: false) == .holdForReview)

        // Asking again while the task has gone quiet nudges it; while it shows progress, it says it is still working.
        #expect(VoiceRouting.activeRepeat(paused: false, reviewWaiting: false, reviewHeld: false,
                                          quietFor: .seconds(3)) == .stillWorking)
        #expect(VoiceRouting.activeRepeat(paused: false, reviewWaiting: false, reviewHeld: false,
                                          quietFor: VoiceRouting.stalledAfter) == .nudge)
        #expect(VoiceRouting.activeRepeat(paused: false, reviewWaiting: false, reviewHeld: false,
                                          quietFor: .seconds(40)) == .nudge, "the 40 s silent stall of 2026-12-18")
        #expect(VoiceRouting.activeRepeat(paused: true, reviewWaiting: false, reviewHeld: false,
                                          quietFor: .seconds(40)) == .resume, "paused still resumes")
        #expect(VoiceRouting.activeRepeat(paused: false, reviewWaiting: true, reviewHeld: false,
                                          quietFor: .seconds(40)) == .holdForReview, "never nudges past a review")

        // The first nudge steers; a second one soon after only says so; one after `nudgeEscalatesAfter` with nothing
        // new since restarts the run; anything new since the last nudge makes the next one steer again.
        #expect(VoiceRouting.nudge(sinceNudge: nil, progressSinceNudge: false) == .steer)
        #expect(VoiceRouting.nudge(sinceNudge: .seconds(2), progressSinceNudge: false) == .wait)
        #expect(VoiceRouting.nudge(sinceNudge: VoiceRouting.nudgeEscalatesAfter, progressSinceNudge: false) == .restart)
        #expect(VoiceRouting.nudge(sinceNudge: .seconds(30), progressSinceNudge: true) == .steer)
        #expect(!VoiceRouting.isRepeat(VoiceRouting.nudgeCorrection, request: "Open Safari.", lastCorrection: nil))

        // What counts as the task getting somewhere: states, steps, timings. Notes and reminders can come while stuck.
        #expect(VoiceRouting.showsProgress(.state(.planning)))
        #expect(VoiceRouting.showsProgress(.stepFinished(index: 0)))
        #expect(VoiceRouting.showsProgress(.outcome(.done(nil))))
        #expect(!VoiceRouting.showsProgress(.note("Still loading")))
        #expect(!VoiceRouting.showsProgress(.reminder("Still running")))

        #expect(!VoiceRouting.shouldStayPausedOnCorrection(sameApp: true, reviewHeld: false),
                "accidental pause in the same app runs a genuine new correction immediately")
        #expect(VoiceRouting.shouldStayPausedOnCorrection(sameApp: false, reviewHeld: false),
                "switching to another app keeps the correction paused")
        #expect(VoiceRouting.shouldStayPausedOnCorrection(sameApp: true, reviewHeld: true),
                "a held review keeps the correction paused")
        #expect(VoiceRouting.shouldStayPausedOnCorrection(sameApp: true, reviewHeld: false, reviewWaiting: true))
    }

    @Test func disablingSideTalkFilterRunsDirectlyWithoutJevAndRecordsVoiceGate() async {
        let localJev = FakeJev(["what is going on here": 0.42])
        let localHost = FakeHost(jev: localJev)
        localHost.filtersSideTalk = false
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        // Steady partial plans ahead immediately without calling Jev when filterSideTalk is off.
        localRouter.steady("what is going on here", mode: .openMic)
        #expect(localHost.calls.contains("prepare what is going on here"))
        #expect(await localJev.asked.isEmpty)

        // Committed sentence runs immediately without calling Jev and records `.bypassed`.
        localRouter.heard("what is going on here", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs == [.newTask("what is going on here")])
        #expect(await localJev.asked.isEmpty)
        #expect(localHost.gateEvents.last?.result == .bypassed)

        // Unprotected speakers still block open-mic sentences even with filterSideTalk off.
        localHost.taskDone()
        localHost.speakersMayEcho = true
        localRouter.heard("close this tab", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs.count == 1)
        #expect(localHost.gateEvents.last?.result == .droppedSpeakers)

        // With filterSideTalk re-enabled, dropped utterances record `.droppedSideTalk` with probability.
        localHost.speakersMayEcho = false
        localHost.filtersSideTalk = true
        localRouter.heard("what is going on here", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs.count == 1)
        #expect(localHost.gateEvents.last?.result == .droppedSideTalk)
        #expect(localHost.gateEvents.last?.probability == 0.42)
    }

    @Test func checkReusesStrongPrefixAddressAheadOutsideCallsAndReasksOnWeakCallOrContradiction() async {
        // 1. Strong prefix check (>= 0.90) outside a call is reused on growing sentence with zero extra Jev call.
        let localJev = FakeJev([
            "open Numbers": 0.92,
            "open Safari": 0.80,
            "open Safari and search Swift": 0.91,
            "open Numbers and make a table": 0.93,
            "open Numbers, actually open Notes": 0.89,
        ])
        let localHost = FakeHost(jev: localJev)
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        localHost.wordsShowing = "open Numbers"
        localRouter.steady("open Numbers", mode: .openMic)
        await until { await localJev.asked.count == 1 }
        localRouter.heard("open Numbers and make a table", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs == [.newTask("open Numbers and make a table")])
        #expect(await localJev.asked == ["open Numbers"], "reused strong prefix check without a second Jev round-trip")

        // 2. Weak prefix score (< 0.90) is NOT blindly reused: re-asks Jev on the full committed sentence.
        localHost.taskDone()
        localHost.wordsShowing = "open Safari"
        localRouter.steady("open Safari", mode: .openMic)
        await until { await localJev.asked.count == 2 }
        localRouter.heard("open Safari and search Swift", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(await localJev.asked == ["open Numbers", "open Safari", "open Safari and search Swift"])
        #expect(localHost.runs.last == .newTask("open Safari and search Swift"))

        // 3. During a call (`inCall == true`), prefix check is never reused for a longer committed sentence.
        localHost.taskDone()
        localHost.inCall = true
        localHost.wordsShowing = "open Numbers"
        localRouter.steady("open Numbers", mode: .openMic)
        await until { await localJev.asked.count == 4 }
        localRouter.heard("open Numbers and make a table", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(await localJev.asked.last == "open Numbers and make a table")

        // 4. Contradiction never reuses the prefix check.
        localHost.taskDone()
        localHost.inCall = false
        localHost.wordsShowing = "open Numbers"
        localRouter.steady("open Numbers", mode: .openMic)
        await until { await localJev.asked.count == 6 }
        localRouter.heard("open Numbers, actually open Notes", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(await localJev.asked.last == "open Numbers, actually open Notes")
    }

    @Test func steadyWarmsCheckAheadForShortStandaloneAndFastCommandsWithoutCapture() async {
        let localJev = FakeJev(["scroll down": 0.94, "kopeeri": 0.91])
        let localHost = FakeHost(jev: localJev)
        let localRouter = SpokenRouter(now: { [clock] in clock.now })
        localRouter.host = localHost

        #expect(VoiceRouting.isCompleteFastCommand("scroll down"))
        #expect(VoiceRouting.isCompleteFastCommand("kopeeri"))
        #expect(VoiceRouting.isStandaloneCommand("ava Mail"))
        #expect(VoiceRouting.isStandaloneCommand("kliki Seaded"))
        #expect(!VoiceRouting.isStandaloneCommand("kliki seda"))

        // Short 2-word fast command warms Jev checkAhead without calling prepareAhead, then commits with 0 extra calls.
        localHost.wordsShowing = "scroll down"
        localRouter.steady("scroll down", mode: .openMic)
        await until { await localJev.asked == ["scroll down"] }
        try? await Task.sleep(for: .milliseconds(25))
        #expect(!localHost.calls.contains { $0.hasPrefix("prepare") }, "fast command skips screen capture / Brain prepare")

        localRouter.heard("Scroll down.", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs == [.newTask("Scroll down.")])
        #expect(await localJev.asked == ["scroll down"], "commit reused warmed checkAhead")

        // 1-word Estonian fast command works identically.
        localHost.taskDone()
        localHost.wordsShowing = "kopeeri"
        localRouter.steady("kopeeri", mode: .openMic)
        await until { await localJev.asked == ["scroll down", "kopeeri"] }
        localRouter.heard("Kopeeri.", explicit: false, mode: .openMic)
        await localRouter.settled()
        #expect(localHost.runs.last == .newTask("Kopeeri."))
        #expect(await localJev.asked == ["scroll down", "kopeeri"])
    }
}

/// A review card answered by voice, through the router that hears everything else (`SpokenReview`).
@MainActor
@Suite struct SpokenReviewRouterTests {
    private let clock = TestClock()
    private let jev = FakeJev(["Send it.": 0.9, "Open Notes.": 0.92, "What time is dinner?": 0.12, "Change the subject first.": 0.9])
    private let host: FakeHost
    private let router: SpokenRouter

    init() {
        host = FakeHost(jev: jev)
        router = SpokenRouter(now: { [clock] in clock.now })
        router.host = host
        host.taskRunning = true
        host.noTask = false
    }

    private func show(_ request: Int = 1, verb: SpokenReview.Verb = .send, hand: ReviewHand? = nil) {
        host.spokenReview = SpokenReview(request: request, verb: verb, hand: hand, shownAt: clock.now)
    }

    /// Says `sentence`, begun `after` the clock's now, committed when it ends.
    private func say(_ sentence: String, after: Duration = .seconds(2), alone: Bool = true, explicit: Bool = false,
                     mode: VoiceMode = .openMic) async {
        let began = clock.now + after
        clock.advance(after + .milliseconds(600))
        router.heard(sentence, explicit: explicit, mode: mode, said: .init(began: began, alone: alone))
        await router.settled()
    }

    @Test func theCardsWordsAnswerItAtOnce() async {
        show(7)
        await say("Send it.")
        #expect(host.answers == ["true 7"])
        #expect(await jev.asked.isEmpty, "no check, no wait")
        #expect(host.runs.isEmpty, "never a correction too")
        #expect(host.gateEvents.map(\.result) == [.approvedReview])
        show(8)
        await say("No.")
        #expect(host.answers == ["true 7", "false 8"])
        #expect(host.gateEvents.map(\.result) == [.approvedReview, .declinedReview])
        #expect(!host.calls.contains("stopTask") && !host.calls.contains { $0.hasPrefix("notice") })
    }

    @Test func inEstonianToo() async {
        show(1)
        await say("Saada ära.")
        show(2)
        await say("Ei, ära saada.")
        #expect(host.answers == ["true 1", "false 2"])
    }

    @Test func aSentenceBegunBeforeTheCardAnswersNothing() async {
        // The transcript lands two seconds after the card, of words said before it: to someone, or to the last card.
        let began = clock.now
        clock.advance(.seconds(1))
        show(4)
        clock.advance(.seconds(2))
        router.heard("Send it.", explicit: false, mode: .openMic, said: .init(began: began, alone: true))
        router.heard("No.", explicit: false, mode: .openMic, said: .init(began: began, alone: true))
        await router.settled()
        #expect(host.answers.isEmpty)
        #expect(host.runs.isEmpty)
        #expect(host.calls.contains("stopCountdown"), "a no, whenever it was said, ends the countdown")
        // Said again, it counts.
        await say("Send it.")
        #expect(host.answers == ["true 4"])
    }

    @Test func aLateAnswerToTheLastCardNeverAnswersTheNext() async {
        show(1)
        let began = clock.now + .seconds(2)
        clock.advance(.seconds(3))
        // Clicked meanwhile; the next card is up when the words arrive.
        host.answerReview(true, request: 1)
        show(2)
        clock.advance(.milliseconds(500))
        router.heard("Send it.", explicit: false, mode: .openMic, said: .init(began: began, alone: true))
        await router.settled()
        #expect(host.answers == ["true 1"], "card 2 still waits")
        #expect(host.spokenReview?.request == 2)
    }

    @Test func theAnswerGoesToTheCardItWasReadWith() async {
        show(5)
        let card = host.spokenReview
        await say("Approve.")
        #expect(host.answers == ["true \(card?.request ?? 0)"])
        // With no card up, the same words are any other sentence.
        await say("Send it.")
        #expect(host.answers.count == 1)
        #expect(host.runs == [.correct("Send it.")])
    }

    @Test func wordsHeardWhileSuperdiveSpokeAreNotAnAnswer() async {
        show()
        host.spokeUntil = clock.now + .seconds(3)
        await say("Send it.")
        #expect(host.answers.isEmpty)
        await say("Send it.", after: .seconds(3))
        #expect(host.answers == ["true 1"])
    }

    @Test func theComputersOwnAudioIsNotAnAnswer() async {
        show()
        host.speakersUnprotected = true
        await say("Send it.")
        await say("No.")
        #expect(host.answers.isEmpty)
        #expect(host.runs.isEmpty)
        #expect(host.calls.filter { $0.hasPrefix("notice") }.count == 2, "each time the card says what to do")
        #expect(host.calls.contains("stopCountdown"))
        await say("Send it.", mode: .pushToTalk)
        #expect(host.answers == ["true 1"], "with Talk pressed it is the user's")
    }

    @Test func pushToTalkAnswersTheCard() async {
        show(1)
        await say("Send it.", mode: .pushToTalk)
        show(2)
        await say("Ära saada.", mode: .pushToTalk)
        #expect(host.answers == ["true 1", "false 2"])
        show(3)
        await say("Change the subject first.", mode: .pushToTalk)
        #expect(host.answers.count == 2)
        #expect(host.runs == [.correct("Change the subject first.")], "said with Talk, it corrects the task as it did before")
    }

    /// Typed before Talk, words don't stand between the user and the card: the answer counts the first time, and they are
    /// the text field's again.
    @Test func whatWasTypedDoesNotKeepAnAnswerBack() async {
        for mode in [VoiceMode.pushToTalk, .openMic] {
            for (sentence, answer) in [("Send it.", "true 7"), ("Saada ära.", "true 7"), ("No.", "false 7"), ("Ei.", "false 7")] {
                show(7)
                host.answers = []
                host.returned = []
                router.carry("and then tell Anna")
                await say(sentence, mode: mode)
                #expect(host.answers == [answer], "\(sentence) in \(mode)")
                #expect(router.draft.isEmpty && host.returned == ["and then tell Anna"], "\(sentence) in \(mode)")
            }
        }
        #expect(host.runs.isEmpty)
    }

    /// "Don't", typed, and then "send it": that is no yes. Said again on its own, it is.
    @Test(arguments: ["don't", "no, wait and", "ära"]) func aNoTypedBeforeAYesKeepsItBackOnce(typed: String) async {
        for mode in [VoiceMode.pushToTalk, .openMic] {
            show(7)
            host.answers = []
            router.carry(typed)
            await say("Send it.", mode: mode)
            #expect(host.answers.isEmpty && host.returned.last == typed)
            await say("Send it.", mode: mode)
            #expect(host.answers == ["true 7"])
        }
    }

    /// Anything else said with Talk is what was typed, gone on with: a correction.
    @Test func otherWordsGoWithWhatWasTyped() async {
        show()
        router.carry("no, change the subject")
        await say("to Hello.", mode: .pushToTalk)
        #expect(host.answers.isEmpty && host.returned.isEmpty)
        #expect(host.runs == [.correct("no, change the subject to Hello.")])
    }

    @Test func whatNeedsAClickIsOnlyDeclinedByVoice() async {
        show(1, verb: .other, hand: .payment)
        await say("Approve.")
        await say("Approve.", explicit: true)
        #expect(host.answers.isEmpty)
        #expect(host.calls.contains("notice Paying needs a click."))
        await say("No.")
        #expect(host.answers == ["false 1"])
    }

    @Test func somethingElseGoesTheWayItDidAndEndsTheCountdown() async {
        show()
        await say("What time is dinner?")
        #expect(host.answers.isEmpty && host.runs.isEmpty)
        #expect(await jev.asked == ["What time is dinner?"], "checked like any sentence")
        #expect(!host.calls.contains("stopCountdown"), "said to someone else, it changes nothing")
        await say("Open Notes.")
        #expect(host.runs.isEmpty, "a request waits until the card is answered")
        #expect(host.calls.contains("stopCountdown"), "the user is talking to Superdive: nothing goes ahead by itself")
        #expect(host.calls.contains("notice Answer the card first: say “send it” or “no”, or click. Then say that again."))
        #expect(host.spokenReview != nil, "and the card stays")
    }

    @Test func stopAndCancelKeepWorking() async {
        show()
        await say("Stop.")
        #expect(host.calls.contains("stopTask"))
        #expect(host.answers.isEmpty)
        // "Cancel", begun before the card could be read: it still stops the task, as it does with no card.
        host.calls = []
        show(2)
        await say("Cancel.", after: .milliseconds(100))
        #expect(host.calls.contains("stopTask"))
        #expect(host.answers.isEmpty)
    }

    @Test func aSentenceStillBeingCheckedKeepsAnApprovalBack() async {
        show()
        await jev.hold()
        router.heard("What time is dinner?", explicit: false, mode: .openMic, said: .init(began: clock.now + .seconds(1), alone: true))
        await until { await jev.asked.count == 1 }
        clock.advance(.seconds(4))
        router.heard("Send it.", explicit: false, mode: .openMic, said: .init(began: clock.now, alone: true))
        #expect(host.answers.isEmpty, "what was said before it may change what it means")
        router.heard("No.", explicit: false, mode: .openMic, said: .init(began: clock.now, alone: true))
        #expect(host.answers == ["false 1"], "a no doesn't wait")
        await jev.release()
        await router.settled()
    }

    @Test func turnedOffNothingChanges() async {
        // The host has no card to answer by voice: what was said is what it was before.
        host.reviewWaiting = true
        await say("Open Notes.")
        #expect(host.answers.isEmpty && host.runs.isEmpty)
        #expect(host.calls.contains("notice \(VoiceRouting.reviewWaitingNotice)"))
        await say("Send it.")
        #expect(host.answers.isEmpty && host.runs.isEmpty)
    }

    @Test func withTheWakePhraseOnlyANamedYesCounts() async {
        show()
        await say("Send it.", mode: .wakePhrase)
        #expect(host.answers.isEmpty)
        await say("Superdive, send it.", mode: .wakePhrase)
        #expect(host.answers == ["true 1"])
    }
}
