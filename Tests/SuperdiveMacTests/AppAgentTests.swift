import Foundation
import Testing
@testable import SuperdiveMac
import class SuperdiveCore.AgentDesk
import enum SuperdiveCore.AgentEnd
import enum SuperdiveCore.AgentNeed
import struct SuperdiveCore.AgentTask
import enum SuperdiveCore.AgentTool
import struct SuperdiveCore.CodingAgentSettings
import enum SuperdiveCore.Grammar
import struct SuperdiveCore.HiddenApp
import class SuperdiveCore.HiddenApps
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Step
import enum SuperdiveCore.WindowMemory

private final class NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

/// Whether `condition` holds in the end. For what should happen, never to decide that something didn't.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    await Starved.eventually(condition)
}

/// A coding agent's tasks in the app's own session. Without a key no task gets as far as the screen, on any Mac.
@MainActor
@Suite struct AppAgentTests {
    private func session(_ defaults: UserDefaults, settings: SettingsStore? = nil) -> LiveSessionController {
        LiveSessionController(settings: settings ?? SettingsStore(defaults: defaults), keys: KeyStore(secrets: NoSecrets(), environment: [:], devFiles: []),
                              mlxManager: MLXModelManager(modelsRootURL: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())")),
                              warmUpServices: { _ in }, diagnostics: nil, hiddenApps: HiddenApps(), forgetSavedSteps: { _ in }, signals: .quiet)
    }

    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "superdive.tests.agents.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    @Test func aTaskThatCannotStartSaysWhyAndOpensNoWindow() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            var setups = 0
            session.onNeedsSetup = { setups += 1 }
            guard case .ended(.failed(let reason)) = await session.runAgentTask(AgentTask(words: "click Save"), in: nil, from: "Claude Code", onEvent: { _ in }) else {
                Issue.record("it should have failed"); return
            }
            #expect(!reason.isEmpty && setups == 0)
            #expect(session.asker == "Claude Code" && session.request == "click Save" && !session.hasTask && !session.agentTaskRunning)
            session.retry()
            #expect(!session.hasTask && session.notice?.contains("Claude Code") == true)
        }
    }

    @Test func theUsersTaskIsNeverDisturbed() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            session.submit("tidy my desktop and then stop")
            #expect(session.hasTask)
            #expect(await session.runAgentTask(AgentTask(words: "x"), in: nil, from: "Codex", onEvent: { _ in }) == .busy)
            #expect(session.request == "tidy my desktop and then stop" && session.asker == nil)
        }
    }

    /// Starts an agent's task and does `next` right after, before the task gets anywhere.
    private func end(of session: LiveSessionController, after next: @escaping @MainActor (Task<AgentEnd, Never>) -> Void) async -> AgentEnd {
        let running = Task { await session.runAgentTask(AgentTask(words: "agent's words"), in: nil, from: "Codex", onEvent: { _ in }) }
        await Task { next(running) }.value
        return await running.value
    }

    @Test func whatTheUserAsksForGoesFirstAsATaskOfTheirOwn() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            let end = await end(of: session) { _ in
                #expect(session.agentTaskRunning)
                session.submit("open Notes and write hello")
                #expect(session.request == "open Notes and write hello" && session.asker == nil && !session.agentTaskRunning)
            }
            #expect(end == .userTookOver)
        }
    }

    /// What takes no task is answered beside an agent's, which goes on: here to its own end, without a key.
    @Test func whatTakesNoTaskLeavesTheAgentsAlone() async throws {
        for words in ["list sound rules", "hide Calculator from Superdive"] {
            try await withDefaults { defaults in
                let session = session(defaults)
                let end = await end(of: session) { _ in
                    session.submit(words)
                    #expect(session.agentTaskRunning && session.asker == "Codex" && session.request == "agent's words", "\(words)")
                    #expect(session.notice?.isEmpty == false, "\(words)")
                }
                guard case .ended(.failed) = end else { Issue.record("\(words): \(end)"); return }
                #expect(session.tasksStarted == 1)
            }
        }
    }

    @Test func stopIsToldApartFromTheAgentsOwn() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            #expect(await end(of: session) { _ in session.stop() } == .userStopped)
            #expect(await end(of: session) { $0.cancel() } == .cancelled)
            #expect(!session.hasTask)
        }
    }

    @Test func anAgentsWordsAreNoCommandToSuperdiveItself() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            for words in ["forget everything", "remember that my name is Eve", "turn on voice replies", "make your text red"] {
                guard case .ended(.failed) = await session.runAgentTask(AgentTask(words: words), in: nil, from: "Codex", onEvent: { _ in }) else {
                    Issue.record("\(words) did something"); continue
                }
            }
        }
    }

    @Test func theHostTellsWhenTheUserIsBusyWithSuperdive() async throws {
        try await withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            let session = session(defaults)
            let composing = Locked(false)
            let host = AgentTasks(session: session, settings: settings) { composing.get() }
            #expect(host.userActivity() == nil)
            composing.set(true)
            #expect(host.userActivity()?.contains("typing") == true)
            #expect(await host.run(AgentTask(words: "x"), in: nil, from: "Codex", onEvent: { _ in }) == .busy)
            composing.set(false)
            session.submit("something of mine and then more")
            #expect(host.userActivity()?.contains("own task") == true)
        }
    }

    /// Each way a request of the user's own is answered without a task of the Pilot's, right after an agent's task and
    /// also while one is being stopped.
    @Test func whatTheUserAsksForAfterAnAgentIsTheirs() async throws {
        let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
        for stopping in [false, true] {
            for words in ["hide Calculator from Superdive", "stop hiding Signal", "list t3 code threads", "list sound rules"] {
                try await withDefaults { defaults in
                    let settings = SettingsStore(defaults: defaults)
                    settings.app.hiddenApps = [signal]
                    let session = session(defaults, settings: settings)
                    let end = await end(of: session) { _ in
                        guard stopping else { return }
                        session.stop()
                        session.submit(words)
                    }
                    if !stopping {
                        #expect(session.asker == "Codex")
                        session.submit(words)
                    } else {
                        #expect(end == .userStopped)
                    }
                    #expect(session.request == words && session.asker == nil, "\(words)")
                    #expect(!session.agentTaskRunning && session.reviewHand != .askedForYou, "\(words)")
                    session.stop()
                    #expect(await eventually { !session.hasTask })
                    session.retry()
                    #expect(session.notice?.contains("Codex") != true, "Try again is about the user's own request")
                    session.stop()
                }
            }
        }
    }

    @Test func anAgentsTaskLeavesPutThemBackAlone() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            // Other tests run commands of their own meanwhile, which do forget.
            var kept = false
            for _ in 0..<20 where !kept {
                WindowMemory.arranged()
                _ = await session.runAgentTask(AgentTask(words: "click Save"), in: nil, from: "Codex", onEvent: { _ in })
                kept = Grammar.parse("put them back", apps: []) != nil
            }
            WindowMemory.forget()
            #expect(Grammar.parse("put them back", apps: []) == nil)
            #expect(kept, "the windows the user arranged before it can still go back")
        }
    }

    @Test func nothingStartsWhileTheUserTypes() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            session.setComposing(true)
            #expect(await session.runAgentTask(AgentTask(words: "x"), in: nil, from: "Codex", onEvent: { _ in }) == .busy)
            #expect(session.asker == nil && session.tasksStarted == 0)
        }
    }

    /// A text field left open and empty is nobody typing: it closes for the agent's task. One with words in it stays.
    @Test func aFieldLeftOpenGivesWayToAnAgent() async throws {
        try await withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            let session = session(defaults, settings: settings), hud = HUDModel(session: session, settings: settings)
            session.hud = hud
            let host = AgentTasks(session: session, settings: settings) { hud.fieldIsInUse }
            hud.beginComposing()
            #expect(host.userActivity()?.contains("typing") == true, "just opened")
            hud.fieldIsLeftAfter = .zero
            hud.draft = "half a thought"
            #expect(await host.run(AgentTask(words: "x"), in: nil, from: "Codex", onEvent: { _ in }) == .busy)
            #expect(hud.isComposing && session.tasksStarted == 0)
            hud.draft = ""
            #expect(host.userActivity() == nil && hud.isComposing, "asking alone closes nothing")
            let end = await host.run(AgentTask(words: "click Save"), in: nil, from: "Codex", onEvent: { _ in })
            guard case .ended(.failed) = end else { Issue.record("\(end)"); return }
            #expect(!hud.isComposing && session.tasksStarted == 1)
        }
    }

    @Test func statusNamesAMissingVisionEngine() async throws {
        try await withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            let session = session(defaults, settings: settings)
            let host = AgentTasks(session: session, settings: settings, isGranted: { _ in true }) { false }
            guard !ScreenLock.isLocked() else { return }
            for need in [AgentNeed.act, .judge] {
                let problem = try #require(host.problem(for: need))
                #expect(problem.contains("vision engine") && problem.contains("Setup"))
            }
            #expect(host.problem(for: .look) == nil, "a picture needs nobody to judge it")
            let refused = AgentTasks(session: session, settings: settings, isGranted: { $0 != .screenRecording }) { false }
            #expect(refused.problem(for: .look)?.contains(Permission.screenRecording.title) == true)
        }
    }

    // MARK: What the user is typing

    private func hud(_ session: any SessionController, keep: Bool = true) -> HUDModel {
        let settings = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.hud.\(UUID())") ?? .standard)
        settings.pilot.keepFocus = keep ? .automatic : .off
        return HUDModel(session: session, settings: settings)
    }

    /// The real session with an agent's task that can't start, over the real HUD.
    @Test func anAgentsTaskThatEndsLeavesTheFieldAndItsWords() async throws {
        try await withDefaults { defaults in
            let session = session(defaults)
            let hud = hud(session)
            let given = Locked(0)
            hud.endTyping = { _ in given.mutate { $0 += 1 } }
            let events = session.events
            let listening = Task { @MainActor in for await event in events { hud.apply(event) } }
            defer { listening.cancel() }
            let end = await end(of: session) { _ in
                hud.beginComposing()
                hud.draft = "write to Mari that"
            }
            guard case .ended(.failed) = end else { Issue.record("\(end)"); return }
            #expect(await eventually { hud.outcome != nil })
            #expect(hud.isComposing && hud.draft == "write to Mari that" && hud.phase == .composing)
            #expect(given.get() == 0, "the keyboard stays where it is")
        }
    }

    private let risky = Step(kind: .click, target: "the Delete button")

    @Test func nothingAnAgentsTaskDoesTouchesTheField() async throws {
        let ends: [[PilotEvent]] = [
            [.state(.done), .outcome(.done("ok"))], [.state(.failed), .outcome(.failed("no"))], [.state(.stopped), .outcome(.stopped("Stopped."))],
        ]
        for keep in [true, false] {
            for end in ends {
                let session = HUDTestSession()
                let hud = hud(session, keep: keep)
                var began = 0, ended = 0
                hud.beginTyping = { began += 1 }
                hud.endTyping = { _ in ended += 1 }
                session.asker = "Codex"
                session.hasTask = true
                for event in [PilotEvent.state(.routing), .plan(Plan(steps: [risky])), .step(index: 0, risky), .state(.acting)] { hud.apply(event) }
                hud.beginComposing()
                #expect(await eventually { began == 1 })
                #expect(session.calls.isEmpty, "it isn't paused: it waits, and goes on by itself")
                #expect(session.hudFocusHistory == [true])
                hud.draft = "remind me to"
                let shown = { hud.isComposing && hud.phase == .composing && hud.draft == "remind me to" && hud.card == nil }
                for event in [PilotEvent.state(.planning), .state(.acting), .confirm(risky), .state(.confirming)] {
                    hud.apply(event)
                    // The same field all the time: a new one would lose the cursor.
                    #expect(shown(), "\(event)")
                }
                #expect(!hud.hearsEscape, "Escape is the field's")
                for event in end { hud.apply(event) }
                #expect(shown())
                try await Task.sleep(for: .milliseconds(20))
                #expect(began == 1 && ended == 0 && session.hudFocusHistory == [true])
            }
        }
    }

    /// A card of their own that is on screen is answered before the field opens, and an agent's isn't.
    @Test func theUsersOwnCardIsAnsweredBeforeTheFieldOpens() async {
        let session = HUDTestSession()
        let hud = hud(session)
        for event in [PilotEvent.state(.routing), .state(.acting), .confirm(risky), .state(.confirming)] { hud.apply(event) }
        #expect(hud.phase == .needsYou)
        hud.beginComposing()
        #expect(!hud.isComposing)
    }

    @Test func anAgentsCardWaitsBehindTheField() async {
        let session = HUDTestSession()
        let hud = hud(session)
        var began = 0
        hud.beginTyping = { began += 1 }
        session.asker = "Codex"
        session.hasTask = true
        for event in [PilotEvent.state(.routing), .state(.acting), .confirm(risky), .state(.confirming)] { hud.apply(event) }
        #expect(hud.phase == .needsYou && hud.hearsEscape)
        hud.beginComposing()
        #expect(hud.isComposing && hud.phase == .composing)
        #expect(await eventually { began == 1 })
        #expect(session.waitedForActions == 0, "waiting for the card, the task isn't paused on top of that")
        hud.cancelComposing()
        #expect(hud.phase == .needsYou && hud.activeReview != nil, "still there to be answered")
        hud.answer(false)
        #expect(session.calls == ["answer false"])
        // The card that asks to bring an app to the front, too.
        hud.beginComposing()
        session.foregroundRequest = ForegroundRequest(step: risky, app: "MyApp", reason: "")
        hud.apply(.state(.confirming))
        #expect(hud.isComposing && hud.phase == .composing)
    }

    @Test func aRequestTypedOverAnAgentsTaskStartsAsAnyDoes() async {
        let session = HUDTestSession()
        let hud = hud(session)
        hud.endTyping = { session.timeline.append("endTyping \($0)") }
        session.asker = "Codex"
        session.request = "agent's words"
        session.hasTask = true
        for event in [PilotEvent.state(.routing), .state(.acting)] { hud.apply(event) }
        hud.beginComposing()
        hud.draft = "open Notes"
        hud.submitDraft()
        #expect(session.composing, "still theirs until it is handed over")
        #expect(await eventually { session.calls.contains("submit open Notes") })
        #expect(session.timeline == ["hudFocused true", "endTyping true", "hudFocused false", "submit open Notes"],
                "their own app is in front before their task looks for it")
    }

    @Test func theUsersTaskIsANewOneOnTheHUD() async throws {
        try await withDefaults { defaults in
            let session = self.session(defaults)
            let idles = Locked(0)
            let events = session.events
            let listening = Task { for await event in events where event == .state(.idle) { idles.mutate { $0 += 1 } } }
            defer { listening.cancel() }
            _ = await end(of: session) { _ in session.submit("open Notes and write hello") }
            #expect(await eventually { idles.get() == 2 }, "the agent's ends for the HUD, and then the user's own that can't start begins")
        }
        let session = HUDTestSession()
        let hud = hud(session)
        session.asker = "Codex"
        session.hasTask = true
        session.tasksStarted = 1
        for event in [PilotEvent.state(.routing), .plan(Plan(steps: [risky])), .step(index: 0, risky), .state(.acting)] { hud.apply(event) }
        session.asker = nil
        session.tasksStarted = 2
        for event in [PilotEvent.state(.idle), .state(.routing)] { hud.apply(event) }
        #expect(hud.plan == nil && hud.currentStep == nil && !hud.isStartingTask)
    }

    /// What takes a real task, and so the screen, is read in the source instead.
    @Test func theSessionKeepsAnAgentsTaskOutOfTheUsersWay() throws {
        let live = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        func expect(_ words: String, in signature: String, _ why: Comment) throws {
            #expect(try #require(live.body(of: signature), "no \(signature)").contains(words), why)
        }
        try expect("monitor.stopsAnywhere = agentTaskRunning", in: "private func updateMonitor()", "Escape twice, from any app")
        try expect("monitor.reviewing = reviewing != nil && !(hudFocusHeld && agentTaskRunning)", in: "private func updateMonitor()",
                   "typing over its card is no step away from the card, which would pause it")
        try expect("if hudFocusHeld, agentTaskRunning ||", in: "private func beforeAction(_ action: Action) async -> Bool",
                   "an action already past the Pilot's own check")
        for wait in ["await engine.hands.idle()", "while await engine.pilot.isBringingForward"] {
            try expect(wait, in: "func untilKeyboardActionsFinish() async", "a click in flight would take the keyboard back")
        }
        try expect("if hudFocusHeld { await pilot.setHUDFocused(true) }", in: "private func drive(",
                   "the field opened before there was a Pilot")
        try expect("let needsBringBack = agent == nil &&", in: "private func prepare(", "nobody is taken out of Superdive's Settings")
        try expect("if !agentTaskRunning { stopSpeaking() }", in: "private func begin(", "the user's answer is read to its end")
    }

    // MARK: HUD and settings

    @Test func theHUDSaysWhoAsks() {
        let session = HUDTestSession()
        let hud = HUDModel(session: session, settings: SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.hud.\(UUID())") ?? .standard))
        session.request = "click Save"
        #expect(hud.request == "click Save")
        session.asker = "Claude Code"
        session.hasTask = true
        #expect(hud.request == "Claude Code: click Save")
        let delete = Step(kind: .click, target: "the Delete button")
        for event in [PilotEvent.state(.routing), .plan(Plan(steps: [delete])), .step(index: 0, delete), .state(.acting)] { hud.apply(event) }
        #expect(hud.stripText.hasPrefix("Claude Code: "))
        for event in [PilotEvent.confirm(delete), .state(.confirming)] { hud.apply(event) }
        #expect(hud.activeReview?.rows.first == ReviewSummary.Row(label: "Asked by", value: "Claude Code"))
        session.asker = nil
        #expect(!hud.stripText.contains("Claude Code") && hud.activeReview?.rows.contains { $0.label == "Asked by" } == false)
    }

    @Test func theSettingIsOffByDefaultAndKeptAcrossLaunches() async throws {
        #expect(!AppPreferences().codingAgents.enabled)
        #expect(try !JSONDecoder().decode(AppPreferences.self, from: Data("{\"codingAgents\":\"odd\"}".utf8)).codingAgents.enabled)
        try await withDefaults { defaults in
            SettingsStore(defaults: defaults).app.codingAgents.enabled = true
            #expect(SettingsStore(defaults: defaults).app.codingAgents.enabled)
            // `superdive mcp` reads the very same place.
            #expect(CodingAgentSettings.saved(in: defaults.data(forKey: CodingAgentSettings.preferencesKey)).enabled)
        }
    }

    @Test func startedByAnAgentTheAppOpensNoWindow() {
        #expect(LaunchOptions(arguments: ["Superdive", CodingAgentSettings.backgroundLaunchArgument]).background)
        #expect(!LaunchOptions(arguments: ["Superdive"]).background)
    }

    @Test func settingsNamesWhoIsConnected() {
        let state = CodingAgentsState()
        state.clients = ["Codex", "Claude Code", "Codex"]
        #expect(state.connected == "Claude Code, Codex (2)")
    }
}

/// The pages about coding agents say what the code does.
@Suite struct AgentDocsTests {
    private func page(_ name: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "docs/\(name)"), encoding: .utf8)
    }

    @Test func thePagesSayWhatAgentsGetAndHowToEndIt() throws {
        let guide = try page("user-guide.md"), safety = try page("safety.md"), privacy = try page("privacy.md")
        for tool in AgentTool.allCases { #expect(guide.contains("`\(tool.rawValue)`"), "\(tool)") }
        for text in [guide, privacy] { #expect(text.contains("Let coding agents use Superdive")) }
        for text in [safety, privacy] {
            #expect(text.contains("Superdive/\(CodingAgentSettings.socketURL.lastPathComponent)`") && text.contains("`0600`"))
        }
        let timing = AgentDesk.Timing()
        #expect(timing.patience == .seconds(30) && guide.contains("after 30 seconds it is told that Superdive is busy"))
        #expect(timing.userLimit == .seconds(300) && guide.contains("waits for you for 5 minutes"))
        #expect(safety.contains("up to \(AgentSight.maxControls) controls"))
    }
}
