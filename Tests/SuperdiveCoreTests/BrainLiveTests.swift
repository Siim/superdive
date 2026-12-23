import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

/// Real harnesses, real network. Runs only with SUPERDIVE_LIVE=1. Set SUPERDIVE_CAPTURE_DIR to also save raw CLI
/// output (used once to make the fixtures in BrainFixtures.swift, after scrubbing ids).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"), .serialized)
struct BrainLiveTests {
    static let task = "open Calculator and compute 12 times 7"
    static let runner: any ProcessRunner = {
        let base = FoundationProcessRunner()
        guard let directory = ProcessInfo.processInfo.environment["SUPERDIVE_CAPTURE_DIR"] else { return base }
        return CapturingRunner(base: base, directory: URL(fileURLWithPath: directory))
    }()

    static func timed(_ brain: any HarnessBrain) async throws -> (Plan, Duration) {
        let started = ContinuousClock.now
        let plan = try await brain.plan(BrainRequest(task: task))
        return (plan, ContinuousClock.now - started)
    }

    static func show(_ label: String, _ plan: Plan, _ latency: Duration) {
        let ms = Int(latency.components.seconds * 1000 + latency.components.attoseconds / 1_000_000_000_000_000)
        print("[live] \(label): \(ms) ms, reply=\(plan.reply ?? "nil")")
        for (index, step) in plan.steps.enumerated() {
            print("[live]   \(index + 1). \(step.kind.rawValue) — \(step.summary)"
                  + (step.doneWhen.map { " (done when: \($0))" } ?? "") + (step.risky ? " [risky]" : ""))
        }
    }

    static func ready(_ brain: any HarnessBrain) async -> Bool {
        let status = await brain.status()
        print("[live] \(brain.kind.label) status: \(status)")
        return status.isReady
    }

