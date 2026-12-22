import AppKit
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

/// The field dictated words go into. While it holds, they are on their way: the dictation is over and not yet done.
private final class SlowField: DictationTyping {
    private let held = Mutex(false)
    var holds: Bool {
        get { held.withLock { $0 } }
        set { held.withLock { $0 = newValue } }
    }

    func isSecure() async -> Bool { false }
    func spot() async -> DictationSpot? { nil }
    func keep(_ text: String) async {}
    func type(_ text: String, continues: Bool) async -> DictationInsertion {
        while holds, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return .inserted(DictatedPiece(text: text, place: nil), appName: "Notes")
    }
    func breakLine(_ text: String) async -> DictationInsertion { .empty }
    func standing(of piece: DictatedPiece) async -> DictationStanding { .unreadable }
    func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement { .refused(.unreadable) }
}

/// Scribe with nothing to say but what a test has it hear.
private actor SilentScribe: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    init() { (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self) }
    nonisolated func hear(_ sentence: String) { continuation.yield(.committed(sentence)) }
    nonisolated func begin(_ words: String) { continuation.yield(.partial(words)) }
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
    let field = SlowField()
    let scribes = Locked<[SilentScribe]>([])
    private final class Forward {
        var apps: [pid_t] = []
        var typingEnded = 0
    }

    private let forward = Forward()
    /// The apps the session brought to the front. None really is.
    var broughtForward: [pid_t] { forward.apps }
    /// Times the text field gave the keyboard back.
    var typingEnded: Int { forward.typingEnded }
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
            activate: { [forward] in forward.apps.append($0.processIdentifier) },
            ears: Ears(microphone: SilentMicrophone(), computer: SilentMicrophone()) { [scribes] _ in
                let scribe = SilentScribe()
                scribes.mutate { $0.append(scribe) }
                return scribe
            },
            dictationField: field)
        hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        hud.endTyping = { [forward] _ in forward.typingEnded += 1 }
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

    /// The step was declined and the task ended with it. Taken for a change of plan, it would plan again and fail for want of
    /// a key.
    func declined() async -> Bool {
        await Starved.eventually { !session.hasTask && hud.outcome != nil } && mac.done.isEmpty
            && hud.outcome == .failed("Finder stays hidden from Superdive.")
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
        #expect(rig.session.monitor.hudFocused)
        rig.hud.cancelComposing()
        // The session has let go of the field.
        #expect(await Starved.eventually { !rig.session.monitor.hudFocused })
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

    // MARK: Behind the user's windows

    /// An app that is never in front, whatever the user does on this Mac meanwhile.
    private var dock: NSRunningApplication {
        get throws { try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first) }
    }

    private func behind(_ app: NSRunningApplication) -> PilotEvent {
        .venue(.background(TargetWindow(app: AppInfo(name: "Dock", bundleID: app.bundleIdentifier, pid: app.processIdentifier), windowID: 1)))
    }

    /// Paused by "wait", by Talk, by the field, or by the Mac locking, and going on again.
    @Test(arguments: ["wait", "talk", "lock"]) func aTaskBehindTheWindowsGoesOnThere(pause: String) async throws {
        let rig = try CardRig(hiding: [], keys: ["ELEVENLABS_API_KEY": "test-only"])
        defer { rig.end() }
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await Starved.eventually { rig.mac.done.count == 1 })
        await rig.session.forward(behind(try dock))
        switch pause {
        case "wait": rig.session.pauseTask()
        case "talk": rig.session.pauseToCorrect()
        default: rig.session.screenLock.onLock()
        }
        #expect(await rig.shows(.paused))
        if pause == "talk" { await louder(rig) } else { rig.session.resume() }
        #expect(await Starved.eventually { !rig.session.taskPaused })
        try await Task.sleep(for: .milliseconds(60))
        #expect(rig.broughtForward.isEmpty && !rig.session.taskPaused)
    }

    @Test func itsCardComesBackWithoutItsApp() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        await rig.session.forward(behind(try dock))
        rig.session.pauseTask()
        await rig.expectAway(card)
        rig.session.resumeTask()
        await rig.expectBackAndApprove(card)
        #expect(rig.broughtForward.isEmpty)
    }

    /// A task in front still gets its app back: the next key would go to the app the user went to.
    @Test func aTaskInFrontStillGetsItsAppBack() async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await Starved.eventually { rig.mac.done.count == 1 })
        let dock = try dock
        await rig.session.forward(behind(dock))
        await rig.session.forward(.venue(.foreground))
        rig.session.pauseTask()
        #expect(await rig.shows(.paused))
        rig.session.resume()
        #expect(await Starved.eventually { rig.broughtForward == [dock.processIdentifier] })
        #expect(await Starved.eventually { rig.session.taskPaused }, "it didn't come, so nothing is typed where the user is")
    }

    // MARK: Going on by itself

    /// A task held up by a dictation whose last words are still on their way into the field.
    private func dictated() async throws -> CardRig {
        let rig = try await pausedToTalk()
        rig.field.holds = true
        rig.session.startDictation()
        #expect(rig.session.isDictating)
        #expect(await Starved.eventually { !rig.scribes.get().isEmpty })
        rig.scribes.get().last?.hear("Hello.")
        try await Task.sleep(for: .milliseconds(30))
        rig.session.stopDictation()
        #expect(await Starved.eventually { !rig.session.isDictating && rig.session.isFinishingDictation })
        #expect(rig.session.taskPaused)
        return rig
    }

    private func wordsAreIn(_ rig: CardRig) async throws {
        rig.field.holds = false
        #expect(await Starved.eventually { !rig.session.isFinishingDictation })
        try await Task.sleep(for: .milliseconds(60))
    }

    /// Talk is pressed already: the task waits for what is said now.
    @Test func aDictationThatEndsWhileTheUserTalksLeavesTheTaskPaused() async throws {
        let rig = try await dictated()
        defer { rig.end() }
        rig.session.startListening()
        #expect(rig.session.micLive && !rig.session.micStaysOpen)
        try await wordsAreIn(rig)
        #expect(rig.session.micLive && rig.session.taskPaused)
    }

    @Test func aDictationThatEndsWhileTheUserTypesLeavesTheTaskPaused() async throws {
        let rig = try await dictated()
        defer { rig.end() }
        rig.hud.beginComposing()
        rig.hud.draft = "not that one"
        try await wordsAreIn(rig)
        #expect(rig.session.taskPaused && rig.hud.isComposing && rig.hud.draft == "not that one")
    }

    @Test func aDictationThatEndsLetsTheTaskGoOn() async throws {
        let rig = try await dictated()
        defer { rig.end() }
        try await wordsAreIn(rig)
        #expect(!rig.session.taskPaused)
    }

    /// Someone in the room talks as the last words go in, and not to Superdive: the task waits only until that is clear.
    @Test func aDictationThatEndsWhileOthersTalkLetsTheTaskGoOnAfterThem() async throws {
        let rig = try await dictated()
        defer { rig.end() }
        rig.settings.app.voiceMode = .openMic
        let before = rig.scribes.get().count
        rig.session.startListening()
        #expect(await Starved.eventually { rig.scribes.get().count > before })
        try await Task.sleep(for: .milliseconds(40))
        rig.scribes.get().last?.begin("so I told her")
        #expect(await Starved.eventually { rig.session.partialTranscript == "so I told her" })
        try await wordsAreIn(rig)
        #expect(rig.session.taskPaused)
        rig.scribes.get().last?.hear("So I told her that it was late.")
        #expect(await Starved.eventually { !rig.session.taskPaused })
        #expect(rig.session.request == folder && rig.session.micLive)
    }

    /// Said while the words are on their way, what isn't about the task neither lets it go on nor takes its going on away.
    @Test func whatIsSaidMeanwhileWaitsForTheWordsToo() async throws {
        let rig = try await dictated()
        defer { rig.end() }
        await louder(rig)
        #expect(rig.session.taskPaused)
        try await wordsAreIn(rig)
        #expect(!rig.session.taskPaused)
    }

    /// Talk pressed in the moment the task takes to go on: the HUD still says it is paused, and it stays so.
    @Test func talkPressedAsTheTaskGoesOnKeepsItPaused() async throws {
        let rig = try await pausedToTalk()
        defer { rig.end() }
        rig.session.resume()
        rig.session.startListening()
        #expect(rig.session.micLive)
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.session.taskPaused)
        await louder(rig)
    }

    // MARK: Typing in the HUD

    /// The user types while their own task ends, and sends it afterwards.
    @Test(arguments: ["done", "stopped", "phone", "T3 Code"]) func whatTheyTypeOutlivesTheTask(end: String) async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        rig.settings.app.t3Code.enabled = true
        rig.mac.holds = true
        rig.session.submit(end == "T3 Code" ? "list t3 code threads" : folder)
        #expect(await Starved.eventually { end == "T3 Code" ? rig.session.hasTask : rig.mac.done.count == 1 })
        rig.hud.beginComposing()
        rig.hud.draft = "remember that I take"
        switch end {
        case "done": rig.mac.holds = false
        case "stopped": rig.session.stop()
        case "phone": try rig.hud.control(fromPhone: RemoteControlRequest(action: .stop))
        default: rig.t3.giveUp()
        }
        #expect(await Starved.eventually { !rig.session.hasTask && rig.hud.outcome != nil })
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.hud.isComposing && rig.hud.draft == "remember that I take" && rig.typingEnded == 0)
        #expect(rig.hud.phase == .composing)
        rig.hud.draft = ownTask
        rig.hud.submitDraft()
        #expect(await Starved.eventually { rig.session.request == ownTask && !rig.session.hasTask })
    }

    /// An answer given beside the task (a schedule, a count) is no task's end, and no reason to close the field either.
    @Test func anAnswerBesideTheTaskLeavesTheField() async throws {
        let rig = try CardRig(hiding: [calculator])
        defer { rig.end() }
        rig.hud.beginComposing()
        rig.hud.draft = "open Notes"
        rig.session.submit("which apps are hidden from Superdive", origin: .cli)
        #expect(await Starved.eventually { rig.hud.reply?.contains("Calculator") == true })
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.hud.isComposing && rig.hud.draft == "open Notes" && rig.typingEnded == 0)
    }

    /// Their card comes while they type, is answered in the field or once it closes, and "no" there is no change of plan.
    @Test(arguments: [false, true]) func theirOwnCardWaitsBehindTheField(typesNo: Bool) async throws {
        let rig = try CardRig()
        defer { rig.end() }
        rig.session.submit(folder)
        rig.hud.beginComposing()
        rig.hud.draft = "and then"
        #expect(await Starved.eventually { rig.hud.isTaskActive })
        // Its step was past the Pilot's own look at the field as it opened: the later ones wait for the user.
        rig.session.setHUDFocused(false)
        #expect(await Starved.eventually { rig.hud.cardWaitsBehindField })
        rig.session.setHUDFocused(true)
        #expect(rig.hud.isComposing && rig.hud.draft == "and then" && rig.typingEnded == 0)
        let card = try #require(rig.session.reviewRequest)
        // A key typed there is no step away from the card.
        rig.session.monitor.stop()
        rig.session.monitor.handle(type: .keyDown, event: try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)))
        try await Task.sleep(for: .milliseconds(40))
        #expect(!rig.session.taskPaused && rig.hud.cardWaitsBehindField)
        if typesNo {
            rig.hud.draft = "no, thanks"
            rig.hud.submitDraft()
            #expect(await rig.declined())
        } else {
            rig.hud.closeField()
            await rig.expectBackAndApprove(card)
            #expect(rig.hud.draft == "and then")
        }
    }

    /// Carried into voice, typed words aren't lost with the microphone.
    @Test func mutingGivesTheTypedWordsBack() async throws {
        let rig = try CardRig(hiding: [], keys: ["ELEVENLABS_API_KEY": "test-only"])
        defer { rig.end() }
        rig.settings.app.voiceMode = .openMic
        rig.hud.beginComposing()
        rig.hud.draft = "remember that"
        rig.hud.switchToVoice()
        #expect(rig.session.micLive && rig.hud.draft.isEmpty)
        rig.session.setMicMuted(true)
        #expect(rig.hud.draft == "remember that")
    }

    /// Setup would take the keyboard: it opens once they are done typing.
    @Test func noWindowOpensOverTheField() async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        var opened = 0
        rig.session.onNeedsSetup = { opened += 1 }
        rig.hud.beginComposing()
        rig.hud.draft = "open Notes"
        rig.session.submit("click Save", origin: .cli)
        #expect(await Starved.eventually { rig.hud.outcome != nil && !rig.session.hasTask })
        #expect(opened == 0 && rig.hud.isComposing && rig.hud.draft == "open Notes")
        rig.hud.closeField()
        #expect(opened == 1)
    }

    /// Nobody has seen the card yet, so nothing said approves it: the microphone can be on while the field is open.
    @Test func aCardBehindTheFieldIsNotApprovedByVoice() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        rig.session.submit(folder)
        rig.hud.beginComposing()
        rig.hud.draft = "and then"
        #expect(await Starved.eventually { rig.hud.isTaskActive })
        rig.session.setHUDFocused(false)
        #expect(await Starved.eventually { rig.hud.cardWaitsBehindField })
        let card = try #require(rig.session.reviewRequest)
        rig.session.answerReview(true, request: card)
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.session.reviewRequest == card && rig.mac.done.isEmpty && rig.hud.cardWaitsBehindField)
        rig.hud.showWaitingReview()
        await rig.expectBackAndApprove(card)
    }

    /// "Waiting for your answer", says the strip over the field. A yes typed there approves nothing, and isn't a change of
    /// plan either: the card shows, and waits for the click.
    @Test(arguments: ["yes", "jah", "Approve.", "allow it", "luba see", "ok"]) func aTypedYesShowsTheCard(words: String) async throws {
        let rig = try CardRig()
        defer { rig.end() }
        rig.session.submit(folder)
        rig.hud.beginComposing()
        #expect(await Starved.eventually { rig.hud.isTaskActive })
        rig.session.setHUDFocused(false)
        #expect(await Starved.eventually { rig.hud.cardWaitsBehindField })
        let card = try #require(rig.session.reviewRequest)
        rig.hud.draft = words
        rig.hud.submitDraft()
        await rig.expectBackAndApprove(card)
    }

    /// Return as the task ends: the run no longer takes it for a correction, and it is a request of its own. Not after Stop,
    /// and not once another task runs.
    @Test func whatIsSentAsTheTaskEndsIsNotLost() {
        typealias Session = LiveSessionController
        #expect(Session.missedCorrection(sameRun: true, taskIsOver: false, stoppedSince: false) == .restart)
        #expect(Session.missedCorrection(sameRun: false, taskIsOver: true, stoppedSince: false) == .newRequest)
        #expect(Session.missedCorrection(sameRun: false, taskIsOver: true, stoppedSince: true) == .drop)
        #expect(Session.missedCorrection(sameRun: false, taskIsOver: false, stoppedSince: false) == .drop)
    }

    /// Stop is for the task: what they typed and took along into voice is the field's again.
    @Test func stopGivesTheTypedWordsBack() async throws {
        let rig = try CardRig(hiding: [], keys: ["ELEVENLABS_API_KEY": "test-only"])
        defer { rig.end() }
        rig.settings.app.voiceMode = .pushToTalk
        rig.mac.holds = true
        rig.session.submit(folder)
        #expect(await Starved.eventually { rig.mac.done.count == 1 && rig.hud.isTaskActive })
        rig.hud.beginComposing()
        rig.hud.draft = "no, the other"
        rig.hud.talkPressed()
        #expect(rig.session.micLive && rig.hud.draft.isEmpty)
        try rig.hud.control(fromPhone: RemoteControlRequest(action: .stop))
        #expect(rig.hud.draft == "no, the other" && !rig.session.micLive)
    }

    /// The window would take the front from the task they just asked for, which needs their app there.
    @Test func noWindowOpensOverWhatTheySend() async throws {
        let rig = try CardRig(hiding: [])
        defer { rig.end() }
        var opened = 0
        rig.session.onNeedsSetup = { opened += 1 }
        rig.hud.beginComposing()
        rig.hud.draft = ownTask
        rig.session.submit("click Save", origin: .cli)
        #expect(await Starved.eventually { rig.hud.outcome != nil && !rig.session.hasTask })
        rig.hud.submitDraft()
        #expect(await Starved.eventually { rig.session.request == ownTask && !rig.session.hasTask })
        #expect(opened == 0)
    }

    // MARK: No to a card that is away

    /// From the phone the card may be on screen here, and a no is a no however it is put.
    @Test(arguments: ["not now", "no thank you", "ära ava", "mitte praegu"]) func noFromThePhoneDeclines(words: String) async throws {
        let rig = try CardRig()
        defer { rig.end() }
        _ = try await rig.card()
        rig.session.submit(words, origin: .cli)
        #expect(await rig.declined())
    }

    /// A yes to a card that is away approves nothing, and leaves the card where it is.
    @Test(arguments: ["yes", "Kinnita.", "approve it", "sure"]) func yesLeavesACardThatIsAway(words: String) async throws {
        for origin in [RequestOrigin.pushToTalk, .typed, .cli] {
            let rig = try CardRig()
            defer { rig.end() }
            let card = try await rig.card()
            rig.session.pauseTask()
            await rig.expectAway(card)
            if origin == .pushToTalk {
                rig.session.runSpoken(.correct(words), origin: origin)
            } else {
                rig.session.submit(words, origin: origin)
            }
            await rig.expectAway(card)
            #expect(rig.session.request == folder, "\(origin)")
        }
    }

    @Test(arguments: ["No.", "Ei!", "not now", "no, don't", "mitte praegu", "Superdive, no", "don't do it"])
    func noDeclinesACardThatIsAway(sentence: String) async throws {
        for origin in [RequestOrigin.pushToTalk, .openMic, .typed, .cli] {
            let rig = try CardRig()
            defer { rig.end() }
            let card = try await rig.card()
            rig.session.pauseTask()
            await rig.expectAway(card)
            let words = WakePhrase.request(in: sentence) ?? sentence
            if origin == .typed || origin == .cli {
                rig.session.submit(words, origin: origin)
            } else {
                rig.session.runSpoken(.correctPaused(words), origin: origin)
            }
            #expect(await rig.declined(), "\(origin)")
            #expect(rig.session.request == folder, "\(origin)")
        }
    }

    /// What isn't a no and nothing else is a change of plan, and yes approves nothing nobody can see.
    @Test func otherWordsLeaveACardThatIsAway() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.pauseTask()
        await rig.expectAway(card)
        for sentence in ["no, the other folder", "not the first one", "no idea what that is", "yes", "ok", "approve"] {
            #expect(!SpokenReview.refuses(sentence), "\(sentence)")
        }
        rig.session.runSpoken(.correctPaused("volume 30 percent"), origin: .pushToTalk)
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.session.reviewRequest == card && rig.hud.hasHeldReview)
    }

    @Test func escapeDeclinesACardThatIsAway() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.monitor.stop()
        // As for a task that works on the screen.
        rig.session.monitor.escapeOnly = false
        rig.session.pauseTask()
        await rig.expectAway(card)
        #expect(rig.hud.hearsEscape && rig.session.escapeDeclinesAwayCard)
        #expect(rig.hud.escaped())
        #expect(await rig.declined())
    }

    /// Once they have clicked or typed elsewhere, come back to a locked Mac, or when the task works behind their windows,
    /// Escape is that app's.
    @Test(arguments: ["clicked", "typed", "behind", "locked"]) func escapeMeantForAnotherAppLeavesTheCard(why: String) async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        rig.session.monitor.stop()
        if why == "behind" { await rig.session.forward(behind(try dock)) }
        if why == "locked" { rig.session.screenLock.onLock() } else { rig.session.pauseTask() }
        await rig.expectAway(card)
        rig.session.monitor.escapeOnly = false
        switch why {
        case "clicked":
            rig.session.monitor.handle(type: .leftMouseDown, event: try #require(CGEvent(
                mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 300, y: 300), mouseButton: .left)))
        case "typed":
            rig.session.monitor.handle(type: .keyDown, event: try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)))
        default: break
        }
        #expect(!rig.session.escapeDeclinesAwayCard)
        #expect(!rig.hud.escaped(), "the app gets it")
        #expect(rig.session.reviewRequest == card && rig.hud.hasHeldReview)
    }

    // MARK: The paired phone

    /// The phone's next command and the status in its answer are one turn: the reply that still shows is the hidden app's.
    @Test func aHiddenAppsAnswerDoesNotGoOutWithThePhonesNextCommand() async throws {
        let rig = try CardRig()
        defer { rig.end() }
        let card = try await rig.card()
        await rig.expectBackAndApprove(card)
        rig.hud.apply(.reply("Anna Kask: the clinic called"))
        func status() -> RemoteMacStatus { rig.hud.phoneStatus(machineName: "Mac", frontmostApp: nil, t3CodeConnected: false) }
        #expect(status().lastReply == RemoteMacStatus.answerStays)
        rig.session.submit(ownTask, origin: .cli)
        #expect(rig.hud.reply == "Anna Kask: the clinic called")
        #expect(status().lastReply == RemoteMacStatus.answerStays)
        #expect(await Starved.eventually { !rig.session.hasTask && rig.hud.reply?.contains("Anna") != true })
        #expect(status().lastReply != RemoteMacStatus.answerStays)
    }
}
