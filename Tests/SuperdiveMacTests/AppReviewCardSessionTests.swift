import CoreGraphics
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

// The review card and the pauses around it in the app's own session, with the real Pilot, the real Guard and the real
// HUD model. A hidden app is what makes a task ask here: it needs no screen, no permission and no model.

private let finder = HiddenApp(bundleID: "com.apple.finder", name: "Finder")
/// On every Mac; nothing opens it here.
private let calculator = HiddenApp(bundleID: "com.apple.calculator", name: "Calculator")
private let folder = "open the Downloads folder"
/// Never done beside a task, as a folder is, and over at once without the screen or the Brain: memory is off here.
private let ownTask = "remember that I take my tea black"

/// Carries out nothing: notes what it was asked, and asks first for a folder while Finder is hidden, as the real one does.
private final class CardMac: MacControl {
    private struct State {
        var done: [MacCommand] = []
        var holds = false
    }

    private let hidden: HiddenApps
    private let state = Mutex(State())
    var done: [MacCommand] { state.withLock { $0.done } }
    /// While true, a command that opens something doesn't finish: the task is at work.
    var holds: Bool {
        get { state.withLock { $0.holds } }
        set { state.withLock { $0.holds = newValue } }
    }

    init(hidden: HiddenApps) { self.hidden = hidden }

    func perform(_ command: MacCommand) async throws -> MacOutcome {
        guard case .web = command else {
            state.withLock { $0.done.append(command) }
            return MacOutcome()
        }
        if let app = hidden.app(for: finder.bundleID) { throw HiddenAppInTheWay(app: app, wanted: true) }
        state.withLock { $0.done.append(command) }
        while holds { try await Task.sleep(for: .milliseconds(5)) }
        return MacOutcome()
    }
}

/// Capture that only says whether it runs.
private final class StillCapture: CapturingEyes {
    private let running = Mutex(false)
    private let started = Mutex(0)
    var isRunning: Bool { running.withLock { $0 } }
    var starts: Int { started.withLock { $0 } }

    func start() async throws {
        running.withLock { $0 = true }
        started.withLock { $0 += 1 }
    }

    func stop() async { running.withLock { $0 = false } }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> SuperdiveCore.Observation {
        SuperdiveCore.Observation(frame: try await crop(.zero))
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}

    func crop(_ region: CGRect) async throws -> Frame {
        Frame(sequence: 1, capturedAt: .now, image: Data([1]), format: .jpeg, pixelSize: CGSize(width: 10, height: 10),
              displayFrame: CGRect(x: 0, y: 0, width: 10, height: 10))
    }

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool { false }
}

private struct NoNetwork: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
}

/// A T3 Code server that takes its time, and then isn't there.
private final class SlowT3: HTTPTransport, T3CodeWebSocketTransport {
    private let answers = Mutex(false)
    func giveUp() { answers.withLock { $0 = true } }

    private func wait() async throws {
        while !answers.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        throw URLError(.cannotConnectToHost)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await wait()
        throw URLError(.cannotConnectToHost)
    }

    func connect(url: URL, headers: [String: String]) async throws -> any T3CodeWebSocketConnection {
        try await wait()
        throw URLError(.cannotConnectToHost)
    }
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

/// A microphone that hears nothing.
private actor SilentMicrophone: AudioCaptureSource {
    private var chunks: AsyncStream<Data>.Continuation?

    func start() async throws -> AudioCapture {
        stop()
        let (stream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, sink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        sink.finish()
        self.chunks = chunks
        return AudioCapture(chunks: stream, levels: levels)
    }

    func stop() {
        chunks?.finish()
        chunks = nil
    }
}

/// Scribe with nothing to say.
private actor SilentScribe: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    init() { (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self) }
    func connect() async throws { continuation.yield(.started) }
    func send(pcm: Data) {}
    func commit() {}
    func close() { continuation.finish() }
}

@MainActor
private final class CardRig {
    let session: LiveSessionController
    let settings: SettingsStore
    let hud: HUDModel
    let hidden = HiddenApps()
    let mac: CardMac
    let capture = StillCapture()
    let t3 = SlowT3()
    private let suite = "superdive.tests.cards.\(UUID().uuidString)"
    private var reading: Task<Void, Never>?

