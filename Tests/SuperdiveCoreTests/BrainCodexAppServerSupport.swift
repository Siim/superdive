import Foundation
import Synchronization
@testable import SuperdiveCore

/// A point a fake waits at until the test opens it.
final class CodexGate: Sendable {
    private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    /// How many callers wait at it now.
    var waiting: Int { state.withLock { $0.waiting.count } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let open = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiting.append(continuation)
                return false
            }
            if open { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

/// Starts a scripted app-server per `start` (the n-th start, from 0, gets `make(n)`) and answers `run` like a CLI
/// whose app-server Superdive can use. `startError` fails a start; `startGate` and `helpGate` hold every start and every
/// `app-server --help` until the test opens them.
final class CodexServerRunner: ProcessRunner {
    typealias Respond = @Sendable (ProcessRequest) throws -> ProcessResult
    private let make: @Sendable (Int) -> CodexServerProcess
    private let respond: Respond
    private let startError: @Sendable (ProcessRequest) -> ProcessFailure?
    private let startGate: CodexGate?
    private let helpGate: CodexGate?
    private let environmentPATH: String
    private let log = Mutex<(starts: [ProcessRequest], runs: [ProcessRequest])>(([], []))

    init(make: @escaping @Sendable (Int) -> CodexServerProcess, respond: @escaping Respond = CodexServerRunner.cli,
         startError: @escaping @Sendable (ProcessRequest) -> ProcessFailure? = { _ in nil }, startGate: CodexGate? = nil,
         helpGate: CodexGate? = nil, path: String = "/usr/bin:/bin") {
        self.make = make
        self.respond = respond
        self.startError = startError
        self.startGate = startGate
        self.helpGate = helpGate
        environmentPATH = path
    }

    convenience init(_ process: CodexServerProcess, respond: @escaping Respond = CodexServerRunner.cli,
                     startGate: CodexGate? = nil, helpGate: CodexGate? = nil) {
        self.init(make: { _ in process }, respond: respond, startGate: startGate, helpGate: helpGate)
    }

    var starts: [ProcessRequest] { log.withLock { $0.starts } }
    var runs: [ProcessRequest] { log.withLock { $0.runs } }
    var helpRuns: Int { runs.filter { $0.arguments == ["app-server", "--help"] }.count }

    func environment() async -> [String: String] { ["PATH": environmentPATH, "HOME": "/Users/user"] }

    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        log.withLock { $0.runs.append(request) }
        if request.arguments == ["app-server", "--help"], let helpGate { await helpGate.wait() }
        return try respond(request)
    }

    func start(_ request: ProcessRequest) async throws -> any RunningProcess {
        if let startGate { await startGate.wait() }
        if let failure = startError(request) { throw failure }
        let index = log.withLock { log -> Int in
            log.starts.append(request)
            return log.starts.count - 1
        }
        return make(index)
    }

    /// `codex app-server --help` of 0.164.0 (trimmed), plus version and login.
    static let appServerHelp = """
        [experimental] Run the app server or related tooling

        Usage: codex app-server [OPTIONS] [COMMAND]

        Options:
          -c, --config <key=value>
                  Override a configuration value that would otherwise be loaded from `~/.codex/config.toml`.
              --listen <URL>
                  Transport endpoint URL. Supported values: `stdio://` (default), `unix://`, `unix://PATH`, `ws://IP:PORT`, `off`
        """

    @Sendable static func cli(_ request: ProcessRequest) throws -> ProcessResult {
        switch request.arguments {
        case ["app-server", "--help"]: fakeResult(appServerHelp)
        case ["--version"]: fakeResult(BrainFixtures.codexVersion)
        case ["login", "status"]: fakeResult(BrainFixtures.codexLoggedIn)
        default: fakeResult("", stderr: "error: unexpected arguments", exit: 2)
        }
    }
}

/// A scripted `codex app-server` speaking the 0.164.0 wire format. It answers the handshake, `config/read` (the n-th
/// with `mcpServers(n)`, from 1) and `thread/start` (ids "thread-1", "thread-2", …, with `instructionSources`), gives
/// the n-th `turn/start` the id "turn-n" (or, with `turnIDsPerThread`, "turn-k" for the thread's k-th turn) and
/// releases `turns[n-1]` after its answer (or
/// before it, with `linesBeforeResponse`), answers `turn/interrupt` with `{}` followed by `interruptLines(turnID,
/// index)`, and answers `thread/unsubscribe`. Like Codex, a `turn/start` on a thread whose turn hasn't completed (no
/// `turn/completed` for it went out yet) steers that turn: the answer carries the running turn's id and no new turn
/// starts. `rejecting(method, n)` answers the n-th request of a method with a JSON-RPC error instead; a write of the
/// `dying` method ends stdout unanswered, as a crash would. `stderr` is what it writes to stderr as it ends (stdout ends
/// or `dying`); `writeStderr` writes more at any time. Every message written to it is recorded. The test can push
/// lines, end stdout, or hold the answer to one `turn/start` until `releaseTurnStart()`.
final class CodexServerProcess: RunningProcess {
    typealias InterruptLines = @Sendable (_ turn: String, _ index: Int) -> [String]
    typealias Rejecting = @Sendable (_ method: String, _ number: Int) -> String?

    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let turns: [[String]]
    private let mcpServers: @Sendable (Int) -> [String]
    private let lastWords: Data
    private let linesBeforeResponse: Bool
    private let turnIDsPerThread: Bool
    private let interruptLines: InterruptLines
    private let rejecting: Rejecting
    private let dying: String?
    private let state: Mutex<State>

