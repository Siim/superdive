import Foundation
import Synchronization
import Testing
@testable import SkycloneCore

/// Real harnesses, real network. Runs only with SKYCLONE_LIVE=1. Set SKYCLONE_CAPTURE_DIR to also save raw CLI
/// output (used once to make the fixtures in BrainFixtures.swift, after scrubbing ids).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SKYCLONE_LIVE"] == "1"), .serialized)
struct BrainLiveTests {
    static let task = "open Calculator and compute 12 times 7"
    static let runner: any ProcessRunner = {
        let base = FoundationProcessRunner()
        guard let directory = ProcessInfo.processInfo.environment["SKYCLONE_CAPTURE_DIR"] else { return base }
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
        guard await Self.ready(brain) else { return }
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
        guard await Self.ready(brain) else { return }
        await brain.prewarm()
        try await Task.sleep(for: .seconds(3)) // let the spare boot
        let session = try await brain.openSession()
        print("[live] session on warm spare: \(session.usedWarmSpare)")
        let first = try await Self.timedTurn(session, BrainRequest(task: Self.task), label: "Claude session turn 1")
        #expect(first.contains { if case .step(let step) = $0 { step.kind == .openApp } else { false } })
        #expect(first.last.map { if case .end = $0 { true } else { false } } == true)
        let second = try await Self.timedTurn(session, BrainRequest(
            task: Self.task,
            history: ["Opened Calculator", "Typed 12*7= but the display still shows 0"],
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
        guard await Self.ready(brain) else { return }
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

    /// Tries every suggested model: an account may not offer all of them.
    @Test func codex() async throws {
        guard await Self.ready(CodexBrain(runner: Self.runner)) else { return }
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
        guard await Self.ready(brain) else { return }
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
