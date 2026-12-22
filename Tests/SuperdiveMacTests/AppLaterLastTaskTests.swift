import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

// "Do this every morning at nine" and "tell me when it's done" in the app's own session, with the real Pilot and the real
// center. What macOS does by itself needs no screen, no permission and no model, and here it does nothing.

/// Says yes to everything and does nothing. While it holds, the task is at work.
private final class QuietMac: MacControl {
    private let state = Mutex((begun: 0, done: 0, holds: false))
    var begun: Int { state.withLock { $0.begun } }
    var done: Int { state.withLock { $0.done } }
    var holds: Bool {
        get { state.withLock { $0.holds } }
        set { state.withLock { $0.holds = newValue } }
    }

    func perform(_ command: MacCommand) async throws -> MacOutcome {
        state.withLock { $0.begun += 1 }
        while holds { try await Task.sleep(for: .milliseconds(5)) }
        state.withLock { $0.done += 1 }
        if case .calendar = command { return MacOutcome(said: "One thing tomorrow: Oncology at 9:00.") }
        return MacOutcome()
    }
}

/// Which app is in front, whatever the person at this Mac has there: with their own terminal, a task would stay in itself.
private final class FrontApp: Accessibility {
    private let app = Mutex(AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 0))
    func bring(_ name: String, _ bundleID: String) { app.withLock { $0 = AppInfo(name: name, bundleID: bundleID, pid: 0) } }

    func frontmostApp() async -> AppInfo? { app.withLock { $0 } }
    func actionableElement(at point: CGPoint) async -> UIElement? { nil }
    func lookalikes(of element: UIElement) async -> [UIElement] { [] }
    func focusedElement() async -> UIElement? { nil }
    func focusedValue() async -> String? { nil }
    func summary(limit: Int) async -> [UIElement] { [] }
    func isSecureInputActive() -> Bool { false }
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct NothingToSee: WatchEyes {
    func glance() async throws -> LumaGrid { throw WatchBlind.notAllowed }
    func look() async throws -> WatchedObservation { throw WatchBlind.notAllowed }
    func text(in observation: WatchedObservation) async -> [String] { [] }
    func stop() async {}
}

private struct NoDownloads: DownloadsListing {
    func files() async throws -> [DownloadedFile] { [] }
}

private let folder = "open the Downloads folder"
private let everyMorning = "Do this every morning at nine"

@MainActor
private final class LastTaskRig {
    let session: LiveSessionController
    let settings: SettingsStore
    let hud: HUDModel
    let center: LaterCenter
    let mac = QuietMac()
    let front = FrontApp()
    let overlay = OverlayModel()
    private final class Heard {
        var posted: [String] = []
        var ends: [String] = []
        var isAway = false
        var askedForNotifications = 0
    }

    private let heard = Heard()
    var posted: [String] { heard.posted }
    var ends: [String] { heard.ends }
    var isAway: Bool {
        get { heard.isAway }
        set { heard.isAway = newValue }
    }
    var askedForNotifications: Int { heard.askedForNotifications }
    var requests: [String] { center.book.schedules.map(\.request) }
    private var reading: Task<Void, Never>?

    init() async throws {
        let suite = "superdive.tests.last.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        settings = SettingsStore(defaults: defaults, memoryStore: MemoryStore(fileURL: FileManager.default.temporaryDirectory.appending(path: "\(suite).json")))
        settings.app.voiceReply.enabled = false
        // With neither a key nor a model, no other task gets as far as the screen.
        let models = MLXModelManager(modelsRootURL: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())"))
        session = LiveSessionController(settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: [:], devFiles: []), brain: .off, mlxManager: models, warmUpServices: { _ in },
                                        diagnostics: nil, t3CodeTokens: .inMemory(), hiddenApps: HiddenApps(), forgetSavedSteps: { _ in }, screenIsLocked: { false }, accessibility: front, makeMac: { [mac] _ in mac },
                                        activate: { _ in }, signals: .quiet)
        var ports = LaterPorts(eyes: { _ in NothingToSee() }, ask: { _, _ in (0, 0) }, downloads: NoDownloads())
        ports.twelveHours = false
        // As `AppModel.makeLater` has them.
        ports.hasTask = { [weak session] in session?.hasTask ?? false }
        ports.tasksStarted = { [weak session] in session?.tasksStarted ?? 0 }
        ports.lastTask = { [weak session] in await session?.lastTask() }
        ports.isAway = { [heard] in heard.isAway }
        ports.post = { [heard] _, text, _ in
            heard.posted.append(text)
            return true
        }
        ports.askForNotifications = { [heard] in heard.askedForNotifications += 1 }
        ports.sayEnd = { [heard, weak session] in
            heard.ends.append($0)
            session?.sayEnd($0)
        }
        center = LaterCenter(ports: ports, store: LaterStore(fileURL: nil))
        hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        session.hud = hud
        session.later = center
        session.overlay = overlay
        hud.later = center
        let events = session.events
        reading = Task { [hud, center] in
            for await event in events {
                center.apply(event)
                hud.apply(event)
            }
        }
        center.start()
        await center.untilLoaded()
    }

    func end() {
        session.stop()
        session.monitor.stop()
        center.shutdown()
        reading?.cancel()
    }

    func until(_ condition: () -> Bool) async -> Bool { await Starved.eventually(condition) }

    /// Runs a task to its end.
    func does(_ request: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        let before = mac.done
        session.submit(request)
        #expect(await until { mac.done == before + 1 && !session.hasTask }, "\(request)", sourceLocation: sourceLocation)
    }
}

