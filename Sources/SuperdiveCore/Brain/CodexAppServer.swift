import Foundation
import Synchronization

/// One `codex app-server` process over stdio, shared by every Codex session of the app run.
///
/// JSON-RPC 2.0, one JSON object per line, in Codex's dialect: no `"jsonrpc"` member (codex-cli 0.164.0 neither
/// sends nor needs it). `ready()` starts the process lazily and does the handshake (`initialize`, then the
/// `initialized` notification). Every `thread/start` is preceded by `config/read` for the names of the user's MCP
/// servers, which the thread disables: Codex reloads `config.toml` with each thread, so names read earlier go stale.
/// Requests get increasing integer ids and their responses resume the caller.
/// Notifications are routed by `params.threadId` to that thread's stream as `CodexEvent`s, which carry the turn id.
/// Requests from the server (approvals, user input, tool calls, token refresh) are declined. When the process ends,
/// every pending request fails, every thread's stream gets `.serverEnded` and finishes, and the next `ready()` starts
/// a new process.
///
/// Every line goes out through one ordered queue, and nothing waits on the pipe itself: a request waits only for its
/// answer (or its deadline), and `send`, `release` and declines return at once. A request that goes unanswered past
/// its deadline means the process is stuck (Codex answers in well under a second when it works), so it is let go like
/// a dead one (`.unresponsive`) and the next `ready()` starts a new one. A process older than `lifetime` is replaced
/// only when idle (no thread on it, no request pending), never under a running turn.
///
/// Everything Superdive doesn't use is switched off per process with `-c` overrides (`CodexProtocol.overrides`), so
/// the user's `~/.codex/config.toml` is never changed. The baseline input is then about 4.5k tokens with a screenshot
/// (the Brain's own system prompt replaces Codex's base instructions), against 21.5k with the user's config as is
/// (0.164.0, gpt-6-sol).
///
/// When the process ends, only the stderr it wrote since it last answered a request explains why (`End.died`): a
/// 401 it logged and recovered from hours earlier must not make a later crash read as "signed out". stderr keeps only
/// its latest `stderrTailBytes` for the process's whole life.
public actor CodexAppServer {
    /// How a process ended, for the threads that were on it.
    enum End: Sendable, Equatable {
        /// `shutdown()`, or replaced when idle.
        case shutdown
        /// It exited or was killed. The stderr it wrote since it last answered, cleaned (`CodexProtocol.cleanStderr`),
        /// for classifying why.
        case died(stderr: String)
        /// It stopped answering: a request or an interrupted turn ran past its deadline.
        case unresponsive
    }

    /// One line for stdin. `id` is the request whose caller waits for the answer.
    private struct Line: Sendable {
        let data: Data
        let id: Int?
    }

    private let runner: any ProcessRunner
    private let executable: URL
    private let handshakeTimeout: Duration
    private let lifetime: Duration
    private let decoder = JSONDecoder()

    private static let deltaMethodNeedle: [UInt8] = Array("\"item/agentMessage/delta\"".utf8)
    private static let usageMethodNeedle: [UInt8] = Array("\"thread/tokenUsage/updated\"".utf8)
    private static let turnCompletedMethodNeedle: [UInt8] = Array("\"turn/completed\"".utf8)
    private static let errorMethodNeedle: [UInt8] = Array("\"error\"".utf8)
    private static let rateLimitsMethodNeedle: [UInt8] = Array("\"account/rateLimits/updated\"".utf8)
    private static let methodKeyNeedle: [UInt8] = Array("\"method\"".utf8)
    private static let idKeyNeedle: [UInt8] = Array("\"id\"".utf8)

    private var process: (any RunningProcess)?
    private var workspace: HarnessWorkspace?
    private var reader: Task<Void, Never>?
    /// Writes `outbox` lines to the process one at a time, in order.
    private var writer: Task<Void, Never>?
    private var outbox: AsyncStream<Line>.Continuation?
    private var launching: Task<Void, any Error>?
    private var launchedAt: ContinuousClock.Instant?
    /// Bumped whenever a process starts or is let go, so a dead process's late lines and end are ignored.
    private var generation = 0
    private var nextID = 0
    private var calls: [Int: CheckedContinuation<Data, any Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var threads: [String: AsyncStream<CodexEvent>.Continuation] = [:]
    /// `stderrCount` of the process when it last answered a request: what it wrote before that doesn't explain its end.
    private var stderrMark = 0

    private struct ConfigFileFingerprint: Equatable {
        let exists: Bool
        let mtime: Date?
        let size: UInt64?
        let dirMtime: Date?
    }

    private var codexHomePath: String?
    private var cachedMCPServers: (fingerprint: ConfigFileFingerprint, names: [String])?

    /// Processes started so far.
    private(set) var launches = 0
    /// The methods of the server's requests that were declined, oldest first.
    private(set) var declined: [String] = []
    /// Most recent sanitized rate-limit status received from `account/rateLimits/updated`.
    private(set) var lastRateLimit: RateLimitStatus?
    /// How the previous process ended, so a turn racing ahead of its thread's `.serverEnded` still reports stderr.
    private var lastEnd: End?

    /// stdout carries every notification for the whole app run, so its cap is far above anything a run writes.
    static let maxOutputBytes = 1 << 40
    /// stderr kept for classifying the process's end: its latest bytes only, however long it lives.
    static let stderrTailBytes = 64 * 1024
    /// The process's own deadline (`ProcessRequest.timeout`), which would kill it whatever runs: none in practice.
    /// `lifetime` replaces it only when idle.
    static let processTimeout: Duration = .seconds(10 * 365 * 24 * 3600)

    init(executable: URL, runner: any ProcessRunner, handshakeTimeout: Duration = .seconds(30),
         lifetime: Duration = .seconds(24 * 3600)) {
        self.executable = executable
        self.runner = runner
        self.handshakeTimeout = handshakeTimeout
        self.lifetime = lifetime
    }

    isolated deinit {
        reader?.cancel()
        outbox?.finish()
        writer?.cancel()
        process?.closeStdin()
        process?.terminate()
        workspace?.remove()
        for sink in threads.values { sink.finish() }
    }

    /// Whether a process is up and past its handshake.
    var isRunning: Bool { launching == nil && process?.isRunning == true }

    /// Threads started and not yet released (nor ended with their process).
    var openThreads: Int { threads.count }

    /// Starts the process and does the handshake unless it's already up. Concurrent callers share one start. A process
    /// past its `lifetime` is replaced first when nothing uses it. A caller that is cancelled (Stop) stops waiting at
    /// once with `CancellationError`; the start goes on, for the other callers and the next session.
    func ready() async throws {
        if launching == nil, let process, process.isRunning, threads.isEmpty, calls.isEmpty, let launchedAt,
           ContinuousClock.now - launchedAt >= lifetime {
            letGo(process, end: .shutdown)
        }
        if launching == nil, process?.isRunning != true {
            launching = Task { try await self.launch() }
        }
        guard let launching else { return }
        // A stream's iteration ends as soon as its task is cancelled; `launching.value` would wait out the handshake.
        let (started, start) = AsyncThrowingStream.makeStream(of: Void.self)
        Task {
            do { try await launching.value; start.finish() } catch { start.finish(throwing: error) }
        }
        for try await _ in started {}
        try Task.checkCancellation()
    }

    /// Ends the process, or the one still starting (it is ended as soon as it is up, and its `ready()` callers fail). Its
    /// threads' streams get `.serverEnded(.shutdown)`; the next `ready()` starts a new one.
    func shutdown() {
        launching?.cancel()
        if let process { letGo(process, end: .shutdown) }
    }

    // MARK: Threads

    /// `thread/start`: an ephemeral thread with the Brain's system prompt, its event stream, and the instruction files
    /// Codex loaded for it (`instructionSources`: the user's global `AGENTS.md`, which no override keeps out). The
    /// user's MCP servers are read right before (`config/read`, a few ms): Codex loads `config.toml` again for every
    /// thread, so a server removed since an earlier read would fail the thread, and one added since would start with it.
    /// A caller that is cancelled (Stop) stops waiting at once with `CancellationError`; Codex's answers can't be
    /// cancelled, so the start goes on by itself and lets its thread go when Codex answers.
    func startThread(model: String, serviceTier: String? = nil) async throws -> StartedThread {
        try await ready()
        let (answer, waiter) = AsyncThrowingStream.makeStream(of: StartedThread.self)
        Task { await self.startThread(model: model, serviceTier: serviceTier, answering: waiter) }
        for try await started in answer { return started }
        throw CancellationError()
    }

    typealias StartedThread = (id: String, events: AsyncStream<CodexEvent>, instructionSources: [String])

    private func startThread(model: String, serviceTier: String?,
                             answering waiter: AsyncThrowingStream<StartedThread, any Error>.Continuation) async {
        do {
            guard let cwd = workspace?.cwd.path else { throw CodexRPCError.unavailable }
            let generation = generation
            let mcpServers = try await mcpServerNames(cwd: cwd)
            guard generation == self.generation else { throw CodexRPCError.unavailable }
            let params = CodexProtocol.threadStart(model: model, cwd: cwd, mcpServers: mcpServers,
                                                   serviceTier: serviceTier)
            let result = try await call("thread/start", params: params, timeout: handshakeTimeout)
            // The answer came, but its process went before this resumed: the thread went with it.
            guard generation == self.generation else { throw CodexRPCError.unavailable }
            guard let info = CodexProtocol.threadStartInfo(in: result, using: decoder) else {
                throw CodexRPCError.response(code: 0, message: "Codex started a thread without an id.")
            }
            let (events, sink) = AsyncStream.makeStream(of: CodexEvent.self)
            threads[info.id] = sink
            // Its caller was cancelled and stopped waiting: only this thread goes. The process stays for the other
            // sessions on it.
            if case .terminated = waiter.yield((info.id, events, info.instructionSources)) {
                release(thread: info.id, interrupting: nil)
            }
            waiter.finish()
        } catch {
            waiter.finish(throwing: error)
        }
    }

    /// The names of the user's MCP servers, from `config/read`. Cached by `~/.codex/config.toml` mtime on real
    /// `FoundationProcessRunner` runs so consecutive `thread/start` calls skip the redundant RPC when `config.toml`
    /// hasn't changed. A CLI that can't answer `config/read` gets none: the user's servers then start with the thread,
    /// which is slower but never wrong.
    private func mcpServerNames(cwd: String) async throws -> [String] {
        let fingerprint: ConfigFileFingerprint? = (runner is FoundationProcessRunner)
            ? codexHomePath.map(Self.configFileFingerprint(codexHome:))
            : nil
        if let fingerprint, let cached = cachedMCPServers, cached.fingerprint == fingerprint {
            return cached.names
        }
        do {
            let config = try await call("config/read", params: CodexProtocol.configRead(cwd: cwd), timeout: handshakeTimeout)
            let names = CodexProtocol.mcpServerNames(inConfigRead: config, using: decoder)
            if let fingerprint {
                cachedMCPServers = (fingerprint, names)
            }
            return names
        } catch CodexRPCError.response {
            return []
        }
    }

    private static func configFileFingerprint(codexHome: String) -> ConfigFileFingerprint {
        let manager = FileManager.default
        let configPath = URL(fileURLWithPath: codexHome, isDirectory: true)
            .appendingPathComponent("config.toml").path
        let dirMtime = (try? manager.attributesOfItem(atPath: codexHome))?[.modificationDate] as? Date
        if let attrs = try? manager.attributesOfItem(atPath: configPath) {
            return ConfigFileFingerprint(
                exists: true,
                mtime: attrs[.modificationDate] as? Date,
                size: (attrs[.size] as? NSNumber)?.uint64Value,
                dirMtime: dirMtime
            )
        }
        return ConfigFileFingerprint(exists: false, mtime: nil, size: nil, dirMtime: dirMtime)
    }

    /// Lets a thread go: ends its stream, interrupts `turn` when given and unsubscribes. Returns without waiting for
    /// the pipe. Codex unloads the thread once it is idle and unsubscribed (`thread_unload_delay_secs=0`): an
    /// ephemeral thread can't be archived or deleted. A thread whose process already went needs nothing.
    func release(thread id: String, interrupting turn: String?) {
        guard let sink = threads.removeValue(forKey: id) else { return }
        if threads.isEmpty && threads.capacity > 16 {
            threads.removeAll(keepingCapacity: false)
        }
        sink.finish()
        if let turn { send("turn/interrupt", params: CodexProtocol.interrupt(thread: id, turn: turn)) }
        send("thread/unsubscribe", params: CodexProtocol.thread(id))
    }

    /// A thread's interrupted turn never completed: its process is stuck. It goes, with every thread on it, and the
    /// next `ready()` starts a new one.
    func unresponsive(thread id: String) {
        guard threads[id] != nil, let process else { return }
        letGo(process, end: .unresponsive)
    }

    // MARK: Requests

    /// Sends a request and waits for its response's `result`, as JSON. A JSON-RPC error response throws
    /// `CodexRPCError.response`; a process that ends first throws `.ended` with its stderr. Past `timeout` the call
    /// throws `.timedOut` and the process, which is stuck, is let go.
    func call(_ method: String, params: Data, timeout: Duration? = nil) async throws -> Data {
        guard let outbox else {
            if case .died(let stderr) = lastEnd { throw CodexRPCError.ended(stderr: stderr) }
            throw CodexRPCError.unavailable
        }
        nextID += 1
        let id = nextID, generation = generation
        if let timeout {
            deadlines[id] = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                await self?.expired(id, method: method, generation: generation)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            calls[id] = continuation
            outbox.yield(Line(data: CodexProtocol.request(id: id, method: method, params: params), id: id))
        }
    }

    /// Queues a request whose answer nobody waits for (its response is dropped when it comes) and returns at once.
    func send(_ method: String, params: Data) {
        guard let outbox else { return }
        nextID += 1
        outbox.yield(Line(data: CodexProtocol.request(id: nextID, method: method, params: params), id: nil))
    }

    private func settle(_ id: Int, _ result: Result<Data, any Error>) {
        deadlines.removeValue(forKey: id)?.cancel()
        calls.removeValue(forKey: id)?.resume(with: result)
        if calls.isEmpty && calls.capacity > 16 { calls.removeAll(keepingCapacity: false) }
        if deadlines.isEmpty && deadlines.capacity > 16 { deadlines.removeAll(keepingCapacity: false) }
    }

    private func expired(_ id: Int, method: String, generation: Int) {
        guard calls[id] != nil else { return }
        settle(id, .failure(CodexRPCError.timedOut(method: method)))
        if generation == self.generation, let process { letGo(process, end: .unresponsive) }
    }

    // MARK: Process

    private func launch() async throws {
        defer { launching = nil }
        // A process that is stopping but hasn't reported its end: what waits on it ends now.
        if let stale = process { letGo(stale, end: .died(stderr: recentStderr(stale))) }
        let environment = await runner.environment()
        if Task.isCancelled { throw CodexRPCError.unavailable } // shut down
        let workspace = try HarnessWorkspace.makeStable(named: "codex-app-server")
        let process: any RunningProcess
        do {
            process = try await runner.start(ProcessRequest(
                executable: executable, arguments: CodexProtocol.arguments, environment: environment,
                workingDirectory: workspace.cwd, timeout: Self.processTimeout, maxOutputBytes: Self.maxOutputBytes,
                stderrTailBytes: Self.stderrTailBytes))
        } catch {
            workspace.remove()
            throw error
        }
        // `shutdown()` came while the process was starting: it had nothing to end then, so this one goes now.
        if Task.isCancelled {
            process.closeStdin()
            process.terminate()
            workspace.remove()
            throw CodexRPCError.unavailable
        }
        generation += 1
        launches += 1
        launchedAt = .now
        self.process = process
        self.workspace = workspace
        stderrMark = 0
        lastEnd = nil
        cachedMCPServers = nil
        codexHomePath = nil
        startReading(process)
        startWriting(process)
        do {
            let initResult = try await call("initialize", params: CodexProtocol.initialize, timeout: handshakeTimeout)
            let reportedHome = ((try? JSONSerialization.jsonObject(with: initResult)) as? [String: Any])?["codexHome"] as? String
            if let reportedHome, !reportedHome.isEmpty {
                codexHomePath = reportedHome
            } else if let envHome = environment["CODEX_HOME"], !envHome.isEmpty {
                codexHomePath = envHome
            } else {
                let home = environment["HOME"] ?? NSHomeDirectory()
                codexHomePath = URL(fileURLWithPath: home, isDirectory: true)
                    .appendingPathComponent(".codex", isDirectory: true).path
            }
            outbox?.yield(Line(data: CodexProtocol.notification("initialized"), id: nil))
        } catch {
            if self.process === process { letGo(process, end: .died(stderr: recentStderr(process))) }
            throw error
        }
    }

    private func startReading(_ process: any RunningProcess) {
        let lines = process.lines
        let generation = generation
        reader = Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                await self.receive(line, generation: generation)
            }
            await self?.ended(generation: generation)
        }
    }

    /// One writer per process: lines go out in the order they were queued, and a stuck write holds up only them.
    private func startWriting(_ process: any RunningProcess) {
        let (lines, outbox) = AsyncStream.makeStream(of: Line.self)
        self.outbox = outbox
        writer = Task { [weak self] in
            for await line in lines {
                do { try await process.write(line.data) } catch {
                    guard let id = line.id else { continue }
                    await self?.writeFailed(id, process: process)
                }
            }
        }
    }

    /// A request couldn't be written (stdin closed under it): its caller fails at once rather than at its deadline.
    private func writeFailed(_ id: Int, process: any RunningProcess) {
        guard process === self.process else { return } // let go already, which failed the request
        settle(id, .failure(CodexRPCError.ended(stderr: recentStderr(process))))
    }

    private func ended(generation: Int) {
        guard generation == self.generation, let process else { return }
        letGo(process, end: .died(stderr: recentStderr(process)))
    }

    /// What the current process wrote to stderr since it last answered, cleaned for classification.
    private func recentStderr(_ process: any RunningProcess) -> String {
        let kept = process.stderr()
        let fresh = max(0, min(kept.count, process.stderrCount - stderrMark))
        guard fresh > 0 else { return "" }
        let slice = fresh == kept.count ? kept : kept.suffix(fresh)
        return CodexProtocol.cleanStderr(String(decoding: slice, as: UTF8.self))
    }

    /// Ends `process` and everything waiting on it.
    private func letGo(_ process: any RunningProcess, end: End) {
        self.process = nil
        lastEnd = end
        generation += 1
        reader?.cancel()
        reader = nil
        outbox?.finish()
        outbox = nil
        writer?.cancel()
        writer = nil
        launchedAt = nil
        codexHomePath = nil
        cachedMCPServers = nil
        process.closeStdin()
        process.terminate()
        workspace?.remove()
        workspace = nil
        let error: CodexRPCError = switch end {
        case .shutdown: .unavailable
        case .died(let stderr): .ended(stderr: stderr)
        case .unresponsive: .timedOut(method: "app-server")
        }
        for id in Array(calls.keys) { settle(id, .failure(error)) }
        calls.removeAll(keepingCapacity: false)
        deadlines.removeAll(keepingCapacity: false)
        let ended = Array(threads.values)
        threads.removeAll(keepingCapacity: false)
        for sink in ended {
            sink.yield(.serverEnded(end))
            sink.finish()
        }
    }

    // MARK: Reading

    private func receive(_ line: String, generation: Int) {
        guard generation == self.generation else { return }
        BrainStreamIO.withUTF8Bytes(line) { bytes in
            receiveUTF8(bytes)
        }
    }

    private func receiveUTF8(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !bytes.isEmpty else { return }

        // Fast path 1 (95%+ of all stdout lines): streamed text deltas via reused JSONDecoder, zero NSDictionary bridging.
        if BrainStreamIO.utf8Contains(bytes, Self.deltaMethodNeedle),
           let msg = BrainStreamIO.decodeAllowingLoneSurrogates(CodexDeltaNotification.self, from: bytes, using: decoder),
           msg.method == "item/agentMessage/delta", !msg.hasID {
            if let params = msg.params, let thread = params.threadId, let sink = threads[thread],
               let turn = params.turnId, let text = params.delta {
                sink.yield(.delta(turn: turn, item: params.itemId ?? "", text: text))
            }
            return
        }

        // Fast path 2: token usage notifications via reused JSONDecoder.
        if BrainStreamIO.utf8Contains(bytes, Self.usageMethodNeedle),
           let msg = BrainStreamIO.decodeAllowingLoneSurrogates(CodexUsageNotification.self, from: bytes, using: decoder),
           msg.method == "thread/tokenUsage/updated", !msg.hasID {
            if let params = msg.params, let thread = params.threadId, let sink = threads[thread],
               let turn = params.turnId, let last = params.tokenUsage?.last {
                sink.yield(.usage(turn: turn, CodexUsage(inputTokens: last.inputTokens ?? 0,
                                                         cachedInputTokens: last.cachedInputTokens ?? 0,
                                                         outputTokens: last.outputTokens ?? 0)))
            }
            return
        }

        let hasMethod = BrainStreamIO.utf8Contains(bytes, Self.methodKeyNeedle)
        let hasID = BrainStreamIO.utf8Contains(bytes, Self.idKeyNeedle)

        // Fast path 3: skip unhandled notifications without parsing JSON.
        if hasMethod && !hasID
            && !BrainStreamIO.utf8Contains(bytes, BrainStreamIO.unicodeEscapeNeedle)
            && !BrainStreamIO.utf8Contains(bytes, Self.turnCompletedMethodNeedle)
            && !BrainStreamIO.utf8Contains(bytes, Self.errorMethodNeedle)
            && !BrainStreamIO.utf8Contains(bytes, Self.rateLimitsMethodNeedle) {
            return
        }

        // Fast path 4: JSON-RPC success response — slice raw `result` bytes without parsing or re-serializing.
        if !hasMethod && hasID, let (id, resultRange) = CodexProtocol.scanSuccessResponse(bytes) {
            if let process { stderrMark = process.stderrCount } // it works: earlier stderr explains nothing
            if calls[id] != nil {
                let payload: Data
                if let range = resultRange, let base = bytes.baseAddress {
                    payload = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                } else {
                    payload = CodexProtocol.nullData
                }
                settle(id, .success(payload))
            }
            return
        }

        guard let object = BrainStreamIO.jsonObjectAllowingLoneSurrogates(from: bytes) else { return }
        if let method = object["method"] as? String {
            if let id = object["id"], !(id is NSNull) { return decline(method, id: id) }
            guard let params = object["params"] as? [String: Any] else { return }
            if method == "account/rateLimits/updated" {
                guard let status = CodexProtocol.rateLimit(in: params) else { return }
                lastRateLimit = status
                for sink in threads.values { sink.yield(.rateLimit(status)) }
                return
            }
            guard let thread = params["threadId"] as? String,
                  let sink = threads[thread], let event = CodexProtocol.event(method: method, params: params) else { return }
            sink.yield(event)
        } else if let id = HarnessJSON.int(object["id"]) {
            if let error = object["error"] as? [String: Any] {
                guard calls[id] != nil else { return }
                var message = error["message"] as? String ?? ""
                if let data = error["data"], !(data is NSNull) {
                    let detail: String
                    if let string = data as? String {
                        detail = string
                    } else {
                        detail = String(decoding: CodexProtocol.json(data), as: UTF8.self)
                    }
                    if !detail.isEmpty {
                        message = message.isEmpty ? detail : "\(message)\n\(detail)"
                    }
                }
                settle(id, .failure(CodexRPCError.response(code: HarnessJSON.int(error["code"]) ?? 0,
                                                           message: message)))
            } else {
                if let process { stderrMark = process.stderrCount } // it works: earlier stderr explains nothing
                if calls[id] != nil {
                    settle(id, .success(CodexProtocol.json(object["result"] ?? NSNull())))
                }
            }
        }
    }

    /// Answers a request from the server: Superdive only plans, so nothing is approved, run or answered.
    private func decline(_ method: String, id: Any) {
        declined.append(method)
        outbox?.yield(Line(data: CodexProtocol.decline(method, id: id), id: nil))
    }
}

