import CoreGraphics
import Foundation
import Synchronization

/// Events streamed for one ACP session from `AntigravityACPServer`.
enum AntigravityACPEvent: Sendable, Equatable {
    case textDelta(String)
    case usage(BrainUsage)
    /// Delivered strictly FIFO after every `textDelta` that preceded `session/prompt`'s response on stdout.
    case promptCompleted(usage: BrainUsage?)
    case promptFailed(AntigravityACPError)
    case serverEnded(AntigravityACPServer.End)
}

/// Errors raised by `AntigravityACPServer` JSON-RPC calls.
enum AntigravityACPError: Error, Sendable, Equatable {
    case unavailable
    case response(code: Int, message: String)
    case ended(stderr: String)
    case timedOut(method: String)
}

/// Parsed incoming JSON-RPC 2.0 frame from `agy acp`.
enum AntigravityACPMessage: Equatable {
    case response(id: Int, result: Data)
    case error(id: Int?, code: Int, message: String)
    case serverRequest(id: AnyHashableSendable, method: String)
    case textDelta(sessionID: String, text: String)
    case usage(sessionID: String, usage: BrainUsage)
    case ignored
}

/// Wrapper for JSON-RPC request IDs (Int or String) received from an ACP server.
struct AnyHashableSendable: Sendable, Equatable {
    enum Raw: Sendable, Equatable {
        case int(Int)
        case string(String)
    }

    let raw: Raw

    var jsonValue: Any {
        switch raw {
        case .int(let value): value
        case .string(let value): value
        }
    }
}

/// Pure JSON-RPC 2.0 encoding and decoding for the Antigravity Agent Client Protocol (`agy acp`).
enum AntigravityACPProtocol {
    static let arguments = ["acp"]
    static let protocolVersion = 1

