import Foundation
import SuperdiveMac
import Synchronization
import Testing
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.AgentTask
import struct SuperdiveCore.AppInfo
import protocol SuperdiveCore.Brain
import struct SuperdiveCore.BrainRequest
import struct SuperdiveCore.DownloadedFile
import protocol SuperdiveCore.DownloadsListing
import enum SuperdiveCore.DiagnosticVoiceGateResult
import struct SuperdiveCore.LaterBook
import class SuperdiveCore.HiddenApps
import enum SuperdiveCore.LaterHold
import class SuperdiveCore.LaterStore
import struct SuperdiveCore.LumaGrid
import enum SuperdiveCore.Outcome
import class SuperdiveCore.MemoryStore
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Plan
import enum SuperdiveCore.RequestOrigin
import struct SuperdiveCore.Schedule
import struct SuperdiveCore.Step
import enum SuperdiveCore.SuperdiveError
import struct SuperdiveCore.TargetWindow
import enum SuperdiveCore.WatchBlind
import protocol SuperdiveCore.WatchEyes

/// Tuesday, 22 December 2026, 14:00:20 in Tallinn.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Tallinn")!
    return calendar
}()
private let start = calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 14, minute: 0, second: 20))!

private final class NoBrain: Brain {
    func plan(_ request: BrainRequest) async throws -> Plan { throw SuperdiveError.brain("no plans here") }
}

/// The Downloads folder; nil: macOS keeps it closed.
private final class Folder: DownloadsListing {
    let list = Mutex<[DownloadedFile]?>(nil)
    let looks = Mutex(0)
    func files() async throws -> [DownloadedFile] {
        looks.withLock { $0 += 1 }
        guard let files = list.withLock({ $0 }) else { throw WatchBlind.notAllowed }
        return files
    }
}

/// The Mac and the session as the center sees them, with time that moves only when told.
@MainActor
private final class LaterRig {
    let clock = Mutex(start)
    var hold: LaterHold?
    /// The HUD's text field is open, empty and left: it closes when it is asked to.
    var fieldIsLeft = false
    var askedToGiveWay = 0
    var isAway = false
    var hasTask = false
    var tasks = 0
    var submitted: [String] = []
    var told: [String] = []
    /// What went to the voice.
    var said: [String] = []
    /// What was said of how a task ended.
    var saidOfEnds: [String] = []
    var stops = 0
    /// What the session knows of the user's last task.
    var last: LastTask?
    let isLocked = Mutex(false)
    let folder = Folder()
    let blind = Blind()

    final class Blind: Sendable { let value = Mutex<WatchBlind?>(nil) }
    var posted: [(title: String, text: String)] = []
    var takesNotifications = true
    var rings: [Date?] = []
    var login = LoginItem.State.off
    var askedForNotifications = 0
    var displayOn = false
    var front: AppInfo? = AppInfo(name: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 7)
    /// What the vision engine answers, by call.
    let answers = Mutex<[Double]>([])
    let file: URL?
    private(set) var center: LaterCenter!

    /// No file: in memory only.
    init(file: URL? = nil) {
        self.file = file
        center = makeCenter()
    }

    func makeCenter() -> LaterCenter {
        var ports = LaterPorts(eyes: { [blind] _ in BusyWindow { blind.value.withLock { $0 } } }, ask: { [answers = Answers(self)] _, _ in answers.next() }, downloads: folder)
        ports.now = { [clock = ClockBox(self)] in clock.now }
        ports.calendar = { calendar }
        ports.twelveHours = false
        ports.hold = { [self] in hold ?? (hasTask ? .task : nil) }
        ports.giveWay = { [self] in
            askedToGiveWay += 1
            guard fieldIsLeft else { return false }
            hold = nil
            return true
        }
        ports.isAway = { [self] in isAway }
        ports.submit = { [self] request in
            submitted.append(request)
            tasks += 1
            hasTask = true
        }
        ports.hasTask = { [self] in hasTask }
        ports.tasksStarted = { [self] in tasks }
        ports.stopTask = { [self] in stops += 1 }
        ports.lastTask = { [self] in last }
        ports.sayEnd = { [self] in saidOfEnds.append($0) }
        ports.tell = { [self] in told.append($0) }
        ports.say = { [self] in said.append($0) }
        ports.isLocked = { [weak self] in self?.isLocked.withLock { $0 } ?? false }
        ports.post = { [self] title, text, _ in
            if takesNotifications { posted.append((title, text)) }
            return takesNotifications
        }
        ports.askForNotifications = { [self] in askedForNotifications += 1 }
        ports.ring = { [self] in rings.append($0) }
        ports.frontApp = { [self] in front }
        ports.pickWindow = { _, front, _ in front.map { .success(TargetWindow(app: $0, windowID: 3)) } ?? .failure(.noWindow(app: nil)) }
        ports.isWindowThere = { id, _ in id == 3 }
        ports.canSee = { true }
        ports.login = { [self] in login }
        ports.setLogin = { [self] isOn in
            login = isOn ? .on : .off
            return login
        }
        ports.keepDisplayOn = { [self] in displayOn = $0 }
        // Nothing moves by itself: the tests tick. A watch's short waits go by at once.
        ports.sleep = { duration in
            try Task.checkCancellation()
            if [.milliseconds(500), .milliseconds(1500), .milliseconds(1600), .seconds(2)].contains(duration) { return try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .seconds(600))
        }
        return LaterCenter(ports: ports, store: LaterStore(fileURL: file))
    }

    func launch() async {
        center.start()
        await center.untilLoaded()
    }

    /// Superdive quits and opens again.
    func relaunch() async {
        center.shutdown()
        center = makeCenter()
        await launch()
    }

    func ask(_ text: String, origin: RequestOrigin = .typed) async -> String? { await center.take(text, origin: origin, taskRunning: hasTask)?() }

    var now: Date { clock.withLock { $0 } }
    func set(_ date: Date) { clock.withLock { $0 = date } }

    /// Lets `seconds` go by, a tick each half second.
    func pass(_ seconds: Double) async {
        for _ in 0..<Int(seconds * 2) {
            clock.withLock { $0 += 0.5 }
            center.tick()
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(15))
    }

    func finish(_ outcome: Outcome) {
        hasTask = false
        center.apply(.outcome(outcome))
    }

    func until(_ condition: () -> Bool) async -> Bool {
        await Starved.eventually(condition)
    }

    private final class ClockBox: @unchecked Sendable {
        // @unchecked: reads one value behind a lock.
        weak var rig: LaterRig?
        init(_ rig: LaterRig) { self.rig = rig }
        var now: Date { rig?.clock.withLock { $0 } ?? start }
    }

    private final class Answers: @unchecked Sendable {
        // @unchecked: as above.
        weak var rig: LaterRig?
        init(_ rig: LaterRig) { self.rig = rig }
        func next() -> (isTrue: Double, isStuck: Double) {
            (rig?.answers.withLock { $0.count > 1 ? $0.removeFirst() : $0.first ?? 0.1 } ?? 0.1, 0)
        }
    }
}

/// A window that shows something new in another place at every look.
private final class BusyWindow: WatchEyes {
    private let looks = Mutex(0)
    /// Why it can't be seen from now on.
    let blind: @Sendable () -> WatchBlind?
    init(blind: @escaping @Sendable () -> WatchBlind?) { self.blind = blind }
    func glance() async throws -> LumaGrid {
        if let blind = blind() { throw blind }
        var grid = LumaGrid(repeating: 40)
        grid.cells[looks.withLock { $0 += 1; return $0 } % grid.cells.count] = 200
        return grid
    }
    func look() async throws -> WatchedObservation { WatchedObservation(frame: LaterFrames.frame, app: nil, elements: []) }
    func text(in observation: WatchedObservation) async -> [String] { [String(repeating: "x", count: looks.withLock { $0 } % 50 + 1)] }
    func stop() async {}
}

