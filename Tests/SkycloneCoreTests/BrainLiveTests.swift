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
