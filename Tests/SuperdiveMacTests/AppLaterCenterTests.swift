import Foundation
import SuperdiveMac
import Synchronization
import Testing
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.AppInfo
import protocol SuperdiveCore.Brain
import struct SuperdiveCore.BrainRequest
import struct SuperdiveCore.DownloadedFile
import protocol SuperdiveCore.DownloadsListing
import enum SuperdiveCore.DiagnosticVoiceGateResult
import struct SuperdiveCore.LaterBook
import enum SuperdiveCore.LaterHold
import class SuperdiveCore.LaterStore
import struct SuperdiveCore.LumaGrid
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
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

private final class NoFolder: DownloadsListing {
    func files() async throws -> [DownloadedFile] { throw WatchBlind.notAllowed }
}

/// The Mac and the session as the center sees them, with time that moves only when told.
@MainActor
private final class LaterRig {
    let clock = Mutex(start)
    var hold: LaterHold?
    var isAway = false
    var hasTask = false
    var tasks = 0
    var submitted: [String] = []
    var told: [String] = []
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
        var ports = LaterPorts(eyes: { _ in BusyWindow() }, ask: { [answers = Answers(self)] _, _ in answers.next() }, downloads: NoFolder())
        ports.now = { [clock = ClockBox(self)] in clock.now }
        ports.calendar = { calendar }
        ports.twelveHours = false
        ports.hold = { [self] in hold ?? (hasTask ? .task : nil) }
        ports.isAway = { [self] in isAway }
        ports.submit = { [self] request in
            submitted.append(request)
            tasks += 1
            hasTask = true
        }
        ports.hasTask = { [self] in hasTask }
        ports.tasksStarted = { [self] in tasks }
        ports.tell = { [self] in told.append($0) }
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
            if [.milliseconds(500), .milliseconds(1500), .milliseconds(1600)].contains(duration) { return try await Task.sleep(for: .milliseconds(2)) }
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
        for _ in 0..<1000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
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
    func glance() async throws -> LumaGrid {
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
        #expect(rig.center.book.records.first?.text == "Sent to Anna.")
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
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let controller = LiveSessionController(settings: settings, keys: KeyStore(secrets: Secrets(), environment: [:], devFiles: []))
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
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = LiveSessionController(
                settings: SettingsStore(defaults: defaults),
                keys: KeyStore(secrets: Secrets(), environment: ["JEV_API_KEY": "test-key"], devFiles: []),
                makeBrain: { _ in NoBrain() }, warmUpServices: { _ in }, diagnostics: nil, t3CodeTokens: .inMemory(), screenIsLocked: { false })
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

    /// The countdown shows with no session open, over the orb too, and one Escape skips it.
    @Test func theCountdownOpensTheHUDByItself() async throws {
        let suite = "superdive.tests.later.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let controller = LiveSessionController(settings: settings, keys: KeyStore(secrets: Secrets(), environment: [:], devFiles: []))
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
}