@MainActor
@Suite struct LaterCenterTests {
    private static func at(_ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    @Test func aScheduleIsSaidBackAndRunsAfterItsCountdown() async {
        let rig = LaterRig()
        await rig.launch()
        #expect(await rig.ask("every Friday at four, do my weekly report") == "Every Friday at 16:00: do my weekly report. Next: Friday, 25 December at 16:00.")
        #expect(rig.askedForNotifications == 1)
        #expect(rig.rings.last == Self.at(25, 16))
        rig.set(Self.at(25, 16))
        rig.center.tick()
        #expect(rig.center.banner?.text == "Weekly report starts in 10 s")
        await rig.pass(4)
        #expect(rig.center.banner?.text == "Weekly report starts in 6 s")
        #expect(rig.submitted.isEmpty)
        await rig.pass(7)
        #expect(await rig.until { rig.submitted == ["do my weekly report"] })
        #expect(rig.center.banner == nil && rig.displayOn, "the login offer keeps out of a running task's way")
        rig.finish(.done("Sent to Anna."))
        #expect(!rig.displayOn && rig.posted.isEmpty, "the user is there and sees the HUD")
        #expect(rig.center.book.records.first?.text == "Done.")
        #expect(rig.rings.last == calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 16)))
        await rig.pass(60)
        #expect(rig.submitted.count == 1, "once per due time")
    }

    @Test func theUserHearsHowItWentWhenAway() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        await rig.pass(11)
        rig.isAway = true
        rig.center.apply(.confirm(Step(kind: .click, target: "Send", risky: true)))
        #expect(await rig.until { rig.posted.count == 1 })
        #expect(rig.posted[0].text.hasPrefix("Waits for your OK"))
        rig.finish(.failed("Couldn't find the build."))
        #expect(await rig.until { rig.posted.count == 2 })
        #expect(rig.posted[1] == ("Check the build", "Couldn't find the build."))
        #expect(rig.center.book.schedules.isEmpty, "a one-off is gone")
    }

