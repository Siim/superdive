import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// MARK: - Deterministic test doubles

/// Records every click posted through `PrivateClickPoster` without sending real CoreGraphics events.
private final class FakePrivateClickPoster: PrivateClickPoster, Sendable {
    struct RecordedClick: Sendable, Equatable {
        var target: TargetWindow
        var point: CGPoint
        var windowOrigin: CGPoint
        var hold: Duration
    }

    private struct State {
        var symbolAvailable: Bool
        var clicks: [RecordedClick] = []
        var onPost: (@Sendable (RecordedClick) -> Void)?
    }

    private let state: Mutex<State>

    init(symbolAvailable: Bool = true, onPost: (@Sendable (RecordedClick) -> Void)? = nil) {
        state = Mutex(State(symbolAvailable: symbolAvailable, onPost: onPost))
    }

    var isSymbolAvailable: Bool { state.withLock { $0.symbolAvailable } }
    var clicks: [RecordedClick] { state.withLock { $0.clicks } }
    var clickCount: Int { state.withLock { $0.clicks.count } }

    func setSymbolAvailable(_ available: Bool) {
        state.withLock { $0.symbolAvailable = available }
    }

    func postClick(
        to target: TargetWindow,
        at point: CGPoint,
        windowOrigin: CGPoint,
        hold: Duration,
        mayPost: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        guard isSymbolAvailable else { return false }
        guard await mayPost() else { return false }
        let record = RecordedClick(target: target, point: point, windowOrigin: windowOrigin, hold: hold)
        let callback = state.withLock { state -> (@Sendable (RecordedClick) -> Void)? in
            state.clicks.append(record)
            return state.onPost
        }
        callback?(record)
        return true
    }
}

/// Deterministic `SelfTestRunner` whose outcome, delay, and invocation count are controlled by tests.
private final class FakeSelfTestRunner: SelfTestRunner, Sendable {
    private let outcome: Mutex<SelfTestOutcome>
    private let delay: Duration
    private let onRun: (@Sendable () async -> Void)?
    let runCount = Atomic<Int>(0)

    init(
        outcome: SelfTestOutcome = .pass(osBuild: "macOS Test 26.0"),
        delay: Duration = .zero,
        onRun: (@Sendable () async -> Void)? = nil
    ) {
        self.outcome = Mutex(outcome)
        self.delay = delay
        self.onRun = onRun
    }

    var runs: Int { runCount.load(ordering: .relaxed) }

    func runSelfTest(using poster: any PrivateClickPoster) async -> SelfTestOutcome {
        runCount.add(1, ordering: .relaxed)
        if delay > .zero {
            try? await Task.sleep(for: delay)
        }
        await onRun?()
        return outcome.withLock { $0 }
    }
}

/// Deterministic `ChangeObserver` returning scripted baseline and change answers.
private final class FakeChangeObserver: ChangeObserver, Sendable {
    private struct State {
        var baseline: ClickBaseline?
        var answers: [Bool]
        var fallbackAnswer: Bool
        var baselineCalls = 0
        var checkCalls = 0
    }

    private let state: Mutex<State>

    init(
        baseline: ClickBaseline? = ClickBaseline(frameSequence: 1, axFingerprint: "initial"),
        answers: [Bool] = [],
        defaultAnswer: Bool = false
    ) {
        state = Mutex(State(baseline: baseline, answers: answers, fallbackAnswer: defaultAnswer))
    }

    var baselineCalls: Int { state.withLock { $0.baselineCalls } }
    var checkCalls: Int { state.withLock { $0.checkCalls } }

    func captureBaseline(for target: TargetWindow, region: CGRect?) async -> ClickBaseline? {
        state.withLock { state in
            state.baselineCalls += 1
            return state.baseline
        }
    }

    func hasObservedChange(for target: TargetWindow, region: CGRect?, since baseline: ClickBaseline) async -> Bool {
        state.withLock { state in
            state.checkCalls += 1
            if !state.answers.isEmpty {
                return state.answers.removeFirst()
            }
            return state.fallbackAnswer
        }
    }
}

