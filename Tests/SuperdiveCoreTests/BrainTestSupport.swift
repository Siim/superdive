import CoreGraphics
import Foundation
import Synchronization
@testable import SuperdiveCore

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
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("superdive-tests-\(UUID().uuidString)")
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

/// A started process for multi-turn sessions: the n-th user message releases `turns[n]` as stdout lines and the n-th
/// interrupt control request releases `interruptReply(requestID, n)` (stdout stays open). The test can push more
/// lines, end stdout, or hold one write until it calls `releaseWrite()`.
final class SessionProcess: RunningProcess {
    typealias InterruptReply = @Sendable (_ requestID: String, _ index: Int) -> [String]

    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let turns: [[String]]
    private let interruptReply: InterruptReply
    private let stderrData: Data
    private let state: Mutex<State>

    private struct State {
        var writes: [Data] = []
        var stdinClosed = false
        var terminated = false
        var attempts = 0
        var holdAt: Int?
        var held: CheckedContinuation<Void, Never>?
        var released = false
    }

    /// `holdingWrite`: the index of the write (messages and interrupts counted together) that waits for
    /// `releaseWrite()`, which keeps the session's command queue busy meanwhile. By default an interrupt is answered
    /// with a successful `control_response` only, as when it lands after the turn's answer.
    init(turns: [[String]] = [], stderr: String = "", holdingWrite: Int? = nil,
         interruptReply: @escaping InterruptReply = { id, _ in [ClaudeStream.controlResponse(id)] }) {
        self.turns = turns
        self.interruptReply = interruptReply
        stderrData = Data(stderr.utf8)
        state = Mutex(State(holdAt: holdingWrite))
        (lines, continuation) = AsyncStream.makeStream(of: String.self)
    }

    /// Every completed stdin write, in order.
    var writes: [Data] { state.withLock { $0.writes } }
    /// What each write was, in order: "user" for a message, "interrupt" for an interrupt control request.
    var kinds: [String] { writes.map(Self.kind) }
    var messages: [Data] { writes.filter { Self.kind($0) == "user" } }
    /// The request ids of the interrupts written.
    var interrupts: [String] { writes.compactMap(Self.interruptID) }
    var stdinClosed: Bool { state.withLock { $0.stdinClosed } }
    var terminated: Bool { state.withLock { $0.terminated } }
    var isRunning: Bool { state.withLock { !$0.terminated } }
    /// Whether the held write is waiting for `releaseWrite()`.
    var isHoldingWrite: Bool { state.withLock { $0.held != nil } }

    static func kind(_ data: Data) -> String {
        if interruptID(data) != nil { return "interrupt" }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["type"] as? String ?? "?"
    }

    static func interruptID(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "control_request",
              (object["request"] as? [String: Any])?["subtype"] as? String == "interrupt" else { return nil }
        return object["request_id"] as? String
    }

    /// The content blocks of the n-th message.
    private func content(_ index: Int) -> [[String: Any]]? {
        let messages = messages
        guard index < messages.count,
              let object = try? JSONSerialization.jsonObject(with: messages[index]) as? [String: Any] else { return nil }
        return (object["message"] as? [String: Any])?["content"] as? [[String: Any]]
    }

    /// The prompt text of the n-th message.
    func prompt(_ index: Int) -> String? {
        content(index)?.first { $0["type"] as? String == "text" }?["text"] as? String
    }

    /// The image block of the n-th message.
    func image(_ index: Int) -> [String: Any]? {
        content(index)?.first { $0["type"] as? String == "image" }?["source"] as? [String: Any]
    }

    func write(_ data: Data) async throws {
        let hold = state.withLock { state -> Bool in
            defer { state.attempts += 1 }
            return state.attempts == state.holdAt
        }
        if hold {
            await withCheckedContinuation { (held: CheckedContinuation<Void, Never>) in
                let now = state.withLock { state -> Bool in
                    if state.released { return true }
                    state.held = held
                    return false
                }
                if now { held.resume() }
            }
        }
        let reply = try state.withLock { state -> [String] in
            guard !state.stdinClosed, !state.terminated else { throw ProcessFailure.stdinClosed }
            state.writes.append(data)
            if let id = Self.interruptID(data) {
                return interruptReply(id, state.writes.filter { Self.interruptID($0) != nil }.count - 1)
            }
            let index = state.writes.filter { Self.interruptID($0) == nil }.count - 1
            return index < turns.count ? turns[index] : []
        }
        for line in reply { continuation.yield(line) }
    }