private struct Unlocked: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await ScreenLock.$assumed.withValue(false) { try await function() }
    }
}

@MainActor
@Suite(Unlocked()) struct LaterLastTaskTests {
    /// Also with questions about later in between, for a second schedule, and in Estonian.
    @Test func whatWasJustDoneIsScheduledInItsOwnWords() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        await rig.does(folder)
        rig.session.submit("what's scheduled")
        #expect(await rig.until { rig.hud.reply?.hasPrefix("Nothing is scheduled.") == true })
        rig.session.submit(everyMorning)
        #expect(await rig.until { rig.requests == [folder] })
        #expect(await rig.until { rig.hud.reply?.hasPrefix("Every day at 09:00: open the Downloads folder. Next: ") == true }, "\(rig.hud.reply ?? "")")
        rig.session.submit("tee sama igal reedel kell neli")
        #expect(await rig.until { rig.requests == [folder, folder] })
        // A newer task is what "this" is from then on.
        await rig.does("louder")
        rig.session.submit("do it again in an hour")
        #expect(await rig.until { rig.requests == [folder, folder, "louder"] })
        #expect(rig.mac.done == 2, "scheduled, and not done now")
    }

    /// The task that runs is the last one too, and the one that was just stopped, whether or not it got to do anything.
    @Test func itMayStillRunOrHaveBeenStopped() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await rig.until { rig.mac.begun == 1 })
        rig.session.submit(everyMorning)
        #expect(await rig.until { rig.requests == [folder] })
        #expect(rig.session.taskRunning && rig.session.request == folder, "the task goes on")
        rig.session.stop()
        rig.session.submit("do it again in an hour")
        #expect(await rig.until { rig.requests == [folder, folder] })
        #expect(await rig.until { rig.session.noTask })
        rig.session.submit("open the Documents folder")
        rig.session.stop()
        #expect(await rig.until { rig.session.noTask })
        rig.session.submit("do it tomorrow at nine")
        #expect(await rig.until { rig.requests.count == 3 })
        #expect(rig.requests.last == "open the Documents folder" && rig.mac.done == 0)
    }

    /// "Do it again" right after Stop is the task that is still being stopped, and not the one before it.
    @Test func stoppedAndDoneAgainAtOnceItIsThatOne() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        await rig.does("louder")
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await rig.until { rig.mac.begun == 2 })
        rig.session.stop()
        #expect(!rig.session.noTask, "it is still on its way out")
        rig.session.submit("do it again")
        rig.session.submit(everyMorning)
        #expect(await rig.until { !rig.requests.isEmpty })
        #expect(rig.requests == [folder])
    }

    /// What corrects "do it again" is about the task done again. Its words go in where "it" stood.
    @Test func whatCorrectsDoingItAgainGoesWithTheTask() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        await rig.does(folder)
        for again in ["do it again", "do the same thing"] {
            rig.session.submit(again)
            rig.session.submit("but in a new window")
            #expect(await rig.until { rig.session.noTask })
            rig.session.submit(everyMorning)
            #expect(await rig.until { rig.requests.count == 1 }, "\(again): \(rig.hud.reply ?? "")")
            #expect(rig.requests == [folder + " (then: but in a new window)"], "\(again)")
            for schedule in rig.center.book.schedules { rig.center.remove(schedule) }
            await rig.does(folder)
        }
    }

    /// "Only the unread ones" carried on another task and means nothing without it, also once it was tried again.
    @Test func theRestOfATaskIsStillThatWhenDoneAgain() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        let refusal = LaterCopy().sayItInFull
        for again in ["", "Try again", "do it again"] {
            await rig.does(folder)
            rig.session.runSpoken(.continueLast("only the unread ones"), origin: .openMic)
            #expect(await rig.until { rig.session.noTask })
            switch again {
            case "": break
            case "Try again": rig.session.retry()
            default: rig.session.submit(again)
            }
            #expect(await rig.until { rig.session.noTask })
            let started = rig.session.tasksStarted
            rig.session.submit(everyMorning)
            #expect(await rig.until { rig.session.tasksStarted == started + 1 && rig.hud.reply == refusal || !rig.requests.isEmpty }, "\(again): \(rig.hud.reply ?? "")")
            #expect(rig.requests.isEmpty, "\(again)")
        }
    }

    /// Nothing done yet, what read the calendar or had a private app in front, what was forgotten, and what is nothing to do again.
    @Test func whatItCannotTellItSays() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        let refusal = LaterCopy().sayItInFull
        rig.session.submit(everyMorning)
        #expect(await rig.until { rig.hud.reply == refusal }, "nothing was done yet")

        for name in ["the calendar", "a private app", "forgotten", "hiding an app", "what it remembers"] {
            if name == "a private app" { rig.front.bring("Terminal", "com.apple.Terminal") }
            await rig.does(name == "the calendar" ? "what's on my calendar tomorrow" : folder)
            switch name {
            case "a private app": rig.front.bring("Notes", "com.apple.Notes")
            case "forgotten": rig.session.forgetRecentTasks(confirm: false)
            case "hiding an app": rig.session.submit("Hide Calculator from Superdive")
            case "what it remembers":
                rig.session.submit("remember that I take my tea black")
                #expect(await rig.until { rig.session.request != folder && !rig.session.hasTask })
            default: break
            }
            #expect(await rig.until { !rig.session.hasTask }, "\(name)")
            let started = rig.session.tasksStarted
            rig.session.submit(everyMorning)
            #expect(await rig.until { rig.session.tasksStarted == started + 1 && rig.hud.reply == refusal }, "\(name): \(rig.hud.reply ?? "")")
            #expect(rig.requests.isEmpty, "\(name)")
        }
    }

    /// A coding agent's task is none of the user's: theirs is still the last.
    @Test func aCodingAgentsTaskIsNotTheirs() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        await rig.does(folder)
        _ = await rig.session.runAgentTask(AgentTask(words: "click Save"), in: nil, from: "Codex", onEvent: { _ in })
        rig.session.submit(everyMorning)
        #expect(await rig.until { rig.requests == [folder] })
    }

    /// "Tell me when it's done" neither watches a window nor corrects the task.
    @Test func theEndOfTheRunningTaskIsTold() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await rig.until { rig.session.taskRunning })
        rig.session.submit("let me know when it's done")
        #expect(rig.askedForNotifications == 1, "it was taken at once")
        #expect(rig.center.book.watches.isEmpty && !rig.center.looksAtScreen && rig.session.request == folder)
        rig.isAway = true
        rig.mac.holds = false
        #expect(await rig.until { rig.posted == ["Done."] && rig.ends == ["Done."] })
        #expect(rig.mac.done == 1, "it went on, and wasn't begun again")
    }

    /// A correction begins the task anew: what it replaced has no end to tell, and the task has one.
    @Test func theEndOfACorrectedTaskIsToldOnce() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        rig.isAway = true
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await rig.until { rig.mac.begun == 1 })
        rig.session.submit("let me know when it's done")
        // Nothing here can plan that, so the task ends with a reason once the step under way is done.
        rig.session.submit("sort it by date as well")
        rig.mac.holds = false
        #expect(await rig.until { rig.session.noTask && !rig.posted.isEmpty })
        #expect(rig.posted.count == 1 && rig.ends == rig.posted && rig.posted != ["Done."], "\(rig.posted), \(rig.ends)")
        await rig.does("louder")
        #expect(rig.posted.count == 1 && rig.ends.count == 1, "the next task wasn't asked about")
    }

    /// With spoken replies on, an end without a reply has words too. One that the session has said isn't said again.
    @Test func theEndIsSaidOnceWithRepliesOn() async throws {
        let rig = try await LastTaskRig()
        defer { rig.end() }
        rig.session.sayEnd("Done.")
        #expect(rig.overlay.subtitle == nil, "replies are off")
        // No key for the voice: what would be said shows as a subtitle.
        rig.settings.app.voiceReply.enabled = true
        rig.session.sayEnd("Done.")
        #expect(rig.overlay.subtitle?.text == "Done.")
        rig.overlay.clearSubtitle()
        rig.session.sayEnd("Done.")
        #expect(rig.overlay.subtitle == nil)
    }
}