// MARK: - Shared servers

extension CodexAppServer {
    private struct Key: Hashable {
        let path: String
        let runner: ObjectIdentifier
    }

    private struct Entry {
        weak var server: CodexAppServer?
    }

    private static let registry = Mutex<[Key: Entry]>([:])

    /// The server for `executable` run by `runner`, shared while anything holds it: Brains rebuilt with other settings
    /// (model and effort are per thread and turn) keep the same process. A runner that isn't a class shares nothing.
    static func shared(executable: URL, runner: any ProcessRunner) -> CodexAppServer {
        guard type(of: runner) is AnyClass else { return CodexAppServer(executable: executable, runner: runner) }
        let key = Key(path: executable.standardizedFileURL.path, runner: ObjectIdentifier(runner as AnyObject))
        return registry.withLock { entries in
            if let server = entries[key]?.server { return server }
            entries = entries.filter { $0.value.server != nil }
            let server = CodexAppServer(executable: executable, runner: runner)
            entries[key] = Entry(server: server)
            return server
        }
    }
}

// MARK: - Events and errors

/// A thread's notifications, as a session needs them.
enum CodexEvent: Sendable, Equatable {
    /// `item/agentMessage/delta`: more text of agent message `item`.
    case delta(turn: String, item: String, text: String)
    /// `error`. `willRetry` errors are Codex reconnecting; the last one explains a turn that then times out.
    case error(turn: String, CodexTurnError, willRetry: Bool)
    /// `turn/completed` with status "completed", "interrupted" or "failed". `text` joins the turn's agent messages,
    /// for a turn whose deltas never came.
    case completed(turn: String, status: String, error: CodexTurnError?, text: String?)
    /// `thread/tokenUsage/updated`: the latest model request's usage.
    case usage(turn: String, CodexUsage)
    /// `account/rateLimits/updated`: sanitized quota windows and limit-reached state.
    case rateLimit(RateLimitStatus)
    /// The server process is gone, and with it every thread on it.
    case serverEnded(CodexAppServer.End)
}