/// Thread-safe mutable box for settings, user PIDs, or modifier flags in tests.
private final class Box<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

// MARK: - Tests

@Suite struct SimulatedBackgroundClickTests {
    private let calculatorTarget = TargetWindow(
        app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 4242),
        windowID: 213_771
    )
    private let calculatorOrigin = CGPoint(x: 163, y: 462)
    private let sevenPoint = CGPoint(x: 192, y: 724)
    private let sevenRegion = CGRect(x: 163, y: 700, width: 57, height: 47)

    private func makeRequest(
        target: TargetWindow? = nil,
        appClass: AppClass = .appKit,
        point: CGPoint? = nil,
        windowOrigin: CGPoint? = nil,
        verificationRegion: CGRect? = nil,
        elementShape: ElementShape? = ElementShape(hasPress: false),
        isKeyWindow: Bool = true
    ) -> SimulatedBackgroundClickRequest {
        SimulatedBackgroundClickRequest(
            target: target ?? calculatorTarget,
            appClass: appClass,
            point: point ?? sevenPoint,
            windowOrigin: windowOrigin ?? calculatorOrigin,
            verificationRegion: verificationRegion ?? sevenRegion,
            elementShape: elementShape,
            isKeyWindow: isKeyWindow
        )
    }

    private func makeSettings(enabled: Bool) -> PilotSettings {
        var settings = PilotSettings()
        settings.privateBackgroundClicksEnabled = enabled
        return settings
    }

    // MARK: 1. Setting opt-in guard

    @Test func settingOffPostsZeroMouseEventsAndThrowsNeedsForeground() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: false) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        #expect(await clicker.isEnabledForPolicy() == false)
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(runner.runs == 0)
        #expect(observer.baselineCalls == 0)
        #expect(await selfTest.state == .untested)
    }

    @Test func turningSettingOffAfterPassingSelfTestBlocksFurtherClicks() async throws {
        let settingsBox = Box(makeSettings(enabled: true))
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { settingsBox.value },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        try await clicker.click(makeRequest())
        #expect(poster.clickCount == 1)

        settingsBox.value.privateBackgroundClicksEnabled = false
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 1)
    }

    // MARK: 2. Missing private symbol & failed self-test gate

    @Test func missingPrivateSymbolLatchesDisabledAndPostsZeroEvents() async {
        let poster = FakePrivateClickPoster(symbolAvailable: false)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Future 99.0")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        #expect(await clicker.isEnabledForPolicy() == false)

        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(runner.runs == 0)
        #expect(await selfTest.isLatchedDisabled)

        // Subsequent attempts stay latched disabled and never post.
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(runner.runs == 0)
    }

    @Test func dynamicSymbolLookupDegradesCleanlyWithoutCrashingWhenSymbolMissing() async {
        #expect(PrivateWindowLocation.resolve(symbol: "SuperdiveNonexistentPrivateSymbol_BG6") == nil)

        let delivered = PostRecorder()
        let poster = LivePrivateClickPoster(
            symbolName: "SuperdiveNonexistentPrivateSymbol_BG6",
            deliver: delivered.record
        )
        #expect(!poster.isSymbolAvailable)

        let posted = await poster.postClick(
            to: calculatorTarget,
            at: sevenPoint,
            windowOrigin: calculatorOrigin,
            hold: .zero,
            mayPost: { true }
        )
        #expect(!posted)
        #expect(delivered.types.isEmpty)
    }

    @Test func failedSelfTestLatchesDisabledAndPostsZeroTargetEvents() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .fail("BackgroundFixture became active", osBuild: "macOS Test"))
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(runner.runs == 1)
        #expect(await selfTest.isLatchedDisabled)
        #expect(await clicker.isEnabledForPolicy() == false)

        // Second call uses the latched failure — runner is NOT called again and 0 events are posted.
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(runner.runs == 1)
    }

    // MARK: 3. Passing self-test + observable change

    @Test func passingSelfTestWithImmediateChangeSucceedsAndCachesSelfTest() async throws {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass(osBuild: "macOS Test"))
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .seconds(2),
            verificationPollInterval: .milliseconds(10)
        )

        try await clicker.click(makeRequest())
        #expect(poster.clickCount == 1)
        #expect(poster.clicks[0].target == calculatorTarget)
        #expect(poster.clicks[0].point == sevenPoint)
        #expect(poster.clicks[0].windowOrigin == calculatorOrigin)
        #expect(runner.runs == 1)
        #expect(await selfTest.isPassed)

        // Second click reuses cached session self-test result.
        try await clicker.click(makeRequest())
        #expect(poster.clickCount == 2)
        #expect(runner.runs == 1)
    }

    @Test func passingSelfTestWithAChangeOnTheThirdLookSucceeds() async throws {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        // First two polls see no change yet (e.g. Calculator redrawing ~47 ms after mouseUp); third poll sees it.
        let observer = FakeChangeObserver(answers: [false, false, true], defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: Starved.patience,
            verificationPollInterval: .milliseconds(5)
        )

        try await clicker.click(makeRequest())
        #expect(poster.clickCount == 1)
        #expect(observer.checkCalls == 3)
    }

    @Test func concurrentSelfTestEvaluationsCoalesceOntoSingleRun() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass(osBuild: "macOS Test"), delay: .milliseconds(25))
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")

        async let first = selfTest.evaluate()
        async let second = selfTest.evaluate()
        async let third = selfTest.evaluate()
        let results = await [first, second, third]

        #expect(results.allSatisfy { $0.passed })
        #expect(runner.runs == 1)
    }

    // MARK: 4. Swallowed-click detection

    @Test func swallowedClickWithNoObservableChangeThrowsNeedsForeground() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: false)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(25),
            verificationPollInterval: .milliseconds(5)
        )

        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        // The click was posted once, polled multiple times, observed no change, and converted to NeedsForeground.
        #expect(poster.clickCount == 1)
        #expect(observer.checkCalls >= 2)
    }

    @Test func missingBaselineRefusesBeforePostingAnyMouseEvent() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(baseline: nil, defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
    }

    @Test func windowEyesObserverDetectsBothVisualChangeAndSwallowedClicks() async throws {
        let source = FakeWindowSource()
        source.set { script in
            script.frame = FakeCalculator.frame
            script.shotDelay = .milliseconds(1)
        }
        let eyes = WindowEyes(target: calculatorTarget, source: source, minimized: { false })
        try await eyes.start()
        defer { Task { await eyes.stop() } }

        let observer = WindowEyesChangeObserver(eyes: eyes)

        // Case 1: Swallowed click — pixels stay identical -> throws NeedsForeground.
        let swallowedPoster = FakePrivateClickPoster(symbolAvailable: true)
        let selfTest1 = SimulatedBackgroundClickSelfTest(
            poster: swallowedPoster,
            runner: FakeSelfTestRunner(outcome: .pass()),
            osBuild: "macOS Test"
        )
        let swallowedClicker = SimulatedBackgroundClick(
            poster: swallowedPoster,
            selfTest: selfTest1,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )
        await #expect(throws: NeedsForeground.self) {
            try await swallowedClicker.click(makeRequest(verificationRegion: sevenRegion))
        }
        #expect(swallowedPoster.clickCount == 1)

        // Case 2: Successful click — pixels in the target region change after the click -> succeeds.
        let changingPoster = FakePrivateClickPoster(symbolAvailable: true) { _ in
            source.set { script in
                // Window-relative rect matching `sevenRegion` (global x: 163..220, y: 700..747).
                script.patch = CGRect(x: 0, y: 238, width: 57, height: 47)
            }
        }
        let selfTest2 = SimulatedBackgroundClickSelfTest(
            poster: changingPoster,
            runner: FakeSelfTestRunner(outcome: .pass()),
            osBuild: "macOS Test"
        )
        let workingClicker = SimulatedBackgroundClick(
            poster: changingPoster,
            selfTest: selfTest2,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(100),
            verificationPollInterval: .milliseconds(5)
        )
        try await workingClicker.click(makeRequest(verificationRegion: sevenRegion))
        #expect(changingPoster.clickCount == 1)

        // Case 3: Stopped WindowEyes never reports a false positive change.
        let seq = try #require(await eyes.captureSequence(after: .now))
        await eyes.stop()
        #expect(await eyes.observedChange(in: sevenRegion, since: seq, after: .now) == false)
    }

    @Test func accessibilityObserverDetectsAXDisplayChangeAndSwallowedClicks() async throws {
        let calc = FakeCalculator()
        let displayText = try #require(calc.tree.children(calc.display, limit: 10).first)
        let scoped = calc.scoped()
        let observer = WindowEyesChangeObserver(eyes: nil, accessibility: scoped)

        // Case 1: Swallowed click — Calculator display stays "127" -> throws NeedsForeground.
        let swallowedPoster = FakePrivateClickPoster(symbolAvailable: true)
        let clicker1 = SimulatedBackgroundClick(
            poster: swallowedPoster,
            selfTest: SimulatedBackgroundClickSelfTest(poster: swallowedPoster, runner: FakeSelfTestRunner(outcome: .pass())),
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(25),
            verificationPollInterval: .milliseconds(5)
        )
        await #expect(throws: NeedsForeground.self) {
            try await clicker1.click(makeRequest())
        }
        #expect(swallowedPoster.clickCount == 1)

        // Case 2: Successful click — Calculator display updates "127" -> "1277" -> succeeds.
        let tree = calc.tree
        nonisolated(unsafe) let displayElement = displayText
        let workingPoster = FakePrivateClickPoster(symbolAvailable: true) { _ in
            tree.set(displayElement, AX.value, "1277" as NSString)
        }
        let clicker2 = SimulatedBackgroundClick(
            poster: workingPoster,
            selfTest: SimulatedBackgroundClickSelfTest(poster: workingPoster, runner: FakeSelfTestRunner(outcome: .pass())),
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(100),
            verificationPollInterval: .milliseconds(5)
        )
        try await clicker2.click(makeRequest())
        #expect(workingPoster.clickCount == 1)
    }

    // MARK: 5. WebKit, sensitive, game, non-key, and user-active PID rejections

    @Test func webKitAndWebContentAreRejectedBeforePostingOrSelfTest() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        let safari = TargetWindow(
            app: AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 5001),
            windowID: 9001
        )
        // AppClass.webKit rejected.
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest(target: safari, appClass: .webKit))
        }
        // Safari bundle ID rejected even if misclassified as .appKit.
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest(target: safari, appClass: .appKit))
        }
        // Embedded WKWebView (`inWebArea == true`) inside an AppKit app rejected.
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest(appClass: .appKit, elementShape: ElementShape(inWebArea: true)))
        }

        #expect(poster.clickCount == 0)
        #expect(runner.runs == 0)
    }

    @Test func sensitiveGamesOpaqueUnmeasuredAndUnsafeShapesAreRejectedBeforePosting() async {
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        for disallowedClass in [AppClass.sensitive, .game, .opaque, .chromium, .electron, .catalyst] {
            await #expect(throws: NeedsForeground.self, "appClass \(disallowedClass)") {
                try await clicker.click(makeRequest(appClass: disallowedClass))
            }
        }

        // Built-in sensitive bundle ID rejected even if appClass was passed as .appKit.
        let terminal = TargetWindow(
            app: AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5002),
            windowID: 9002
        )
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest(target: terminal, appClass: .appKit))
        }

        // Unsafe element shapes rejected.
        for shape in [
            ElementShape(opensMenu: true),
            ElementShape(isWindowControl: true),
            ElementShape(isMenuItem: true),
            ElementShape(isSecure: true),
        ] {
            await #expect(throws: NeedsForeground.self) {
                try await clicker.click(makeRequest(elementShape: shape))
            }
        }

        // Non-key window rejected (clicking could order it forward).
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest(isKeyWindow: false))
        }

        // Own PID rejected.
        let ownTarget = TargetWindow(
            app: AppInfo(name: "Superdive", bundleID: "com.haugas.superdive", pid: ProcessInfo.processInfo.processIdentifier),
            windowID: 9003
        )
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest(target: ownTarget))
        }

        #expect(poster.clickCount == 0)
        #expect(runner.runs == 0)
    }

    @Test func userActivePIDIsRejectedBeforePostingAndOnMidFlightActivation() async {
        let userPIDsBox = Box<Set<Int32>>([calculatorTarget.app.pid])
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let runner = FakeSelfTestRunner(outcome: .pass())
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: runner, osBuild: "macOS Test")
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { userPIDsBox.value },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )

        // Already in userPIDs() -> rejected immediately before self-test or posting.
        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(runner.runs == 0)

        // User switches into the target WHILE the self-test runs -> re-check blocks posting.
        userPIDsBox.value = [77]
        let racingRunner = FakeSelfTestRunner(outcome: .pass()) {
            userPIDsBox.value = [4242]
        }
        let racingSelfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: racingRunner, osBuild: "macOS Test")
        let racingClicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: racingSelfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { userPIDsBox.value },
            areModifiersOrButtonsHeld: { false },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5)
        )
        await #expect(throws: NeedsForeground.self) {
            try await racingClicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)
        #expect(racingRunner.runs == 1)
    }

    // MARK: 6. Held modifiers / mouse buttons guard (Safety rule 8)

    @Test func heldModifiersWaitThenThrowNeedsForegroundWithoutPosting() async throws {
        let held = Box(true)
        let poster = FakePrivateClickPoster(symbolAvailable: true)
        let selfTest = SimulatedBackgroundClickSelfTest(poster: poster, runner: FakeSelfTestRunner(outcome: .pass()))
        let observer = FakeChangeObserver(defaultAnswer: true)

        let clicker = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { held.value },
            clickHold: .zero,
            verificationWindow: .milliseconds(30),
            verificationPollInterval: .milliseconds(5),
            modifierWaitTimeout: .milliseconds(25),
            modifierPollInterval: .milliseconds(5)
        )

        await #expect(throws: NeedsForeground.self) {
            try await clicker.click(makeRequest())
        }
        #expect(poster.clickCount == 0)

        // Once released in time, the click succeeds.
        Task {
            try? await Task.sleep(for: .milliseconds(10))
            held.value = false
        }
        let clicker2 = SimulatedBackgroundClick(
            poster: poster,
            selfTest: selfTest,
            changeObserver: observer,
            settings: { self.makeSettings(enabled: true) },
            userPIDs: { [77] },
            areModifiersOrButtonsHeld: { held.value },
            clickHold: .zero,
            verificationWindow: Starved.patience,
            verificationPollInterval: .milliseconds(5),
            modifierWaitTimeout: Starved.patience,
            modifierPollInterval: .milliseconds(5)
        )
        try await clicker2.click(makeRequest())
        #expect(poster.clickCount == 1)
    }

    // MARK: 7. LivePrivateClickPoster event tagging & window-location routing

    @Test func livePosterTagsEventsSetsField51AndRoutesWindowRelativeCoordinates() async throws {
        // Record delivered events and the exact window-relative points passed to the private routing function.
        final class DetailedRecorder: Sendable {
            struct Entry: Sendable {
                var type: CGEventType
                var pid: Int32
                var userData: Int64
                var windowField: Int64
                var stateID: Int64
                var location: CGPoint
                var clickState: Int64
            }

            let entries = Mutex<[Entry]>([])

            @Sendable func record(_ event: CGEvent, _ pid: Int32) {
                let entry = Entry(
                    type: event.type,
                    pid: pid,
                    userData: event.getIntegerValueField(.eventSourceUserData),
                    windowField: event.getIntegerValueField(ProcessEvents.windowField),
                    stateID: event.getIntegerValueField(.eventSourceStateID),
                    location: event.location,
                    clickState: event.getIntegerValueField(.mouseEventClickState)
                )
                entries.withLock { $0.append(entry) }
            }
        }

        // Capture window-relative points set by the private symbol in a lock-protected array via a static C callback.
        RecordedWindowLocations.reset()
        let recorder = DetailedRecorder()
        let poster = LivePrivateClickPoster(
            setWindowLocation: recordWindowLocationCallback,
            deliver: recorder.record
        )
        #expect(poster.isSymbolAvailable)

        let posted = await poster.postClick(
            to: calculatorTarget,
            at: sevenPoint,
            windowOrigin: calculatorOrigin,
            hold: .milliseconds(2),
            mayPost: { true }
        )
        #expect(posted)

        let entries = recorder.entries.withLock { $0 }
        #expect(entries.map(\.type) == [.leftMouseDown, .leftMouseUp])
        for entry in entries {
            #expect(entry.pid == calculatorTarget.app.pid)
            #expect(entry.userData == SuperdiveEventTag)
            #expect(entry.windowField == Int64(calculatorTarget.windowID))
            #expect(entry.stateID != Int64(CGEventSourceStateID.hidSystemState.rawValue))
            #expect(entry.stateID != Int64(CGEventSourceStateID.combinedSessionState.rawValue))
            #expect(entry.location == sevenPoint)
            #expect(entry.clickState == 1)
        }
        let expectedLocal = CGPoint(x: sevenPoint.x - calculatorOrigin.x, y: sevenPoint.y - calculatorOrigin.y)
        #expect(RecordedWindowLocations.snapshot() == [expectedLocal, expectedLocal])

        // When mayPost returns false, zero events are delivered.
        let abortedRecorder = DetailedRecorder()
        let abortedPoster = LivePrivateClickPoster(
            setWindowLocation: recordWindowLocationCallback,
            deliver: abortedRecorder.record
        )
        #expect(await abortedPoster.postClick(
            to: calculatorTarget,
            at: sevenPoint,
            windowOrigin: calculatorOrigin,
            hold: .zero,
            mayPost: { false }
        ) == false)
        #expect(abortedRecorder.entries.withLock { $0 }.isEmpty)
    }

    // MARK: 8. Backward-compatible Settings decoding

    @Test func settingsDefaultsPrivateBackgroundClicksOffAndDecodesLegacyJSONCleanly() throws {
        #expect(PilotSettings().privateBackgroundClicksEnabled == false)

        // Empty JSON object decodes with default false.
        let fromEmpty = try JSONDecoder().decode(PilotSettings.self, from: Data("{}".utf8))
        #expect(fromEmpty.privateBackgroundClicksEnabled == false)

        // Legacy payload missing `privateBackgroundClicksEnabled` preserves existing values and defaults the new key to false.
        let legacyJSON = #"{"maxSteps":18,"visibleThreshold":0.75}"#
        let decodedLegacy = try JSONDecoder().decode(PilotSettings.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.maxSteps == 18)
        #expect(decodedLegacy.visibleThreshold == 0.75)
        #expect(decodedLegacy.privateBackgroundClicksEnabled == false)

        // Round-trip when explicitly enabled.
        var enabled = PilotSettings()
        enabled.privateBackgroundClicksEnabled = true
        let encoded = try JSONEncoder().encode(enabled)
        let roundTripped = try JSONDecoder().decode(PilotSettings.self, from: encoded)
        #expect(roundTripped.privateBackgroundClicksEnabled == true)
    }

    @Test func defaultTimingsMatchTightenedBackgroundClickConstants() {
        #expect(SimulatedBackgroundClick.defaultClickHold == .milliseconds(20))
        #expect(SimulatedBackgroundClick.defaultVerificationPollInterval == .milliseconds(10))
        #expect(SimulatedBackgroundClick.defaultModifierPollInterval == .milliseconds(5))
    }

    @Test func windowEyesChangeObserverChecksAXBeforeTakingScreenshot() async throws {
        final class CountingEyes: Eyes, Sendable {
            private let seq = Mutex<UInt64>(0)
            let observeCalls = Mutex(0)
            let changedCalls = Mutex(0)

            func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
                let next = seq.withLock { value -> UInt64 in value += 1; return value }
                observeCalls.withLock { $0 += 1 }
                let frame = Frame(
                    sequence: next,
                    capturedAt: .now,
                    image: Data(),
                    format: .jpeg,
                    pixelSize: CGSize(width: 100, height: 100),
                    displayFrame: CGRect(x: 0, y: 0, width: 100, height: 100)
                )
                return Observation(frame: frame)
            }

            func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}
            func crop(_ region: CGRect) async throws -> Frame { try await observe(after: nil, detail: .glance).frame }
            func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
                changedCalls.withLock { $0 += 1 }
                return false
            }
        }

        let calc = FakeCalculator()
        let displayText = try #require(calc.tree.children(calc.display, limit: 10).first)
        let eyes = CountingEyes()
        let observer = WindowEyesChangeObserver(eyes: eyes, accessibility: calc.scoped())

        let baseline = try #require(await observer.captureBaseline(for: calculatorTarget, region: sevenRegion))
        #expect(baseline.frameSequence == 1)
        #expect(baseline.axFingerprint != nil)
        #expect(eyes.observeCalls.withLock { $0 } == 1)

        // Mutating AX state causes hasObservedChange to return true from AX alone without another screenshot!
        calc.tree.set(displayText, AX.value, "999" as NSString)
        let changed = await observer.hasObservedChange(for: calculatorTarget, region: sevenRegion, since: baseline)
        #expect(changed)
        #expect(eyes.observeCalls.withLock { $0 } == 1, "AX change detected without taking a second screenshot")
        #expect(eyes.changedCalls.withLock { $0 } == 0)
    }
}