    init(hiding apps: [HiddenApp] = [finder], keys: [String: String] = [:]) throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        settings = SettingsStore(defaults: defaults, memoryStore: MemoryStore(
            fileURL: FileManager.default.temporaryDirectory.appending(path: "\(suite).json")))
        settings.app.hiddenApps = apps
        settings.app.voiceReply.enabled = false
        settings.app.t3Code.serverURL = "http://127.0.0.1:3773"
        mac = CardMac(hidden: hidden)
        session = LiveSessionController(
            settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: keys, devFiles: []), brain: .off,
            jevTransport: NoNetwork(), warmUpServices: { _ in }, diagnostics: nil,
            t3CodeClient: T3CodeClient(http: t3, webSocket: t3), t3CodeTokens: .inMemory(initialToken: "test-only"),
            hiddenApps: hidden, forgetSavedSteps: { _ in }, capture: capture, makeMac: { [mac] _ in mac },
            ears: Ears(microphone: SilentMicrophone(), computer: SilentMicrophone()) { _ in SilentScribe() })
        hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        hud.endTyping = { _ in }
        session.hud = hud
        let events = session.events
        reading = Task { [hud] in for await event in events { hud.apply(event) } }
    }

    func end() {
        session.stop()
        session.monitor.stop()
        reading?.cancel()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func shows(_ phase: HUDPhase) async -> Bool { await Starved.eventually { hud.phase == phase } }

    /// A task that asks for its card, and the card's number.
    func card() async throws -> Int {
        session.submit(folder)
        #expect(await shows(.needsYou))
        return try #require(session.reviewRequest)
    }

    /// What a sentence of the open mic does now.
    func heard(_ sentence: String) -> VoiceRouting.SpokenAction {
        VoiceRouting.heard(sentence, mode: .openMic, taskRunning: session.taskRunning, checking: false,
                           taskPaused: session.taskPaused, reviewWaiting: session.reviewWaiting)
    }

    /// Nothing answers yes to the card that is away, by any way there is, and Resume is still what brings it back.
    func expectAway(_ card: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await shows(.paused), sourceLocation: sourceLocation)
        #expect(!session.reviewWaiting && session.spokenReview == nil, "voice has no card to answer", sourceLocation: sourceLocation)
        #expect(hud.hasHeldReview && hud.spokenReview == nil, sourceLocation: sourceLocation)
        session.answerReview(true, request: card)
        session.answerConfirm(true)
        hud.answer(true)
        #expect(session.reviewRequest == card, "it still waits", sourceLocation: sourceLocation)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(mac.done.isEmpty && session.hasTask, sourceLocation: sourceLocation)
        #expect(hud.hasHeldReview && hud.resumeButtonTitle == HUDCopy.showReview, sourceLocation: sourceLocation)
        #expect(heard("Superdive, resume") == .resumeTask, sourceLocation: sourceLocation)
    }

    /// The card is back, and a click on it carries the step out.
    func expectBackAndApprove(_ card: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await shows(.needsYou), sourceLocation: sourceLocation)
        #expect(session.reviewWaiting && session.reviewRequest == card && hud.spokenReview?.request == card,
                sourceLocation: sourceLocation)
        #expect(mac.done.isEmpty, sourceLocation: sourceLocation)
        hud.answer(true)
        #expect(await Starved.eventually { mac.done.count == 1 && !session.hasTask }, sourceLocation: sourceLocation)
        #expect(await shows(.done), sourceLocation: sourceLocation)
    }
}

/// The tests run as on an unlocked Mac: a locked one starts no task, and this one may be locked while they run.
private struct Unlocked: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await ScreenLock.$assumed.withValue(false) { try await function() }
    }
}