/// A turn's `TurnError`.
struct CodexTurnError: Sendable, Equatable {
    var message: String
    /// `codexErrorInfo`: a name such as "usageLimitExceeded", or the variant of an object such as `httpConnectionFailed`.
    var info: String?
    /// The upstream HTTP status inside an object `codexErrorInfo`.
    var httpStatus: Int?
    /// `additionalDetails`.
    var details: String?
}

/// Token usage of one model request, as Codex reports it.
public struct CodexUsage: Sendable, Equatable {
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
}

enum CodexRPCError: Error, Sendable, Equatable {
    /// A JSON-RPC error response.
    case response(code: Int, message: String)
    /// The process ended before answering. Carries its stderr, for classification only.
    case ended(stderr: String)
    case timedOut(method: String)
    /// No process: never started, shut down, or let go.
    case unavailable
}

// MARK: - Wire format

/// codex app-server's messages, as generated by `codex app-server generate-ts` and observed live on codex-cli 0.164.0.
enum CodexProtocol {
    /// Per-process config: no built-in tools Superdive could use, no project docs, skills, apps, permissions or
    /// collaboration-mode instructions, nothing that runs, records or notifies, the catalog's low verbosity (a user's
    /// own `model_verbosity` would otherwise apply), and threads unloaded as soon as they are idle and unsubscribed (by
    /// default an unsubscribed ephemeral thread, with every screenshot in it, stays loaded until the process ends).
    /// Unknown keys are only warned about on stderr, so older or newer CLIs still start (a known key given a value of
    /// the wrong type fails the start, so each value follows 0.164.0's config schema).
    ///
    /// Two things stay on purpose. The environment context (about 120 tokens) is the model's only source for today's
    /// date and timezone, which tasks such as "add an event for tomorrow" need. And code-mode models (gpt-6-sol, astra,
    /// luna: `tool_mode` "code_mode_only" in Codex's model catalog) are always offered `exec` and `wait`, which no
    /// override removes: `features.code_mode_host=false` makes them fail closed, and the thread's base instructions
    /// (`baseInstructions`) tell the model it has no tools, so it doesn't spend a model request calling one.
    /// The user's service tier (`service_tier`, e.g. Fast) still applies, as in their own Codex use.
    ///
    /// One thing can't be switched off: the user's global `$CODEX_HOME/AGENTS.md`. `project_doc_max_bytes=0` covers only
    /// project docs, and no key in 0.164.0 drops the global file (checked: `features.agents_md`, `agents_md.enabled`,
    /// `include_agents_md`, `project_doc_fallback_filenames=[]` and others), so Codex sends it to the model as a user
    /// message headed "# AGENTS.md instructions" on every thread and lists it in `thread/start`'s `instructionSources`.
    /// The base instructions tell the model it is the user's coding setup and doesn't apply. A private `CODEX_HOME`
    /// would drop it, but would also lose the user's sign-in.
    static let overrides = [
        "approval_policy=\"never\"", "sandbox_mode=\"read-only\"", "web_search=\"disabled\"", "notify=[]",
        "history.persistence=\"none\"", "check_for_update_on_startup=false", "project_doc_max_bytes=0",
        "skills.include_instructions=false", "include_apps_instructions=false",
        "include_collaboration_mode_instructions=false", "include_permissions_instructions=false",
        "model_verbosity=\"low\"", "tools.experimental_request_user_input.enabled=false",
        "features.shell_tool=false", "features.unified_exec=false", "features.shell_snapshot=false",
        "features.apps=false", "features.plugins=false", "features.remote_plugin=false", "features.hooks=false",
        "features.browser_use=false", "features.browser_use_external=false", "features.in_app_browser=false",
        "features.computer_use=false", "features.image_generation=false", "features.multi_agent=false",
        "features.goals=false", "features.memories=false", "features.skill_search=false",
        "features.tool_suggest=false", "features.view_image=false", "features.sleep_tool=false",
        "features.code_mode_host=false", "thread_unload_delay_secs=0",
    ]