    func releaseWrite() {
        let held = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.held = nil }
            return state.held
        }
        held?.resume()
    }

    func emit(_ lines: [String]) { for line in lines { continuation.yield(line) } }
    func endStdout() { continuation.finish() }
    func closeStdin() { state.withLock { $0.stdinClosed = true } }

    func terminate() {
        state.withLock { $0.terminated = true }
        releaseWrite()
        continuation.finish()
    }

    func stderr() -> Data { stderrData }
    func waitForExit() async -> Int32 { 0 }
}

/// Claude Code stream-json output lines, shaped like a captured `--include-partial-messages` run (claude 2.1.347):
/// init, a thinking block, a text block streamed as `text_delta`s, the full assistant message, then the result.
enum ClaudeStream {
    static func event(_ event: [String: Any]) -> String {
        let object: [String: Any] = ["type": "stream_event", "event": event, "session_id": "00000000-0000-0000-0000-000000000000"]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func delta(_ text: String) -> String {
        event(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": text]])
    }

    /// A delta whose JSON string content is written verbatim, e.g. half a surrogate pair `\ud83d`.
    static func rawDelta(_ escaped: String) -> String {
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":""#
            + escaped + #""}},"session_id":"00000000-0000-0000-0000-000000000000"}"#
    }

    static let preamble = [
        #"{"type":"system","subtype":"init","model":"claude-sonnet-5-5","session_id":"00000000-0000-0000-0000-000000000000"}"#,
        event(["type": "message_start", "message": ["id": "msg_SCRUBBED", "role": "assistant"]]),
        event(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]]),
        event(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": ""]]),
        event(["type": "content_block_stop", "index": 0]),
        event(["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]]),
    ]

    static func closing(_ text: String) -> [String] {
        let assistant: [String: Any] = ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": text]]]]
        let data = try! JSONSerialization.data(withJSONObject: assistant)
        return [
            event(["type": "content_block_stop", "index": 1]),
            String(decoding: data, as: UTF8.self),
            event(["type": "message_delta", "delta": ["stop_reason": "end_turn"]]),
            event(["type": "message_stop"]),
        ]
    }

    static func success(_ text: String = "") -> String {
        BrainFixtures.claudeResult(isError: false, status: nil, result: text)
    }

    /// A whole turn: preamble, each chunk as a delta, closing events and a successful result.
    static func turn(_ chunks: [String]) -> [String] {
        let text = chunks.joined()
        return preamble + chunks.map(delta) + closing(text) + [success(text)]
    }

    /// Claude Code's answer to a control request (claude 2.1.347).
    static func controlResponse(_ requestID: String, success: Bool = true) -> String {
        success
            ? #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(requestID)","response":{"still_queued":[]}}}"#
            : #"{"type":"control_response","response":{"subtype":"error","request_id":"\#(requestID)","error":"No query is running"}}"#
    }

    /// What an interrupt that stopped a turn mid-answer adds, as captured from claude 2.1.347: the partial assistant
    /// message (`aborted`), the interruption note as a user message, the closing stream events and one
    /// `error_during_execution` result without a `result` field.
    static func interrupted(_ partial: String) -> [String] {
        func json(_ object: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        let session = "00000000-0000-0000-0000-000000000000"
        return [
            json(["type": "assistant", "aborted": true, "session_id": session, "parent_tool_use_id": NSNull(),
                  "message": ["role": "assistant", "stop_reason": NSNull(), "content": [["type": "text", "text": partial]]]]),
            json(["type": "user", "session_id": session, "parent_tool_use_id": NSNull(),
                  "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]]),
            event(["type": "content_block_stop", "index": 1]),
            event(["type": "message_delta", "delta": ["stop_reason": NSNull()]]),
            event(["type": "message_stop"]),
            #"{"type":"result","subtype":"error_during_execution","is_error":true,"duration_ms":1040,"num_turns":1,"#
                + #""stop_reason":null,"errors":["[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=null"],"#
                + #""session_id":"\#(session)"}"#,
        ]
    }
}

/// Collects a turn: its events, and the error it ended with.
func brainCollect(_ stream: AsyncThrowingStream<PlanEvent, any Error>) async -> (events: [PlanEvent], error: (any Error)?) {
    var events: [PlanEvent] = []
    do {
        for try await event in stream { events.append(event) }
        return (events, nil)
    } catch {
        return (events, error)
    }
}