    private struct State {
        var writes: [Data] = []
        var stderr = Data()
        var stdinClosed = false
        var terminated = false
        var ended = false
        var threads = 0
        var turnStarts = 0
        var interrupts = 0
        var requests: [String: Int] = [:]
        var threadTurns: [String: Int] = [:]
        /// The turn each thread runs, by thread id, until its `turn/completed` goes out.
        var active: [String: String] = [:]
        var steered = 0
        var holdTurnStart: Int?
        var held: [String]?
        var gateMethod: String?
        var gate: CheckedContinuation<Void, Never>?
        var gateOpen = false
        /// What `thread/start` answers as `instructionSources`.
        var instructionSources: [String] = []

        /// Notes the turns that `lines` complete.
        mutating func track(_ lines: [String]) {
            for line in lines {
                guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      object["method"] as? String == "turn/completed", let params = object["params"] as? [String: Any],
                      let thread = params["threadId"] as? String,
                      let turn = (params["turn"] as? [String: Any])?["id"] as? String, active[thread] == turn else { continue }
                active[thread] = nil
            }
        }
    }

    convenience init(turns: [[String]] = [], mcpServers: [String] = [], instructionSources: [String] = [], stderr: String = "",
                     linesBeforeResponse: Bool = false, turnIDsPerThread: Bool = false, holdingTurnStart: Int? = nil,
                     gating method: String? = nil, rejecting: @escaping Rejecting = { _, _ in nil }, dying: String? = nil,
                     interruptLines: @escaping InterruptLines = { turn, _ in [CodexWire.completed(turn: turn, status: "interrupted")] }) {
        self.init(turns: turns, mcpServersByRead: { _ in mcpServers }, instructionSources: instructionSources, stderr: stderr,
                  linesBeforeResponse: linesBeforeResponse, turnIDsPerThread: turnIDsPerThread,
                  holdingTurnStart: holdingTurnStart, gating: method, rejecting: rejecting, dying: dying,
                  interruptLines: interruptLines)
    }

    init(turns: [[String]] = [], mcpServersByRead: @escaping @Sendable (Int) -> [String], instructionSources: [String] = [],
         stderr: String = "", linesBeforeResponse: Bool = false,
         turnIDsPerThread: Bool = false, holdingTurnStart: Int? = nil, gating method: String? = nil,
         rejecting: @escaping Rejecting = { _, _ in nil }, dying: String? = nil,
         interruptLines: @escaping InterruptLines = { turn, _ in [CodexWire.completed(turn: turn, status: "interrupted")] }) {
        self.turns = turns
        mcpServers = mcpServersByRead
        lastWords = Data(stderr.utf8)
        self.linesBeforeResponse = linesBeforeResponse
        self.turnIDsPerThread = turnIDsPerThread
        self.interruptLines = interruptLines
        self.rejecting = rejecting
        self.dying = dying
        state = Mutex(State(holdTurnStart: holdingTurnStart, gateMethod: method, instructionSources: instructionSources))
        (lines, continuation) = AsyncStream.makeStream(of: String.self)
    }

    var writes: [Data] { state.withLock { $0.writes } }
    var stdinClosed: Bool { state.withLock { $0.stdinClosed } }
    var terminated: Bool { state.withLock { $0.terminated } }
    var isRunning: Bool { state.withLock { !$0.terminated && !$0.ended } }
    var turnStarts: Int { state.withLock { $0.turnStarts } }
    /// `turn/start`s that came while their thread still ran a turn, which Codex treats as steering it.
    var steered: Int { state.withLock { $0.steered } }
    var isHoldingTurnStart: Bool { state.withLock { $0.held != nil } }
    /// Whether a write of the gated method waits for `openGate()`.
    var isGated: Bool { state.withLock { $0.gate != nil } }