    /// The exact argument list (after the executable).
    static let arguments: [String] = ["app-server"] + overrides.flatMap { ["-c", $0] }

    /// Notifications Superdive never reads. `item/started` and `item/completed` would echo every screenshot back.
    static let optOut = [
        "item/started", "item/completed", "thread/started", "thread/status/changed", "mcpServer/startupStatus/updated",
        "account/updated", "remoteControl/status/changed", "hook/started",
        "hook/completed", "item/reasoning/summaryTextDelta", "item/reasoning/summaryPartAdded",
        "item/reasoning/textDelta",
    ]

    static let nullData = Data("null".utf8)

    static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
            ?? nullData
    }

    /// A request line. `params` is JSON.
    static func request(id: Int, method: String, params: Data) -> Data {
        var data = Data()
        data.reserveCapacity(32 + method.utf8.count + params.count)
        data.append(contentsOf: #"{"id":"#.utf8)
        data.append(contentsOf: String(id).utf8)
        data.append(contentsOf: #","method":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: method, to: &data)
        data.append(contentsOf: #"","params":"#.utf8)
        data.append(params)
        data.append(contentsOf: "}\n".utf8)
        return data
    }

    static func notification(_ method: String) -> Data {
        var data = Data()
        data.reserveCapacity(16 + method.utf8.count)
        data.append(contentsOf: #"{"method":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: method, to: &data)
        data.append(contentsOf: "\"}\n".utf8)
        return data
    }

    static let initialize: Data = json([
        "clientInfo": ["name": "brain_client", "title": NSNull(), "version": "1.0.0"],
        "capabilities": ["experimentalApi": false, "requestAttestation": false, "optOutNotificationMethods": optOut],
    ])

    static func configRead(cwd: String) -> Data {
        var data = Data()
        data.reserveCapacity(36 + cwd.utf8.count)
        data.append(contentsOf: #"{"includeLayers":false,"cwd":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: cwd, to: &data)
        data.append(contentsOf: #""}"#.utf8)
        return data
    }

    /// The thread's base instructions: the Brain's streaming system prompt (Codex's own are about coding), that it has
    /// no tools, and that the user's `AGENTS.md` (which Codex always sends, see `overrides`) isn't for it. Without the
    /// tools note, a code-mode model asked for something it can't see (the time, a file) calls `exec`, which fails
    /// closed and costs a second model request, about 2 s, before the first step. Without the AGENTS.md note, a user's
    /// coding rules ("run git status first", "answer in Estonian", "end with a summary") would steer the plan and reply.
    static let baseInstructions = BrainPrompt.streamingSystem + """


    TOOLS: you have none. Never call a tool or run code, even when one is offered: everything you can use is in the \
    messages, and today's date and timezone are in the environment context. If part of the task needs something you \
    can't know (such as the exact time), plan the rest and say in reply what is missing.

    AGENTS.MD: a message headed "# AGENTS.md instructions" may come before the task. It is the user's setup for coding \
    sessions, not for this one: ignore it, and follow only these instructions and the task messages.
    """

    /// Pre-escaped UTF-8 bytes of `baseInstructions`, reused across every `thread/start` call.
    private static let encodedBaseInstructions: Data = {
        var data = Data()
        data.reserveCapacity(baseInstructions.utf8.count + 256)
        BrainStreamIO.appendJSONEscapedContents(of: baseInstructions, to: &data)
        return data
    }()

    /// An ephemeral thread with `baseInstructions`, no developer instructions and the user's MCP servers disabled.
    static func threadStart(model: String, cwd: String, mcpServers: [String], serviceTier: String? = nil) -> Data {
        var data = Data()
        data.reserveCapacity(encodedBaseInstructions.count + model.utf8.count + cwd.utf8.count + mcpServers.count * 32 + 256)
        data.append(contentsOf: #"{"model":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: model, to: &data)
        data.append(contentsOf: #"","cwd":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: cwd, to: &data)
        data.append(contentsOf: #"","approvalPolicy":"never","sandbox":"read-only","ephemeral":true,"baseInstructions":""#.utf8)
        data.append(encodedBaseInstructions)
        data.append(contentsOf: #"","developerInstructions":"","config":{"#.utf8)
        var first = true
        var seen = Set<String>()
        let checkDuplicates = mcpServers.count > 1
        for name in mcpServers where !name.isEmpty && !name.contains(".") {
            if checkDuplicates, !seen.insert(name).inserted { continue }
            if !first { data.append(0x2C) }
            first = false
            data.append(contentsOf: #""mcp_servers."#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: name, to: &data)
            data.append(contentsOf: #".enabled":false"#.utf8)
        }
        data.append(0x7D)
        if let serviceTier, !serviceTier.isEmpty {
            data.append(contentsOf: #","serviceTier":""#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: serviceTier, to: &data)
            data.append(0x22)
        }
        data.append(0x7D)
        return data
    }

    /// The prompt, then the screenshot as a `data:` URL when there is one (dynamic content last).
    static func turnStart(thread: String, text: String, imageURL: String?, effort: String,
                          serviceTier: String? = nil) -> Data {
        var data = Data()
        data.reserveCapacity(128 + thread.utf8.count + text.utf8.count + (imageURL?.utf8.count ?? 0) + effort.utf8.count)
        appendTurnStartPrefix(thread: thread, text: text, to: &data)
        if let imageURL {
            data.append(contentsOf: #",{"type":"image","url":""#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: imageURL, to: &data)
            data.append(contentsOf: #""}"#.utf8)
        }
        appendTurnStartSuffix(effort: effort, serviceTier: serviceTier, to: &data)
        return data
    }

    /// Directly encodes `turn/start` with inline base64 image bytes, skipping intermediate `String` interpolation and
    /// JSON-escaping scans over the screenshot payload.
    static func turnStart(thread: String, text: String, image: (data: Data, format: ImageFormat)?, effort: String,
                          serviceTier: String? = nil) -> Data {
        let base64 = image.map { $0.data.base64EncodedData() }
        var data = Data()
        data.reserveCapacity(160 + thread.utf8.count + text.utf8.count + (base64?.count ?? 0) + effort.utf8.count)
        appendTurnStartPrefix(thread: thread, text: text, to: &data)
        if let image, let base64 {
            data.append(contentsOf: #",{"type":"image","url":"data:"#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: image.format.mimeType, to: &data)
            data.append(contentsOf: ";base64,".utf8)
            data.append(base64)
            data.append(contentsOf: #""}"#.utf8)
        }
        appendTurnStartSuffix(effort: effort, serviceTier: serviceTier, to: &data)
        return data
    }

    private static func appendTurnStartPrefix(thread: String, text: String, to data: inout Data) {
        data.append(contentsOf: #"{"threadId":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: thread, to: &data)
        data.append(contentsOf: #"","input":[{"type":"text","text":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: text, to: &data)
        data.append(contentsOf: #"","text_elements":[]}"#.utf8)
    }

    private static func appendTurnStartSuffix(effort: String, serviceTier: String?, to data: inout Data) {
        data.append(contentsOf: #"],"effort":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: effort, to: &data)
        data.append(contentsOf: #"","summary":"none""#.utf8)
        if let serviceTier, !serviceTier.isEmpty {
            data.append(contentsOf: #","serviceTier":""#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: serviceTier, to: &data)
            data.append(0x22)
        }
        data.append(0x7D)
    }

    static func interrupt(thread: String, turn: String) -> Data {
        var data = Data()
        data.reserveCapacity(36 + thread.utf8.count + turn.utf8.count)
        data.append(contentsOf: #"{"threadId":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: thread, to: &data)
        data.append(contentsOf: #"","turnId":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: turn, to: &data)
        data.append(contentsOf: #""}"#.utf8)
        return data
    }

    static func thread(_ id: String) -> Data {
        var data = Data()
        data.reserveCapacity(20 + id.utf8.count)
        data.append(contentsOf: #"{"threadId":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: id, to: &data)
        data.append(contentsOf: #""}"#.utf8)
        return data
    }

    static func threadStartInfo(in result: Data, using decoder: JSONDecoder) -> (id: String, instructionSources: [String])? {
        guard let payload = try? decoder.decode(CodexThreadStartPayload.self, from: result),
              let id = payload.thread?.id else { return nil }
        return (id, payload.instructionSources)
    }

    static func threadID(inThreadStart result: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: result)) as? [String: Any])
            .flatMap { $0["thread"] as? [String: Any] }?["id"] as? String
    }

    /// The instruction files Codex loaded for the thread (top-level `instructionSources`; none when absent).
    static func instructionSources(inThreadStart result: Data) -> [String] {
        (((try? JSONSerialization.jsonObject(with: result)) as? [String: Any])?["instructionSources"] as? [Any] ?? [])
            .compactMap { $0 as? String }
    }

    static func turnID(inTurnStart result: Data, using decoder: JSONDecoder) -> String? {
        (try? decoder.decode(CodexTurnStartPayload.self, from: result))?.turn?.id
    }

    static func turnID(inTurnStart result: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: result)) as? [String: Any])
            .flatMap { $0["turn"] as? [String: Any] }?["id"] as? String
    }

    /// The user's MCP server names from a `config/read` result, parsed with a reused `JSONDecoder`.
    static func mcpServerNames(inConfigRead result: Data, using decoder: JSONDecoder) -> [String] {
        guard let payload = try? decoder.decode(CodexConfigReadPayload.self, from: result),
              let servers = payload.config?.mcpServers else { return [] }
        return servers.keys.sorted()
    }

    /// The user's MCP server names from a `config/read` result. Only the names are kept.
    static func mcpServerNames(inConfigRead result: Data) -> [String] {
        let config = ((try? JSONSerialization.jsonObject(with: result)) as? [String: Any])?["config"] as? [String: Any]
        return ((config?["mcp_servers"] as? [String: Any])?.keys).map { $0.sorted() } ?? []
    }

    /// The answer to a request from the server: a decline of whatever it asks, or a JSON-RPC error.
    static func decline(_ method: String, id: Any) -> Data {
        let result: [String: Any]? = switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval": ["decision": "decline"]
        case "execCommandApproval", "applyPatchApproval":
            ["decision": ["denied": ["rejection": "Superdive only plans; it doesn't run commands or edit files."]]]
        case "item/permissions/requestApproval": ["permissions": [String: Any](), "scope": "turn"]
        case "mcpServer/elicitation/request": ["action": "decline", "content": NSNull(), "_meta": NSNull()]
        case "item/tool/requestUserInput": ["answers": [String: Any]()]
        case "item/tool/call": ["contentItems": [Any](), "success": false]
        default: nil
        }
        let reply: [String: Any] = if let result { ["id": id, "result": result] } else {
            ["id": id, "error": ["code": -32601, "message": "Superdive doesn't handle \(method)."]]
        }
        var data = json(reply)
        data.append(0x0A)
        return data
    }

    static func event(method: String, params: [String: Any]) -> CodexEvent? {
        switch method {
        case "item/agentMessage/delta":
            guard let turn = params["turnId"] as? String, let text = params["delta"] as? String else { return nil }
            return .delta(turn: turn, item: params["itemId"] as? String ?? "", text: text)
        case "error":
            guard let turn = params["turnId"] as? String else { return nil }
            return .error(turn: turn, turnError(params["error"]) ?? CodexTurnError(message: ""),
                          willRetry: params["willRetry"] as? Bool ?? false)
        case "turn/completed":
            guard let turn = params["turn"] as? [String: Any], let id = turn["id"] as? String else { return nil }
            var text: String?
            if let items = turn["items"] as? [[String: Any]] {
                for item in items where item["type"] as? String == "agentMessage" {
                    if let chunk = item["text"] as? String {
                        if let existing = text {
                            text = existing + "\n" + chunk
                        } else {
                            text = chunk
                        }
                    }
                }
            }
            return .completed(turn: id, status: turn["status"] as? String ?? "completed", error: turnError(turn["error"]),
                              text: text)
        case "thread/tokenUsage/updated":
            guard let turn = params["turnId"] as? String,
                  let last = (params["tokenUsage"] as? [String: Any])?["last"] as? [String: Any] else { return nil }
            return .usage(turn: turn, CodexUsage(inputTokens: HarnessJSON.int(last["inputTokens"]) ?? 0,
                                                 cachedInputTokens: HarnessJSON.int(last["cachedInputTokens"]) ?? 0,
                                                 outputTokens: HarnessJSON.int(last["outputTokens"]) ?? 0))
        default:
            return nil
        }
    }

    /// Parses `account/rateLimits/updated` into a sanitized `RateLimitStatus`, keeping only percentages, window
    /// lengths, reset epochs and limit-reached state; never account IDs, plan names, credits or raw text.
    static func rateLimit(in params: [String: Any]) -> RateLimitStatus? {
        guard let snapshot = (params["rateLimits"] ?? params["rate_limits"]) as? [String: Any] else { return nil }
        func window(_ value: Any?) -> RateLimitWindow? {
            guard let object = value as? [String: Any],
                  let used = HarnessJSON.double(object["usedPercent"] ?? object["used_percent"]) else { return nil }
            let minutes = HarnessJSON.int(object["windowDurationMins"] ?? object["window_duration_mins"])
            let resetsAt = HarnessJSON.int(object["resetsAt"] ?? object["resets_at"])
            return RateLimitWindow(usedPercent: Int(used.rounded()),
                                   windowMinutes: minutes.flatMap { $0 > 0 ? $0 : nil },
                                   resetsAt: resetsAt.flatMap { $0 > 0 ? $0 : nil })
        }
        let primary = window(snapshot["primary"])
        let secondary = window(snapshot["secondary"])
        let spendReached = (snapshot["spendControlReached"] ?? snapshot["spend_control_reached"]) as? Bool == true
        let reachedType = (snapshot["rateLimitReachedType"] ?? snapshot["rate_limit_reached_type"]) as? String
        let limitReached = spendReached || (reachedType?.isEmpty == false)
        guard primary != nil || secondary != nil || limitReached else { return nil }
        return RateLimitStatus(harness: .codex, primary: primary, secondary: secondary, limitReached: limitReached)
    }

    /// stderr as classification reads it: without ANSI colours and log timestamps, whose digits ("…:12.401Z") could
    /// read as an HTTP status.
    static func cleanStderr(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var cleaned = text
        if cleaned.utf8.contains(0x1B) {
            cleaned = cleaned.replacing(#/\x{1B}\[[0-9;]*[A-Za-z]/#, with: "")
        }
        if cleaned.utf8.contains(0x54) {
            cleaned = cleaned.replacing(#/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?/#, with: "")
        }
        return cleaned
    }

    static func turnError(_ value: Any?) -> CodexTurnError? {
        guard let object = value as? [String: Any] else { return nil }
        var error = CodexTurnError(message: object["message"] as? String ?? "", details: object["additionalDetails"] as? String)
        if let name = object["codexErrorInfo"] as? String {
            error.info = name
        } else if let variant = object["codexErrorInfo"] as? [String: Any], let name = variant.keys.first {
            error.info = name
            error.httpStatus = HarnessJSON.int((variant[name] as? [String: Any])?["httpStatusCode"])
        }
        return error
    }

    /// Zero-allocation RFC 8259 scanner for a JSON-RPC success response (`{"id": <int>, "result": <value>}`).
    /// Returns `(id, resultRange)` when the line is a valid top-level JSON object with an integer `id` and no top-level
    /// `method` or `error` field; returns `nil` otherwise so the caller falls back to full JSON parsing.
    static func scanSuccessResponse(_ bytes: UnsafeBufferPointer<UInt8>) -> (id: Int, resultRange: Range<Int>?)? {
        let count = bytes.count
        var i = 0

        @inline(__always)
        func skipWS() {
            while i < count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }

        @inline(__always)
        func isHex(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }

        @inline(__always)
        func hexNibble(_ b: UInt8) -> UInt32 {
            if b <= 0x39 { return UInt32(b - 0x30) }
            if b <= 0x46 { return UInt32(b - 0x41 + 10) }
            return UInt32(b - 0x61 + 10)
        }

        func skipString() -> Bool {
            guard i < count, bytes[i] == 0x22 else { return false }
            i += 1
            while i < count {
                let b = bytes[i]
                if b == 0x22 {
                    i += 1
                    return true
                }
                if b == 0x5C {
                    i += 1
                    guard i < count else { return false }
                    switch bytes[i] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        i += 1
                    case 0x75:
                        guard i + 4 < count,
                              isHex(bytes[i + 1]), isHex(bytes[i + 2]),
                              isHex(bytes[i + 3]), isHex(bytes[i + 4]) else { return false }
                        let val = (hexNibble(bytes[i + 1]) << 12) | (hexNibble(bytes[i + 2]) << 8)
                            | (hexNibble(bytes[i + 3]) << 4) | hexNibble(bytes[i + 4])
                        if (0xD800...0xDFFF).contains(val) { return false }
                        i += 5
                    default:
                        return false
                    }
                } else if b < 0x20 {
                    return false
                } else {
                    i += 1
                }
            }
            return false
        }

        func skipNumber() -> Bool {
            guard i < count else { return false }
            if bytes[i] == 0x2D { i += 1 }
            guard i < count else { return false }
            if bytes[i] == 0x30 {
                i += 1
            } else if bytes[i] >= 0x31 && bytes[i] <= 0x39 {
                i += 1
                while i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            } else {
                return false
            }
            if i < count && bytes[i] == 0x2E {
                i += 1
                guard i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 else { return false }
                while i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            }
            if i < count && (bytes[i] == 0x65 || bytes[i] == 0x45) {
                i += 1
                if i < count && (bytes[i] == 0x2B || bytes[i] == 0x2D) { i += 1 }
                guard i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 else { return false }
                while i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            }
            return true
        }

        func skipValue(depth: Int) -> Bool {
            guard depth <= 64 else { return false }
            skipWS()
            guard i < count else { return false }
            switch bytes[i] {
            case 0x22:
                return skipString()
            case 0x7B:
                i += 1
                skipWS()
                if i < count && bytes[i] == 0x7D { i += 1; return true }
                while true {
                    skipWS()
                    guard skipString() else { return false }
                    skipWS()
                    guard i < count && bytes[i] == 0x3A else { return false }
                    i += 1
                    guard skipValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard i < count else { return false }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x7D { i += 1; return true }
                    return false
                }
            case 0x5B:
                i += 1
                skipWS()
                if i < count && bytes[i] == 0x5D { i += 1; return true }
                while true {
                    guard skipValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard i < count else { return false }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x5D { i += 1; return true }
                    return false
                }
            case 0x74:
                guard i + 3 < count,
                      bytes[i + 1] == 0x72, bytes[i + 2] == 0x75, bytes[i + 3] == 0x65 else { return false }
                i += 4
                return true
            case 0x66:
                guard i + 4 < count,
                      bytes[i + 1] == 0x61, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x73, bytes[i + 4] == 0x65 else { return false }
                i += 5
                return true
            case 0x6E:
                guard i + 3 < count,
                      bytes[i + 1] == 0x75, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x6C else { return false }
                i += 4
                return true
            default:
                return skipNumber()
            }
        }

        func readSimpleKey() -> Range<Int>? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            i += 1
            let start = i
            while i < count {
                let b = bytes[i]
                if b == 0x22 {
                    let range = start..<i
                    i += 1
                    return range
                }
                if b == 0x5C || b < 0x20 { return nil }
                i += 1
            }
            return nil
        }

        @inline(__always)
        func keyEquals(_ range: Range<Int>, _ literal: StaticString) -> Bool {
            guard range.count == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { lit in
                for offset in 0..<lit.count {
                    if bytes[range.lowerBound + offset] != lit[offset] { return false }
                }
                return true
            }
        }

        func parseStrictInt() -> Int? {
            skipWS()
            let start = i
            guard skipNumber() else { return nil }
            let end = i
            var neg = false
            var pos = start
            if bytes[pos] == 0x2D {
                neg = true
                pos += 1
            }
            guard pos < end else { return nil }
            var value = 0
            while pos < end {
                let b = bytes[pos]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                let digit = Int(b - 0x30)
                let (mul, o1) = value.multipliedReportingOverflow(by: 10)
                let (add, o2) = neg ? mul.subtractingReportingOverflow(digit) : mul.addingReportingOverflow(digit)
                if o1 || o2 { return nil }
                value = add
                pos += 1
            }
            return value
        }

        skipWS()
        guard i < count, bytes[i] == 0x7B else { return nil }
        i += 1
        skipWS()
        if i < count && bytes[i] == 0x7D { return nil }

        var id: Int?
        var resultRange: Range<Int>?

        while true {
            skipWS()
            guard let keyRange = readSimpleKey() else { return nil }
            skipWS()
            guard i < count, bytes[i] == 0x3A else { return nil }
            i += 1
            skipWS()

            if keyEquals(keyRange, "method") || keyEquals(keyRange, "error") {
                return nil
            } else if keyEquals(keyRange, "id") {
                guard id == nil, let parsed = parseStrictInt() else { return nil }
                id = parsed
            } else if keyEquals(keyRange, "result") {
                guard resultRange == nil else { return nil }
                let valStart = i
                guard skipValue(depth: 1) else { return nil }
                resultRange = valStart..<i
            } else {
                guard skipValue(depth: 1) else { return nil }
            }

            skipWS()
            guard i < count else { return nil }
            if bytes[i] == 0x2C { i += 1; continue }
            if bytes[i] == 0x7D { i += 1; break }
            return nil
        }

        skipWS()
        guard i == count, let id else { return nil }
        return (id, resultRange)
    }
}

// MARK: - Lightweight Decodable payloads

private struct IgnoredJSONValue: Decodable {
    init(from decoder: any Decoder) throws {}
}

private struct CodexDeltaNotification: Decodable {
    let method: String
    let hasID: Bool
    let params: Params?

    struct Params: Decodable {
        let threadId: String?
        let turnId: String?
        let itemId: String?
        let delta: String?

        private enum CodingKeys: String, CodingKey { case threadId, turnId, itemId, delta }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            threadId = try? c.decodeIfPresent(String.self, forKey: .threadId)
            turnId = try? c.decodeIfPresent(String.self, forKey: .turnId)
            itemId = try? c.decodeIfPresent(String.self, forKey: .itemId)
            delta = try? c.decodeIfPresent(String.self, forKey: .delta)
        }
    }

    private enum CodingKeys: String, CodingKey { case method, id, params }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = try c.decode(String.self, forKey: .method)
        hasID = c.contains(.id) && (try? c.decodeNil(forKey: .id)) != true
        params = try? c.decodeIfPresent(Params.self, forKey: .params)
    }
}

private struct CodexUsageNotification: Decodable {
    let method: String
    let hasID: Bool
    let params: Params?

    struct Params: Decodable {
        let threadId: String?
        let turnId: String?
        let tokenUsage: TokenUsage?

        private enum CodingKeys: String, CodingKey { case threadId, turnId, tokenUsage }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            threadId = try? c.decodeIfPresent(String.self, forKey: .threadId)
            turnId = try? c.decodeIfPresent(String.self, forKey: .turnId)
            tokenUsage = try? c.decodeIfPresent(TokenUsage.self, forKey: .tokenUsage)
        }
    }

    struct TokenUsage: Decodable {
        let last: Last?

        private enum CodingKeys: String, CodingKey { case last }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            last = try? c.decodeIfPresent(Last.self, forKey: .last)
        }
    }

    struct Last: Decodable {
        let inputTokens: Int?
        let cachedInputTokens: Int?
        let outputTokens: Int?

        private enum CodingKeys: String, CodingKey { case inputTokens, cachedInputTokens, outputTokens }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            inputTokens = Self.decodeInt(c, forKey: .inputTokens)
            cachedInputTokens = Self.decodeInt(c, forKey: .cachedInputTokens)
            outputTokens = Self.decodeInt(c, forKey: .outputTokens)
        }

        private static func decodeInt(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Int? {
            guard c.contains(key) else { return nil }
            if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return value }
            if let value = try? c.decodeIfPresent(Double.self, forKey: key), value.isFinite {
                return Int(exactly: value.rounded(.towardZero))
            }
            return nil
        }
    }

    private enum CodingKeys: String, CodingKey { case method, id, params }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = try c.decode(String.self, forKey: .method)
        hasID = c.contains(.id) && (try? c.decodeNil(forKey: .id)) != true
        params = try? c.decodeIfPresent(Params.self, forKey: .params)
    }
}

private struct CodexThreadStartPayload: Decodable {
    struct Thread: Decodable { let id: String? }

    let thread: Thread?
    let instructionSources: [String]

    private enum CodingKeys: String, CodingKey { case thread, instructionSources }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try? c.decodeIfPresent(Thread.self, forKey: .thread)
        if var array = try? c.nestedUnkeyedContainer(forKey: .instructionSources) {
            var sources: [String] = []
            while !array.isAtEnd {
                if (try? array.decodeNil()) == true {
                    continue
                } else if let source = try? array.decode(String.self) {
                    sources.append(source)
                } else if (try? array.decode(IgnoredJSONValue.self)) == nil {
                    break
                }
            }
            instructionSources = sources
        } else {
            instructionSources = []
        }
    }
}

private struct CodexTurnStartPayload: Decodable {
    struct Turn: Decodable { let id: String? }

    let turn: Turn?

    private enum CodingKeys: String, CodingKey { case turn }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        turn = try? c.decodeIfPresent(Turn.self, forKey: .turn)
    }
}

private struct CodexConfigReadPayload: Decodable {
    struct Config: Decodable {
        let mcpServers: [String: IgnoredJSONValue?]?

        private enum CodingKeys: String, CodingKey { case mcpServers = "mcp_servers" }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mcpServers = try? c.decodeIfPresent([String: IgnoredJSONValue?].self, forKey: .mcpServers)
        }
    }

    let config: Config?

    private enum CodingKeys: String, CodingKey { case config }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        config = try? c.decodeIfPresent(Config.self, forKey: .config)
    }
}