    @Test func skipAndEscapeAndStartNow() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        rig.center.tick()
        #expect(rig.center.escapeSkips)
        rig.center.skip()
        #expect(rig.told == ["Skipped. Next: tomorrow at 09:00."])
        await rig.pass(30)
        #expect(rig.submitted.isEmpty)
        rig.set(Self.at(24, 9))
        rig.center.tick()
        rig.center.startNow()
        #expect(await rig.until { rig.submitted == ["open Calendar"] })
    }

    @Test func aSpokenAnswerCountsOnlyWhileItCountsDown() async {
        let rig = LaterRig()
        await rig.launch()
        #expect(await rig.ask("skip it") == nil)
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        rig.center.tick()
        #expect(await rig.ask("skip it") == "")
        #expect(rig.center.banner?.kind != .countdown && rig.submitted.isEmpty)
    }

    /// Said or typed, it is skipped, and it says so: on the HUD, and aloud where replies are.
    @Test(arguments: ["Stop.", "cancel", "wait", "no", "not now", "skip", "peata", "tühista", "oota", "ei", "mitte praegu", "jäta vahele",
                      "Not right now.", "no, not right now", "don't do that", "don't start now", "skip it today", "not now, later", "cancel this",
                      "praegu ei", "ära praegu tee", "jäta täna vahele", "ei, ära tee"])
    func anAnswerSkipsAndSaysSo(word: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        rig.center.tick()
        #expect(rig.center.isAboutToStart)
        #expect(await rig.ask(word) == "")
        #expect(rig.told == ["Skipped. Next: tomorrow at 09:00."] && rig.said == rig.told)
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && !rig.center.isAboutToStart)
        #expect(await rig.ask(word) == nil, "nothing is about to start any more")
    }

    /// "No" to a one-time schedule is never, and it says so.
    @Test(arguments: ["Stop.", "no", "skip", "cancel", "don't do that", "tühista", "ei, ära tee", "jäta vahele"])
    func aNoDropsAOneTimeSchedule(word: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        rig.center.tick()
        #expect(await rig.ask(word) == "")
        #expect(rig.told == ["Skipped. It won't run."] && rig.said == rig.told && rig.center.book.schedules.isEmpty)
        await rig.pass(30)
        rig.set(start + 86400)
        await rig.pass(30)
        #expect(rig.submitted.isEmpty)
    }

    /// "Tee ära" asks for it to be done.
    @Test(arguments: ["tee ära", "Tee see ära!", "tee kohe ära", "käivita kohe ära", "tee aruanne ära"])
    func getItDoneStartsIt(word: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("20 minuti pärast saada aruanne Karinile")
        rig.set(start + 1200)
        rig.center.tick()
        #expect(await rig.ask(word) == "")
        #expect(await rig.until { rig.submitted == ["saada aruanne Karinile"] }, "\(rig.told)")
        #expect(rig.told.isEmpty)
    }

    /// Called by its name, it is still only this time that is left out.
    @Test(arguments: ["skip the weekly report", "skip the report", "Don't do the report.", "don't do my weekly report", "stop the weekly report", "stop the Friday report", "no, skip the report", "skip the report this time", "skip today's report", "not today, skip the weekly report",
                      "cancel the report for today", "Superdive, skip the weekly report", "skip the schedule", "stop doing the report"])
    func skippedByItsNameItComesUpAgain(sentence: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every Friday at four, do my weekly report")
        rig.set(Self.at(25, 16))
        rig.center.tick()
        #expect(await rig.ask(sentence) == "", "\(sentence)")
        #expect(rig.told == ["Skipped. Next: Friday, 1 January at 16:00."] && rig.said == rig.told, "\(sentence): \(rig.told)")
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && rig.center.book.schedules.count == 1)
    }

    @Test(arguments: ["jäta nädalaaruanne vahele", "ära tee nädala aruannet", "jäta aruanne ära", "ära seda aruannet tee", "aruannet pole vaja", "peata aruanne", "jäta reedene aruanne vahele"])
    func skippedByItsEstonianNameToo(sentence: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("igal reedel kell neli tee nädala aruanne")
        rig.set(Self.at(25, 16))
        rig.center.tick()
        #expect(await rig.ask(sentence) == "", "\(sentence)")
        #expect(rig.told == ["Jäi vahele. Järgmine: reedel, 1. jaanuaril kell 16:00."], "\(sentence): \(rig.told)")
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && rig.center.book.schedules.count == 1)
    }

    /// "Later" and "now" with its name.
    @Test func putOffAndStartedByItsName() async {
        for (sentence, told, started) in [("do the report later", ["Put off until 14:30."], false), ("send the report in an hour", ["Put off until 15:20."], false),
                                          ("start the report now", [], true), ("send the report now", [], true), ("don't send the report now", ["Put off until 14:30."], false)] {
            let rig = LaterRig()
            await rig.launch()
            _ = await rig.ask("in 20 minutes send the report")
            rig.set(start + 1200)
            rig.center.tick()
            #expect(await rig.ask(sentence) == "", "\(sentence)")
            #expect(rig.told == told, "\(sentence): \(rig.told)")
            #expect(started ? await rig.until { rig.submitted == ["send the report"] } : rig.center.book.schedules.count == 1, "\(sentence)")
        }
    }

    /// Only these take it away for good, and it says that they do.
    @Test(arguments: ["cancel the weekly report", "delete the weekly report", "remove the Friday report", "delete the report", "cancel this schedule", "stop doing my weekly report every Friday", "don't do the report every Friday any more"])
    func deletedByItsNameItIsGone(sentence: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every Friday at four, do my weekly report")
        rig.set(Self.at(25, 16))
        rig.center.tick()
        #expect(await rig.ask(sentence) == "Cancelled: Weekly report.", "\(sentence)")
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && rig.center.book.schedules.isEmpty && !rig.center.isAboutToStart)
    }

    /// What names something else is a request of its own, and the countdown comes back after it.
    @Test(arguments: ["skip this song", "skip the intro", "open Mail", "read me the report from Anna", "skip the monthly budget", "stop the music", "don't send the invoice", "what's in the report", "is the report ready?", "delete the report from Finder"])
    func anotherNameIsNoAnswer(sentence: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every Friday at four, do my weekly report")
        rig.set(Self.at(25, 16))
        rig.center.tick()
        #expect(await rig.ask(sentence) == nil, "\(sentence)")
        #expect(rig.told.isEmpty && rig.center.isAboutToStart && rig.center.book.schedules.count == 1)
    }

    /// The verb of the schedule is no answer by itself: "don't stop the music" is a no to one that would stop it. "Stop the
    /// music" wants what it is about to do: now, and once.
    @Test func theVerbOfTheScheduleIsPartOfItsName() async {
        for (sentence, told, submitted) in [("don't stop the music", ["Skipped. Next: tomorrow at 22:00."], []), ("stop the music", [], ["stop the music"])] {
            let rig = LaterRig()
            await rig.launch()
            _ = await rig.ask("every night at ten stop the music")
            rig.set(Self.at(22, 22))
            rig.center.tick()
            #expect(await rig.ask(sentence) == "", "\(sentence)")
            #expect(rig.told == told, "\(sentence): \(rig.told)")
            #expect(await rig.until { !rig.center.isAboutToStart })
            #expect(rig.submitted == submitted, "\(sentence)")
        }
    }

    /// "Wait" and "not now" are later, and not never: it counts down again in ten minutes, once.
    @Test(arguments: ["Wait!", "not now", "Not right now.", "not yet", "later", "oota", "mitte praegu", "hiljem", "praegu ei"])
    func notNowPutsAOneTimeScheduleOff(word: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        await rig.pass(3)
        #expect(await rig.ask(word) == "")
        #expect(rig.told == ["Put off until 14:30."] && rig.said == rig.told, "\(rig.told)")
        #expect(rig.center.book.schedules.map(\.request) == ["check the build"] && !rig.center.isAboutToStart)
        await rig.pass(60)
        #expect(rig.submitted.isEmpty)
        rig.set(start + 1804)
        rig.center.tick()
        #expect(rig.center.banner?.text == "Check the build starts in 10 s")
        await rig.pass(11)
        #expect(await rig.until { rig.submitted == ["check the build"] })
        rig.finish(.done(nil))
        await rig.pass(60)
        #expect(rig.submitted.count == 1 && rig.center.book.schedules.isEmpty)
    }

    /// In the language it was asked in, on a time of its own, and also when Superdive restarts meanwhile.
    @Test func itIsPutOffUntilTheTimeThatWasSaid() async {
        let (folder, file) = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: file)
        await rig.launch()
        _ = await rig.ask("20 minuti pärast kontrolli ehitust")
        rig.set(start + 1200)
        rig.center.tick()
        #expect(await rig.ask("mitte praegu, tunni pärast") == "")
        #expect(rig.told == ["Lükatud edasi: kell 15:20."])
        #expect(await rig.until { text(of: file).contains("kontrolli ehitust") && !text(of: file).contains("\"started\"") })
        await rig.pass(1)
        await rig.relaunch()
        rig.set(start + 4799)
        rig.center.tick()
        #expect(rig.center.banner?.kind != .countdown)
        rig.set(start + 4800)
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["kontrolli ehitust"] })
    }

    /// One that repeats comes up at its next time as well: the hour that was said is once.
    @Test func oneThatRepeatsIsDoneOnceAtTheTimeThatWasSaid() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        rig.center.tick()
        #expect(await rig.ask("not now, in an hour") == "")
        #expect(rig.told == ["Put off until 10:00. Next: tomorrow at 09:00."])
        rig.set(Self.at(23, 10))
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["open Calendar"] })
        rig.finish(.done(nil))
        await rig.pass(30)
        #expect(rig.submitted.count == 1 && rig.center.book.schedules.count == 1)
        #expect(rig.center.book.nextDue(now: rig.now, calendar: calendar) == Self.at(24, 9))
    }

    /// Quit right after a change: its own save waits for the main actor, which only ends the app by then.
    @Test func whatChangedJustBeforeTheEndIsSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "later.json")
        let rig = LaterRig(file: file)
        #expect(rig.center.lastSave() == nil, "a file that isn't read yet is never written over")
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        #expect(await rig.until { text(of: file).contains("open Calendar") })
        rig.center.remove(try #require(rig.center.book.schedules.first))
        let save = try #require(rig.center.lastSave())
        ProcessEnd.finish(within: 60) { await save() }
        #expect(!text(of: file).contains("open Calendar"))
        rig.center.standBy()
        #expect(rig.center.lastSave() == nil, "the file is the other copy's")
    }

    /// It comes up by then anyway: it isn't done twice.
    @Test(arguments: [("every weekday at 9 open Calendar", "not now, tomorrow", "Skipped. Next: tomorrow at 09:00."),
                      ("every 30 minutes open Calendar", "not now, in an hour", "Skipped. Next: ")])
    func oneThatRepeatsComesUpBeforeThat(request: String, answer: String, told: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask(request)
        rig.set(request.contains("weekday") ? Self.at(23, 9) : start + 1800)
        await rig.pass(2)
        #expect(await rig.ask(answer) == "")
        #expect(rig.told.count == 1 && rig.told[0].hasPrefix(told), "\(rig.told)")
        #expect(rig.center.book.schedules.count == 1)
    }

    /// The countdown is over and the due time is being written down: "wait" still puts it off.
    @Test func putOffJustAsItStartsItComesAgain() async {
        let (folder, file) = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: file)
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        rig.center.tick()
        rig.center.startNow()
        #expect(await rig.ask("wait") == "")
        #expect(await rig.until { !rig.center.isAboutToStart })
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && rig.told == ["Put off until 14:30."] && rig.center.book.schedules.count == 1)
        rig.set(start + 1800)
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["check the build"] })
    }

    /// While the user types, the countdown waits, and is still what "no" is about.
    @Test func anAnswerTypedWhileItWaitsSkipsToo() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        await rig.pass(4)
        rig.hold = .typing
        await rig.pass(2)
        #expect(rig.center.banner?.kind == .waiting)
        #expect(await rig.ask("cancel") == "")
        rig.hold = nil
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && rig.told.count == 1)
    }

    /// The countdown is over and the due time is being written down: "stop" still comes in time.
    @Test func skippedJustAsItStartsItDoesNotStart() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: folder.appending(path: "later.json"))
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        rig.center.tick()
        rig.center.startNow()
        #expect(rig.center.banner?.kind != .countdown && rig.center.isAboutToStart && rig.center.escapeSkips)
        let answer = rig.center.take("stop", origin: .openMic, taskRunning: false)
        #expect(await answer?() == "")
        #expect(rig.center.skip() == nil, "once")
        #expect(await rig.until { !rig.center.isAboutToStart })
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && !rig.displayOn && rig.told == ["Skipped. Next: tomorrow at 09:00."])
        // Not "closed in the middle of it" after a restart either.
        await rig.relaunch()
        #expect(rig.posted.isEmpty && rig.center.book.records.map(\.text) == rig.told)
    }

    /// A new download is opened while the old copy still runs. One of them has the schedules; the other says so, and never
    /// writes over the file. It has them once the first is gone, without doing again what was done.
    @Test func ofTwoCopiesOnlyOneRunsASchedule() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "later.json"), lock = folder.appending(path: "open.lock")
        let old = LaterRig(file: file), new = LaterRig(file: file)
        var oldPlace: SoleCopy? = SoleCopy(fileURL: lock)
        let newPlace = SoleCopy(fileURL: lock)
        #expect(oldPlace?.take() == true)
        await old.launch()
        _ = await old.ask("every weekday at 9 open Calendar")

        // As `AppModel.start` does it.
        #expect(!newPlace.take())
        new.center.standBy()
        newPlace.whenFree { Task { @MainActor in new.center.start() } }
        #expect(new.center.isElsewhere && !old.center.isElsewhere)
        #expect(await new.ask("every Friday at four, do my weekly report")
                == "Another copy of Superdive is open and keeps your schedules and watches. Quit it first, or tell that one.")
        #expect(await new.ask("iga päev kell 8 ava Mail")?.hasPrefix("Teine Superdive'i koopia on avatud") == true)
        #expect(await new.ask("open Mail") == nil, "anything else is a request as always")
        let saved = try Data(contentsOf: file)
        new.center.setWatchHours(8)
        new.center.forgetResults()
        await new.pass(1)
        #expect(try Data(contentsOf: file) == saved, "the file is the other's")

        for rig in [old, new] { rig.set(Self.at(23, 9)) }
        for rig in [old, new] { await rig.pass(12) }
        #expect(await old.until { old.submitted == ["open Calendar"] })
        #expect(new.submitted.isEmpty && new.center.banner == nil)
        old.finish(.done(nil))
        #expect(await old.until { (try? String(contentsOf: file, encoding: .utf8))?.contains("\"Done.\"") == true })
        old.center.shutdown()
        oldPlace = nil

        #expect(await new.until { !new.center.isElsewhere })
        await new.center.untilLoaded()
        #expect(new.center.book.schedules.map(\.request) == ["open Calendar"])
        await new.pass(30)
        #expect(new.submitted.isEmpty, "once per due time, whichever copy")
        new.set(Self.at(24, 9))
        await new.pass(12)
        #expect(await new.until { new.submitted == ["open Calendar"] })
    }

    /// The user's own request came in while the due time was being written down: the schedule waits for it, and never
    /// becomes a correction of it.
    @Test(arguments: ["every weekday at 9 open Calendar", "tomorrow at 9 open Calendar"])
    func aTaskThatCameFirstIsWaitedFor(asked: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask(asked)
        rig.set(Self.at(23, 9))
        rig.center.tick()
        rig.center.startNow()
        rig.hasTask = true
        #expect(await rig.until { !rig.center.isAboutToStart })
        await rig.pass(60)
        #expect(rig.submitted.isEmpty && !rig.displayOn && rig.center.book.started == nil)
        rig.hasTask = false
        await rig.pass(3)
        #expect(rig.center.banner?.kind == .countdown, "it counts down again, in sight")
        await rig.pass(10)
        #expect(await rig.until { rig.submitted == ["open Calendar"] })
        rig.finish(.done(nil))
        await rig.pass(30)
        #expect(rig.submitted.count == 1)
    }

    // MARK: Waiting for the user

    /// The display stays on while it works, and goes off, and the Mac locks, while only the user can go on.
    @Test func waitingForTheUserDoesNotKeepTheDisplayOn() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes send the report")
        rig.set(start + 1200)
        await rig.pass(11)
        #expect(await rig.until { rig.displayOn })
        for state in [PilotState.routing, .planning, .acting, .waiting] {
            rig.center.apply(.state(state))
            #expect(rig.displayOn, "\(state)")
        }
        rig.center.apply(.confirm(Step(kind: .click, target: "Send", risky: true)))
        rig.center.apply(.state(.confirming))
        #expect(!rig.displayOn)
        await rig.pass(600)
        #expect(!rig.displayOn)
        rig.center.apply(.state(.acting))
        #expect(rig.displayOn)
        rig.center.apply(.state(.paused))
        #expect(!rig.displayOn, "paused, it waits for the user too")
        rig.center.apply(.state(.planning))
        #expect(rig.displayOn)
        rig.finish(.done(nil))
        rig.center.apply(.state(.acting))
        #expect(!rig.displayOn, "a task of the user's own is no reason")
    }

    /// Any card: a risky step, a hidden app, an app that has to come to the front. Once each, also for a user who left with
    /// the card already up.
    @Test func aUserWhoIsAwayIsToldOfEachCardOnce() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes open Signal")
        rig.set(start + 1200)
        await rig.pass(11)
        #expect(await rig.until { rig.displayOn })
        rig.isAway = true
        // No `.confirm` comes with it, and the session says it a second time.
        rig.center.apply(.note("Signal is hidden from Superdive"))
        rig.center.apply(.state(.confirming))
        rig.center.apply(.state(.confirming))
        await rig.pass(60)
        #expect(rig.posted.map(\.text) == ["Waits for your OK."], "and not which app, which is hidden")
        rig.center.apply(.state(.acting))
        rig.center.apply(.confirm(Step(kind: .click, target: "Send", risky: true)))
        rig.center.apply(.state(.confirming))
        await rig.pass(60)
        #expect(rig.posted.count == 2 && rig.posted.last?.text.hasPrefix("Waits for your OK: ") == true)
        rig.center.apply(.confirmWithdrawn)
        rig.center.apply(.state(.acting))
        // The user is there as the next one comes up, looks elsewhere (the task pauses), and leaves.
        rig.isAway = false
        rig.center.apply(.state(.confirming))
        rig.center.apply(.state(.paused))
        await rig.pass(5)
        #expect(rig.posted.count == 2)
        rig.isAway = true
        await rig.pass(60)
        #expect(rig.posted.count == 3)
        rig.finish(.stopped("Stopped."))
        await rig.pass(60)
        #expect(rig.posted.count == 4, "how it ended")
    }

    // MARK: What is kept

    private func temporary() -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        return (folder, folder.appending(path: "later.json"))
    }

    private func text(of file: URL) -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

    /// What was on the calendar is told, to a user who is away in a notification, and is never in the file.
    @Test func whatItReadOutIsNotKept() async {
        let (folder, file) = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: file)
        await rig.launch()
        _ = await rig.ask("every weekday at 9 tell me what's on my calendar today")
        rig.set(Self.at(23, 9))
        await rig.pass(11)
        #expect(await rig.until { rig.submitted.count == 1 })
        rig.isAway = true
        rig.finish(.done("One thing today: Oncology at 9:00."))
        #expect(await rig.until { rig.posted.last?.text == "One thing today: Oncology at 9:00." })
        #expect(await rig.until { text(of: file).contains("Done.") })
        #expect(!text(of: file).contains("Oncology"))
        // Deleted, nothing about it is left.
        rig.center.remove(rig.center.book.schedules[0])
        #expect(await rig.until { !text(of: file).contains("calendar") })
        #expect(rig.center.book.records.isEmpty)
    }

    @Test func aScheduleDeletedWhileItRunsLeavesNothing() async {
        let rig = LaterRig()
        await rig.launch()
        for delete in [true, false] {
            _ = await rig.ask("every weekday at 9 open Calendar")
            rig.set(rig.center.book.nextDue(now: rig.now, calendar: calendar) ?? rig.now)
            let before = rig.submitted.count
            await rig.pass(11)
            #expect(await rig.until { rig.submitted.count == before + 1 })
            if delete { rig.center.remove(rig.center.book.schedules[0]) } else { #expect(await rig.ask("cancel the calendar schedule") != nil) }
            rig.finish(.failed("Couldn't open Calendar."))
            #expect(rig.center.book.records.isEmpty && rig.center.book.schedules.isEmpty)
        }
    }

    @Test func resultsCanBeForgotten() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        await rig.pass(11)
        #expect(await rig.until { rig.submitted.count == 1 })
        rig.finish(.failed("Couldn't find the build."))
        #expect(rig.center.book.records.map(\.text) == ["Couldn't find the build."])
        rig.center.forgetResults()
        #expect(rig.center.book.records.isEmpty)
    }

    /// The schedules that couldn't be read are the user's words too: what forgets everything forgets them.
    @Test func whatCouldNotBeReadIsForgottenToo() async throws {
        let (folder, file) = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"schedules\": \"send the offer to Jane Doe".utf8).write(to: file)
        let aside = folder.appending(path: "later-unreadable.json")
        let rig = LaterRig(file: file)
        await rig.launch()
        #expect(rig.center.keepsUnreadable && text(of: aside).contains("Jane Doe"))
        // Also with no results to clear.
        rig.center.forgetResults()
        #expect(await rig.until { !rig.center.keepsUnreadable })
        #expect(!FileManager.default.fileExists(atPath: aside.path))
        // Right after a launch, before the file was even tried.
        try Data("not a book: Jane Doe".utf8).write(to: file)
        rig.center.shutdown()
        let next = rig.makeCenter()
        next.start()
        next.forgetResults()
        await next.untilLoaded()
        #expect(await rig.until { !FileManager.default.fileExists(atPath: aside.path) && !next.keepsUnreadable })
        next.shutdown()
    }

    /// Set back five hours: the next time isn't put off again at every look.
    @Test func aClockSetBackDoesNotHoldAnIntervalUp() async {
        let rig = LaterRig()
        rig.set(start + 5 * 3600)
        await rig.launch()
        _ = await rig.ask("every 30 minutes check the build")
        rig.set(start)
        rig.center.tick()
        #expect(rig.rings.last == start + 1800)
        rig.set(start + 1800)
        rig.center.tick()
        await rig.pass(11)
        #expect(await rig.until { rig.submitted == ["check the build"] })
    }

    @Test func itWaitsForTypingAndForALockedMac() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.center.dismissLoginOffer()
        rig.hold = .typing
        rig.set(start + 1200)
        await rig.pass(60)
        #expect(rig.center.banner == nil, "nothing comes up under the user's typing")
        rig.hold = nil
        await rig.pass(4)
        rig.hold = .typing
        await rig.pass(4)
        #expect(rig.center.banner?.kind == .waiting && !rig.center.escapeSkips, "Escape belongs to what is typed in")
        rig.hold = .locked
        await rig.pass(120)
        #expect(rig.center.banner == nil && rig.submitted.isEmpty)
        rig.hold = nil
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["check the build"] })
    }

    /// A text field left open and empty doesn't hold up what is due, and isn't touched before something is.
    @Test func aFieldLeftOpenGivesWayToWhatIsDue() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.center.dismissLoginOffer()
        rig.hold = .typing
        rig.fieldIsLeft = true
        await rig.pass(5)
        #expect(rig.askedToGiveWay == 0 && rig.hold == .typing)
        rig.fieldIsLeft = false
        rig.set(start + 1200)
        await rig.pass(5)
        #expect(rig.askedToGiveWay > 0 && rig.center.banner == nil && rig.submitted.isEmpty, "someone still types")
        rig.fieldIsLeft = true
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["check the build"] })
    }

    @Test func anHourLateItIsSkippedAloud() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 10, 1))
        rig.center.tick()
        #expect(await rig.until { rig.posted.count == 1 })
        #expect(rig.posted[0] == ("Open Calendar", "Skipped. It was due today at 09:00, but the Mac was asleep or Superdive wasn't open for more than an hour after that. Next: tomorrow at 09:00."))
        await rig.pass(20)
        #expect(rig.submitted.isEmpty && rig.posted.count == 1)
    }

    /// Without permission for notifications, the HUD and the menu say it.
    @Test func withoutNotificationsTheHUDSaysIt() async {
        let rig = LaterRig()
        rig.takesNotifications = false
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 11))
        rig.center.tick()
        #expect(await rig.until { rig.told.count == 1 })
        #expect(rig.center.book.records.first?.title == "Open Calendar")
    }

    @Test func severalDueAtOnceRunOneAfterAnother() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        _ = await rig.ask("every weekday at 9 open Mail")
        rig.set(Self.at(23, 9))
        rig.center.tick()
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["open Calendar"] })
        await rig.pass(60)
        #expect(rig.submitted.count == 1, "the first one still runs")
        rig.finish(.done(nil))
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["open Calendar", "open Mail"] })
    }

    /// Quit in the countdown, it starts after the relaunch; quit in the middle of the run, it doesn't start again, and says so.
    @Test func aRestartNeverRunsItTwice() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: folder.appending(path: "later.json"))
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(Self.at(23, 9))
        await rig.pass(5)
        await rig.relaunch()
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["open Calendar"] })
        rig.hasTask = false
        await rig.relaunch()
        #expect(rig.posted.contains { $0.text.contains("closed in the middle") })
        await rig.pass(60)
        #expect(rig.submitted.count == 1)
    }

    /// Nothing starts that couldn't be written down first.
    @Test func whatCannotBeSavedDoesNotStart() async throws {
        let blocked = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        try Data().write(to: blocked)
        defer { try? FileManager.default.removeItem(at: blocked) }
        let rig = LaterRig(file: blocked.appending(path: "later.json"))
        await rig.launch()
        #expect(await rig.ask("in 20 minutes check the build")?.contains("couldn't be saved") == true)
        #expect(rig.center.book.schedules.isEmpty)
    }

    @Test func openAtLoginIsOfferedOnce() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every weekday at 9 open Calendar")
        #expect(rig.center.banner?.kind == .offersLogin && rig.login == .off, "offered, never turned on by itself")
        rig.center.setLogin(true)
        #expect(rig.login == .on && rig.center.banner == nil)
        rig.login = .off
        _ = await rig.ask("every weekday at 10 open Mail")
        #expect(rig.center.banner == nil)
    }

    @Test func aCodingAgentCannotScheduleAndAScheduleMakesNoOther() async {
        let rig = LaterRig()
        await rig.launch()
        #expect(await rig.ask("every Friday at four, send the report", origin: .agent) == "Only you can schedule something.")
        #expect(rig.center.take("every Friday at four, send the report", origin: .later, taskRunning: false) == nil)
        #expect(rig.center.book.schedules.isEmpty)
        #expect(await rig.ask("every minute check the build") == "Superdive can do something every 5 minutes at most.")
    }

    @Test func listsAndCancels() async {
        let rig = LaterRig()
        await rig.launch()
        #expect(await rig.ask("what's scheduled")?.hasPrefix("Nothing is scheduled.") == true)
        _ = await rig.ask("every Friday at four, do my weekly report")
        _ = await rig.ask("igal tööpäeval kell 9 ava Kalender")
        #expect(await rig.ask("what's scheduled") == "• Every Friday at 16:00: do my weekly report\n• Every weekday at 09:00: ava Kalender")
        #expect(await rig.ask("stop all schedules")?.hasPrefix("All 2 schedules are off.") == true)
        #expect(rig.rings.last == .some(nil), "nothing is due any more")
        #expect(await rig.ask("start all schedules") == "All 2 schedules are on.")
        #expect(await rig.ask("cancel the Friday report") == "Cancelled: Weekly report.")
        #expect(rig.center.book.schedules.map(\.request) == ["ava Kalender"])
    }

    /// While the report is being done, "stop" with its name is for this one. The next ones come.
    @Test func stoppedByItsNameWhileItRunsItComesUpAgain() async {
        for (sentence, stops) in [("stop the weekly report", 1), ("skip the report", 1), ("stop", 0), ("don't send it to Anna", 0), ("don't use the weekly report from Anna", 0), ("don't do the weekly report", 0)] {
            let rig = LaterRig()
            await rig.launch()
            _ = await rig.ask("every Friday at four, do my weekly report")
            rig.set(Self.at(25, 16))
            await rig.pass(11)
            #expect(await rig.until { rig.submitted.count == 1 })
            #expect(await rig.ask(sentence) == (stops == 1 ? "" : nil), "\(sentence)")
            #expect(rig.stops == stops && rig.center.book.schedules.count == 1, "\(sentence)")
        }
    }

    /// The task may have been paused for these words, and goes on once they are taken: it is stopped before that.
    @Test func stoppedByItsNameItStopsAtOnce() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every Friday at four, do my weekly report")
        rig.set(Self.at(25, 16))
        await rig.pass(11)
        #expect(await rig.until { rig.submitted.count == 1 })
        let answer = rig.center.take("stop the weekly report", origin: .typed, taskRunning: true)
        #expect(rig.stops == 1)
        #expect(await answer?() == "" && rig.stops == 1)
    }

    /// With nothing counting down either, only "cancel" and "every Friday" take it away.
    @Test(arguments: ["don't do my weekly report", "don't do the weekly report", "skip the weekly report"])
    func notDoingItLeavesItInTheBook(sentence: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("every Friday at four, do my weekly report")
        #expect(await rig.ask(sentence) == nil, "\(sentence)")
        #expect(rig.center.book.schedules.count == 1)
    }

    /// Cancelled just as it starts, it doesn't start, also a one-time one that has left the book already.
    @Test(arguments: ["every weekday at 9 do the report", "tomorrow at 9 do the report"])
    func cancelledJustAsItStartsItDoesNotStart(asked: String) async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask(asked)
        rig.set(Self.at(23, 9))
        rig.center.tick()
        rig.center.startNow()
        let answer = rig.center.take("cancel the report", origin: .typed, taskRunning: false)
        #expect(await answer?() == "Cancelled: Report.")
        #expect(await rig.until { !rig.center.isAboutToStart })
        await rig.pass(30)
        #expect(rig.submitted.isEmpty && rig.center.book.schedules.isEmpty && rig.center.book.started == nil)
    }

    // MARK: What was done before

    /// Said back, so the user hears what was understood, and done in its own words.
    @Test(arguments: [
        ("do this every day at nine", "Every day at 09:00: open Numbers and update the sales sheet. Next: tomorrow at 09:00.", "open Numbers and update the sales sheet"),
        ("do it again in an hour", "Today at 15:00: open Numbers and update the sales sheet.", "open Numbers and update the sales sheet"),
        ("do the same thing every Friday and send it to Anna", "Every Friday at 09:00: open Numbers and update the sales sheet and send it to Anna. Next: Friday, 25 December at 09:00.", "open Numbers and update the sales sheet and send it to Anna"),
        ("tee sama homme kell üheksa", "Homme kell 09:00: open Numbers and update the sales sheet.", "open Numbers and update the sales sheet"),
    ])
    func theLastTaskIsWhatIsDoneAgain(asked: String, reply: String, request: String) async {
        // It ended a while ago, still runs, or came with a "please".
        for last in [LastTask(request: "open Numbers and update the sales sheet", ago: 590), LastTask(request: "open Numbers and update the sales sheet"), LastTask(request: "Please open Numbers and update the sales sheet.", ago: 3),
                     LastTask(request: "and open Numbers and update the sales sheet", isContinuation: true, ago: 3)] {
            let rig = LaterRig()
            await rig.launch()
            rig.last = last
            #expect(await rig.ask(asked) == reply, "\(last)")
            #expect(rig.center.book.schedules.map(\.request) == [request])
        }
    }

    /// Too long ago, nothing yet, private, or no sentence of its own: it says what to say, and schedules nothing.
    @Test(arguments: [nil, LastTask(request: "open Mail", ago: 601), LastTask(request: "what's on my calendar", ago: 5, staysInTask: true), LastTask(request: "open Signal", staysInTask: true), LastTask(request: "send it to Anna", ago: 5),
                      LastTask(request: "only the unread ones", isContinuation: true, ago: 5), LastTask(request: "", ago: 5)])
    func whatItCannotTellIsNotScheduled(last: LastTask?) async {
        let rig = LaterRig()
        await rig.launch()
        rig.last = last
        #expect(await rig.ask("do this every morning at nine") == "Superdive can't tell what to do then: say it in full, like “every weekday at 9 open Calendar”.")
        #expect(await rig.ask("tee seda iga päev") == "Superdive ei tea, mida siis teha: ütle see täies pikkuses, näiteks „igal tööpäeval kell 9 ava Kalender“.")
        #expect(await rig.ask("when the build is done, do the same thing")?.hasPrefix("Superdive can't tell") == true)
        #expect(rig.center.book.isEmpty && rig.askedForNotifications == 0)
    }

    /// The last task with something else about it: those words mean nothing by then, and it isn't quite the last task.
    @Test(arguments: ["do the same for Anna every Friday", "every Friday do the same but send it to Mark", "do this for all my files every morning at nine", "when Anna replies, do the same for her"])
    func whatSaysMoreOfItIsNotScheduled(asked: String) async {
        let rig = LaterRig()
        await rig.launch()
        rig.last = LastTask(request: "open Numbers and update the sales sheet", ago: 5)
        #expect(await rig.ask(asked)?.hasPrefix("Superdive can't tell what to do then: say it in full") == true)
        #expect(await rig.ask("tee sama Karinile igal reedel")?.hasPrefix("Superdive ei tea, mida siis teha") == true)
        #expect(rig.center.book.isEmpty)
    }

    /// "Don't do this every Friday" is the opposite of a schedule.
    @Test func aNoInFrontOfItSchedulesNothing() async {
        let rig = LaterRig()
        await rig.launch()
        rig.last = LastTask(request: "open Numbers", ago: 5)
        #expect(await rig.ask("ära tee seda igal reedel") == nil)
        #expect(rig.center.book.isEmpty)
    }

    /// "Do the same on Fridays" after another schedule is that one again, until a newer task.
    @Test func afterAnotherScheduleItIsThatOne() async {
        let rig = LaterRig()
        await rig.launch()
        rig.last = LastTask(request: "open Numbers", ago: 60)
        _ = await rig.ask("every weekday at 9 open Calendar")
        rig.set(rig.now + 30)
        rig.last?.ago = 90
        #expect(await rig.ask("do the same every Saturday at ten")?.hasPrefix("Every Saturday at 10:00: open Calendar.") == true)
        rig.set(rig.now + 30)
        rig.last?.ago = 5
        #expect(await rig.ask("do the same every Sunday at ten")?.hasPrefix("Every Sunday at 10:00: open Numbers.") == true)
        rig.last?.ago = nil
        #expect(await rig.ask("do the same every Monday at ten")?.hasPrefix("Every Monday at 10:00: open Numbers.") == true)
    }

    /// What followed a watch had its "it" from what happened then.
    @Test func whatFollowedAWatchIsNotRepeated() async {
        let rig = LaterRig()
        rig.front = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 8)
        rig.folder.list.withLock { $0 = [Self.file("film.mp4.crdownload", at: start)] }
        await rig.launch()
        _ = await rig.ask("when the download finishes, open it")
        #expect(await rig.until { rig.folder.looks.withLock { $0 } > 2 })
        rig.folder.list.withLock { $0 = [Self.file("film.mp4", at: start)] }
        #expect(await rig.until { !rig.posted.isEmpty })
        await rig.pass(12)
        #expect(await rig.until { rig.submitted.count == 1 })
        for request in [rig.submitted[0], rig.submitted[0] + " (then: in QuickTime)"] {
            rig.last = LastTask(request: request, ago: 5)
            #expect(await rig.ask("do this every morning at nine")?.hasPrefix("Superdive can't tell") == true, "\(request)")
            #expect(rig.center.book.schedules.isEmpty)
        }
    }

    @Test func whatFollowsAWatchCanBeTheLastTask() async {
        let rig = LaterRig()
        await rig.launch()
        rig.last = LastTask(request: "open the log", ago: 5)
        #expect(await rig.ask("when the build is done, do the same thing") == "Watching Xcode until the build is done, for 2 hours at most. Then: open the log.")
        #expect(await rig.ask("when the export is done, send it to Anna")?.hasSuffix("Then: send it to Anna.") == true, "that is the export")
    }

    // MARK: When its own task is done

    /// No window is watched for it: the task's own end is told, once.
    @Test(arguments: [("tell me when it's done", "I'll tell you when it's done.", "Done."), ("let me know when you're finished", "I'll tell you when it's done.", "Done."), ("ütle mulle, kui see on valmis", "Ütlen sulle, kui see on valmis.", "Tehtud.")])
    func theEndOfTheTaskIsTold(asked: String, reply: String, told: String) async {
        let rig = LaterRig()
        await rig.launch()
        (rig.tasks, rig.hasTask) = (1, true)
        #expect(await rig.ask(asked) == reply)
        #expect(rig.center.book.isEmpty && !rig.center.looksAtScreen && rig.askedForNotifications == 1)
        rig.isAway = true
        rig.center.apply(.state(.acting))
        #expect(rig.posted.isEmpty && rig.saidOfEnds.isEmpty)
        rig.finish(.done(nil))
        #expect(rig.saidOfEnds == [told])
        #expect(await rig.until { rig.posted.map(\.text) == [told] })
        (rig.tasks, rig.hasTask) = (2, true)
        rig.finish(.done(nil))
        await rig.pass(1)
        #expect(rig.posted.count == 1 && rig.saidOfEnds.count == 1 && rig.center.book.records.isEmpty)
    }

    /// The HUD shows it to a user who is there. An end without a reply has words all the same, but not after the user's own Stop,
    /// and not to a locked Mac.
    @Test func howItIsToldFollowsHowItEnded() async {
        for (outcome, isAway, isLocked, posted, said) in [
            (Outcome.done("Sent to Anna."), false, false, [String](), ["Sent to Anna."]), (.failed("Couldn't find the file."), false, false, [], ["Couldn't find the file."]),
            (.failed("Couldn't find the file."), true, false, ["Couldn't find the file."], ["Couldn't find the file."]), (.stopped("Stopped."), false, false, [], []), (.done("Sent to Anna."), true, true, ["Sent to Anna."], []),
        ] {
            let rig = LaterRig()
            await rig.launch()
            (rig.tasks, rig.hasTask) = (1, true)
            _ = await rig.ask("tell me when it's done")
            rig.isAway = isAway
            rig.isLocked.withLock { $0 = isLocked }
            rig.finish(outcome)
            #expect(await rig.until { rig.posted.map(\.text) == posted }, "\(outcome)")
            #expect(rig.saidOfEnds == said, "\(outcome)")
        }
    }

    @Test func withoutNotificationsTheHUDSaysThatItIsDone() async {
        let rig = LaterRig()
        rig.takesNotifications = false
        await rig.launch()
        (rig.tasks, rig.hasTask) = (1, true)
        _ = await rig.ask("tell me when it's done")
        rig.isAway = true
        rig.finish(.done("All sorted."))
        #expect(await rig.until { rig.told == ["All sorted."] })
    }

    @Test func aReminderForTheEndOfTheTaskIsToldWithIt() async {
        let rig = LaterRig()
        await rig.launch()
        (rig.tasks, rig.hasTask) = (1, true)
        #expect(await rig.ask("remind me when it's done to call my mum") == "I'll tell you when it's done. Reminder: call your mum.")
        rig.finish(.done("Sent."))
        #expect(await rig.until { rig.posted.map(\.text) == ["Sent. Reminder: call your mum."] }, "also to a user who is there")
        #expect(rig.saidOfEnds == ["Sent. Reminder: call your mum."])
    }

    /// Asked once more, or for something else too, what was to be told is still told.
    @Test func askedAgainNoReminderIsLost() async {
        let rig = LaterRig()
        await rig.launch()
        (rig.tasks, rig.hasTask) = (1, true)
        _ = await rig.ask("when it's done, remind me to call Anna")
        #expect(await rig.ask("tell me when it's done") == "I'll tell you when it's done. Reminder: call Anna.")
        #expect(await rig.ask("remind me when it's done to buy milk") == "I'll tell you when it's done. Reminder: call Anna, buy milk.")
        #expect(await rig.ask("remind me when it's done to buy milk") == "I'll tell you when it's done. Reminder: call Anna, buy milk.")
        rig.finish(.done("Sent."))
        #expect(rig.saidOfEnds == ["Sent. Reminder: call Anna, buy milk."])
        // The next task has none of it.
        (rig.tasks, rig.hasTask) = (2, true)
        #expect(await rig.ask("tell me when it's done") == "I'll tell you when it's done.")
    }

    /// Another task took its place: that one's end isn't what was asked about.
    @Test func theEndOfAnotherTaskIsNotTold() async {
        let rig = LaterRig()
        await rig.launch()
        (rig.tasks, rig.hasTask) = (1, true)
        _ = await rig.ask("tell me when it's done")
        rig.isAway = true
        rig.tasks = 2
        rig.finish(.done("Something else."))
        await rig.pass(1)
        #expect(rig.posted.isEmpty && rig.saidOfEnds.isEmpty)
    }

    /// A schedule's own task tells a user who is away anyway: not twice.
    @Test func theEndOfAScheduledTaskIsToldOnce() async {
        let rig = LaterRig()
        await rig.launch()
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        await rig.pass(11)
        #expect(await rig.until { rig.submitted.count == 1 })
        #expect(await rig.ask("let me know when it's done") == "I'll tell you when it's done.")
        rig.isAway = true
        rig.finish(.done("It passed."))
        #expect(await rig.until { !rig.posted.isEmpty })
        await rig.pass(1)
        #expect(rig.posted.map(\.text) == ["It passed."] && rig.saidOfEnds == ["It passed."])
    }

    /// The copy of Superdive without the schedules still tells of its own task. A coding agent can't ask for it.
    @Test func anyCopyTellsOfItsOwnTask() async {
        let rig = LaterRig()
        rig.center.standBy()
        (rig.tasks, rig.hasTask) = (1, true)
        #expect(await rig.ask("tell me when it's done") == "I'll tell you when it's done.")
        rig.finish(.done(nil))
        #expect(rig.saidOfEnds == ["Done."])
        #expect(await rig.ask("do this every morning at nine")?.hasPrefix("Another copy of Superdive") == true)
        (rig.tasks, rig.hasTask) = (2, true)
        #expect(await rig.ask("tell me when it's done", origin: .agent) == "Only you can schedule something.")
        rig.finish(.done(nil))
        #expect(rig.saidOfEnds.count == 1)
    }

    // MARK: Watches

    @Test func aWatchTellsAndThenDoesTheNextThing() async {
        let rig = LaterRig()
        rig.answers.withLock { $0 = [0.1, 0.1, 0.95] }
        await rig.launch()
        #expect(await rig.ask("when the build is done, open the log") == "Watching Xcode until the build is done, for 2 hours at most. Then: open the log.")
        #expect(rig.center.looksAtScreen && rig.center.watchingLine == "Watching Xcode, 0 min")
        // The clock only moves here, and both the questions and the second look need time to have passed.
        for _ in 0..<600 where rig.posted.isEmpty {
            rig.set(rig.now + 4)
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await rig.until { !rig.posted.isEmpty })
        #expect(rig.posted.first?.title == "Xcode")
        #expect(rig.posted.first?.text.hasSuffix("The build is done. Next: open the log.") == true)
        #expect(!rig.center.looksAtScreen)
        #expect(rig.submitted.isEmpty, "the countdown comes first")
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["open the log"] })
    }

    /// Asked only to tell or to remind, it does nothing when the time comes.
    @Test(arguments: [
        ("tell me when the update is ready to install", "Watching Xcode until the update is ready to install, for 2 hours at most.", "The update is ready to install."),
        ("remind me when the build is done to email my boss", "Watching Xcode until the build is done, for 2 hours at most. Reminder: email your boss.", "The build is done. Reminder: email your boss."),
    ])
    func whatWasOnlyToBeToldIsNeverDone(asked: String, started: String, told: String) async {
        let rig = LaterRig()
        rig.answers.withLock { $0 = [0.1, 0.1, 0.95] }
        await rig.launch()
        #expect(await rig.ask(asked) == started)
        for _ in 0..<600 where rig.posted.isEmpty {
            rig.set(rig.now + 4)
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await rig.until { !rig.posted.isEmpty })
        #expect(rig.posted.first?.text.hasSuffix(told) == true, "\(rig.posted)")
        #expect(rig.center.book.schedules.isEmpty && rig.center.banner == nil)
        await rig.pass(12)
        #expect(rig.submitted.isEmpty)
    }

    @Test func aFourthWatchIsRefusedAndAllCanBeStopped() async {
        let rig = LaterRig()
        await rig.launch()
        for name in ["export", "render", "build"] { #expect(await rig.ask("tell me when the \(name) finishes")?.hasPrefix("Watching Xcode") == true) }
        #expect(await rig.ask("tell me when the upload finishes")?.contains("3 things at most") == true)
        #expect(await rig.ask("stop watching") == "Stopped watching.")
        #expect(rig.center.book.watches.isEmpty && !rig.center.looksAtScreen)
    }

    /// A browser's downloads are in the folder: when macOS keeps it closed, that is said right away.
    @Test func aDownloadInABrowserNeedsTheFolder() async {
        let rig = LaterRig()
        rig.front = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 8)
        await rig.launch()
        #expect(await rig.ask("tell me when the download finishes")?.contains("Downloads folder") == true)
        #expect(rig.center.book.watches.isEmpty)
    }

    private static func file(_ name: String, at date: Date) -> DownloadedFile { DownloadedFile(name: name, size: 100, changed: date) }

    /// The file's name is shown. What is said may go to the voice service, and what is kept is in a file: neither has it.
    @Test func theNameOfADownloadIsOnlyShown() async {
        for estonian in [false, true] {
            for takesNotifications in [true, false] {
                let (folder, file) = temporary()
                defer { try? FileManager.default.removeItem(at: folder) }
                let rig = LaterRig(file: file)
                rig.front = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 8)
                rig.takesNotifications = takesNotifications
                rig.folder.list.withLock { $0 = [Self.file("Offer Jane Doe.pdf.crdownload", at: start)] }
                await rig.launch()
                #expect(await rig.ask(estonian ? "ütle, kui allalaadimine lõppeb" : "tell me when the download finishes") != nil)
                #expect(await rig.until { rig.folder.looks.withLock { $0 } > 2 }, "seen while it wasn't done")
                rig.folder.list.withLock { $0 = [Self.file("Offer Jane Doe.pdf", at: start)] }
                #expect(await rig.until { !rig.said.isEmpty })
                #expect((rig.posted.map(\.text) + rig.told).contains { $0.contains("Offer Jane Doe.pdf") })
                #expect(rig.said == [estonian ? "Allalaadimine lõppes." : "The download has finished."])
                #expect(await rig.until { text(of: file).contains(rig.said[0]) })
                #expect(!text(of: file).contains("Jane Doe"))
            }
        }
    }

    /// Made sensitive or hidden while it is watched, the app is let go of. A hidden one isn't named, on screen or in the file.
    @Test func anAppTakenAwayFromAWatchEndsIt() async {
        for (blind, title, text) in [(WatchBlind.appSensitive, "Xcode", "Stopped watching Xcode: it is on the list of sensitive apps now."),
                                     (.appHidden, "Superdive", "Stopped watching: that app is hidden from Superdive now.")] {
            let rig = LaterRig()
            await rig.launch()
            _ = await rig.ask("tell me when the export finishes")
            rig.blind.value.withLock { $0 = blind }
            #expect(await rig.until { rig.posted.count == 1 })
            #expect(rig.posted[0] == (title, text) && rig.center.book.watches.isEmpty)
            #expect(rig.center.book.records.map(\.title) == [title])
        }
    }

    /// Nothing is said aloud to a locked Mac: whoever is near it needn't be the user.
    @Test func aLockedMacIsNotSpokenTo() async {
        let rig = LaterRig()
        rig.front = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 8)
        rig.folder.list.withLock { $0 = [Self.file("film.mp4.crdownload", at: start)] }
        await rig.launch()
        _ = await rig.ask("tell me when the download finishes")
        #expect(await rig.until { rig.folder.looks.withLock { $0 } > 2 })
        rig.isLocked.withLock { $0 = true }
        rig.folder.list.withLock { $0 = [Self.file("film.mp4", at: start)] }
        #expect(await rig.until { rig.posted.count == 1 })
        try? await Task.sleep(for: .milliseconds(20))
        #expect(rig.said.isEmpty)
    }

    /// Superdive was closed as the download finished: opened again, it says so, and does what was to follow.
    @Test func aDownloadThatFinishedWhileClosedIsTold() async {
        let (folder, file) = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: file)
        rig.front = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 8)
        rig.folder.list.withLock { $0 = [Self.file("old.pdf", at: start - 86400), Self.file("film.mp4.crdownload", at: start)] }
        await rig.launch()
        #expect(await rig.ask("when the download finishes, open it")?.hasPrefix("Watching Downloads") == true)
        #expect(await rig.until { text(of: file).contains("the download finishes") })
        rig.center.shutdown()
        rig.folder.list.withLock { $0 = [Self.file("old.pdf", at: start - 86400), Self.file("film.mp4", at: start + 60)] }
        rig.set(start + 660)
        await rig.relaunch()
        #expect(await rig.until { rig.posted.count == 1 })
        #expect(rig.posted.first?.text == "film.mp4 has finished downloading. Next: open it.")
        await rig.pass(12)
        #expect(await rig.until { rig.submitted == ["The download has finished. Now open it"] })
    }

    @Test func aWatchGoesOnAfterARestart() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-later-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = LaterRig(file: folder.appending(path: "later.json"))
        await rig.launch()
        _ = await rig.ask("tell me when the export finishes")
        try? await Task.sleep(for: .milliseconds(30))
        await rig.relaunch()
        #expect(rig.center.book.watches.count == 1 && rig.posted.isEmpty)
        rig.center.shutdown()
    }
}