    static func initializeRequest(id: Int) -> Data {
        encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": [
                "protocolVersion": protocolVersion,
                "clientCapabilities": [String: Any](),
                "clientInfo": [
                    "name": "Superdive",
                    "version": "1.0",
                ],
            ] as [String: Any],
        ])
    }

    static func sessionNewRequest(id: Int, cwd: String) -> Data {
        encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/new",
            "params": [
                "cwd": cwd,
                "mcpServers": [Any](),
            ] as [String: Any],
        ])
    }

    static func setModelRequest(id: Int, sessionID: String, model: String) -> Data {
        encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/set_model",
            "params": [
                "sessionId": sessionID,
                "modelId": model,
            ],
        ])
    }

    static func setConfigOptionRequest(id: Int, sessionID: String, configID: String, value: String) -> Data {
        encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/set_config_option",
            "params": [
                "sessionId": sessionID,
                "configId": configID,
                "value": value,
            ],
        ])
    }

    /// Multimodal ACP `session/prompt` request with text and optional inline JPEG/PNG screenshot block.
    static func promptRequest(id: Int, sessionID: String, text: String,
                              image: (data: Data, mimeType: String)? = nil) -> Data {
        var blocks: [[String: Any]] = [
            ["type": "text", "text": text],
        ]
        if let image, !image.data.isEmpty {
            blocks.append([
                "type": "image",
                "data": image.data.base64EncodedString(),
                "mimeType": image.mimeType,
            ])
        }
        return encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/prompt",
            "params": [
                "sessionId": sessionID,
                "prompt": blocks,
            ] as [String: Any],
        ])
    }

    static func cancelNotification(sessionID: String) -> Data {
        encodeLine([
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": [
                "sessionId": sessionID,
            ],
        ])
    }

    /// JSON-RPC error reply declining any server-initiated tool, filesystem, terminal, or permission call.
    static func declineErrorResponse(id: AnyHashableSendable, method: String) -> Data {
        encodeLine([
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "error": [
                "code": -32601,
                "message": "Client tools are disabled during Superdive planning (\(method)).",
            ] as [String: Any],
        ])
    }

    static func parseMessage(_ data: Data) -> AntigravityACPMessage {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .ignored
        }

        // Server-initiated request (has both `method` and `id`).
        if let method = object["method"] as? String, let rawID = object["id"], !(rawID is NSNull) {
            if let intID = HarnessJSON.int(rawID) {
                return .serverRequest(id: AnyHashableSendable(raw: .int(intID)), method: method)
            }
            if let stringID = rawID as? String {
                return .serverRequest(id: AnyHashableSendable(raw: .string(stringID)), method: method)
            }
            return .ignored
        }

        // JSON-RPC response or error matching one of our integer request IDs.
        if let id = HarnessJSON.int(object["id"]) {
            if let error = object["error"] as? [String: Any] {
                let code = HarnessJSON.int(error["code"]) ?? -1
                let message = (error["message"] as? String) ?? "ACP request failed."
                return .error(id: id, code: code, message: message)
            }
            if let result = object["result"] {
                let resultData = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
                return .response(id: id, result: resultData)
            }
            return .response(id: id, result: Data("{}".utf8))
        }

        // Notification (`session/update`).
        guard let method = object["method"] as? String else { return .ignored }
        if method == "session/update",
           let params = object["params"] as? [String: Any],
           let sessionID = params["sessionId"] as? String, !sessionID.isEmpty,
           let update = params["update"] as? [String: Any] {
            let kind = (update["sessionUpdate"] as? String) ?? ""
            if kind == "agent_message_chunk" || kind == "agent_output_chunk" {
                if let text = extractChunkText(from: update), !text.isEmpty {
                    return .textDelta(sessionID: sessionID, text: text)
                }
            }
            if let usage = extractUsage(from: update) {
                return .usage(sessionID: sessionID, usage: usage)
            }
        }
        return .ignored
    }

    static func parseInitializeResult(_ data: Data) -> (version: String?, supportsImages: Bool) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, true)
        }
        let version = (object["agentInfo"] as? [String: Any])?["version"] as? String
        let caps = object["agentCapabilities"] as? [String: Any]
        let promptCaps = caps?["promptCapabilities"] as? [String: Any]
        let supportsImages = (promptCaps?["image"] as? Bool) ?? true
        return (version, supportsImages)
    }

    static func parseSessionID(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["sessionId"] as? String, !id.isEmpty else {
            return nil
        }
        return id
    }

    static func parsePromptUsage(_ data: Data) -> BrainUsage? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return extractUsage(from: object)
    }

    private static func extractChunkText(from update: [String: Any]) -> String? {
        if let direct = update["text"] as? String { return direct }
        if let content = update["content"] as? [String: Any] {
            if let type = content["type"] as? String, type != "text" { return nil }
            return content["text"] as? String
        }
        if let blocks = update["content"] as? [[String: Any]] {
            let joined = blocks.compactMap { block -> String? in
                if let type = block["type"] as? String, type != "text" { return nil }
                return block["text"] as? String
            }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private static func extractUsage(from container: [String: Any]) -> BrainUsage? {
        let usageObject = (container["usage"] as? [String: Any])
            ?? (container["tokenUsage"] as? [String: Any])
            ?? container
        let input = HarnessJSON.int(usageObject["inputTokens"])
            ?? HarnessJSON.int(usageObject["input_tokens"])
            ?? HarnessJSON.int(usageObject["promptTokens"])
        let output = HarnessJSON.int(usageObject["outputTokens"])
            ?? HarnessJSON.int(usageObject["output_tokens"])
            ?? HarnessJSON.int(usageObject["completionTokens"])
        let cached = HarnessJSON.int(usageObject["cachedInputTokens"])
            ?? HarnessJSON.int(usageObject["cached_input_tokens"])
            ?? HarnessJSON.int(usageObject["cacheReadInputTokens"])
        guard input != nil || output != nil || cached != nil else { return nil }
        return BrainUsage(inputTokens: input ?? 0, outputTokens: output ?? 0, cachedInputTokens: cached ?? 0)
    }

    private static func encodeLine(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }
}

/// One long-lived `agy acp` subprocess over stdio, shared by Antigravity Brain sessions during the app run.
///
/// Implements the documented Agent Client Protocol (JSON-RPC 2.0 over stdin/stdout): `initialize`, `session/new`,
/// best-effort `session/set_model` & `session/set_config_option` (`thought_level`), multimodal `session/prompt`
/// (text + JPEG screenshot), live `session/update` (`agent_message_chunk`) streaming, and `session/cancel`.
/// Any server-initiated tool/fs/terminal/permission request is declined automatically so the Brain plans only.
public actor AntigravityACPServer {
    enum End: Sendable, Equatable {
        case shutdown
        case died(stderr: String)
        case unresponsive
    }

    private struct Line: Sendable {
        let data: Data
        let id: Int?
    }

    private let executable: URL
    private let runner: any ProcessRunner
    private let handshakeTimeout: Duration

    private var process: (any RunningProcess)?
    private var workspace: HarnessWorkspace?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var outbox: AsyncStream<Line>.Continuation?
    private var launching: Task<Void, any Error>?
    private var generation = 0
    private var nextID = 0
    private var calls: [Int: CheckedContinuation<Data, any Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var promptCalls: [Int: String] = [:]
    private var sessions: [String: AsyncStream<AntigravityACPEvent>.Continuation] = [:]
    private var stderrMark = 0

    private(set) var launches = 0
    private(set) var agentVersion: String?
    private(set) var supportsImages = true
    private(set) var declinedMethods: [String] = []

    static let maxOutputBytes = 1 << 30
    static let stderrTailBytes = 64 * 1024
    static let processTimeout: Duration = .seconds(10 * 365 * 24 * 3600)

    init(executable: URL, runner: any ProcessRunner, handshakeTimeout: Duration = .seconds(30)) {
        self.executable = executable
        self.runner = runner
        self.handshakeTimeout = handshakeTimeout
    }

    isolated deinit {
        reader?.cancel()
        outbox?.finish()
        writer?.cancel()
        process?.closeStdin()
        process?.terminate()
        workspace?.remove()
        for sink in sessions.values { sink.finish() }
    }

    var isRunning: Bool { launching == nil && process?.isRunning == true }

    func ready() async throws {
        if launching == nil, process?.isRunning != true {
            launching = Task { try await self.launch() }
        }
        guard let launching else { return }
        let (started, start) = AsyncThrowingStream.makeStream(of: Void.self)
        Task {
            do { try await launching.value; start.finish() } catch { start.finish(throwing: error) }
        }
        for try await _ in started {}
        try Task.checkCancellation()
    }

    func shutdown() {
        launching?.cancel()
        if let process { letGo(process, end: .shutdown) }
    }

    func startSession(model: String, effort: String) async throws -> (id: String, events: AsyncStream<AntigravityACPEvent>) {
        try await ready()
        guard let cwd = workspace?.cwd.path else { throw AntigravityACPError.unavailable }
        let generation = self.generation
        let created = try await call(timeout: handshakeTimeout) { id in
            AntigravityACPProtocol.sessionNewRequest(id: id, cwd: cwd)
        }
        guard generation == self.generation else { throw AntigravityACPError.unavailable }
        guard let sessionID = AntigravityACPProtocol.parseSessionID(created) else {
            throw AntigravityACPError.response(code: 0, message: "Antigravity ACP started a session without a sessionId.")
        }
        if !model.isEmpty {
            _ = try? await call(timeout: handshakeTimeout) { id in
                AntigravityACPProtocol.setModelRequest(id: id, sessionID: sessionID, model: model)
            }
        }
        if !effort.isEmpty {
            _ = try? await call(timeout: handshakeTimeout) { id in
                AntigravityACPProtocol.setConfigOptionRequest(id: id, sessionID: sessionID,
                                                              configID: "thought_level", value: effort)
            }
        }
        guard generation == self.generation else { throw AntigravityACPError.unavailable }
        let (events, sink) = AsyncStream.makeStream(of: AntigravityACPEvent.self)
        sessions[sessionID] = sink
        return (sessionID, events)
    }

    /// Sends `session/prompt` and delivers completion strictly FIFO on the session's `events` stream (after all
    /// `textDelta` notifications sent before the JSON-RPC response on stdout).
    func sendPrompt(sessionID: String, text: String, image: (data: Data, mimeType: String)?, timeout: Duration) {
        guard let outbox else {
            sessions[sessionID]?.yield(.promptFailed(.unavailable))
            return
        }
        nextID += 1
        let id = nextID
        let generation = self.generation
        promptCalls[id] = sessionID
        deadlines[id] = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.expired(id, generation: generation)
        }
        let payload = AntigravityACPProtocol.promptRequest(id: id, sessionID: sessionID, text: text, image: image)
        outbox.yield(Line(data: payload, id: id))
    }

    func cancel(sessionID: String) {
        guard let outbox else { return }
        outbox.yield(Line(data: AntigravityACPProtocol.cancelNotification(sessionID: sessionID), id: nil))
    }

    func release(sessionID: String, cancelActive: Bool) {
        guard let sink = sessions.removeValue(forKey: sessionID) else { return }
        sink.finish()
        if cancelActive { cancel(sessionID: sessionID) }
    }

    // MARK: - Process lifecycle

    private func launch() async throws {
        defer { launching = nil }
        if let stale = process { letGo(stale, end: .died(stderr: recentStderr(stale))) }
        let environment = await runner.environment()
        if Task.isCancelled { throw AntigravityACPError.unavailable }
        let workspace = try HarnessWorkspace.make()
        let process: any RunningProcess
        do {
            process = try await runner.start(ProcessRequest(
                executable: executable,
                arguments: AntigravityACPProtocol.arguments,
                environment: environment,
                workingDirectory: workspace.cwd,
                timeout: Self.processTimeout,
                maxOutputBytes: Self.maxOutputBytes,
                stderrTailBytes: Self.stderrTailBytes
            ))
        } catch {
            workspace.remove()
            throw error
        }
        if Task.isCancelled {
            process.closeStdin()
            process.terminate()
            workspace.remove()
            throw AntigravityACPError.unavailable
        }
        generation += 1
        launches += 1
        self.process = process
        self.workspace = workspace
        stderrMark = 0
        startReading(process)
        startWriting(process)
        do {
            let initData = try await call(timeout: handshakeTimeout) { id in
                AntigravityACPProtocol.initializeRequest(id: id)
            }
            let parsed = AntigravityACPProtocol.parseInitializeResult(initData)
            agentVersion = parsed.version
            supportsImages = parsed.supportsImages
        } catch {
            if self.process === process { letGo(process, end: .died(stderr: recentStderr(process))) }
            throw error
        }
    }

    private func call(timeout: Duration?, encode: (Int) -> Data) async throws -> Data {
        guard let outbox else { throw AntigravityACPError.unavailable }
        nextID += 1
        let id = nextID
        let generation = self.generation
        let payload = encode(id)
        if let timeout {
            deadlines[id] = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                await self?.expired(id, generation: generation)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            calls[id] = continuation
            outbox.yield(Line(data: payload, id: id))
        }
    }

    private func settle(_ id: Int, _ result: Result<Data, any Error>) {
        deadlines.removeValue(forKey: id)?.cancel()
        if let sessionID = promptCalls.removeValue(forKey: id) {
            switch result {
            case .success(let data):
                sessions[sessionID]?.yield(.promptCompleted(usage: AntigravityACPProtocol.parsePromptUsage(data)))
            case .failure(let error):
                let acpError = (error as? AntigravityACPError) ?? .unavailable
                sessions[sessionID]?.yield(.promptFailed(acpError))
            }
            return
        }
        calls.removeValue(forKey: id)?.resume(with: result)
    }

    private func expired(_ id: Int, generation: Int) {
        guard calls[id] != nil || promptCalls[id] != nil else { return }
        settle(id, .failure(AntigravityACPError.timedOut(method: "acp")))
        if generation == self.generation, let process { letGo(process, end: .unresponsive) }
    }

    private func startReading(_ process: any RunningProcess) {
        let lines = process.lines
        let generation = self.generation
        reader = Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                await self.receive(line, generation: generation)
            }
            await self?.ended(generation: generation)
        }
    }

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

    private func receive(_ line: String, generation: Int) {
        guard generation == self.generation else { return }
        if let process { stderrMark = process.stderrCount }
        switch AntigravityACPProtocol.parseMessage(Data(line.utf8)) {
        case .response(let id, let result):
            settle(id, .success(result))
        case .error(let id, let code, let message):
            if let id { settle(id, .failure(AntigravityACPError.response(code: code, message: message))) }
        case .serverRequest(let id, let method):
            declinedMethods.append(method)
            outbox?.yield(Line(data: AntigravityACPProtocol.declineErrorResponse(id: id, method: method), id: nil))
        case .textDelta(let sessionID, let text):
            sessions[sessionID]?.yield(.textDelta(text))
        case .usage(let sessionID, let usage):
            sessions[sessionID]?.yield(.usage(usage))
        case .ignored:
            break
        }
    }

    private func writeFailed(_ id: Int, process: any RunningProcess) {
        guard process === self.process else { return }
        settle(id, .failure(AntigravityACPError.ended(stderr: recentStderr(process))))
    }

    private func ended(generation: Int) {
        guard generation == self.generation, let process else { return }
        letGo(process, end: .died(stderr: recentStderr(process)))
    }

    private func recentStderr(_ process: any RunningProcess) -> String {
        let kept = process.stderr()
        let fresh = max(0, min(kept.count, process.stderrCount - stderrMark))
        return String(decoding: kept.suffix(fresh), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func letGo(_ process: any RunningProcess, end: End) {
        self.process = nil
        generation += 1
        reader?.cancel()
        reader = nil
        outbox?.finish()
        outbox = nil
        writer?.cancel()
        writer = nil
        process.closeStdin()
        process.terminate()
        workspace?.remove()
        workspace = nil
        let error: AntigravityACPError = switch end {
        case .shutdown: .unavailable
        case .died(let stderr): .ended(stderr: stderr)
        case .unresponsive: .timedOut(method: "acp")
        }
        for id in Array(calls.keys) + Array(promptCalls.keys) { settle(id, .failure(error)) }
        let active = sessions.values
        sessions = [:]
        for sink in active {
            sink.yield(.serverEnded(end))
            sink.finish()
        }
    }
}

/// One warm, streaming, multimodal Antigravity ACP conversation (`AntigravityBrain.open()`).
public actor AntigravityACPSession: BrainSession {
    public nonisolated let model: String
    public nonisolated let effort: String
    public nonisolated let sessionID: String
    public nonisolated var supportsWarmCarryOver: Bool { true }
    public nonisolated let telemetry: AsyncStream<BrainTelemetry>

    private let server: AntigravityACPServer
    private let events: AsyncStream<AntigravityACPEvent>
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private let timeout: Duration
    private let maxSteps: Int
    private let imageMaxSide: Int
    private var reader: Task<Void, Never>?
    private var closed = false
    private var serverGone = false
    private var failure: SuperdiveError?
    private var turnNumbers = 0
    private var sentTask: String?
    private var sentHistoryCount = 0
    private var sentHeard: String?
    private var sentRouteContext: RouteContext?
    private var recordedTurnUsages: [Int: BrainUsage] = [:]
    private var activeTurn: ActiveTurn?

    private final class ActiveTurn {
        let number: Int
        var continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation?
        var assembler = PlanLineAssembler()
        var fullText = ""
        var steps = 0
        var ended = false
        let imageSize: CGSize?

        init(number: Int, continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation, imageSize: CGSize?) {
            self.number = number
            self.continuation = continuation
            self.imageSize = imageSize
        }
    }

    init(server: AntigravityACPServer, sessionID: String, events: AsyncStream<AntigravityACPEvent>,
         model: String, effort: String, timeout: Duration, maxSteps: Int, imageMaxSide: Int = 1024) {
        self.server = server
        self.events = events
        self.sessionID = sessionID
        self.model = model
        self.effort = effort
        self.timeout = timeout
        self.maxSteps = maxSteps
        self.imageMaxSide = imageMaxSide
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    private func ensureReaderStarted() {
        guard reader == nil, !closed else { return }
        let stream = events
        reader = Task { [weak self] in
            for await event in stream {
                await self?.handle(event)
            }
            await self?.streamEnded()
        }
    }

    isolated deinit {
        reader?.cancel()
        telemetrySink.finish()
        let server = server, id = sessionID
        Task { await server.release(sessionID: id, cancelActive: true) }
    }

    public var isOpen: Bool { !closed && !serverGone && failure == nil }
    public var turnUsages: [Int: BrainUsage] { recordedTurnUsages }

    private final class TurnHandle: Sendable {
        private let flag = Atomic(false)
        var dropped: Bool { flag.load(ordering: .acquiring) }
        func drop() { flag.store(true, ordering: .releasing) }
    }

    public nonisolated func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: PlanEvent.self)
        let handle = TurnHandle()
        continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            handle.drop()
            Task { await self?.cancelActiveTurn() }
        }
        Task { [weak self] in
            guard let self else {
                continuation.finish(throwing: SuperdiveError.brain("Antigravity session ended."))
                return
            }
            await self.runTurn(request, continuation: continuation, handle: handle)
        }
        return stream
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        let active = activeTurn
        activeTurn = nil
        active?.continuation?.finish()
        reader?.cancel()
        reader = nil
        telemetrySink.finish()
        await server.release(sessionID: sessionID, cancelActive: active != nil)
    }

    private func cancelActiveTurn() async {
        guard let turn = activeTurn else { return }
        activeTurn = nil
        turn.continuation?.finish()
        await server.cancel(sessionID: sessionID)
    }

    private func runTurn(_ request: BrainRequest,
                         continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation,
                         handle: TurnHandle) async {
        guard !handle.dropped else {
            continuation.finish()
            return
        }
        if let failure {
            continuation.finish(throwing: failure)
            return
        }
        guard !closed, !serverGone else {
            continuation.finish(throwing: SuperdiveError.brain("Antigravity session closed."))
            return
        }
        ensureReaderStarted()

        turnNumbers += 1
        let turnNumber = turnNumbers
        let isFirst = sentTask == nil
        let supportsImages = await server.supportsImages
        let fitted: (data: Data, mimeType: String, size: CGSize)? = if supportsImages, let frame = request.observation?.frame,
                                                                       !frame.image.isEmpty {
            {
                let maxSide = isFirst ? imageMaxSide : BrainImage.replanMaxSide
                let image = BrainImage.fitted(frame, maxSide: maxSide)
                let mime = image.format == .png ? "image/png" : "image/jpeg"
                return (image.data, mime, image.size)
            }()
        } else {
            nil
        }

        let promptText: String
        if isFirst {
            let user = BrainPrompt.user(for: request, screenshotAttached: fitted != nil, format: .lines, imageSize: fitted?.size)
            promptText = [
                BrainPrompt.streamingSystem,
                "Do not use any tools, do not read or edit files, and do not run commands. Plan only.",
                user,
            ].joined(separator: "\n\n")
            sentTask = request.task
            sentHistoryCount = request.history.count
            sentHeard = request.heard
            sentRouteContext = request.routeContext
        } else {
            let addedHistory = request.history.count > sentHistoryCount
                ? Array(request.history[sentHistoryCount...])
                : []
            let heardChanged = request.heard != sentHeard ? request.heard : nil
            let routeChanged = request.routeContext != sentRouteContext ? request.routeContext : nil
            let taskChanged = request.task != sentTask || request.isFollowUpTask
            promptText = BrainPrompt.followUp(
                for: request,
                newHistory: addedHistory,
                heard: heardChanged,
                taskChanged: taskChanged,
                screenshotAttached: fitted != nil,
                imageSize: fitted?.size,
                routeContext: routeChanged
            )
            sentTask = request.task
            sentHistoryCount = request.history.count
            sentHeard = request.heard
            sentRouteContext = request.routeContext
        }

        let turn = ActiveTurn(number: turnNumber, continuation: continuation, imageSize: fitted?.size)
        activeTurn = turn

        await server.sendPrompt(
            sessionID: sessionID,
            text: promptText,
            image: fitted.map { ($0.data, $0.mimeType) },
            timeout: timeout
        )
    }

    private func handle(_ event: AntigravityACPEvent) {
        switch event {
        case .textDelta(let delta):
            guard let turn = activeTurn, !turn.ended else { return }
            turn.fullText += delta
            for line in turn.assembler.append(delta) {
                consume(line: line, in: turn)
                if turn.ended || activeTurn !== turn { return }
            }
        case .usage(let usage):
            if let turn = activeTurn {
                recordUsage(usage, forTurn: turn.number)
            }
        case .promptCompleted(let usage):
            if let usage, let turn = activeTurn {
                recordUsage(usage, forTurn: turn.number)
            } else if let usage {
                recordUsage(usage, forTurn: turnNumbers)
            }
            if let turn = activeTurn {
                finishTurnAfterPrompt(turn)
            }
        case .promptFailed(let error):
            let mapped = classifyACPError(error)
            if let turn = activeTurn {
                activeTurn = nil
                turn.continuation?.finish(throwing: mapped)
                turn.continuation = nil
            }
        case .serverEnded(let end):
            serverGone = true
            let err: SuperdiveError = switch end {
            case .shutdown: .brain("Antigravity session ended.")
            case .unresponsive: .timeout(HarnessKind.antigravity.label)
            case .died(let stderr):
                HarnessErrors.classify(stderr, kind: .antigravity, model: model, markers: .antigravity)
            }
            failure = err
            if let turn = activeTurn {
                activeTurn = nil
                turn.continuation?.finish(throwing: err)
                turn.continuation = nil
            }
        }
    }

    private func streamEnded() {
        serverGone = true
        if let turn = activeTurn {
            activeTurn = nil
            turn.continuation?.finish(throwing: failure ?? SuperdiveError.brain("Antigravity ACP stream ended."))
            turn.continuation = nil
        }
    }

    private func consume(line: String, in turn: ActiveTurn) {
        do {
            let parsed = try PlanLine.parse(line, index: turn.steps, maxSteps: maxSteps,
                                            kind: .antigravity, imageSize: turn.imageSize)
            switch parsed {
            case .skip:
                break
            case .step(let step):
                turn.steps += 1
                turn.continuation?.yield(.step(step))
            case .end(let reply, let more):
                turn.ended = true
                turn.continuation?.yield(.end(reply: reply, more: more))
                turn.continuation?.finish()
                turn.continuation = nil
                if activeTurn === turn { activeTurn = nil }
            case .plan(let plan):
                for step in plan.steps {
                    turn.steps += 1
                    turn.continuation?.yield(.step(step))
                }
                turn.ended = true
                turn.continuation?.yield(.end(reply: plan.reply, more: plan.more))
                turn.continuation?.finish()
                turn.continuation = nil
                if activeTurn === turn { activeTurn = nil }
            }
        } catch {
            if activeTurn === turn { activeTurn = nil }
            turn.continuation?.finish(throwing: error)
            turn.continuation = nil
        }
    }

    private func finishTurnAfterPrompt(_ turn: ActiveTurn) {
        guard activeTurn === turn, !turn.ended else { return }
        if let tail = turn.assembler.flush() {
            consume(line: tail, in: turn)
            if turn.ended || activeTurn !== turn { return }
        }
        // Fallback: if the model replied with a multi-line JSON object instead of NDJSON lines, parse the whole reply.
        if turn.steps == 0, let object = HarnessJSON.extractObject(turn.fullText),
           let plan = try? PlanDecoding.plan(from: object, kind: .antigravity, maxSteps: maxSteps, imageSize: turn.imageSize) {
            for step in plan.steps {
                turn.continuation?.yield(.step(step))
            }
            turn.ended = true
            turn.continuation?.yield(.end(reply: plan.reply, more: plan.more))
            turn.continuation?.finish()
            turn.continuation = nil
            activeTurn = nil
            return
        }
        activeTurn = nil
        turn.continuation?.finish(throwing: SuperdiveError.invalidOutput("Antigravity's answer ended without its end line."))
        turn.continuation = nil
    }

    private func recordUsage(_ usage: BrainUsage, forTurn turnNumber: Int) {
        recordedTurnUsages[turnNumber] = usage
        telemetrySink.yield(.usage(usage))
    }

    private func classifyACPError(_ error: any Error) -> SuperdiveError {
        if let superdive = error as? SuperdiveError { return superdive }
        switch error {
        case AntigravityACPError.timedOut:
            return .timeout(HarnessKind.antigravity.label)
        case AntigravityACPError.response(_, let message):
            return HarnessErrors.classify(message, kind: .antigravity, model: model, markers: .antigravity)
        case AntigravityACPError.ended(let stderr):
            return HarnessErrors.classify(stderr, kind: .antigravity, model: model, markers: .antigravity)
        case AntigravityACPError.unavailable:
            return .brain("Antigravity ACP server isn't running.")
        default:
            return HarnessErrors.map(error, kind: .antigravity) as? SuperdiveError
                ?? .brain("Antigravity stopped without a plan.")
        }
    }
}
