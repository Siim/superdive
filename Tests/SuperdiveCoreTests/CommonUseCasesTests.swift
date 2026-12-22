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

        await rig.pilot.prepare("open Google Chrome and play something on youtube")
        await rig.pilot.waitForSpeculativeActions()
        #expect(brain.requests.get().first?.observation?.app?.name == "Google Chrome")
        #expect(brain.requests.get().first?.history.first?.text == "Done: Open Google Chrome")

        // Sentence commits: adopts speculative Turn 1 cleanly without re-opening Chrome.
        let outcome = await rig.run("open Google Chrome and play something on youtube")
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
        await session.drainTelemetry(within: .seconds(1))
        let writtenAfterDrain = process.receivedMessages()
        #expect(writtenAfterDrain.contains { ($0["error"] as? [String: Any])?["code"] as? Int == -32601 })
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

    @Test func antigravityACPOrderedTurnCancelPreventsLeakageAndLateCancelSafety() async throws {
        let process = FakeACPProcess(responses: [
            .holdUntilCancel(
                initialLines: [#"{"kind":"open_app","app":"Calculator"}"#],
                trailingLinesOnCancel: [
                    #"{"kind":"key","keys":"escape"}"#,
                    #"{"end":true,"reply":"LEAKED FROM TURN 1","more":false}"#,
                ]
            ),
            .stream(lines: [
                #"{"kind":"open_app","app":"Notes"}"#,
                #"{"end":true,"reply":"Turn 2 clean.","more":false}"#,
            ], usage: (input: 500, output: 20, cached: 300), injectToolRequest: nil),
            .holdUntilCancel(
                initialLines: [#"{"kind":"open_app","app":"Safari"}"#],
                trailingLinesOnCancel: [#"{"end":true,"reply":"STALE TURN 3","more":false}"#],
                cancelErrorCode: -32800
            ),
            .delayedStream(delay: .milliseconds(30), lines: [
                #"{"kind":"key","keys":"cmd+n"}"#,
                #"{"end":true,"reply":"Turn 4 unaffected.","more":false}"#,
            ]),
        ])
        let runner = FakeACPRunner(process)
        let brain = AntigravityBrain(model: "gemini-4-neon", effort: "low", runner: runner,
                                     executable: URL(fileURLWithPath: "/opt/fake/bin/agy"), transport: .acp,
                                     keepsWarmSpare: false)
        let session = try #require(await brain.open() as? AntigravityACPSession)

        // Turn 1 emits one step, then its consumer cancels it mid-flight.
        let turn1Task = Task {
            var seen: [PlanEvent] = []
            for try await event in session.turn(BrainRequest(task: "open Calculator")) {
                seen.append(event)
                if seen.count == 1 { break }
            }
            return seen
        }
        let turn1Events = try await turn1Task.value
        #expect(turn1Events.count == 1)

        // Immediately start Turn 2: it must wait for Turn 1's cancel + completion and absorb Turn 1's trailing lines.
        var turn2Events: [PlanEvent] = []
        for try await event in session.turn(BrainRequest(task: "open Notes")) {
            turn2Events.append(event)
        }
        #expect(turn2Events.count == 2)
        if case .step(let s) = turn2Events[0] { #expect(s.kind == .openApp && s.app == "Notes") }
        else { Issue.record("Expected Notes open_app step in Turn 2") }
        if case .end(let reply, _) = turn2Events[1] { #expect(reply == "Turn 2 clean.") }
        else { Issue.record("Expected clean end event in Turn 2") }

        let methods = process.receivedMessages().compactMap { $0["method"] as? String }
        let promptIndices = methods.enumerated().compactMap { $0.element == "session/prompt" ? $0.offset : nil }
        let cancelIndex = try #require(methods.firstIndex(of: "session/cancel"))
        #expect(promptIndices.count == 2)
        #expect(cancelIndex > promptIndices[0] && cancelIndex < promptIndices[1])

        // Turn 3 is superseded directly by Turn 4 while Turn 3's consumer is cancelled right after Turn 4 is queued;
        // a late cancel for Turn 3 (checked via `turn.handle === handle`) must never cancel Turn 4.
        let (turn3Started, markTurn3Started) = AsyncStream.makeStream(of: Void.self)
        let turn3Task = Task {
            for try await _ in session.turn(BrainRequest(task: "open Safari")) {
                markTurn3Started.yield()
                markTurn3Started.finish()
            }
        }
        for await _ in turn3Started {}

        let stream4 = session.turn(BrainRequest(task: "new note"))
        turn3Task.cancel()
        var turn4Events: [PlanEvent] = []
        for try await event in stream4 {
            turn4Events.append(event)
        }
        _ = try? await turn3Task.value
        #expect(turn4Events.count == 2)
        if case .end(let reply, _) = turn4Events[1] { #expect(reply == "Turn 4 unaffected.") }
        else { Issue.record("Expected Turn 4 to finish cleanly") }
        #expect(await session.turnsSentCount == 4)
        #expect(await session.interruptsSent == 2)
        #expect(await session.isOpen)

        await session.close()
        await brain.shutdown()
    }

    @Test func antigravityACPPerTurnTimeoutClosesOnlySessionAndKeepsSharedServerAlive() async throws {
        let process = FakeACPProcess(responses: [
            .hang(),
            .stream(lines: [
                #"{"kind":"key","keys":"return"}"#,
                #"{"end":true,"reply":"Recovered on shared server.","more":false}"#,
            ], usage: nil, injectToolRequest: nil),
        ])
        let runner = FakeACPRunner(process)
        let brain = AntigravityBrain(model: "gemini-4-neon", effort: "low", runner: runner,
                                     executable: URL(fileURLWithPath: "/opt/fake/bin/agy"), transport: .acp,
                                     timeout: .milliseconds(150), keepsWarmSpare: false)

        let session1 = try #require(await brain.open() as? AntigravityACPSession)
        await #expect(throws: SuperdiveError.timeout("Antigravity")) {
            for try await _ in session1.turn(BrainRequest(task: "hang forever")) {}
        }
        #expect(await session1.isOpen == false)
        #expect(process.isRunning, "Per-turn LLM timeout must not kill the shared ACP server")
        let sawCancel = await Starved.eventually {
            process.receivedMessages().contains { $0["method"] as? String == "session/cancel" }
        }
        #expect(sawCancel)

        // A second session immediately uses the same live server without relaunching.
        let session2 = try #require(await brain.open() as? AntigravityACPSession)
        var events2: [PlanEvent] = []
        for try await event in session2.turn(BrainRequest(task: "press return")) {
            events2.append(event)
        }
        #expect(events2.count == 2)
        #expect(runner.startCount == 1)

        await session2.close()
        await brain.shutdown()
    }

    @Test func antigravityACPSetModelErrorPropagationAndMethodNotFoundFallback() async throws {
        // 1. Non--32601 model error with string `error.data` surfaces cleanly via `classifyACPError` in both `plan` and `open`.
        let modelErrorProcess = FakeACPProcess(
            responses: [],
            setModelError: .init(code: -32602, message: "Invalid params", dataJSON: #""unknown model: bad-model""#)
        )
        let modelErrorBrain = AntigravityBrain(model: "bad-model", effort: "low",
                                               runner: FakeACPRunner(modelErrorProcess),
                                               executable: URL(fileURLWithPath: "/opt/fake/bin/agy"),
                                               transport: .acp, keepsWarmSpare: false)
        let expectedModelError = SuperdiveError.brain("Antigravity can't use the model bad-model. Pick another in Settings.")
        await #expect(throws: expectedModelError) {
            try await modelErrorBrain.plan(BrainRequest(task: "open Notes"))
        }
        let failedSession = await modelErrorBrain.open()
        await #expect(throws: expectedModelError) {
            for try await _ in failedSession.turn(BrainRequest(task: "open Notes")) {}
        }
        await modelErrorBrain.shutdown()

        // 2. Non--32601 auth error in dictionary `error.data` surfaces as `.harnessSignedOut`.
        let authErrorProcess = FakeACPProcess(
            responses: [],
            setModelError: .init(code: -32000, message: "Internal error",
                                 dataJSON: #"{"details":"UNAUTHENTICATED: please sign in"}"#)
        )
        let authErrorBrain = AntigravityBrain(model: "gemini-4-neon", effort: "low",
                                              runner: FakeACPRunner(authErrorProcess),
                                              executable: URL(fileURLWithPath: "/opt/fake/bin/agy"),
                                              transport: .acp, keepsWarmSpare: false)
        await #expect(throws: SuperdiveError.harnessSignedOut("Antigravity")) {
            try await authErrorBrain.plan(BrainRequest(task: "open Notes"))
        }
        await authErrorBrain.shutdown()

        // 3. JSON-RPC -32601 (method not found) on `session/set_model` is still ignored gracefully.
        let unsupportedProcess = FakeACPProcess(
            responses: [.stream(lines: [#"{"end":true,"reply":"Fallback OK.","more":false}"#], usage: nil, injectToolRequest: nil)],
            setModelError: .init(code: -32601, message: "Method not found", dataJSON: nil)
        )
        let unsupportedBrain = AntigravityBrain(model: "gemini-4-neon", effort: "low",
                                                runner: FakeACPRunner(unsupportedProcess),
                                                executable: URL(fileURLWithPath: "/opt/fake/bin/agy"),
                                                transport: .acp, keepsWarmSpare: false)
        let plan = try await unsupportedBrain.plan(BrainRequest(task: "say hi"))
        #expect(plan.reply == "Fallback OK.")
        await unsupportedBrain.shutdown()
    }

    @Test func antigravityACPWarmSpareReuseAsyncRefillSharedServerAndShutdownCleanup() async throws {
        let process = FakeACPProcess(responses: [
            .stream(lines: [#"{"end":true,"reply":"Warm 1.","more":false}"#], usage: nil, injectToolRequest: nil),
            .stream(lines: [#"{"end":true,"reply":"Warm 2.","more":false}"#], usage: nil, injectToolRequest: nil),
        ])
        let runner = FakeACPRunner(process)
        let fakeAgy = URL(fileURLWithPath: "/opt/fake/bin/agy")
        let brain1 = AntigravityBrain(model: "gemini-4-neon", effort: "low", runner: runner, executable: fakeAgy,
                                      transport: .acp, server: nil, timeout: .seconds(30),
                                      pollInterval: .milliseconds(50), maxSteps: PlanSchema.maxSteps,
                                      home: FileManager.default.homeDirectoryForCurrentUser,
                                      keepsWarmSpare: true, spareLifetime: .seconds(600),
                                      refillDelay: .milliseconds(40))

        // `prewarm()` starts the server and prepares 1 warm spare ACP session.
        await brain1.prewarm()
        #expect(await brain1.hasWarmSpare)
        #expect(runner.startCount == 1)
        let sessionNewsAfterPrewarm = process.receivedMessages().filter { $0["method"] as? String == "session/new" }.count
        #expect(sessionNewsAfterPrewarm == 1)

        // First `open()` consumes the warm spare immediately with zero extra `session/new` calls.
        let session1 = try #require(await brain1.open() as? AntigravityACPSession)
        #expect(await session1.usedWarmSpare)
        #expect(await session1.diagnosticWarmSpare == true)
        #expect(await brain1.lastPlanUsedWarmSpare)
        let sessionNewsImmediatelyAfterOpen = process.receivedMessages().filter { $0["method"] as? String == "session/new" }.count
        #expect(sessionNewsImmediatelyAfterOpen == 1)

        // Background `refillSoon` replaces the warm spare asynchronously.
        for _ in 0..<50 {
            if await brain1.hasWarmSpare { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await brain1.hasWarmSpare)
        let sessionNewsAfterRefill = process.receivedMessages().filter { $0["method"] as? String == "session/new" }.count
        #expect(sessionNewsAfterRefill == 2)

        // A second Brain using the same executable and runner shares the same `AntigravityACPServer` process.
        let brain2 = AntigravityBrain(model: "gemini-4-hydrogen", effort: "medium", runner: runner,
                                      executable: fakeAgy, transport: .acp, keepsWarmSpare: false)
        let session2 = try #require(await brain2.open() as? AntigravityACPSession)
        #expect(runner.startCount == 1)

        await session1.close()
        await session2.close()
        await brain1.shutdown()
        #expect(await brain1.hasWarmSpare == false)
        #expect(process.isRunning == false)
        await brain2.shutdown()
    }

    @Test func antigravityACPPerTurnEffortSwitchingHistorySliceAndUsageCacheKeys() async throws {
        let process = FakeACPProcess(responses: [
            .streamWithUsageJSON(
                lines: [#"{"end":true,"reply":"Turn 1 low.","more":false}"#],
                usageJSON: #"{"promptTokenCount":800,"candidatesTokenCount":40,"cachedContentTokenCount":250}"#
            ),
            .streamWithUsageJSON(
                lines: [#"{"end":true,"reply":"Turn 2 high.","more":false}"#],
                usageJSON: #"{"input_tokens":900,"output_tokens":50,"cache_read_tokens":350}"#
            ),
            .streamWithUsageJSON(
                lines: [#"{"end":true,"reply":"Turn 3 still high.","more":false}"#],
                usageJSON: #"{"input_tokens":950,"output_tokens":55,"cache_read_input_tokens":450}"#
            ),
            .stream(
                lines: [#"{"end":true,"reply":"Turn 4 back to low.","more":false}"#],
                usage: nil, injectToolRequest: nil
            ),
        ])
        let runner = FakeACPRunner(process)
        let brain = AntigravityBrain(model: "gemini-4-neon", effort: "low", runner: runner,
                                     executable: URL(fileURLWithPath: "/opt/fake/bin/agy"),
                                     transport: .acp, keepsWarmSpare: false)
        let session = try #require(await brain.open() as? AntigravityACPSession)
        #expect(session.supportsPerTurnEffort)

        // Turn 1: default effort ("low") -> no extra set_config_option; raw JPEG base64 has unescaped slashes.
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                          format: .jpeg, pixelSize: CGSize(width: 800, height: 600),
                          displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let req1 = BrainRequest(task: "first task", observation: Observation(frame: frame),
                                history: ["Done: step 1", "Done: step 2"], effort: nil)
        for try await _ in session.turn(req1) {}
        await session.drainTelemetry(within: .seconds(1))
        #expect(await session.turnsSentCount == 1)
        #expect(await session.turnUsages[1] == BrainUsage(inputTokens: 800, outputTokens: 40, cachedInputTokens: 250))
        let rawPrompt1 = try #require(process.rawReceivedLines().first { $0.contains("\"session/prompt\"") })
        #expect(!rawPrompt1.contains("\\/"))

        // Turn 2: raise effort to "high" + carried follow-up task with shorter history -> sends set_config_option("thought_level", "high")
        // before prompt and preserves the follow-up history entry.
        let req2 = BrainRequest(task: "second task", history: ["Done: follow-up step"], effort: "high", isFollowUpTask: true)
        for try await _ in session.turn(req2) {}
        await session.drainTelemetry(within: .seconds(1))
        #expect(await session.currentEffort == "high")
        #expect(await session.turnsSentCount == 2)
        #expect(await session.turnUsages[2] == BrainUsage(inputTokens: 900, outputTokens: 50, cachedInputTokens: 350))

        // Turn 3: keep "high" -> must NOT send a redundant set_config_option.
        let req3 = BrainRequest(task: "second task", history: ["Done: follow-up step", "Done: another step"], effort: "high")
        for try await _ in session.turn(req3) {}
        await session.drainTelemetry(within: .seconds(1))
        #expect(await session.turnsSentCount == 3)
        #expect(await session.turnUsages[3] == BrainUsage(inputTokens: 950, outputTokens: 55, cachedInputTokens: 450))

        // Turn 4: drop back to "low" -> sends set_config_option("thought_level", "low") before prompt.
        let req4 = BrainRequest(task: "third task", effort: "low", isFollowUpTask: true)
        for try await _ in session.turn(req4) {}
        #expect(await session.currentEffort == "low")
        #expect(await session.turnsSentCount == 4)

        let messages = process.receivedMessages()
        let effortValues = messages.compactMap { msg -> String? in
            guard msg["method"] as? String == "session/set_config_option",
                  let params = msg["params"] as? [String: Any],
                  params["configId"] as? String == "thought_level" else { return nil }
            return params["value"] as? String
        }
        // Session setup ("low") + Turn 2 switch ("high") + Turn 4 switch ("low") — Turn 1 & Turn 3 skipped redundant calls.
        #expect(effortValues == ["low", "high", "low"])

        // Verify Turn 2's prompt carried the follow-up history entry despite history.count < previous sentHistoryCount.
        let prompts = messages.filter { $0["method"] as? String == "session/prompt" }
        #expect(prompts.count == 4)
        let prompt2Blocks = try #require((prompts[1]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        let prompt2Text = try #require(prompt2Blocks.first?["text"] as? String)
        #expect(prompt2Text.contains("Done: follow-up step"))

        await session.close()
        await brain.shutdown()
    }
}

// MARK: - Fake ACP Server Process for Deterministic Tests

private final class FakeACPProcess: RunningProcess, @unchecked Sendable {
    struct RPCError: Sendable {
        let code: Int
        let message: String
        let dataJSON: String?
    }

    enum TurnReply: Sendable {
        case stream(lines: [String], usage: (input: Int, output: Int, cached: Int)?, injectToolRequest: String?)
        case streamWithUsageJSON(lines: [String], usageJSON: String)
        case delayedStream(delay: Duration, lines: [String])
        case raw(text: String)
        case holdUntilCancel(initialLines: [String], trailingLinesOnCancel: [String], cancelErrorCode: Int? = nil)
        case hang(initialLines: [String] = [])
    }

    private struct PendingCancel {
        let id: Int
        let trailingLines: [String]
        let cancelErrorCode: Int?
    }

    nonisolated let lines: AsyncStream<String>
    private let sink: AsyncStream<String>.Continuation
    private let setModelError: RPCError?
    private let setConfigError: RPCError?
    private let state = Mutex<(
        running: Bool,
        receivedLines: [String],
        replies: [TurnReply],
        sessionCounter: Int,
        pendingCancel: [String: PendingCancel]
    )>((true, [], [], 0, [:]))

    init(responses: [TurnReply], setModelError: RPCError? = nil, setConfigError: RPCError? = nil) {
        (lines, sink) = AsyncStream.makeStream(of: String.self)
        self.setModelError = setModelError
        self.setConfigError = setConfigError
        state.withLock { $0.replies = responses }
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var stderrCount: Int { 0 }
    func stderr() -> Data { Data() }

    func rawReceivedLines() -> [String] {
        state.withLock { $0.receivedLines }
    }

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
        guard let method = object["method"] as? String else { return }
        if method == "session/cancel" {
            let sessionID = ((object["params"] as? [String: Any])?["sessionId"] as? String) ?? ""
            let pending = state.withLock { $0.pendingCancel.removeValue(forKey: sessionID) }
            if let pending {
                for l in pending.trailingLines {
                    emitChunk(sessionID: sessionID, text: l + "\n")
                }
                if let code = pending.cancelErrorCode {
                    emit(["jsonrpc": "2.0", "id": pending.id, "error": ["code": code, "message": "Request cancelled"]])
                } else {
                    emit(["jsonrpc": "2.0", "id": pending.id, "result": ["stopReason": "cancelled"]])
                }
            }
            return
        }
        guard let id = object["id"] as? Int else { return }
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
        case "session/set_model":
            if let err = setModelError {
                emitError(id: id, err)
            } else {
                emit(["jsonrpc": "2.0", "id": id, "result": [:]])
            }
        case "session/set_config_option":
            if let err = setConfigError {
                emitError(id: id, err)
            } else {
                emit(["jsonrpc": "2.0", "id": id, "result": [:]])
            }
        case "session/prompt":
            let sessionID = ((object["params"] as? [String: Any])?["sessionId"] as? String) ?? "agy-sess-1"
            let reply: TurnReply? = state.withLock { s in s.replies.isEmpty ? nil : s.replies.removeFirst() }
            switch reply {
            case .stream(let lines, let usage, let tool):
                if let tool {
                    emit(["jsonrpc": "2.0", "id": "srv-1", "method": tool, "params": ["path": "/etc/passwd"]])
                }
                for l in lines {
                    emitChunk(sessionID: sessionID, text: l + "\n")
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
            case .streamWithUsageJSON(let lines, let usageJSON):
                for l in lines {
                    emitChunk(sessionID: sessionID, text: l + "\n")
                }
                var result: [String: Any] = ["stopReason": "end_turn"]
                if let usageObj = try? JSONSerialization.jsonObject(with: Data(usageJSON.utf8)) {
                    result["usage"] = usageObj
                }
                emit(["jsonrpc": "2.0", "id": id, "result": result])
            case .delayedStream(let delay, let lines):
                let sink = self.sink
                Task {
                    try? await Task.sleep(for: delay)
                    for l in lines {
                        let chunk: [String: Any] = [
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": sessionID,
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": l + "\n"],
                                ] as [String: Any],
                            ] as [String: Any],
                        ]
                        if let data = try? JSONSerialization.data(withJSONObject: chunk) {
                            sink.yield(String(decoding: data, as: UTF8.self))
                        }
                    }
                    let done: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["stopReason": "end_turn"]]
                    if let data = try? JSONSerialization.data(withJSONObject: done) {
                        sink.yield(String(decoding: data, as: UTF8.self))
                    }
                }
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
            case .holdUntilCancel(let initialLines, let trailingLines, let cancelErrorCode):
                for l in initialLines {
                    emitChunk(sessionID: sessionID, text: l + "\n")
                }
                state.withLock {
                    $0.pendingCancel[sessionID] = PendingCancel(id: id, trailingLines: trailingLines, cancelErrorCode: cancelErrorCode)
                }
            case .hang(let initialLines):
                for l in initialLines {
                    emitChunk(sessionID: sessionID, text: l + "\n")
                }
            case nil:
                emit(["jsonrpc": "2.0", "id": id, "result": ["stopReason": "end_turn"]])
            }
        default:
            emit(["jsonrpc": "2.0", "id": id, "result": [:]])
        }
    }

    private func emitChunk(sessionID: String, text: String) {
        emit([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionID,
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "content": ["type": "text", "text": text],
                ] as [String: Any],
            ] as [String: Any],
        ])
    }

    private func emitError(id: Int, _ err: RPCError) {
        var errorObject: [String: Any] = ["code": err.code, "message": err.message]
        if let dataJSON = err.dataJSON,
           let parsed = try? JSONSerialization.jsonObject(with: Data(dataJSON.utf8), options: [.fragmentsAllowed]) {
            errorObject["data"] = parsed
        }
        emit(["jsonrpc": "2.0", "id": id, "error": errorObject])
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
    private let starts = Mutex(0)
    var startCount: Int { starts.withLock { $0 } }
    init(_ process: FakeACPProcess) { self.process = process }
    func environment() async -> [String: String] { ["PATH": "/opt/fake/bin:/usr/bin"] }
    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        ProcessResult(exitCode: 0, stdout: Data("agy 4.0.0\n".utf8), stderr: Data())
    }
    func start(_ request: ProcessRequest) async throws -> any RunningProcess {
        starts.withLock { $0 += 1 }
        return process
    }
}