    /// Every message written, parsed.
    var messages: [[String: Any]] { writes.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }
    /// The method of each request and notification written, in order; "response" for answers to the server's requests.
    var methods: [String] { messages.map { $0["method"] as? String ?? "response" } }
    /// The turn requests only.
    var turnMethods: [String] { methods.filter { $0.hasPrefix("turn/") } }
    /// The answers to the server's requests, by the request's id.
    var responses: [[String: Any]] { messages.filter { $0["method"] == nil } }

    func params(_ method: String) -> [[String: Any]] {
        messages.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? [String: Any] }
    }

    /// The input of the n-th `turn/start`, from 0.
    func input(_ index: Int) -> [[String: Any]]? {
        let starts = params("turn/start")
        return index < starts.count ? starts[index]["input"] as? [[String: Any]] : nil
    }

    func prompt(_ index: Int) -> String? { input(index)?.first { $0["type"] as? String == "text" }?["text"] as? String }

    func write(_ data: Data) async throws {
        let method = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["method"] as? String
        if let method, method == state.withLock({ $0.gateMethod }) {
            await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in
                let open = state.withLock { state -> Bool in
                    if state.gateOpen { return true }
                    state.gate = gate
                    return false
                }
                if open { gate.resume() }
            }
        }
        let (reply, dies) = try state.withLock { state -> ([String], Bool) in
            guard !state.stdinClosed, !state.terminated, !state.ended else { throw ProcessFailure.stdinClosed }
            state.writes.append(data)
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let method = object["method"] as? String, let id = (object["id"] as? NSNumber)?.intValue else { return ([], false) }
            if method == dying {
                state.ended = true
                state.stderr += lastWords
                return ([], true)
            }
            let params = object["params"] as? [String: Any] ?? [:]
            state.requests[method, default: 0] += 1
            if let message = rejecting(method, state.requests[method] ?? 0) {
                if method == "turn/start" { state.turnStarts += 1 }
                return ([CodexWire.line(["id": id, "error": ["code": -32600, "message": message]])], false)
            }
            let reply = Self.reply(to: method, id: id, params: params, in: &state, turns: turns, mcpServers: mcpServers,
                                   linesBeforeResponse: linesBeforeResponse, turnIDsPerThread: turnIDsPerThread,
                                   interruptLines: interruptLines)
            state.track(reply)
            return (reply, false)
        }
        for line in reply { continuation.yield(line) }
        if dies { continuation.finish() }
    }

    private static func reply(to method: String, id: Int, params: [String: Any], in state: inout State, turns: [[String]],
                              mcpServers: @Sendable (Int) -> [String], linesBeforeResponse: Bool, turnIDsPerThread: Bool,
                              interruptLines: InterruptLines) -> [String] {
        switch method {
        case "initialize":
            return [CodexWire.response(id, ["userAgent": "brain_client/0.164.0 (Mac OS 27.0.1; arm64) unknown (brain_client; 1.0.0)",
                                            "codexHome": "/Users/user/.codex", "platformFamily": "unix", "platformOs": "macos"])]
        case "config/read":
            let names = mcpServers(state.requests["config/read"] ?? 0)
            let servers = Dictionary(uniqueKeysWithValues: names.map { ($0, ["command": "/usr/local/bin/\($0)"]) })
            return [CodexWire.response(id, ["config": ["model": "gpt-6.3-astra", "mcp_servers": servers], "origins": [:]])]
        case "thread/start":
            state.threads += 1
            return [CodexWire.response(id, ["thread": ["id": "thread-\(state.threads)", "ephemeral": true, "status": ["type": "idle"]],
                                            "model": params["model"] ?? "", "reasoningEffort": "xhigh",
                                            "instructionSources": state.instructionSources])]
        case "turn/start":
            state.turnStarts += 1
            let number = state.turnStarts
            let thread = params["threadId"] as? String ?? ""
            if let running = state.active[thread] { // Codex steers the running turn
                state.steered += 1
                return [CodexWire.response(id, ["turn": ["id": running, "items": [], "status": "inProgress", "error": NSNull()]])]
            }
            state.threadTurns[thread, default: 0] += 1
            let turnID = "turn-\(turnIDsPerThread ? state.threadTurns[thread] ?? 0 : number)"
            state.active[thread] = turnID
            let script = number <= turns.count ? turns[number - 1] : []
            let answer = CodexWire.response(id, ["turn": ["id": turnID, "items": [], "status": "inProgress", "error": NSNull()]])
            let all = linesBeforeResponse ? script + [answer] : [answer] + script
            if state.holdTurnStart == number {
                state.held = all
                return []
            }
            return all
        case "turn/interrupt":
            let index = state.interrupts
            state.interrupts += 1
            return [CodexWire.response(id, [:])] + interruptLines(params["turnId"] as? String ?? "", index)
        case "thread/unsubscribe":
            return [CodexWire.response(id, ["status": "unsubscribed"])]
        default:
            return [CodexWire.line(["id": id, "error": ["code": -32601, "message": "unknown method"]])]
        }
    }

    /// Lets the gated write (and any later one of that method) through.
    func openGate() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.gateOpen = true
            defer { state.gate = nil }
            return state.gate
        }
        gate?.resume()
    }

    /// Answers the held `turn/start` and releases its lines.
    func releaseTurnStart() {
        let held = state.withLock { state -> [String] in
            defer { state.held = nil }
            state.holdTurnStart = nil
            state.track(state.held ?? [])
            return state.held ?? []
        }
        for line in held { continuation.yield(line) }
    }

    func emit(_ lines: [String]) {
        state.withLock { $0.track(lines) }
        for line in lines { continuation.yield(line) }
    }

    func endStdout() {
        state.withLock { state in
            state.ended = true
            state.stderr += lastWords
        }
        continuation.finish()
    }

    func writeStderr(_ text: String) { state.withLock { $0.stderr += Data(text.utf8) } }

    func closeStdin() { state.withLock { $0.stdinClosed = true } }

    func terminate() {
        state.withLock { $0.terminated = true }
        openGate()
        continuation.finish()
    }

    func stderr() -> Data { state.withLock { $0.stderr } }
    func waitForExit() async -> Int32 { 0 }
}