/// Settings offers private clicks only where their self-test finds its fixture (audit item 94).
@Suite struct FixturePresenceTests {
    @Test func theFixtureIsFoundWhereTheSelfTestLooksForIt() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("sd-fixture-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        /// A layout with the running binary in `bin/` and the app at `Apps/Superdive.app`, holding `files`.
        func found(_ files: [String], executable: Bool = false, fixturePath: String? = nil) throws -> Bool {
            let layout = root.appendingPathComponent(UUID().uuidString)
            for file in files {
                let url = layout.appendingPathComponent(file)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                #expect(manager.createFile(atPath: url.path, contents: Data(),
                                           attributes: [.posixPermissions: executable ? 0o755 : 0o644]))
            }
            return FixtureSelfTestRunner(fixturePath: fixturePath, executable: layout.appendingPathComponent("bin/Superdive"),
                                         mainBundle: layout.appendingPathComponent("Apps/Superdive.app")).hasFixture
        }
        #expect(try !found([]), "a downloaded app")
        #expect(try found(["bin/BackgroundFixture"], executable: true), "built with SwiftPM")
        #expect(try !found(["bin/BackgroundFixture"]), "not something to run")
        for app in ["bin/BackgroundFixture.app", "bin/dist/BackgroundFixture.app", "Apps/BackgroundFixture.app",
                    "Apps/Superdive.app/Contents/Helpers/BackgroundFixture.app",
                    "Apps/Superdive.app/Contents/Resources/BackgroundFixture.app"] {
            #expect(try found(["\(app)/Contents/Info.plist"]), "\(app)")
        }
        #expect(try !found(["elsewhere/BackgroundFixture.app/Contents/Info.plist"]))
        #expect(try !found([], fixturePath: root.appendingPathComponent("none.app").path))
    }
}

private enum RecordedWindowLocations {
    static let points = Mutex<[CGPoint]>([])
    static func reset() { points.withLock { $0.removeAll() } }
    static func append(_ point: CGPoint) { points.withLock { $0.append(point) } }
    static func snapshot() -> [CGPoint] { points.withLock { $0 } }
}

private let recordWindowLocationCallback: PrivateWindowLocation.SetWindowLocation = { _, point in
    RecordedWindowLocations.append(point)
}
