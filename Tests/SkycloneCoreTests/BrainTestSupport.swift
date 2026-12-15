import CoreGraphics
import Foundation
import Synchronization
@testable import SkycloneCore

/// A scripted ProcessRunner: records every request, answers `run` from a closure and `start` with FakeProcesses.
final class FakeRunner: ProcessRunner {
    let env: [String: String]
    private let respond: @Sendable (ProcessRequest) async throws -> ProcessResult
    private let makeProcess: @Sendable (ProcessRequest) -> FakeProcess
    private let log = Mutex<(runs: [ProcessRequest], starts: [ProcessRequest], processes: [FakeProcess])>(([], [], []))

    init(env: [String: String] = ["PATH": "/usr/bin:/bin", "HOME": "/Users/user"],
         respond: @escaping @Sendable (ProcessRequest) async throws -> ProcessResult = { _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) },
         makeProcess: @escaping @Sendable (ProcessRequest) -> FakeProcess = { _ in FakeProcess(reply: []) }) {
        self.env = env
        self.respond = respond
        self.makeProcess = makeProcess
    }

    var runs: [ProcessRequest] { log.withLock { $0.runs } }
    var starts: [ProcessRequest] { log.withLock { $0.starts } }
    var processes: [FakeProcess] { log.withLock { $0.processes } }

    func environment() async -> [String: String] { env }

    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        log.withLock { $0.runs.append(request) }
        return try await respond(request)
    }

    func start(_ request: ProcessRequest) async throws -> any RunningProcess {
        let process = makeProcess(request)
        log.withLock {
            $0.starts.append(request)
            $0.processes.append(process)
        }
        return process
    }
}

/// A started process that answers its first stdin write with `reply` lines, then ends stdout.
final class FakeProcess: RunningProcess {
    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let reply: [String]
    private let stderrData: Data
    private let state = Mutex<(writes: [Data], stdinClosed: Bool, terminated: Bool, alive: Bool)>(([], false, false, true))

    init(reply: [String], stderr: String = "", alive: Bool = true) {
        self.reply = reply
        stderrData = Data(stderr.utf8)
        (lines, continuation) = AsyncStream.makeStream(of: String.self)
        state.withLock { $0.alive = alive }
    }

    var writes: [Data] { state.withLock { $0.writes } }
    var stdinClosed: Bool { state.withLock { $0.stdinClosed } }
    var terminated: Bool { state.withLock { $0.terminated } }
    var isRunning: Bool { state.withLock { $0.alive && !$0.terminated } }

    func write(_ data: Data) async throws {
        let first = try state.withLock { state -> Bool in
            guard !state.stdinClosed, state.alive else { throw ProcessFailure.stdinClosed }
            state.writes.append(data)
            return state.writes.count == 1
        }
        guard first else { return }
        for line in reply { continuation.yield(line) }
        if !reply.isEmpty { continuation.finish() }
    }

    func closeStdin() { state.withLock { $0.stdinClosed = true } }

    func terminate() {
        state.withLock { $0.terminated = true }
        continuation.finish()
    }

    func stderr() -> Data { stderrData }
    func waitForExit() async -> Int32 { 0 }
}

func fakeResult(_ stdout: String, stderr: String = "", exit: Int32 = 0) -> ProcessResult {
    ProcessResult(exitCode: exit, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
}

func brainTestFrame(bytes: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3], format: ImageFormat = .jpeg) -> Frame {
    Frame(sequence: 7, capturedAt: .now, image: Data(bytes), format: format, pixelSize: CGSize(width: 1280, height: 800),
          displayFrame: CGRect(x: 0, y: 0, width: 1512, height: 982))
}

/// A unique temporary directory, removed by the caller.
func brainTempDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("skyclone-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Lines of a multi-line fixture.
func brainFixtureLines(_ text: String) -> [String] { text.split(separator: "\n").map(String.init) }

/// Waits until `condition` holds, up to a second.
func brainEventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<100 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}