/// The session hands what is about later to the center, and nothing else.
@MainActor
@Suite struct LaterSessionTests {
    private final class Secrets: SecretStore {
        func read(account: String) throws -> String? { nil }
        func write(_ secret: String, account: String) throws {}
        func delete(account: String) throws {}
    }

    @Test func aTypedScheduleIsAnsweredWithoutATask() async throws {
        let suite = "superdive.tests.later.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let controller = LiveSessionController(settings: settings, keys: KeyStore(secrets: Secrets(), environment: [:], devFiles: []), signals: .quiet)
        let rig = LaterRig()
        await rig.launch()
        controller.later = rig.center
        let hud = HUDModel(session: controller, settings: settings)
        hud.later = rig.center
        let events = controller.events
        let listening = Task { @MainActor in for await event in events { hud.apply(event) } }
        defer { listening.cancel() }

        controller.submit("every Friday at four, do my weekly report")
        #expect(await rig.until { hud.reply != nil })
        #expect(hud.reply?.hasPrefix("Every Friday at 16:00") == true)
        #expect(!controller.hasTask && !controller.screenObserved)
        #expect(rig.center.book.schedules.count == 1)

        // A correction, a continuation and a sentence of the open mic go the same way.
        controller.runSpoken(.continueLast("and in 20 minutes check the build"), origin: .openMic)
        #expect(await rig.until { rig.center.book.schedules.count == 2 })
        #expect(!controller.hasTask)
    }