    @Test func claudeCodeColdAndWarm() async throws {
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        let (cold, coldTime) = try await Self.timed(brain)
        Self.show("Claude Code cold (warm spare used: \(await brain.lastPlanUsedWarmSpare))", cold, coldTime)
        for round in 1...2 {
            try await Task.sleep(for: .seconds(3)) // let the replacement spare boot
            let (warm, warmTime) = try await Self.timed(brain)
            Self.show("Claude Code warm #\(round) (warm spare used: \(await brain.lastPlanUsedWarmSpare))", warm, warmTime)
            #expect(await brain.lastPlanUsedWarmSpare)
        }
        await brain.shutdown()
        let coldOnly = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: Self.runner, keepsWarmSpare: false)
        let (again, againTime) = try await Self.timed(coldOnly)
        Self.show("Claude Code cold, no spare", again, againTime)
        #expect(cold.steps.contains { $0.kind == .openApp })
    }

    static func ms(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// One turn, timed to its first `.step` and to `.end`.
    static func timedTurn(_ session: ClaudeSession, _ request: BrainRequest, label: String) async throws -> [PlanEvent] {
        let started = ContinuousClock.now
        var firstStep: Duration?
        var events: [PlanEvent] = []
        for try await event in session.turn(request) {
            events.append(event)
            if case .step = event, firstStep == nil { firstStep = ContinuousClock.now - started }
            if case .end(let reply, let more) = event {
                print("[live] \(label): first step \(firstStep.map { "\(ms($0)) ms" } ?? "none"), end \(ms(ContinuousClock.now - started)) ms, "
                      + "reply=\(reply ?? "nil"), more=\(more)")
            }
        }
        for case .step(let step) in events {
            print("[live]   \(step.kind.rawValue) — \(step.summary)" + (step.doneWhen.map { " (done when: \($0))" } ?? "")
                  + (step.risky ? " [risky]" : "") + (step.unless.isEmpty ? "" : " [unless: \(step.unless.map(\.when))]"))
        }
        return events
    }

    /// Streams turn 1 on the warm spare, then a re-plan on the same process.
    @Test func claudeCodeSession() async throws {
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        await brain.prewarm()
        try await Task.sleep(for: .seconds(3)) // let the spare boot
        let session = try await brain.openSession()
        #expect(session.usedWarmSpare)
        let first = try await Self.timedTurn(session, BrainRequest(task: Self.task), label: "Claude session turn 1")
        #expect(first.contains { if case .step(let step) = $0 { step.kind == .openApp } else { false } })
        #expect(first.last.map { if case .end = $0 { true } else { false } } == true)
        let second = try await Self.timedTurn(session, BrainRequest(
            task: Self.task,
            history: [HistoryEntry("Opened Calculator", elapsed: .milliseconds(500)),
                      HistoryEntry("Typed 12*7= but the display still shows 0", elapsed: .seconds(2))],
            replanReason: "the Calculator display still shows 0 after typing"), label: "Claude session turn 2 (re-plan)")
        #expect(second.last.map { if case .end = $0 { true } else { false } } == true)
        #expect(await session.turnsSent == 2)
        await session.close()
        await brain.shutdown()
    }

    /// Reads turn 1 through a TurnFeed and cancels it after the first step, as the Pilot does when it re-plans
    /// mid-stream, then runs turn 2 on the same process: the interrupt keeps the session usable. `atOnce` starts
    /// turn 2 right after the cancel, as the Pilot does, so the interrupt and turn 2's message go out while turn 1
    /// still streams and turn 1's tail arrives after turn 2's message. Otherwise turn 2 waits until turn 1's
    /// interrupted result was read, which times the interrupt.
    @Test(arguments: [false, true])
    func claudeCodeSessionSurvivesADroppedTurn(atOnce: Bool) async throws {
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: Self.runner, keepsWarmSpare: false)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        let session = try await brain.openSession()
        let started = ContinuousClock.now
        let feed = TurnFeed.streaming(session.turn(BrainRequest(
            task: "open TextEdit, start a new document, type a shopping list of eight items one per line, "
                + "make the first line bold, and save it to the Desktop as list.rtf")), live: false, maxSteps: 25, emit: { _ in })
        guard case .step(let step) = try await feed.item(at: 0) else {
            Issue.record("turn 1 had no first step")
            await session.close()
            return
        }
        let firstStep = ContinuousClock.now - started
        feed.cancel()
        let cancelled = ContinuousClock.now
        print("[live] dropped turn (\(atOnce ? "re-plan at once" : "re-plan once absorbed")): first step "
              + "\(Self.ms(firstStep)) ms (\(step.kind.rawValue) — \(step.summary))")
        if !atOnce {
            #expect(await brainEventually { await session.interruptsSent == 1 })
            var absorbed: Duration?
            for _ in 0..<500 where absorbed == nil {
                if await session.unansweredTurns == 0 { absorbed = ContinuousClock.now - cancelled } else {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            print("[live]   interrupted result absorbed \(absorbed.map { "\(Self.ms($0)) ms" } ?? "not within 5 s") after cancel")
            // A working interrupt stops the answer at once (about 20 ms); an ignored one leaves the rest of it to come.
            #expect(absorbed.map { $0 < .seconds(1) } == true)
            #expect(session.isProcessRunning)
            #expect(await session.isOpen)
        }

        let second = ContinuousClock.now
        let events = try await Self.timedTurn(session, BrainRequest(
            task: "open Calculator and compute 12 times 7", replanReason: "The user changed the task."),
            label: "Claude session turn 2 after the drop")
        let elapsed = ContinuousClock.now - second
        #expect(events.last.map { if case .end = $0 { true } else { false } } == true)
        #expect(elapsed < .seconds(10))
        // Turn 1 was stopped mid-answer and absorbed its own result; none of its steps reached turn 2.
        #expect(await session.interruptedResults == ["error_during_execution"])
        let steps = events.compactMap { if case .step(let step) = $0 { step } else { nil } }
        #expect(steps.contains { $0.app == "Calculator" })
        #expect(!steps.contains { $0.app == "TextEdit" })
        #expect(session.isProcessRunning)
        #expect(await session.isOpen)
        #expect(await session.turnsSent == 2)
        #expect(await session.interruptsSent == 1)
        await session.close()
        #expect(!session.isProcessRunning)
    }

    /// One turn on a Codex session, timed to its first `.step` and to `.end`, with the token usage Codex reported.
    static func timedTurn(_ session: CodexSession, _ request: BrainRequest, label: String) async throws
        -> (events: [PlanEvent], firstStep: Duration?, end: Duration?, usage: CodexUsage?) {
        let reportsBefore = await session.usageReports.count
        let started = ContinuousClock.now
        var firstStep: Duration?
        var end: Duration?
        var events: [PlanEvent] = []
        for try await event in session.turn(request) {
            events.append(event)
            if case .step = event, firstStep == nil { firstStep = ContinuousClock.now - started }
            if case .end(let reply, let more) = event {
                end = ContinuousClock.now - started
                print("[live] \(label): first step \(firstStep.map { "\(ms($0)) ms" } ?? "none"), end \(end.map(ms) ?? 0) ms, "
                      + "reply=\(reply ?? "nil"), more=\(more)")
            }
        }
        // `.end` comes with the end line, before Codex reports the turn's usage and completes it: wait for both (usage
        // comes first, once per model request), not for a fixed time.
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await !session.isTurnRunning, await session.usageReports.count > reportsBefore { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        // No report for this turn leaves nil, not the previous turn's numbers.
        let usage: CodexUsage? = await session.usageReports.count > reportsBefore ? session.lastUsage : nil
        if let usage {
            print("[live]   input \(usage.inputTokens) tokens (\(usage.cachedInputTokens) cached), output \(usage.outputTokens)")
        }
        for case .step(let step) in events {
            print("[live]   \(step.kind.rawValue) — \(step.summary)" + (step.doneWhen.map { " (done when: \($0))" } ?? ""))
        }
        return (events, firstStep, end, usage)
    }

    /// Turn 1 with a screenshot on the prewarmed spare thread, then a re-plan on the same thread.
    @Test func codexSession() async throws {
        let brain = CodexBrain(model: "gpt-6-sol", effort: "low", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        #expect(try await brain.usesAppServer())
        let warming = ContinuousClock.now
        await brain.prewarm()
        print("[live] Codex app-server and spare thread started in \(Self.ms(ContinuousClock.now - warming)) ms")
        try await Task.sleep(for: .seconds(3)) // Codex sets the spare thread up in the background, as before a task
        let opening = ContinuousClock.now
        let session = try await brain.openSession()
        print("[live] Codex session opened in \(Self.ms(ContinuousClock.now - opening)) ms "
              + "(warm spare: \(await brain.lastPlanUsedWarmSpare))")
        #expect(await brain.lastPlanUsedWarmSpare)
        let screen = Observation(frame: BrainClaudeSessionTests.pngFrame(width: 1600, height: 1000),
                                 app: AppInfo(name: "Finder", bundleID: "com.apple.finder"))
        let (first, firstStep, _, usage) = try await Self.timedTurn(session, BrainRequest(task: Self.task, observation: screen),
                                                                    label: "Codex session turn 1")
        #expect(first.contains { if case .step(let step) = $0 { step.kind == .openApp } else { false } })
        #expect(first.last.map { if case .end = $0 { true } else { false } } == true)
        // Unused built-ins stay off: about 4.5k input tokens with a 768 px screenshot (21.5k with a user's config).
        #expect((usage?.inputTokens ?? .max) < 12_000)
        // The ticket's latency targets (first step in ~2 s on turn 1, ~1.5 s on a re-plan) are measured and printed
        // here, not asserted: network and model time vary too much for a bound that tight. Measured (0.164.0,
        // gpt-6-sol): turn 1 1.2–1.4 s on a set-up spare thread (2.3–2.7 s on a new one, whose first turn waits ~1.3 s
        // for Codex's background setup), re-plans 1.2–2.1 s with outliers to 3.3 s, all of it the model's time to first
        // token (0.65–2.5 s with the request already sent). The bounds below catch a fall back to
        // `codex exec`'s 5–11 s. A tool call (~2 s more) is caught exactly by the usage reports below, a re-plan that
        // waits out the settle grace by the scripted `aTurnThatAnsweredIsNotInterruptedAndTheNextWaitsForItsCompletion`
        // and the dropped-turn test.
        #expect((firstStep ?? .seconds(60)) < .seconds(4))
        let (second, secondStep, _, _) = try await Self.timedTurn(session, BrainRequest(
            task: Self.task, observation: screen,
            history: [HistoryEntry("Opened Calculator (no window came to the front)", elapsed: .seconds(2))],
            replanReason: "the Calculator window did not come to the front"), label: "Codex session turn 2 (re-plan)")
        #expect(second.last.map { if case .end = $0 { true } else { false } } == true)
        #expect((secondStep ?? .seconds(60)) < .seconds(3))
        #expect(await session.turnsSent == 2)
        let reports = await session.usageReports
        #expect(reports.count == 2 && Set(reports).count == 2, "a turn made more than one model request: \(reports)")
        await session.close()
        await brain.shutdown()
    }

    /// Reads turn 1 through a TurnFeed and cancels it after the first step, as the Pilot does when it re-plans
    /// mid-stream, then runs turn 2 on the same thread. `atOnce` starts turn 2 right after the cancel.
    @Test(arguments: [false, true])
    func codexSessionSurvivesADroppedTurn(atOnce: Bool) async throws {
        let brain = CodexBrain(model: "gpt-6-sol", effort: "low", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        let session = try await brain.openSession()
        let started = ContinuousClock.now
        let feed = TurnFeed.streaming(session.turn(BrainRequest(
            task: "open TextEdit, start a new document, type a shopping list of eight items one per line, "
                + "make the first line bold, and save it to the Desktop as list.rtf")), live: false, maxSteps: 25, emit: { _ in })
        guard case .step(let step) = try await feed.item(at: 0) else {
            Issue.record("turn 1 had no first step")
            await session.close()
            return
        }
        print("[live] Codex dropped turn (\(atOnce ? "re-plan at once" : "re-plan once absorbed")): first step "
              + "\(Self.ms(ContinuousClock.now - started)) ms (\(step.kind.rawValue) — \(step.summary))")
        feed.cancel()
        let cancelled = ContinuousClock.now
        if !atOnce {
            #expect(await brainEventually { await session.interruptsSent == 1 })
            var absorbed: Duration?
            for _ in 0..<500 where absorbed == nil {
                if await !session.isTurnRunning { absorbed = ContinuousClock.now - cancelled } else {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            print("[live]   interrupted turn completed \(absorbed.map { "\(Self.ms($0)) ms" } ?? "not within 5 s") after cancel")
            #expect(absorbed.map { $0 < .seconds(1) } == true)
        }
        let (events, firstStep, _, _) = try await Self.timedTurn(session, BrainRequest(
            task: "open Calculator and compute 12 times 7", replanReason: "The user changed the task."),
            label: "Codex session turn 2 after the drop")
        #expect(events.last.map { if case .end = $0 { true } else { false } } == true)
        // Measured 1.3–1.5 s; a wait for the settle grace (2 s) or a tool call (~2 s) would pass 2.5 s.
        #expect((firstStep ?? .seconds(60)) < .seconds(2.5))
        let steps = events.compactMap { if case .step(let step) = $0 { step } else { nil } }
        #expect(steps.contains { $0.app == "Calculator" })
        #expect(!steps.contains { $0.app == "TextEdit" })
        #expect(await session.interruptedStatuses == ["interrupted"])
        #expect(await session.isOpen)
        #expect(await session.turnsSent == 2)
        #expect(await session.interruptsSent == 1)
        await session.close()
        await brain.shutdown()
    }

    /// A task that tempts a code-mode model to call `exec` (it can't see the clock) makes one model request, no tool
    /// call. Then, on the same thread, today's date comes from the environment context.
    @Test func codexSessionCallsNoToolAndKnowsTheDate() async throws {
        let brain = CodexBrain(model: "gpt-6-sol", effort: "low", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        let session = try await brain.openSession()
        let tempting = try await Self.timedTurn(session, BrainRequest(
            task: "open TextEdit and type the current date and time, exactly as it is right now"),
            label: "Codex session, a task that tempts a tool call").events
        #expect(tempting.last.map { if case .end = $0 { true } else { false } } == true)
        let first = await session.usageReports
        #expect(first.count == 1, "the turn made \(first.count) model requests")
        let dated = try await Self.timedTurn(session, BrainRequest(task: "open TextEdit and type today's date"),
                                             label: "Codex session, today's date").events
        let reports = await session.usageReports
        #expect(reports.count == 2 && Set(reports).count == 2, "a turn made more than one model request: \(reports)")
        let year = String(Calendar.current.component(.year, from: .now))
        let typed = dated.compactMap { event -> String? in if case .step(let step) = event { step.text } else { nil } }
        #expect(typed.contains { $0.contains(year) }, "today's date isn't typed: \(typed)")
        await session.close()
        await brain.shutdown()
    }

    /// The main display, captured with `screencapture -x -t jpg` into a private folder that is removed as soon as the
    /// file is read, and downscaled in memory to the JPEG a session sends (768 px on its long side).
    static func realScreen() throws -> Observation {
        let directory = FileManager.default.temporaryDirectory.appending(path: "superdive-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "screen.jpg")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-t", "jpg", file.path]
        capture.standardOutput = FileHandle.nullDevice
        capture.standardError = FileHandle.nullDevice
        try capture.run()
        capture.waitUntilExit()
        let captured = try? Data(contentsOf: file)
        try? FileManager.default.removeItem(at: directory)
        guard capture.terminationStatus == 0, let captured, let size = BrainClaudeSessionTests.pixelSize(captured) else {
            throw SuperdiveError.invalidOutput("screencapture didn't capture the screen")
        }
        let display = CGDisplayBounds(CGMainDisplayID())
        let full = Frame(sequence: 1, capturedAt: .now, image: captured, format: .jpeg, pixelSize: size, displayFrame: display)
        let fitted = BrainImage.fitted(full, maxSide: BrainImage.replanMaxSide)
        guard let fittedSize = BrainClaudeSessionTests.pixelSize(fitted.data) else {
            throw SuperdiveError.invalidOutput("the screenshot couldn't be downscaled")
        }
        print("[live] screenshot \(Int(size.width))×\(Int(size.height)) px, sent as \(Int(fittedSize.width))×"
              + "\(Int(fittedSize.height)) px \(fitted.format.rawValue), \(fitted.data.count / 1024) KiB")
        return Observation(frame: Frame(sequence: 1, capturedAt: .now, image: fitted.data, format: fitted.format,
                                        pixelSize: fittedSize, displayFrame: display))
    }

    /// The ticket's measurement on the real screen (a 768 px JPEG): turn 1, a re-plan on the same thread, then a turn
    /// whose consumer drops it after its first step, as the Pilot does when it re-plans mid-stream, with the next turn
    /// started at once on the same thread. Prints time to the first `.step` and to `.end` and input tokens per turn.
    /// Targets: turn 1 first step ~2 s, re-plan ~1.5 s, baseline input ~10k tokens.
    @Test func codexSessionOnTheRealScreen() async throws {
        let brain = CodexBrain(model: "gpt-6-sol", effort: "low", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        #expect(try await brain.usesAppServer())
        let screen = try Self.realScreen()
        let warming = ContinuousClock.now
        await brain.prewarm()
        print("[live] Codex app-server and spare thread started in \(Self.ms(ContinuousClock.now - warming)) ms")
        // As in the app, where `prewarm()` runs well before the first task: Codex finishes setting the spare thread up
        // in the background (websocket, warm-up request) about 1.3 s after `thread/start` answered.
        try await Task.sleep(for: .seconds(3))
        let opening = ContinuousClock.now
        let session = try await brain.openSession()
        print("[live] Codex session opened in \(Self.ms(ContinuousClock.now - opening)) ms "
              + "(warm spare: \(await brain.lastPlanUsedWarmSpare))")
        #expect(await brain.lastPlanUsedWarmSpare)
        func ends(_ events: [PlanEvent]) -> Bool { events.last.map { if case .end = $0 { true } else { false } } == true }
        func steps(_ events: [PlanEvent]) -> [Step] { events.compactMap { if case .step(let step) = $0 { step } else { nil } } }

        let turn1 = try await Self.timedTurn(session, BrainRequest(task: Self.task, observation: screen),
                                             label: "Codex real screen turn 1")
        #expect(ends(turn1.events))
        #expect(steps(turn1.events).contains { $0.kind == .openApp })

        // The full history every turn; the session sends only the lines Codex hasn't had.
        let history = [HistoryEntry("Opened Calculator", elapsed: .milliseconds(500)),
                       HistoryEntry("Typed 12*7= but the display still shows 0", elapsed: .seconds(2))]
        let turn2 = try await Self.timedTurn(session, BrainRequest(
            task: Self.task, observation: screen, history: history,
            replanReason: "Typing didn't register. Click the keys instead."), label: "Codex real screen turn 2 (re-plan)")
        #expect(ends(turn2.events))
        #expect(steps(turn2.events).contains { $0.kind == .click })

        // Turn 3 is dropped after its first step; turn 4 starts at once on the same thread.
        let dropStarted = ContinuousClock.now
        let feed = TurnFeed.streaming(session.turn(BrainRequest(
            task: "open TextEdit, start a new document, type a shopping list of eight items one per line, "
                + "make the first line bold, and save it to the Desktop as list.rtf",
            observation: screen, history: history, replanReason: "The user changed the task.")),
            live: false, maxSteps: 25, emit: { _ in })
        guard case .step(let dropped) = try await feed.item(at: 0) else {
            Issue.record("turn 3 had no first step")
            await session.close()
            await brain.shutdown()
            return
        }
        let droppedFirstStep = ContinuousClock.now - dropStarted
        feed.cancel()
        print("[live] Codex real screen turn 3 (dropped after its first step): first step \(Self.ms(droppedFirstStep)) ms "
              + "(\(dropped.kind.rawValue) — \(dropped.summary))")
        let turn4 = try await Self.timedTurn(session, BrainRequest(
            task: Self.task, observation: screen, history: history, replanReason: "The user changed the task back."),
            label: "Codex real screen turn 4 (started at once after the drop)")
        #expect(ends(turn4.events))
        #expect(!steps(turn4.events).isEmpty)
        #expect(!steps(turn4.events).contains { $0.app == "TextEdit" || ($0.text ?? "").localizedCaseInsensitiveContains("list.rtf") })
        #expect(await session.interruptsSent == 1)
        #expect(await session.interruptedStatuses == ["interrupted"])
        #expect(await session.isOpen)
        #expect(await session.turnsSent == 4)
        // One model request per answered turn (no tool call); the dropped turn's report is skipped.
        let reports = await session.usageReports
        #expect(reports.count == 3 && Set(reports).count == 3, "usage reports per turn: \(reports)")

        func row(_ label: String, _ turn: (events: [PlanEvent], firstStep: Duration?, end: Duration?, usage: CodexUsage?))
            -> String {
            "\(label): first step \(turn.firstStep.map { "\(Self.ms($0)) ms" } ?? "none"), end "
                + "\(turn.end.map { "\(Self.ms($0)) ms" } ?? "none"), input \(turn.usage.map { "\($0.inputTokens)" } ?? "?") "
                + "(\(turn.usage.map { "\($0.cachedInputTokens)" } ?? "?") cached), output \(turn.usage.map { "\($0.outputTokens)" } ?? "?")"
        }
        print("[live] SUMMARY " + row("turn 1", turn1))
        print("[live] SUMMARY " + row("turn 2 re-plan", turn2))
        print("[live] SUMMARY turn 3 dropped: first step \(Self.ms(droppedFirstStep)) ms, interrupts \(await session.interruptsSent), "
              + "statuses \(await session.interruptedStatuses)")
        print("[live] SUMMARY " + row("turn 4 after the drop", turn4))
        // Bounds that catch a fall back to `codex exec` (5–11 s) or a tool call, not the targets themselves.
        #expect((turn1.firstStep ?? .seconds(60)) < .seconds(4))
        #expect((turn2.firstStep ?? .seconds(60)) < .seconds(3))
        #expect((turn1.usage?.inputTokens ?? .max) < 12_000)
        await session.close()
        await brain.shutdown()
    }

    /// Tries every suggested model: an account may not offer all of them.
    @Test func codex() async throws {
        guard await Self.ready(CodexBrain(runner: Self.runner)) else { try skipLive("Codex isn't ready") }
        var planned = 0
        for model in BrainFactory.suggestedModels(for: .codex) {
            let brain = CodexBrain(model: model, effort: "low", runner: Self.runner)
            do {
                let (plan, latency) = try await Self.timed(brain)
                Self.show("Codex \(model)", plan, latency)
                #expect(plan.steps.contains { $0.kind == .openApp })
                planned += 1
            } catch {
                print("[live] Codex \(model): \(error)")
            }
        }
        #expect(planned > 0)
    }

    @Test func antigravity() async throws {
        let brain = AntigravityBrain(model: "flash", runner: Self.runner)
        guard await Self.ready(brain) else { try skipLive("\(brain.kind.label) isn't ready") }
        let (plan, latency) = try await Self.timed(brain)
        Self.show("Antigravity flash", plan, latency)
        #expect(plan.steps.contains { $0.kind == .openApp })
    }
}

/// Tees raw CLI output into files. Test-only.
final class CapturingRunner: ProcessRunner {
    let base: any ProcessRunner
    let directory: URL
    private let counter = Mutex(0)

    init(base: any ProcessRunner, directory: URL) {
        self.base = base
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func name(_ request: ProcessRequest) -> String {
        let index = counter.withLock { value -> Int in
            value += 1
            return value
        }
        return "\(index)-\(request.executable.lastPathComponent)-\(request.arguments.first ?? "")"
    }

    func environment() async -> [String: String] { await base.environment() }

    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        let result = try await base.run(request)
        let name = name(request)
        try? result.stdout.write(to: directory.appendingPathComponent(name + ".stdout"))
        try? result.stderr.write(to: directory.appendingPathComponent(name + ".stderr"))
        if let last = request.arguments.firstIndex(of: "--output-last-message").map({ request.arguments[$0 + 1] }) {
            try? FileManager.default.copyItem(atPath: last, toPath: directory.appendingPathComponent(name + ".last").path)
        }
        return result
    }

    func start(_ request: ProcessRequest) async throws -> any RunningProcess {
        TeeProcess(base: try await base.start(request), file: directory.appendingPathComponent(name(request) + ".stdout"))
    }
}

final class TeeProcess: RunningProcess {
    let base: any RunningProcess
    let lines: AsyncStream<String>

    init(base: any RunningProcess, file: URL) {
        self.base = base
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        lines = stream
        Task {
            let handle = try? FileHandle(forWritingTo: file)
            for await line in base.lines {
                try? handle?.write(contentsOf: Data((line + "\n").utf8))
                continuation.yield(line)
            }
            try? handle?.close()
            continuation.finish()
        }
    }

    var isRunning: Bool { base.isRunning }
    func write(_ data: Data) async throws { try await base.write(data) }
    func closeStdin() { base.closeStdin() }
    func terminate() { base.terminate() }
    func stderr() -> Data { base.stderr() }
    func waitForExit() async -> Int32 { await base.waitForExit() }
}