@MainActor
@Suite(Unlocked()) struct ReviewCardSessionTests {
    @Test func waitPutsTheCardAwayAndResumeBringsItBack() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        #expect(rig.heard("Wait.") == .pauseTask)
        rig.session.pauseTask()
        await rig.expectAway(card)
        rig.session.resumeTask()
        await rig.expectBackAndApprove(card)
    }

    /// The Pilot is paused already while a card shown again waits: it says nothing more that would take the card away.
    @Test func waitPutsAwayACardThatWasShownAgainToo() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.pauseTask()
        await rig.expectAway(card)
        rig.session.resumeTask()
        #expect(await rig.shows(.needsYou))
        rig.session.pauseTask()
        await rig.expectAway(card)
        rig.session.resumeTask()
        #expect(await rig.shows(.needsYou))
        rig.session.screenLock.onLock()
        await rig.expectAway(card)
        rig.session.resumeTask()
        await rig.expectBackAndApprove(card)
    }

    @Test func aLockPutsTheCardAwayAndResumeBringsItBack() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.screenLock.onLock()
        await rig.expectAway(card)
        rig.session.screenLock.onUnlock()
        #expect(rig.session.notice == ScreenLock.unlockedMessage)
        await rig.expectAway(card)
        rig.hud.resume()
        await rig.expectBackAndApprove(card)
    }

    /// "Resume", and before the card is back "wait", or the Mac locks.
    @Test(arguments: [false, true]) func theLastWordWinsWhileTheCardComesBack(locks: Bool) async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.pauseTask()
        await rig.expectAway(card)
        rig.session.resumeTask()
        if locks { rig.session.screenLock.onLock() } else { rig.session.pauseTask() }
        try await Task.sleep(for: .milliseconds(80))
        await rig.expectAway(card)
        rig.session.resumeTask()
        await rig.expectBackAndApprove(card)
    }

    /// Saying no needs no card on screen.
    @Test func aCardThatIsAwayCanStillBeDeclined() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.pauseTask()
        await rig.expectAway(card)
        rig.hud.answer(false)
        #expect(await Starved.eventually { !rig.session.hasTask })
        #expect(rig.mac.done.isEmpty)
    }

    // MARK: What is no task of the Pilot's

    /// The question whether to show an app again has nothing to pause: "wait" and a lock leave it where it is, and the next
    /// task starts as any other.
    @Test func aQuestionOutsideATaskLeavesNoPauseBehind() async throws {
        let rig = try CardRig(hiding: [calculator])
        defer { rig.end() }
        rig.session.submit("stop hiding Calculator")
        #expect(await rig.shows(.needsYou))
        rig.session.pauseTask()
        rig.session.pauseToCorrect()
        rig.session.screenLock.onLock()
        rig.session.screenLock.onUnlock()
        #expect(rig.session.reviewWaiting && !rig.session.taskPaused && rig.session.notice == nil)
        rig.hud.answer(false)
        #expect(await Starved.eventually { !rig.session.hasTask })
        #expect(rig.session.notice == nil && !rig.session.taskPaused)
        #expect(rig.settings.app.hiddenApps == [calculator])
        rig.session.submit(folder)
        #expect(await Starved.eventually { rig.mac.done.count == 1 && !rig.session.hasTask })
        #expect(await rig.shows(.done))
    }

    @Test func aT3CodeRequestLeavesNoPauseBehind() async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        rig.session.submit("list t3 code threads")
        #expect(rig.session.hasTask)
        try await Task.sleep(for: .milliseconds(20))
        rig.session.pauseToCorrect()
        rig.session.pauseTask()
        await rig.session.untilActionsFinish()
        rig.t3.giveUp()
        #expect(await Starved.eventually { !rig.session.hasTask })
        #expect(!rig.session.taskPaused)
        rig.session.submit(folder)
        #expect(await Starved.eventually { rig.mac.done.count == 1 && !rig.session.hasTask })
    }

    /// Asked while the question is up, something else is a task of its own: "stop hiding Calculator" isn't what it corrects.
    @Test func whatIsAskedDuringAQuestionIsATaskOfItsOwn() async throws {
        let rig = try CardRig(hiding: [calculator])
        defer { rig.end() }
        rig.session.submit("stop hiding Calculator")
        #expect(await rig.shows(.needsYou))
        rig.session.runSpoken(.correct(ownTask), origin: .pushToTalk)
        #expect(rig.session.request == ownTask)
        #expect(await Starved.eventually { !rig.session.hasTask })
        #expect(await rig.shows(.done), "and the HUD shows its end, not Planning for good")
        #expect(rig.settings.app.hiddenApps == [calculator], "nobody said yes")
    }

    /// Stopped, and at once something new: the old task never gets to clean up after itself.
    @Test func aStoppedTaskLeavesNoPauseBehind() async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        rig.session.submit(folder)
        // Before its run exists: nothing can be paused yet, so it is noted.
        rig.session.pauseTask()
        #expect(rig.session.taskPaused)
        rig.session.stop()
        rig.session.submit(folder)
        #expect(!rig.session.taskPaused)
        #expect(await Starved.eventually { !rig.mac.done.isEmpty && !rig.session.hasTask })
        #expect(await rig.shows(.done))
    }

    // MARK: Screen capture

    /// "Show Calculator to …" is planned ahead with the screen before the sentence says what it is.
    @Test(arguments: [("show Calculator to", "show Calculator to Superdive again"), ("tell T3 code", "tell T3 code to run the tests")])
    func captureStopsWhenTheWordsPlannedAheadNeedNoScreen(partial: String, sentence: String) async throws {
        let rig = try CardRig(hiding: [calculator], keys: ["JEV_API_KEY": "test-only"])
        defer { rig.end() }
        rig.session.prewarm()
        rig.session.prepareAhead(partial)
        try #require(rig.session.screenObserved, "nothing was planned ahead")
        rig.session.runSpoken(.newTask(sentence), origin: .pushToTalk)
        #expect(!rig.session.screenObserved, "from the sentence on, not only once it is dealt with")
        #expect(await Starved.eventually { rig.capture.starts > 0 && !rig.capture.isRunning })
        rig.session.stop()
        rig.t3.giveUp()
        #expect(await Starved.eventually { !rig.session.hasTask })
        #expect(!rig.session.screenObserved && !rig.capture.isRunning)
    }

    // MARK: Paused only to talk

    /// A task at work, paused for the user to say something.
    private func pausedToTalk() async throws -> CardRig {
        let rig = try CardRig(hiding: [], keys: ["ELEVENLABS_API_KEY": "test-only"])
        rig.settings.app.voiceMode = .pushToTalk
        rig.settings.pilot.keepFocus = .off
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await Starved.eventually { rig.mac.done.count == 1 })
        rig.session.pauseToCorrect()
        #expect(await rig.shows(.paused))
        return rig
    }

    private func louder(_ rig: CardRig) async {
        rig.session.runSpoken(.correct("volume 30 percent"), origin: .pushToTalk)
        #expect(await Starved.eventually { rig.mac.done.count == 2 })
        try? await Task.sleep(for: .milliseconds(40))
    }

    @Test func whatIsNotAboutTheTaskLetsItGoOn() async throws {
        let rig = try await pausedToTalk()
        defer { rig.end() }
        await louder(rig)
        #expect(!rig.session.taskPaused)
    }

    /// The microphone closed with nothing said: from then on the pause is the user's, and only Resume ends it.
    @Test func aPauseToTalkThatHeardNothingLastsUntilResume() async throws {
        let rig = try await pausedToTalk()
        defer { rig.end() }
        rig.session.startListening()
        #expect(rig.session.micLive)
        try await Task.sleep(for: .milliseconds(30))
        rig.session.stopListening()
        #expect(await Starved.eventually { !rig.session.micLive })
        try await Task.sleep(for: .milliseconds(60))
        await louder(rig)
        #expect(rig.session.taskPaused)
        rig.session.resume()
        #expect(await Starved.eventually { !rig.session.taskPaused })
    }

    @Test func aCorrectionFieldClosedAgainLeavesThePauseToTheUser() async throws {
        let rig = try await pausedToTalk()
        defer { rig.end() }
        rig.hud.beginComposing()
        try await Task.sleep(for: .milliseconds(40))
        rig.hud.cancelComposing()
        try await Task.sleep(for: .milliseconds(60))
        await louder(rig)
        #expect(rig.session.taskPaused)
    }

    /// Clicking in another app meanwhile is taking over; moving the mouse while talking isn't.
    @Test(arguments: [(CGEventType.leftMouseDown, true), (.mouseMoved, false)])
    func goingOnWithOnesOwnWorkMakesThePauseTheUsers(input: CGEventType, stays: Bool) async throws {
        let rig = try await pausedToTalk()
        defer { rig.end() }
        // Only what the test gives it: the tap goes, and the hand on the real mouse with it.
        rig.session.monitor.stop()
        rig.session.monitor.escapeOnly = false
        for x in [300.0, 420, 560, 700] {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: input,
                                             mouseCursorPosition: CGPoint(x: x, y: 300), mouseButton: .left))
            rig.session.monitor.handle(type: input, event: event)
        }
        try await Task.sleep(for: .milliseconds(40))
        await louder(rig)
        #expect(rig.session.taskPaused == stays)
    }

    /// "Wait" said into a pause made for talking: the user asked for it, so nothing but Resume ends it.
    @Test func waitSaidWhilePausedToTalkLasts() async throws {
        let rig = try await pausedToTalk()
        defer { rig.end() }
        rig.session.pauseTask()
        await louder(rig)
        #expect(rig.session.taskPaused)
    }

    /// The user's own task comes in place of a coding agent's: the HUD shows it as a new one.
    @Test func aTaskInPlaceOfAnAgentsIsANewOne() async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        let agents = Task { await rig.session.runAgentTask(AgentTask(words: "click Save"), in: nil, from: "Codex", onEvent: { _ in }) }
        // Right after it has started: without the permissions a test doesn't have, it soon ends by itself.
        await Task {
            #expect(rig.session.agentTaskRunning)
            // As far as it got when the user spoke up.
            rig.hud.apply(.state(.routing))
            rig.hud.apply(.state(.acting))
            rig.session.pauseToCorrect()
            rig.session.submit(ownTask)
            #expect(rig.session.request == ownTask && !rig.session.taskPaused && rig.session.pauseReason == nil)
        }.value
        #expect(await agents.value == .userTookOver)
        #expect(await Starved.eventually { !rig.session.hasTask })
        #expect(await rig.shows(.done))
    }
}