    /// "What's scheduled?", said with Talk while a task works: the task, paused only for the talking, goes on.
    @Test func aTaskPausedToAskAboutLaterGoesOn() async throws {
        for sentence in ["what's scheduled", "Mis on plaanis?", "in 20 minutes check the build"] {
            let suite = "superdive.tests.later.\(UUID().uuidString)"
            let defaults = try #require(MemoryDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = LiveSessionController(
                settings: SettingsStore(defaults: defaults),
                keys: KeyStore(secrets: Secrets(), environment: ["JEV_API_KEY": "test-key"], devFiles: []),
                makeBrain: { _ in NoBrain() }, warmUpServices: { _ in }, diagnostics: nil, t3CodeTokens: .inMemory(), screenIsLocked: { false }, signals: .quiet)
            let rig = LaterRig()
            await rig.launch()
            controller.later = rig.center
            controller.prewarm()
            // Up to `stop` in one go, so the task never gets to run.
            controller.submit("clear the drawings")
            controller.pauseToCorrect()
            let waits = controller.taskPaused
            controller.runSpoken(.correct(sentence), origin: .pushToTalk)
            let goesOn = !controller.taskPaused && controller.taskRunning
            controller.stop()
            #expect(waits && goesOn, "\(sentence)")
            #expect(await rig.until { controller.noTask })
            controller.shutdown()
        }
    }

    /// A schedule counts down in a session with nothing running. `memory`: not the user's own.
    private func counting() async throws -> (controller: LiveSessionController, settings: SettingsStore, rig: LaterRig, cleanup: () -> Void) {
        let suite = "superdive.tests.later.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        let memory = FileManager.default.temporaryDirectory.appending(path: "superdive-later-memory-\(UUID().uuidString).json")
        let settings = SettingsStore(defaults: defaults, memoryStore: MemoryStore(fileURL: memory))
        let controller = LiveSessionController(settings: settings, keys: KeyStore(secrets: Secrets(), environment: [:], devFiles: []),
                                               warmUpServices: { _ in }, diagnostics: nil, hiddenApps: HiddenApps(), forgetSavedSteps: { _ in }, signals: .quiet)
        let rig = LaterRig()
        await rig.launch()
        controller.later = rig.center
        _ = await rig.ask("in 20 minutes check the build")
        rig.set(start + 1200)
        rig.center.tick()
        #expect(controller.scheduleStarts)
        return (controller, settings, rig, { defaults.removePersistentDomain(forName: suite) })
    }

    /// Typed, said, by the Stop button, Escape twice or the phone: with nothing running yet, it is for the countdown.
    @Test func stopInAnyFormSkipsWhatCountsDown() async throws {
        let ways: [(String, @MainActor (LiveSessionController) -> Void)] = [
            ("typed", { $0.submit("stop") }), ("said", { $0.skipSchedule() }), ("button", { $0.stop() }),
            ("words that only a countdown takes", { $0.submit("don't do that") }), ("said to push to talk", { $0.runSpoken(.newTask("Cancel."), origin: .pushToTalk) }),
            ("typed with its name", { $0.submit("don't check the build") }), ("said with its name", { $0.runSpoken(.newTask("Skip the build."), origin: .openMic) }), ("said with its name to wait", { $0.putOffSchedule("check the build later") }),
            ("typed to wait", { $0.submit("not now") }), ("said to wait", { $0.putOffSchedule("Not right now.") }),
        ]
        for (name, stop) in ways {
            let (controller, _, rig, cleanup) = try await counting()
            defer { cleanup() }
            stop(controller)
            let told = name.hasSuffix("wait") ? "Put off until 14:30." : "Skipped. It won't run."
            #expect(await rig.until { rig.told == [told] }, "\(name): \(rig.told)")
            #expect(!controller.scheduleStarts && !controller.hasTask, "\(name)")
            await rig.pass(30)
            #expect(rig.submitted.isEmpty, "\(name)")
        }
    }

    /// What is kept about how schedules went goes with everything else that is forgotten.
    @Test func forgettingTakesTheResultsAlong() async throws {
        for hides in [false, true] {
            let (controller, settings, rig, cleanup) = try await counting()
            defer { cleanup() }
            controller.stop()
            #expect(rig.center.book.records.count == 1)
            if hides { controller.submit("Hide Calculator from Superdive") } else { await settings.resetMemory() }
            #expect(rig.center.book.records.isEmpty, "hides: \(hides)")
        }
        // "Forget everything", said or typed, clears the saved steps in the user's own file: here only read in the source.
        let session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        #expect(session.body(of: "if memoryCommand == .reset")?.contains("later?.forgetResults()") == true)
    }

    @Test func askedForAfterACodingAgentsTaskItIsTheUsers() async throws {
        let suite = "superdive.tests.later.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // With neither a key nor a model, no task gets as far as the screen.
        let models = MLXModelManager(modelsRootURL: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())"))
        let controller = LiveSessionController(settings: SettingsStore(defaults: defaults), keys: KeyStore(secrets: Secrets(), environment: [:], devFiles: []),
                                               mlxManager: models, warmUpServices: { _ in }, diagnostics: nil, signals: .quiet)
        let rig = LaterRig()
        await rig.launch()
        controller.later = rig.center
        _ = await controller.runAgentTask(AgentTask(words: "click Save"), in: nil, from: "Codex", onEvent: { _ in })
        #expect(controller.asker == "Codex")
        controller.submit("every Friday at four, do my weekly report")
        #expect(await rig.until { controller.request == "every Friday at four, do my weekly report" })
        #expect(controller.asker == nil && controller.reviewHand == nil)
    }

    /// The countdown shows with no session open, over the orb too, and one Escape skips it.
    @Test func theCountdownOpensTheHUDByItself() async throws {
        let suite = "superdive.tests.later.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let controller = LiveSessionController(settings: settings, keys: KeyStore(secrets: Secrets(), environment: [:], devFiles: []), signals: .quiet)
        let hud = HUDModel(session: controller, settings: settings)
        let rig = LaterRig()
        await rig.launch()
        hud.later = rig.center
        #expect(hud.phase == .hidden)
        _ = await rig.ask("in 20 minutes check the build")
        rig.center.dismissLoginOffer()
        #expect(hud.phase == .hidden)
        rig.set(start + 1200)
        rig.center.tick()
        #expect(hud.phase == .idle && hud.hasBanner && hud.orbState == nil && hud.hearsEscape)
        hud.escaped()
        #expect(hud.phase == .hidden && !hud.hearsEscape)
        #expect(rig.submitted.isEmpty)
    }

    /// Escape skips what counts down on screen first. Only the next one is for a card that a pause has put away, and only
    /// when the session says it can't be meant for something else.
    @Test func escapeSkipsTheCountdownBeforeACardThatIsAway() async throws {
        let suite = "superdive.tests.later.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = HUDTestSession()
        let hud = HUDModel(session: session, settings: SettingsStore(defaults: defaults))
        let rig = LaterRig()
        await rig.launch()
        hud.later = rig.center
        session.reviewRequest = 1
        for event in [PilotEvent.state(.routing), .state(.acting), .confirm(Step(kind: .click, target: "the Send button", risky: true)),
                      .state(.confirming), .state(.paused)] { hud.apply(event) }
        #expect(hud.hasHeldReview)
        #expect(!hud.escaped(), "the app they are in gets it")
        #expect(session.calls.isEmpty && hud.hasHeldReview)
        session.escapeDeclinesAwayCard = true
        _ = await rig.ask("in 20 minutes check the build")
        rig.center.dismissLoginOffer()
        rig.set(start + 1200)
        rig.center.tick()
        #expect(hud.hearsEscape)
        #expect(hud.escaped())
        #expect(session.calls.isEmpty && hud.hasHeldReview)
        #expect(hud.hearsEscape && hud.escaped())
        #expect(session.calls == ["answer false"] && !hud.hasHeldReview)
        #expect(!hud.hearsEscape)
    }
}