/// app-server output lines, shaped like captured codex-cli 0.164.0 output (ids replaced).
enum CodexWire {
    static func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
               as: UTF8.self)
    }

    static func response(_ id: Int, _ result: [String: Any]) -> String { line(["id": id, "result": result]) }

    static func notification(_ method: String, _ params: [String: Any]) -> String {
        line(["method": method, "params": params, "emittedAtMs": 1797303030119])
    }

    static func delta(_ text: String, turn: String = "turn-1", item: String = "msg-1", thread: String = "thread-1") -> String {
        notification("item/agentMessage/delta", ["threadId": thread, "turnId": turn, "itemId": item, "delta": text])
    }

    /// A delta whose JSON string content is written verbatim, e.g. half a surrogate pair `\ud83d`.
    static func rawDelta(_ escaped: String, turn: String = "turn-1", item: String = "msg-1") -> String {
        #"{"method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":""# + turn + #"","itemId":""#
            + item + #"","delta":""# + escaped + #""}}"#
    }

    static func completed(turn: String = "turn-1", status: String = "completed", text: String? = nil,
                          error: [String: Any]? = nil, thread: String = "thread-1") -> String {
        let items: [[String: Any]] = text.map { [["type": "agentMessage", "id": "msg-1", "text": $0, "phase": "final_answer"]] } ?? []
        return notification("turn/completed", ["threadId": thread, "turn": [
            "id": turn, "rootTurnId": turn, "items": items, "itemsView": "summary", "status": status,
            "error": error ?? NSNull(), "startedAt": 1797303027, "completedAt": 1797303031, "durationMs": 3689,
        ] as [String: Any]])
    }

    /// A `TurnError`. `info` is a name such as "usageLimitExceeded" or an object such as
    /// `["httpConnectionFailed": ["httpStatusCode": 401]]`.
    static func turnError(_ message: String, info: Any? = nil, details: String? = nil) -> [String: Any] {
        ["message": message, "codexErrorInfo": info ?? NSNull(), "additionalDetails": details ?? NSNull(), "misalignment": NSNull()]
    }

    static func error(_ message: String, info: Any? = nil, details: String? = nil, willRetry: Bool = false,
                      turn: String = "turn-1", thread: String = "thread-1") -> String {
        notification("error", ["error": turnError(message, info: info, details: details), "willRetry": willRetry,
                               "threadId": thread, "turnId": turn])
    }

    static func usage(input: Int, cached: Int, output: Int, turn: String = "turn-1") -> String {
        let last: [String: Any] = ["totalTokens": input + output, "inputTokens": input, "cachedInputTokens": cached,
                                   "cacheWriteInputTokens": 0, "outputTokens": output, "reasoningOutputTokens": 0]
        return notification("thread/tokenUsage/updated", ["threadId": "thread-1", "turnId": turn,
                                                          "tokenUsage": ["total": last, "last": last, "modelContextWindow": 258400]])
    }

    static func serverRequest(id: Any, method: String, params: [String: Any] = [:]) -> String {
        line(["id": id, "method": method, "params": params.merging(["threadId": "thread-1", "turnId": "turn-1"]) { a, _ in a }])
    }

    /// A whole turn: each chunk as a delta, then `turn/completed`.
    static func turn(_ chunks: [String], turn: String = "turn-1", thread: String = "thread-1") -> [String] {
        chunks.map { delta($0, turn: turn, thread: thread) } + [completed(turn: turn, text: chunks.joined(), thread: thread)]
    }
}
