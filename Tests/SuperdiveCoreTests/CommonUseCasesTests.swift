import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

/// Extensive end-to-end coverage of everyday macOS workflows, latency/algorithmic optimizations,
/// Skydive-grade speculative execution, and Antigravity ACP streaming + vision integration.
@Suite(.timeLimit(.minutes(1))) struct CommonUseCasesTests {
    private static let chromeApp = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 401)
    private static let mailApp = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 402)
    private static let sketchApp = AppInfo(name: "Sketch", bundleID: "com.bohemiancoding.sketch3", pid: 403)
    private static let calcApp = AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 404)
    private static let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 405)
    private static let finderApp = AppInfo(name: "Finder", bundleID: "com.apple.finder", pid: 406)
    private static let slackApp = AppInfo(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 407)

    // MARK: - 1. Everyday Browser Workflows (Chrome / Safari)

    @Test func chromeOpenNavigateSearchAndFastShortcutsRunWithoutFalseConfirmations() async {
        let reflexes = readyReflexes()
        let plan = Plan(reply: "Opened YouTube search.", steps: [
            Step(kind: .openApp, app: "Google Chrome", doneWhen: "a Google Chrome window is in front"),
            Step(kind: .key, keys: "cmd+l"),
            Step(kind: .type, text: "youtube.com"),
            Step(kind: .key, keys: "return", doneWhen: "YouTube is open"),
            Step(kind: .type, text: "lofi beats"),
            Step(kind: .key, keys: "return", doneWhen: "YouTube shows search results"),
        ])
        let addressBar = UIElement(id: 10, role: "AXTextField", label: "Address and search bar",
                                   frame: CGRect(x: 160, y: 50, width: 800, height: 32),
                                   inWebArea: false, ownerBundleID: Self.chromeApp.bundleID)
        let youtubeSearch = UIElement(id: 11, role: "AXSearchField", label: "Search",
                                      frame: CGRect(x: 320, y: 90, width: 520, height: 36),
                                      inWebArea: true, ownerBundleID: Self.chromeApp.bundleID)
        let rig = PilotRig(reflexes: reflexes, plans: [plan])
        rig.ax.windowFrame.set(CGRect(x: 0, y: 25, width: 1440, height: 900))
        rig.ax.windowTitle.set("New Tab - Google Chrome")
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            switch action {
            case .openApp("Google Chrome"):
                ax.front.set(Self.chromeApp)
                eyes.app.set(Self.chromeApp)
            case .keys(let chord) where chord == KeyChord(modifiers: [.command], key: "l"):
                ax.focused.set(addressBar)
            case .keys(let chord) where chord == KeyChord(key: "return") && ax.windowTitle.get() == "New Tab - Google Chrome":
                ax.windowTitle.set("YouTube - Google Chrome")
                ax.focused.set(youtubeSearch)
            default:
                break
            }
        }

        let outcome = await rig.run("open Google Chrome and go to youtube.com and search for lofi beats")
        #expect(outcome == .done("Opened YouTube search."))
        // Zero confirmation popups on normal browser navigation and search!
        #expect(rig.guardian.steps.get().isEmpty)
        // Trivial "a Google Chrome window is in front" verified locally via AX without calling Jev!
        let openAppJevChecks = reflexes.asks.get().filter { $0.doneWhen == "a Google Chrome window is in front" }
        #expect(openAppJevChecks.isEmpty)

        // Follow-up everyday browser shortcuts execute via deterministic Grammar (~5 ms, 0 Jev/Brain calls).
        let asksBefore = reflexes.asks.get().count
        let brainBefore = rig.brain.requests.get().count
        for (phrase, expectedChord) in [
            ("new tab", "cmd+t"),
            ("reload page", "cmd+r"),
            ("go back", "cmd+["),
            ("go forward", "cmd+]"),
            ("next tab", "ctrl+tab"),
            ("previous tab", "ctrl+shift+tab"),
            ("close tab", "cmd+w"),
            ("reopen closed tab", "cmd+shift+t"),
        ] {
            let result = await rig.run(phrase)
            #expect(result == .done(nil), "\(phrase)")
            #expect(rig.hands.actions.get().last == pressed(expectedChord), "\(phrase)")
        }
        #expect(reflexes.asks.get().count == asksBefore, "Grammar shortcuts make zero Jev calls")
        #expect(rig.brain.requests.get().count == brainBefore, "Grammar shortcuts make zero Brain calls")
    }

    // MARK: - 2. Sketch Multi-Stroke Drawing Canvas Cache & Finder Trash Guard

    @Test func sketchMultiStrokeDrawingCachesCanvasBoxAndSkipsFalseRiskPrompts() async {
        let reflexes = ScriptedReflexes { ask, observation, _ in
            // Even if Jev would flag a drag with high risk, Sketch canvas drags skip askRisk & risk checks.
            if ask.target != nil {
                return Verdict(frameSequence: observation.frame.sequence,
                               target: JevBox(top: 0.1, bottom: 0.9, left: 0.1, right: 0.9),
                               targetConfidence: 0.95, targetVisible: 0.98,
                               screen: .ready, screenConfidence: 0.95,
                               screenProbabilities: [.ready: 0.95], risk: 0.95, targetCount: .one)
            }
            return Verdict.done(observation)
        }
        let strokes = (0..<8).map { i in
            let y = 0.2 + Double(i) * 0.06
            return Step(kind: .drag, target: "the white canvas in Sketch", path: [[0.2, y], [0.7, y]])
        }
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(reply: "Drew 8 lines.", steps: strokes)])
        rig.ax.front.set(Self.sketchApp)
        rig.eyes.app.set(Self.sketchApp)
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 1000, height: 700))

        let outcome = await rig.run("draw a simple house in Sketch")
        #expect(outcome == .done(nil))
        #expect(rig.guardian.steps.get().isEmpty, "canvas drawing strokes never prompt Guard")
        let dragCount = rig.hands.actions.get().filter { if case .drag = $0 { true } else { false } }.count
        #expect(dragCount == 8)
        // Same-turn canvas box cache cuts 8 Jev `locate` calls down to just 1!
        let locateAsks = reflexes.asks.get().filter { $0.target == "the white canvas in Sketch" }
        #expect(locateAsks.count == 1, "expected 1 Jev locate for 8 same-turn canvas strokes, got \(locateAsks.count)")
    }

    @Test func finderDragToTrashStillRequiresExplicitApproval() async {
        let reflexes = ScriptedReflexes { ask, observation, _ in
            if ask.target != nil {
                return Verdict(frameSequence: observation.frame.sequence,
                               target: JevBox(top: 0.1, bottom: 0.9, left: 0.1, right: 0.9),
                               targetConfidence: 0.95, targetVisible: 0.95,
                               screen: .ready, screenConfidence: 0.95,
                               screenProbabilities: [.ready: 0.95], risk: 0.9, targetCount: .one)
            }
            return Verdict.done(observation)
        }
        let drag = Step(kind: .drag, target: "Finder window", path: [[0.3, 0.3], [0.8, 0.8]])
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(steps: [drag])]) {
            $0.approval = .countdown(seconds: 3)
        }
        rig.ax.front.set(Self.finderApp)
        rig.eyes.app.set(Self.finderApp)
        rig.ax.windowFrame.set(CGRect(x: 0, y: 25, width: 1200, height: 800))
        rig.ax.elements.set([
            UIElement(id: 1, role: "AXStaticText", label: "report.pdf", frame: CGRect(x: 280, y: 280, width: 80, height: 30), ownerBundleID: Self.finderApp.bundleID),
            UIElement(id: 2, role: "AXButton", label: "Trash", frame: CGRect(x: 780, y: 780, width: 60, height: 60), ownerBundleID: "com.apple.dock"),
        ])
        rig.guardian.answer.set(false)

        let outcome = await rig.run("drag selected files to Trash")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit], "multi-item delete to Trash forces explicit Guard even in countdown mode")
        #expect(rig.hands.actions.get().isEmpty)
    }

    // MARK: - 3. Mail Compose, Messaging Guard & Quick Follow-Up Ledger

    @Test func appleMailMultiLineDraftRunsSmoothlyThenSendGuardsAndQuickFollowUpAnswersFromLedger() async {
        let reflexes = ScriptedReflexes { ask, observation, _ in
            if ask.target != nil {
                return Verdict.found(observation, x: 0.8, y: 0.1)
            }
            return Verdict.done(observation)
        }
        reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.96, confidence: 0.94, acts: 0.02)
        }
        let mailBody = UIElement(id: 50, role: "AXWebArea", label: "Message Content",
                                 frame: CGRect(x: 100, y: 200, width: 600, height: 400),
                                 ownerBundleID: Self.mailApp.bundleID)
        let sendButton = UIElement(id: 51, role: "AXButton", label: "Send",
                                   frame: CGRect(x: 780, y: 80, width: 50, height: 30),
                                   actions: ["AXPress"], ownerBundleID: Self.mailApp.bundleID)
        let plan = Plan(reply: "Draft ready.", steps: [
            Step(kind: .type, text: "Hi Anna,\n\nSee you at 5pm.\n\nBest,\nSiim"),
            Step(kind: .click, target: "the Send button", doneWhen: "the compose window closes"),
        ])
        let rig = PilotRig(reflexes: reflexes, plans: [plan])
        rig.ax.front.set(Self.mailApp)
        rig.eyes.app.set(Self.mailApp)
        rig.ax.focused.set(mailBody)
        rig.ax.elements.set([mailBody, sendButton])
        rig.ax.recipient.set("anna@example.com")
        rig.guardian.answer.set(false)

        // Multi-line body types without prompting; clicking Send hits explicit Guard (new recipient) and stops cleanly.
        let outcome = await rig.run("draft and send an email to Anna")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get().count == 1, "body was typed, Send was blocked")
        #expect(rig.guardian.steps.get().count == 1)
        #expect(rig.guardian.modes.get() == [.explicit])

        // Follow-up "Did you send it?" is answered instantly from ground-truth send ledger with 0 Brain turns!
        let brainTurnsBefore = rig.brain.requests.get().count
        let followUp = await rig.run("Did you send it?")
        if case .done(let reply?) = followUp {
            #expect(reply.localizedCaseInsensitiveContains("no") || reply.localizedCaseInsensitiveContains("not"))
        } else {
            Issue.record("Expected quick ledger answer, got \(followUp)")
        }
        #expect(rig.brain.requests.get().count == brainTurnsBefore, "quick follow-up uses 0 Brain turns")
    }

    @Test func messagingAppReturnStillTriggersGuard() async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [
            Plan(steps: [Step(kind: .key, keys: "return")]),
        ])
        rig.ax.front.set(Self.slackApp)
        rig.eyes.app.set(Self.slackApp)
        rig.guardian.answer.set(false)

        let outcome = await rig.run("send the message in Slack")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get() == [Step(kind: .key, keys: "return")])
        #expect(rig.hands.actions.get().isEmpty)
    }

    // MARK: - 4. Calculator, Notes, Editing Fast Paths & Rich open_app Verification

    @Test func calculatorFastLocalOpenAppSkipsJevWhileRichStateStillUsesJev() async {
        let reflexes = readyReflexes()
        let calcPlan = Plan(reply: "Computed 12 × 7.", steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .type, text: "12*7=", doneWhen: "the Calculator display shows 84"),
        ])
        let rig = PilotRig(reflexes: reflexes, plans: [calcPlan])
        rig.ax.windowFrame.set(CGRect(x: 200, y: 200, width: 320, height: 480))
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            if case .openApp("Calculator") = action {
                ax.front.set(Self.calcApp)
                eyes.app.set(Self.calcApp)
            }
        }

        #expect(await rig.run("open Calculator and compute 12 times 7") == .done("Computed 12 × 7."))
        #expect(!reflexes.asks.get().contains { $0.doneWhen == "a Calculator window is in front" })
        #expect(reflexes.asks.get().contains { $0.doneWhen == "the Calculator display shows 84" })

        // Contrast: rich content condition on open_app MUST still verify with Jev.
        #expect(Pilot.isTrivialAppInFrontCondition("a Calculator window is in front", app: "Calculator"))
        #expect(Pilot.isTrivialAppInFrontCondition("Google Chrome is open", app: "Google Chrome"))
        #expect(!Pilot.isTrivialAppInFrontCondition("Safari shows the Apple homepage", app: "Safari"))
        #expect(!Pilot.isTrivialAppInFrontCondition("Notes displays the grocery list", app: "Notes"))
    }

    @Test func everydayEditingAndWindowShortcutsParseDeterministicallyInGrammar() {
        let apps = ["Notes", "Safari", "Google Chrome"]
        for (phrase, chord) in [
            ("undo", "cmd+z"),
            ("redo", "cmd+shift+z"),
            ("select all", "cmd+a"),
            ("copy", "cmd+c"),
            ("paste", "cmd+v"),
            ("cut", "cmd+x"),
            ("save", "cmd+s"),
            ("save document", "cmd+s"),
            ("zoom in", "cmd+="),
            ("zoom out", "cmd+-"),
            ("reset zoom", "cmd+0"),
            ("minimize window", "cmd+m"),
            ("focus address bar", "cmd+l"),
            ("new window", "cmd+n"),
        ] {
            #expect(Grammar.parse(phrase, apps: apps) == .keys(KeyChord(parsing: chord)!), "\(phrase)")
        }
    }

    // MARK: - 5. Skydive-Grade Compound Prefix Speculation & Warm Session Router Race

    @Test func compoundSpeechPrefixOpensAppWhileSpeakingAndAvoidsRetractions() async {
        let apps = ["Google Chrome", "Notes", "Numbers", "Safari"]
        #expect(Grammar.leadingOpenAppPrefix("open Google Chrome and search YouTube", apps: apps) == "Google Chrome")
        #expect(Grammar.leadingOpenAppPrefix("switch to Notes then make a shopping list", apps: apps) == "Notes")
        #expect(Grammar.leadingOpenAppPrefix("open Numbers, actually open Notes", apps: apps) == nil, "retraction must not launch Numbers")
        #expect(Grammar.leadingOpenAppPrefix("open Numbers instead of Safari", apps: apps) == nil, "retraction must not launch")

        let brain = StreamingBrain([
            [
                .step(Step(kind: .openApp, app: "Google Chrome")),
                .step(Step(kind: .key, keys: "cmd+l")),
                .step(Step(kind: .type, text: "youtube.com")),
                .end(reply: "On YouTube."),
            ],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        rig.ax.front.set(Self.notesApp)
        rig.eyes.app.set(Self.notesApp)
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            if case .openApp("Google Chrome") = action {
                ax.front.set(Self.chromeApp)
                eyes.app.set(Self.chromeApp)
            }
        }

        // 2-word app-opening prefix runs immediately while speaking; extending it keeps Chrome open and never re-opens it.
        await rig.pilot.prepare("open Google Chrome")
        await rig.pilot.waitForSpeculativeActions()
        #expect(rig.hands.actions.get() == [.openApp("Google Chrome")], "Chrome launched before sentence even committed")

        await rig.pilot.prepare("open Google Chrome and go to youtube")
        await rig.pilot.waitForSpeculativeActions()
        #expect(brain.requests.get().first?.observation?.app?.name == "Google Chrome")
        #expect(brain.requests.get().first?.history.first?.text == "Done: Open Google Chrome")

        // Sentence commits: adopts speculative Turn 1 cleanly without re-opening Chrome.
        let outcome = await rig.run("open Google Chrome and go to youtube")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().filter { $0 == .openApp("Google Chrome") }.count == 1)
    }

    @Test func warmSessionRacesRouterAndBrainConcurrentlyOnFollowUpTask() async {
        let routerEntered = Gate(), routerRelease = Gate(), brainTurn2Started = Gate()
        let reflexes = ScriptedReflexes()
        let routeCalls = Locked(0)
        reflexes.routeHandler.set { _, _ in
            let call = routeCalls.mutate { n -> Int in n += 1; return n }
            if call == 2 {
                routerEntered.open()
                await routerRelease.wait()
            }
            return Route(intent: .task, probability: 0.95, confidence: 0.92, single: 0.1,
                         complexity: .standard, complexityProbability: 0.9)
        }
        let brain = StreamingBrain([
            [.step(keyStep("cmd+n")), .end(reply: "Created.")],
            [.mark(brainTurn2Started), .step(keyStep("cmd+b")), .end(reply: "Bolded.")],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)

        // Task 1 warms and parks session 1.
        #expect(await rig.run("create a new note") == .done(nil))
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.opened == 1)

        // Task 2: Brain Turn 1 starts on the carried warm session concurrently WHILE Router is still in flight!
        let task2 = Task { await rig.run("make the heading bold") }
        await routerEntered.wait()
        await brainTurn2Started.wait()
        #expect(!routerRelease.isOpen, "Warm-session Brain turn must start before Router finishes")
        #expect(brain.opened == 1, "Reused warm session without opening a second session")

        routerRelease.open()
        #expect(await task2.value == .done(nil))
        #expect(brain.requests.get().count == 2)
        #expect(brain.requests.get()[1].isFollowUpTask == true)
        await rig.pilot.clearWarmSession()
    }

    // MARK: - 6. Wait Throttling

    @Test func waitUntilThrottlesJevPollsOnStillScreen() async {
        let reflexes = ScriptedReflexes { _, obs, _ in
            Verdict(frameSequence: obs.frame.sequence, done: 0.1, screen: .loading,
                    screenProbabilities: [.loading: 0.9])
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Step(kind: .wait, doneWhen: "results are visible")]),
        ]) {
            $0.waitTimeout = .milliseconds(160)
            $0.maxReplans = 0
        }

        _ = await rig.run("wait for results to finish loading")
        let waitPolls = reflexes.asks.get().filter { $0.doneWhen == "results are visible" }.count
        #expect(waitPolls >= 1 && waitPolls <= 5, "throttled wait should not spam Jev (got \(waitPolls) polls)")
    }

    // MARK: - 7. Antigravity ACP Streaming, Vision & Tool-Refusal Integration

    @Test func antigravityACPStreamsNDJSONAttachesScreenshotDeclinesToolsAndCarriesWarmSession() async throws {
        let process = FakeACPProcess(responses: [
            .stream(lines: [
                #"{"kind":"open_app","app":"Calculator","doneWhen":"a Calculator window is in front"}"#,
                #"{"kind":"type","text":"12*7=","doneWhen":"the Calculator display shows 84"}"#,
                #"{"end":true,"reply":"Computing 12 × 7.","more":false}"#,
            ], usage: (input: 1200, output: 85, cached: 400), injectToolRequest: "fs/read_text_file"),
            .stream(lines: [
                #"{"kind":"key","keys":"escape"}"#,
                #"{"end":true,"reply":"Cleared.","more":false}"#,
            ], usage: (input: 600, output: 30, cached: 500), injectToolRequest: nil),
        ])
        let runner = FakeACPRunner(process)
        let fakeAgy = URL(fileURLWithPath: "/opt/fake/bin/agy")
        let brain = AntigravityBrain(model: "gemini-4-neon", effort: "low", runner: runner,
                                     executable: fakeAgy, transport: .acp)

        #expect(await brain.supportsStreaming)
        let session = try #require(await brain.open() as? AntigravityACPSession)
        #expect(session.supportsWarmCarryOver)
        #expect(await session.isOpen)

        // Turn 1: sends screenshot as inline ACP image block, streams steps, declines server tool call, records usage.
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                          format: .jpeg, pixelSize: CGSize(width: 800, height: 600),
                          displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let req1 = BrainRequest(task: "open Calculator and compute 12 times 7", observation: Observation(frame: frame))
        var events1: [PlanEvent] = []
        for try await event in session.turn(req1) {
            events1.append(event)
        }
        #expect(events1.count == 3)
        if case .step(let s0) = events1[0] { #expect(s0.kind == .openApp && s0.app == "Calculator") }
        else { Issue.record("Expected open_app step first") }
        if case .end(let reply, let more) = events1[2] { #expect(reply == "Computing 12 × 7." && !more) }
        else { Issue.record("Expected end event") }

        let written = process.receivedMessages()
        #expect(written.contains { $0["method"] as? String == "initialize" })
        #expect(written.contains { $0["method"] as? String == "session/new" })
        #expect(written.contains { ($0["method"] as? String == "session/set_model") && (($0["params"] as? [String: Any])?["modelId"] as? String == "gemini-4-neon") })
        #expect(written.contains { ($0["method"] as? String == "session/set_config_option") && (($0["params"] as? [String: Any])?["configId"] as? String == "thought_level") })
        // Verify multimodal image block was attached on Turn 1!
        let promptCall = try #require(written.first { $0["method"] as? String == "session/prompt" })
        let promptBlocks = try #require((promptCall["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        #expect(promptBlocks.contains { $0["type"] as? String == "text" })
        #expect(promptBlocks.contains { ($0["type"] as? String == "image") && ($0["mimeType"] as? String == "image/jpeg") })
        // Verify server-initiated tool request was declined with JSON-RPC -32601!
        #expect(written.contains { ($0["error"] as? [String: Any])?["code"] as? Int == -32601 })
        #expect(await session.turnUsages[1] == BrainUsage(inputTokens: 1200, outputTokens: 85, cachedInputTokens: 400))

        // Turn 2 on the same warm session!
        let req2 = BrainRequest(task: "clear it", observation: Observation(frame: frame), isFollowUpTask: true)
        var events2: [PlanEvent] = []
        for try await event in session.turn(req2) {
            events2.append(event)
        }
        #expect(events2.count == 2)
        await session.close()
        await brain.shutdown()
    }

    @Test func antigravityACPAcceptsSingleJSONObjectFallbackReply() async throws {
        let process = FakeACPProcess(responses: [
            .raw(text: #"{"reply":"Done.","steps":[{"kind":"scroll","direction":"down"}],"more":false}"#),
        ])
        let runner = FakeACPRunner(process)
        let brain = AntigravityBrain(model: "gemini-4-hydrogen", effort: "low", runner: runner,
                                     executable: URL(fileURLWithPath: "/opt/fake/bin/agy"), transport: .acp)
        let plan = try await brain.plan(BrainRequest(task: "scroll down"))
        #expect(plan.reply == "Done.")
        #expect(plan.steps == [Step(kind: .scroll, direction: .down)])
        await brain.shutdown()
    }
}

// MARK: - Fake ACP Server Process for Deterministic Tests

private final class FakeACPProcess: RunningProcess, @unchecked Sendable {
    enum TurnReply: Sendable {
        case stream(lines: [String], usage: (input: Int, output: Int, cached: Int)?, injectToolRequest: String?)
        case raw(text: String)
    }

    nonisolated let lines: AsyncStream<String>
    private let sink: AsyncStream<String>.Continuation
    private let state = Mutex<(
        running: Bool,
        receivedLines: [String],
        replies: [TurnReply],
        sessionCounter: Int
    )>((true, [], [], 0))

    init(responses: [TurnReply]) {
        (lines, sink) = AsyncStream.makeStream(of: String.self)
        state.withLock { $0.replies = responses }
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var stderrCount: Int { 0 }
    func stderr() -> Data { Data() }

    func receivedMessages() -> [[String: Any]] {
        let raw = state.withLock { $0.receivedLines }
        return raw.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    func write(_ data: Data) async throws {
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let lineString = String(line)
            guard let object = try? JSONSerialization.jsonObject(with: Data(lineString.utf8)) as? [String: Any] else { continue }
            state.withLock { $0.receivedLines.append(lineString) }
            handle(object)
        }
    }

    private func handle(_ object: [String: Any]) {
        guard let method = object["method"] as? String, let id = object["id"] as? Int else { return }
        switch method {
        case "initialize":
            emit([
                "jsonrpc": "2.0",
                "id": id,
                "result": [
                    "protocolVersion": 1,
                    "agentInfo": ["name": "antigravity", "version": "4.0.0"],
                    "agentCapabilities": ["promptCapabilities": ["image": true]],
                ] as [String: Any],
            ])
        case "session/new":
            let sid = state.withLock { s -> String in s.sessionCounter += 1; return "agy-sess-\(s.sessionCounter)" }
            emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": sid]])
        case "session/set_model", "session/set_config_option":
            emit(["jsonrpc": "2.0", "id": id, "result": [:]])
        case "session/prompt":
            let sessionID = ((object["params"] as? [String: Any])?["sessionId"] as? String) ?? "agy-sess-1"
            let reply: TurnReply? = state.withLock { s in s.replies.isEmpty ? nil : s.replies.removeFirst() }
            switch reply {
            case .stream(let lines, let usage, let tool):
                if let tool {
                    emit(["jsonrpc": "2.0", "id": "srv-1", "method": tool, "params": ["path": "/etc/passwd"]])
                }
                for l in lines {
                    emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sessionID,
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": l + "\n"],
                            ] as [String: Any],
                        ] as [String: Any],
                    ])
                }
                var result: [String: Any] = ["stopReason": "end_turn"]
                if let usage {
                    result["usage"] = [
                        "inputTokens": usage.input,
                        "outputTokens": usage.output,
                        "cachedInputTokens": usage.cached,
                    ]
                }
                emit(["jsonrpc": "2.0", "id": id, "result": result])
            case .raw(let text):
                emit([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": sessionID,
                        "update": [
                            "sessionUpdate": "agent_output_chunk",
                            "text": text,
                        ] as [String: Any],
                    ] as [String: Any],
                ])
                emit(["jsonrpc": "2.0", "id": id, "result": ["stopReason": "end_turn"]])
            case nil:
                emit(["jsonrpc": "2.0", "id": id, "result": ["stopReason": "end_turn"]])
            }
        default:
            emit(["jsonrpc": "2.0", "id": id, "result": [:]])
        }
    }

    private func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        sink.yield(String(decoding: data, as: UTF8.self))
    }

    func closeStdin() {}
    func waitForExit() async -> Int32 { 0 }
    func terminate() {
        state.withLock { $0.running = false }
        sink.finish()
    }
}

private final class FakeACPRunner: ProcessRunner, @unchecked Sendable {
    let process: FakeACPProcess
    init(_ process: FakeACPProcess) { self.process = process }
    func environment() async -> [String: String] { ["PATH": "/opt/fake/bin:/usr/bin"] }
    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        ProcessResult(exitCode: 0, stdout: Data("agy 4.0.0\n".utf8), stderr: Data())
    }
    func start(_ request: ProcessRequest) async throws -> any RunningProcess { process }
}
