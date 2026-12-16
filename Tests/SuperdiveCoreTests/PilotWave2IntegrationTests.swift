import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Wave 2 integration tests covering Pilot fail-fast fatal Brain errors, installed-app prioritization & repeated-request
/// detection, parallel AX window fallback & Electron `step.at`, semantic web/Electron `AXPress` fresh-handle & early
/// refire, `sameApp`/`isTrivialAppInFrontCondition` edition normalization, warm-pool preservation across fast-path
/// commands, per-turn-effort carry-over, 8-turn carry-over cap, and `preferredImageDetail`.
@Suite(.timeLimit(.minutes(1))) struct PilotWave2IntegrationTests {
    private struct CustomApps: AppCatalog {
        let names: [String]
        func appNames() async -> [String] { names }
    }

    private final class FatalStreamSession: BrainSession, @unchecked Sendable {
        private let errorToThrow: @Sendable () -> (any Error)?
        private let fallbackPlan: Plan
        private let onRequest: @Sendable (BrainRequest) -> Void
        private let onClose: @Sendable () -> Void
        private let closed = Locked(false)

        init(errorToThrow: @escaping @Sendable () -> (any Error)?,
             fallbackPlan: Plan,
             onRequest: @escaping @Sendable (BrainRequest) -> Void,
             onClose: @escaping @Sendable () -> Void) {
            self.errorToThrow = errorToThrow
            self.fallbackPlan = fallbackPlan
            self.onRequest = onRequest
            self.onClose = onClose
        }

        var isOpen: Bool { !closed.get() }

        func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
            onRequest(request)
            let error = errorToThrow()
            let plan = fallbackPlan
            return AsyncThrowingStream { continuation in
                if let error {
                    continuation.finish(throwing: error)
                } else {
                    for step in plan.steps { continuation.yield(.step(step)) }
                    continuation.yield(.end(reply: plan.reply, more: plan.more))
                    continuation.finish()
                }
            }
        }

        func close() async {
            let newlyClosed = closed.mutate { flag -> Bool in
                guard !flag else { return false }
                flag = true
                return true
            }
            if newlyClosed { onClose() }
        }
    }

    private final class FatalStreamBrain: Brain, @unchecked Sendable {
        var supportsStreaming: Bool { true }
        let nextError = Locked<(any Error)?>(nil)
        let fallbackPlan = Locked(Plan(reply: "Recovered.", steps: []))
        let requests = Locked<[BrainRequest]>([])
        let opened = Locked(0)
        let closed = Locked(0)

        init(error: any Error) {
            nextError.set(error)
        }

        func plan(_ request: BrainRequest) async throws -> Plan {
            requests.mutate { $0.append(request) }
            if let error = nextError.get() { throw error }
            return fallbackPlan.get()
        }

        func open() async -> any BrainSession {
            opened.mutate { $0 += 1 }
            return FatalStreamSession(
                errorToThrow: { [nextError] in nextError.get() },
                fallbackPlan: fallbackPlan.get(),
                onRequest: { [requests] req in requests.mutate { $0.append(req) } },
                onClose: { [closed] in closed.mutate { $0 += 1 } }
            )
        }
    }

    private final class PerTurnEffortSession: BrainSession, @unchecked Sendable {
        private let onTurn: @Sendable (BrainRequest) -> Plan
        private let closedFlag = Locked(false)
        let sentCount = Locked(0)

        init(onTurn: @escaping @Sendable (BrainRequest) -> Plan) {
            self.onTurn = onTurn
        }

        var supportsPerTurnEffort: Bool { true }
        var supportsWarmCarryOver: Bool { true }
        var isOpen: Bool { !closedFlag.get() }
        var turnsSentCount: Int { sentCount.get() }
        var isClosed: Bool { closedFlag.get() }

        func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
            sentCount.mutate { $0 += 1 }
            let plan = onTurn(request)
            return AsyncThrowingStream { continuation in
                for step in plan.steps { continuation.yield(.step(step)) }
                continuation.yield(.end(reply: plan.reply, more: plan.more))
                continuation.finish()
            }
        }

        func close() async {
            closedFlag.set(true)
        }
    }

    private final class PerTurnEffortBrain: Brain, @unchecked Sendable {
        var supportsStreaming: Bool { true }
        let plans: Locked<[Plan]>
        let requests = Locked<[BrainRequest]>([])
        let sessions = Locked<[PerTurnEffortSession]>([])
        let preferredDetail: FrameDetail?

        init(_ plans: [Plan], preferredDetail: FrameDetail? = nil) {
            self.plans = Locked(plans)
            self.preferredDetail = preferredDetail
        }

        var sessionFingerprint: BrainSessionFingerprint {
            BrainSessionFingerprint(harness: .codex, brainType: "PerTurnEffortBrain", model: "gpt-5.4", effort: "low")
        }

        func preferredImageDetail(isFirstSessionTurn: Bool, sharpLook: Bool) -> FrameDetail {
            if let preferredDetail { return preferredDetail }
            return (isFirstSessionTurn || sharpLook) ? .look : .glance
        }

        func plan(_ request: BrainRequest) async throws -> Plan {
            nextPlan(for: request)
        }

        func open() async -> any BrainSession {
            await open(effort: nil)
        }

        func open(effort: String?) async -> any BrainSession {
            let session = PerTurnEffortSession { [self] request in
                self.nextPlan(for: request)
            }
            sessions.mutate { $0.append(session) }
            return session
        }

        var opened: Int { sessions.get().count }
        var closed: Int { sessions.get().filter(\.isClosed).count }

        private func nextPlan(for request: BrainRequest) -> Plan {
            requests.mutate { $0.append(request) }
            return plans.mutate { list in
                list.isEmpty ? Plan(reply: "Done.", steps: []) : list.removeFirst()
            }
        }
    }

    private func makePilot(
        eyes: FakeEyes = FakeEyes(),
        ax: FakeAccessibility = FakeAccessibility(),
        reflexes: ScriptedReflexes = readyReflexes(),
        brain: any Brain,
        hands: RecordingHands = RecordingHands(),
        guardian: FakeGuard = FakeGuard(),
        apps: [String] = ["Notes", "Safari", "Mail", "Calculator"],
        warmPool: WarmBrainSessionPool = WarmBrainSessionPool(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        configure: (inout PilotSettings) -> Void = { _ in }
    ) -> Pilot {
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        return Pilot(
            ports: PilotPorts(
                eyes: eyes, accessibility: ax, reflexes: reflexes, brain: brain,
                hands: hands, guardian: guardian, apps: CustomApps(names: apps)
            ),
            settings: settings,
            warmPool: warmPool,
            now: now
        )
    }

    // MARK: 1. Fatal Brain error fail-fast

    @Test func fatalInvalidModelErrorFailsOnTurnOneWithoutReplansOrRecentPollution() async {
        let modelError = SuperdiveError.brain(
            "Codex can't use the model \"gpt-6.3-astra\". Pick another in Settings."
        )
        let brain = FatalStreamBrain(error: modelError)
        let pilot = makePilot(brain: brain, configure: {
            $0.maxReplans = 5
            $0.maxTurns = 7
        })

        let outcome = await pilot.run("open my project and run tests")
        #expect(outcome == .failed("Brain error: Codex can't use the model \"gpt-6.3-astra\". Pick another in Settings."))
        #expect(brain.requests.get().count == 1, "Must fail immediately on Turn 1 with zero replans")
        #expect(brain.opened.get() == 1)
        #expect(brain.closed.get() == 1)
        #expect(await !pilot.hasWarmSession)

        // Broken config error must NOT pollute `recentTasks` for the next valid request.
        brain.nextError.set(nil)
        let followUp = await pilot.run("tell me what is on screen")
        #expect(followUp == .done("Recovered."))
        #expect(brain.requests.get().last?.recent.isEmpty == true)
    }

    @Test func fatalSignedOutErrorFailsImmediatelyOnTurnOneWithCleanMessage() async {
        let brain = FatalStreamBrain(error: SuperdiveError.harnessSignedOut("Codex"))
        let pilot = makePilot(brain: brain, configure: {
            $0.maxReplans = 4
            $0.maxTurns = 6
        })

        let outcome = await pilot.run("summarize this document and save it")
        #expect(outcome == .failed("Codex is signed out. Sign in from Terminal."))
        #expect(brain.requests.get().count == 1)
        #expect(brain.closed.get() == 1)
    }

    // MARK: 2. Installed apps prioritization & repeated request detection

    @Test func brainRequestPrioritizesMatchingInstalledAppAndFlagsRepeatedFailedOrQuestionRequests() async throws {
        // Put "T3 Code (Nightly)" past index 90 inside a 110-app list so only candidate prioritization keeps it at top.
        var apps = (1...95).map { String(format: "UtilityApp %03d", $0) }
        apps.append("T3 Code (Nightly)")
        apps.append(contentsOf: (96...110).map { String(format: "ToolApp %03d", $0) })

        let brain = ScriptedBrain([
            // Turn 1: Brain asks a clarifying question with 0 steps (non-acting turn).
            Plan(reply: "Which code application did you mean?", steps: []),
            // Turn 2: User repeats "open tree code" -> repeatedRequest must be true.
            Plan(steps: [Step(kind: .key, keys: "cmd+n", doneWhen: "a window opens")]),
            // Turn 3: Unrelated request after a succeeding acting turn -> repeatedRequest must be false.
            Plan(reply: "Done.", steps: []),
        ])
        let clock = FakeClock()
        let pilot = makePilot(brain: brain, apps: apps, now: { clock.now() })

        // First request: misheard "open tree code" does not match Grammar directly and goes to Brain.
        let firstOutcome = await pilot.run("open tree code")
        #expect(firstOutcome == .done("Which code application did you mean?"))
        let req1 = try #require(brain.requests.get().first)
        #expect(req1.installedApps.first == "T3 Code (Nightly)")
        #expect(req1.installedApps.count == BrainPrompt.maxInstalledApps)
        #expect(req1.repeatedRequest == false)

        // User repeats the request 15 s later after the 0-step clarifying question -> repeatedRequest == true!
        clock.advance(by: .seconds(15))
        _ = await pilot.run("please open tree code")
        let req2 = try #require(brain.requests.get().dropFirst().first)
        #expect(req2.installedApps.first == "T3 Code (Nightly)")
        #expect(req2.repeatedRequest == true)

        // Repeating a request that actually acted and succeeded does NOT set repeatedRequest.
        clock.advance(by: .seconds(10))
        _ = await pilot.run("open tree code")
        let req3 = try #require(brain.requests.get().last)
        #expect(req3.repeatedRequest == false)
    }

    // MARK: 3. Parallel AX window fallback, Electron `step.at` rich aria-label, and steer inside `locate`

    @Test func locateFindsElectronWindowButtonViaParallelAXFallbackWhenJevMisses() async {
        let sendFrame = CGRect(x: 780, y: 820, width: 110, height: 34)
        let sendButton = UIElement(
            id: 1, role: "AXButton", label: "Send message (⌘↩)", frame: sendFrame,
            actions: ["AXPress"], inWebArea: true, ownerBundleID: "com.t3code.desktop"
        )
        let reflexes = ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .done(obs)
        }
        let rig = PilotRig(
            reflexes: reflexes,
            plans: [Plan(steps: [Step(kind: .click, target: "the Send button")])]
        )
        rig.ax.find([sendButton])

        let outcome = await rig.run("send the draft now and close it")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.click(at: sendFrame.center, button: .left, count: 1)])
        #expect(reflexes.asks.get().filter { $0.target != nil }.count == 1,
                "Parallel AX fallback resolves on look 1 without extra Jev retries or scrolls")
        #expect(rig.brain.requests.get().count == 1)
    }

    @Test func brainSpotAcceptsRichElectronAriaLabelsWithoutMisfitReplan() async {
        let sendFrame = CGRect(x: 790, y: 810, width: 100, height: 32)
        let sendButton = UIElement(
            id: 1, role: "AXButton", label: "Send message (⌘↩)", frame: sendFrame,
            actions: ["AXPress"], inWebArea: true, ownerBundleID: "com.t3code.desktop"
        )
        let reflexes = ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .done(obs)
        }
        let rig = PilotRig(
            reflexes: reflexes,
            plans: [Plan(steps: [Step(kind: .click, target: "the Send button", at: [0.84, 0.826])])]
        )
        rig.ax.elements.set([sendButton])

        let outcome = await rig.run("send the message now and stop")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.click(at: sendFrame.center, button: .left, count: 1)])
        #expect(rig.brain.requests.get().count == 1)
    }

    // MARK: 4. Semantic web/Electron `AXPress` refire with fresh handle, focus-on-button & early refire

    @Test func verifyDoneEarlyRefiresSemanticWebButtonWithFreshHandleEvenWhenClickFocusedIt() async {
        let clock = FakeClock()
        let initialFrame = CGRect(x: 480, y: 480, width: 80, height: 34)
        let shiftedFrame = CGRect(x: 482, y: 481, width: 80, height: 34) // within 4 pt Focus.frameSlack
        let initialButton = UIElement(
            id: 10, role: "AXButton", label: "Continue", frame: initialFrame,
            actions: ["AXPress"], inWebArea: true, ownerBundleID: "com.t3code.desktop"
        )
        let freshButton = UIElement(
            id: 20, role: "AXButton", label: "Continue", frame: shiftedFrame,
            actions: ["AXPress"], inWebArea: true, ownerBundleID: "com.t3code.desktop"
        )
        let refiredFlag = Locked(false)
        let verifyPolls = Locked(0)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                return .found(obs, x: 0.52, y: 0.497)
            }
            let poll = verifyPolls.mutate { count -> Int in count += 1; return count }
            if refiredFlag.get() {
                return .done(obs, 0.95)
            }
            // Advance virtual clock across polls 1 and 2 past 500 ms while staying well below 2,500 ms verifyTimeout.
            clock.advance(by: poll == 1 ? .milliseconds(250) : .milliseconds(300))
            return .done(obs, 0.05)
        }
        let rig = PilotRig(
            reflexes: reflexes,
            plans: [Plan(steps: [Step(kind: .click, target: "the Continue button", doneWhen: "step 2 appears")])],
            clock: clock
        ) {
            $0.verifyTimeout = .milliseconds(2500)
        }
        rig.ax.elements.set([initialButton])
        rig.hands.onPerform.set { [ax = rig.ax] action in
            switch action {
            case .click:
                // Simulate Electron mousedown moving keyboard focus onto the clicked button AND re-rendering a fresh handle.
                ax.focused.set(freshButton)
                ax.elements.set([freshButton])
            case .press(let pressed, _):
                if pressed.id == freshButton.id {
                    refiredFlag.set(true)
                }
            default:
                break
            }
        }

        let outcome = await rig.run("continue to the next step and stop")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [
            .click(at: initialFrame.center, button: .left, count: 1),
            .press(freshButton, clickIfFails: false),
        ])
        #expect(verifyPolls.get() == 3, "Early refire triggers at poll 2 (~550 ms) instead of waiting out 2.5 s timeout")
    }

    // MARK: 5. Edition-normalized `sameApp` & `isTrivialAppInFrontCondition`

    @Test func sameAppAndTrivialAppInFrontNormalizeEditionSuffixesAndSkipJevVerify() async {
        #expect(Pilot.sameApp("T3 Code", "T3 Code (Nightly)"))
        #expect(Pilot.sameApp("T3 Code (Nightly)", "T3 Code Nightly"))
        #expect(Pilot.sameApp("T3 Code (Beta)", "T3 Code (Nightly)"))
        #expect(!Pilot.sameApp("Safari", "T3 Code (Nightly)"))

        #expect(Pilot.isTrivialAppInFrontCondition("T3 Code is in front", app: "T3 Code (Nightly)"))
        #expect(Pilot.isTrivialAppInFrontCondition("a T3 Code (Nightly) window is open", app: "T3 Code (Nightly)"))
        #expect(Pilot.isTrivialAppInFrontCondition("T3 Code Nightly is active", app: "T3 Code (Nightly)"))
        #expect(!Pilot.isTrivialAppInFrontCondition("T3 Code shows the skyclone thread", app: "T3 Code (Nightly)"))
        #expect(!Pilot.isTrivialAppInFrontCondition("Safari is in front", app: "T3 Code (Nightly)"))

        // End-to-end: open_app("T3 Code (Nightly)") with doneWhen "T3 Code is in front" verifies locally with 0 Jev calls.
        let t3App = AppInfo(name: "T3 Code (Nightly)", bundleID: "com.t3code.desktop", pid: 77)
        let reflexes = ScriptedReflexes { _, obs, _ in .done(obs, 0.95) }
        let rig = PilotRig(
            reflexes: reflexes,
            plans: [Plan(steps: [Step(kind: .openApp, app: "T3 Code (Nightly)", doneWhen: "T3 Code is in front")])]
        )
        rig.ax.windowFrame.set(CGRect(x: 0, y: 25, width: 1200, height: 800))
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            if case .openApp = action {
                ax.front.set(t3App)
                eyes.app.set(t3App)
            }
        }

        let outcome = await rig.run("switch to T3 Code and check it")
        #expect(outcome == .done(nil))
        #expect(reflexes.asks.get().isEmpty, "Trivial app-in-front check must verify locally via AX with 0 Jev calls")
    }

    // MARK: 6. Warm pool preservation across fast-path, per-turn effort reuse, 8-turn cap & preferredImageDetail

    @Test func warmPoolSurvivesInterveningGrammarFastPathCommands() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "First done.")],
            [.step(keyStep("cmd+b")), .end(reply: "Second done.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            if case .openApp(let name) = action {
                let opened = AppInfo(name: name, bundleID: "com.apple.\(name)", pid: 90)
                ax.front.set(opened)
                eyes.app.set(opened)
            }
        }

        // Task 1: Brain task parks a warm session.
        #expect(await rig.run("select everything and check the heading") == .done(nil))
        #expect(brain.opened == 1 && brain.closed == 0)
        #expect(await rig.pilot.hasWarmSession)

        // Task 2 & 3: Intervening Grammar fast-path commands (`scroll down`, `open Notes`) must NOT evict warmPool.
        #expect(await rig.run("scroll down") == .done(nil))
        #expect(await rig.pilot.hasWarmSession && brain.closed == 0)
        #expect(await rig.run("open Notes") == .done(nil))
        #expect(await rig.pilot.hasWarmSession && brain.closed == 0)

        // Task 4: Next Brain task still reuses Session 1!
        #expect(await rig.run("bold the title and review it") == .done(nil))
        #expect(brain.opened == 1 && brain.closed == 0)
        #expect(brain.requests.get().last?.isFollowUpTask == true)

        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
    }

    @Test func perTurnEffortSessionReusesWarmSessionAcrossEffortsCapsAtEightTurnsAndHonorsGlanceDetail() async {
        let plans = (1...10).map { Plan(reply: "Done \($0).", steps: []) }
        let brain = PerTurnEffortBrain(plans, preferredDetail: .glance)
        let eyes = FakeEyes()
        let pilot = makePilot(eyes: eyes, brain: brain)

        // Task 1 (default effort) -> parks warm session; preferredImageDetail(.glance) requests `.glance` directly.
        #expect(await pilot.run("check the dashboard and summarize") == .done("Done 1."))
        #expect(brain.opened == 1 && brain.closed == 0)
        #expect(await pilot.hasWarmSession)
        #expect(eyes.details.get().values.allSatisfy { $0 == .glance })

        // Task 2 ("think hard" -> xhigh effort) reuses the exact same per-turn-effort session!
        #expect(await pilot.run("think hard: inspect the chart and compare") == .done("Done 2."))
        #expect(brain.opened == 1 && brain.closed == 0)
        #expect(brain.requests.get().last?.isFollowUpTask == true)
        #expect(brain.requests.get().last?.effort == "xhigh")

        // Turns 3..7 keep reusing Session 1; Turn 8 hits `maxWarmCarryOverTurns` (8) and retires Session 1 cleanly.
        for index in 3...7 {
            #expect(await pilot.run("step \(index) and confirm") == .done("Done \(index)."))
            #expect(brain.opened == 1)
            #expect(await pilot.hasWarmSession)
        }
        #expect(await pilot.run("step 8 and confirm") == .done("Done 8."))
        #expect(brain.opened == 1)
        #expect(await !pilot.hasWarmSession, "Warm carry-over caps at 8 turns to prevent unbounded context bloat")
        #expect(brain.closed == 1)

        // Task 9 opens a fresh Session 2 cleanly.
        #expect(await pilot.run("step 9 and confirm") == .done("Done 9."))
        #expect(brain.opened == 2)
        #expect(brain.requests.get().last?.isFollowUpTask == false)

        await pilot.clearWarmSession()
    }
}
