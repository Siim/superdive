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

    /// Multimodal ACP `session/prompt` request with text and optional inline JPEG/PNG screenshot block, assembled
    /// directly into a single pre-sized buffer without an intermediate base64 `String` or JSON-escaping scan.
    static func promptRequest(id: Int, sessionID: String, text: String,
                              image: (data: Data, mimeType: String)? = nil) -> Data {
        let base64: Data? = if let image, !image.data.isEmpty {
            image.data.base64EncodedData()
        } else {
            nil
        }
        var data = Data()
        data.reserveCapacity(160 + sessionID.utf8.count + text.utf8.count + (base64?.count ?? 0) + (image?.mimeType.utf8.count ?? 0))
        data.append(contentsOf: #"{"jsonrpc":"2.0","id":"#.utf8)
        data.append(contentsOf: String(id).utf8)
        data.append(contentsOf: #","method":"session/prompt","params":{"sessionId":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: sessionID, to: &data)
        data.append(contentsOf: #"","prompt":[{"type":"text","text":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: text, to: &data)
        data.append(contentsOf: #""}"#.utf8)
        if let image, let base64 {
            data.append(contentsOf: #",{"type":"image","data":""#.utf8)
            data.append(base64)
            data.append(contentsOf: #"","mimeType":""#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: image.mimeType, to: &data)
            data.append(contentsOf: #""}"#.utf8)
        }
        data.append(contentsOf: "]}}\n".utf8)
        return data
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

    static func parseMessage(_ line: String) -> AntigravityACPMessage {
        BrainStreamIO.withUTF8Bytes(line) { bytes in
            parseMessageUTF8(bytes)
        }
    }

    static func parseMessage(_ data: Data) -> AntigravityACPMessage {
        data.withUnsafeBytes { raw in
            parseMessageUTF8(raw.bindMemory(to: UInt8.self))
        }
    }

    private static func parseMessageUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> AntigravityACPMessage {
        guard !bytes.isEmpty,
              let object = BrainStreamIO.jsonObjectAllowingLoneSurrogates(from: bytes) else {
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
                let message = formatErrorMessage(error)
                return .error(id: id, code: code, message: message)
            }
            if let result = object["result"], !(result is NSNull) {
                let resultData = (try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed]))
                    ?? Data("{}".utf8)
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

    private static func formatErrorMessage(_ error: [String: Any]) -> String {
        let base = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = extractErrorData(error["data"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (base.isEmpty, detail.isEmpty) {
        case (true, true): return "ACP request failed."
        case (false, true): return base
        case (true, false): return detail
        case (false, false):
            return base.localizedCaseInsensitiveContains(detail) ? base : "\(base): \(detail)"
        }
    }

    private static func extractErrorData(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = value as? [String: Any] {
            var parts: [String] = []
            if let nested = dict["error"] as? [String: Any], let nestedText = extractErrorData(nested) {
                parts.append(nestedText)
            } else {
                for key in ["details", "detail", "message", "error", "reason"] {
                    if let text = dict[key] as? String {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            parts.append(trimmed)
                            break
                        }
                    }
                }
            }
            if let code = HarnessJSON.int(dict["status"] ?? dict["statusCode"] ?? dict["code"]) {
                let codeString = String(code)
                if !parts.contains(where: { $0.contains(codeString) }) {
                    parts.insert(codeString, at: 0)
                }
            }
            if !parts.isEmpty {
                return parts.joined(separator: " ")
            }
            if let jsonData = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]) {
                return String(decoding: jsonData, as: UTF8.self)
            }
            return nil
        }
        if JSONSerialization.isValidJSONObject(value),
           let jsonData = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]) {
            return String(decoding: jsonData, as: UTF8.self)
        }
        let text = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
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
            ?? (container["usageMetadata"] as? [String: Any])
            ?? container
        let input = HarnessJSON.int(usageObject["inputTokens"])
            ?? HarnessJSON.int(usageObject["input_tokens"])
            ?? HarnessJSON.int(usageObject["promptTokens"])
            ?? HarnessJSON.int(usageObject["promptTokenCount"])
        let output = HarnessJSON.int(usageObject["outputTokens"])
            ?? HarnessJSON.int(usageObject["output_tokens"])
            ?? HarnessJSON.int(usageObject["completionTokens"])
            ?? HarnessJSON.int(usageObject["candidatesTokenCount"])
        let cached = HarnessJSON.int(usageObject["cachedInputTokens"])
            ?? HarnessJSON.int(usageObject["cached_input_tokens"])
            ?? HarnessJSON.int(usageObject["cacheReadInputTokens"])
            ?? HarnessJSON.int(usageObject["cache_read_tokens"])
            ?? HarnessJSON.int(usageObject["cachedContentTokenCount"])
            ?? HarnessJSON.int(usageObject["cache_read_input_tokens"])
        guard input != nil || output != nil || cached != nil else { return nil }
        return BrainUsage(inputTokens: input ?? 0, outputTokens: output ?? 0, cachedInputTokens: cached ?? 0)
    }

    private static func encodeLine(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }
}

/// One long-lived `agy acp` subprocess over stdio, shared by Antigravity Brain sessions during the app run.
///
/// Implements the documented Agent Client Protocol (JSON-RPC 2.0 over stdin/stdout): `initialize`, `session/new`,
/// pipelined `session/set_model` & `session/set_config_option` (`thought_level`), multimodal `session/prompt`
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

    func startSession(model: String, effort: String) async throws -> (id: String, events: AsyncStream<AntigravityACPEvent>, supportsImages: Bool) {
        try await ready()
        guard let cwd = workspace?.cwd.path else { throw AntigravityACPError.unavailable }
        let generation = self.generation
        let created = try await call(method: "session/new", timeout: handshakeTimeout) { id in
            AntigravityACPProtocol.sessionNewRequest(id: id, cwd: cwd)
        }
        guard generation == self.generation else { throw AntigravityACPError.unavailable }
        guard let sessionID = AntigravityACPProtocol.parseSessionID(created) else {
            throw AntigravityACPError.response(code: 0, message: "Antigravity ACP started a session without a sessionId.")
        }
        if !model.isEmpty || !effort.isEmpty {
            try await withThrowingTaskGroup(of: Void.self) { group in
                if !model.isEmpty {
                    group.addTask { try await self.applyModel(sessionID: sessionID, model: model) }
                }
                if !effort.isEmpty {
                    group.addTask {
                        _ = try await self.setConfigOption(sessionID: sessionID, configID: "thought_level", value: effort)
                    }
                }
                try await group.waitForAll()
            }
        }
        guard generation == self.generation else { throw AntigravityACPError.unavailable }
        try Task.checkCancellation()
        let (events, sink) = AsyncStream.makeStream(of: AntigravityACPEvent.self)
        sessions[sessionID] = sink
        return (sessionID, events, supportsImages)
    }

    private func applyModel(sessionID: String, model: String) async throws {
        do {
            _ = try await call(method: "session/set_model", timeout: handshakeTimeout) { id in
                AntigravityACPProtocol.setModelRequest(id: id, sessionID: sessionID, model: model)
            }
        } catch AntigravityACPError.response(code: -32601, _) {
            // Method not found on this ACP server — continue with server default model.
        }
    }

    /// Sets a session config option (e.g. `thought_level`). Ignores JSON-RPC `-32601` (method not found) and `-32602`
    /// (unsupported config option/value), while rethrowing auth, transport, server-ended, or timeout failures.
    @discardableResult
    func setConfigOption(sessionID: String, configID: String, value: String) async throws -> Bool {
        guard !value.isEmpty else { return false }
        do {
            _ = try await call(method: "session/set_config_option", timeout: handshakeTimeout) { id in
                AntigravityACPProtocol.setConfigOptionRequest(id: id, sessionID: sessionID,
                                                              configID: configID, value: value)
            }
            return true
        } catch AntigravityACPError.response(code: -32601, _),
                AntigravityACPError.response(code: -32602, _) {
            return false
        }
    }

    /// Sends `session/prompt` and delivers completion strictly FIFO on the session's `events` stream (after all
    /// `textDelta` notifications sent before the JSON-RPC response on stdout).
    /// Per-turn LLM timeouts are enforced by `AntigravityACPSession` so one slow turn never tears down the shared server.
    func sendPrompt(sessionID: String, text: String, image: (data: Data, mimeType: String)?) {
        guard let sink = sessions[sessionID] else { return }
        guard let outbox else {
            sink.yield(.promptFailed(.unavailable))
            return
        }
        nextID += 1
        let id = nextID
        promptCalls[id] = sessionID
        let payload = AntigravityACPProtocol.promptRequest(id: id, sessionID: sessionID, text: text, image: image)
        outbox.yield(Line(data: payload, id: id))
    }

    func cancel(sessionID: String) {
        guard let outbox else { return }
        outbox.yield(Line(data: AntigravityACPProtocol.cancelNotification(sessionID: sessionID), id: nil))
    }

    func release(sessionID: String, cancelActive: Bool) {
        guard let sink = sessions.removeValue(forKey: sessionID) else { return }
        for (id, sid) in promptCalls where sid == sessionID {
            promptCalls.removeValue(forKey: id)
            deadlines.removeValue(forKey: id)?.cancel()
        }
        sink.finish()
        if cancelActive { cancel(sessionID: sessionID) }
    }

    // MARK: - Process lifecycle

    private func launch() async throws {
        defer { launching = nil }
        if let stale = process { letGo(stale, end: .died(stderr: recentStderr(stale))) }
        let environment = await runner.environment()
        if Task.isCancelled { throw AntigravityACPError.unavailable }
        let workspace = try HarnessWorkspace.makeStable(named: "antigravity-acp")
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
            let initData = try await call(method: "initialize", timeout: handshakeTimeout) { id in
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

    private func call(method: String, timeout: Duration?, encode: (Int) -> Data) async throws -> Data {
        try Task.checkCancellation()
        guard outbox != nil else { throw AntigravityACPError.unavailable }
        nextID += 1
        let id = nextID
        let generation = self.generation
        let payload = encode(id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard self.generation == generation, let currentOutbox = self.outbox else {
                    continuation.resume(throwing: AntigravityACPError.unavailable)
                    return
                }
                if let timeout {
                    deadlines[id] = Task { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        await self?.expired(id, method: method, generation: generation)
                    }
                }
                calls[id] = continuation
                currentOutbox.yield(Line(data: payload, id: id))
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelCall(id) }
        }
    }

    private func cancelCall(_ id: Int) {
        settle(id, .failure(CancellationError()))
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

    private func expired(_ id: Int, method: String, generation: Int) {
        guard calls[id] != nil else { return }
        settle(id, .failure(AntigravityACPError.timedOut(method: method)))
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
        switch AntigravityACPProtocol.parseMessage(line) {
        case .response(let id, let result):
            if let process { stderrMark = process.stderrCount }
            settle(id, .success(result))
        case .error(let id, let code, let message):
            if let id { settle(id, .failure(AntigravityACPError.response(code: code, message: message))) }
        case .serverRequest(let id, let method):
            declinedMethods.append(method)
            outbox?.yield(Line(data: AntigravityACPProtocol.declineErrorResponse(id: id, method: method), id: nil))
        case .textDelta(let sessionID, let text):
            if let process { stderrMark = process.stderrCount }
            sessions[sessionID]?.yield(.textDelta(text))
        case .usage(let sessionID, let usage):
            if let process { stderrMark = process.stderrCount }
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
        for id in Array(calls.keys) { settle(id, .failure(error)) }
        for id in Array(promptCalls.keys) { deadlines.removeValue(forKey: id)?.cancel() }
        promptCalls = [:]
        let active = sessions.values
        sessions = [:]
        for sink in active {
            sink.yield(.serverEnded(end))
            sink.finish()
        }
    }
}

// MARK: - Shared servers

extension AntigravityACPServer {
    private struct Key: Hashable {
        let path: String
        let runner: ObjectIdentifier
    }

    private struct Entry {
        weak var server: AntigravityACPServer?
    }

    private static let registry = Mutex<[Key: Entry]>([:])

    /// The server for `executable` run by `runner`, shared while anything holds it: Brains rebuilt with other settings
    /// (model and effort are per session and per turn) keep the same process. A runner that isn't a class shares nothing.
    static func shared(executable: URL, runner: any ProcessRunner) -> AntigravityACPServer {
        guard type(of: runner) is AnyClass else { return AntigravityACPServer(executable: executable, runner: runner) }
        let key = Key(path: executable.standardizedFileURL.path, runner: ObjectIdentifier(runner as AnyObject))
        return registry.withLock { entries in
            if let server = entries[key]?.server { return server }
            entries = entries.filter { $0.value.server != nil }
            let server = AntigravityACPServer(executable: executable, runner: runner)
            entries[key] = Entry(server: server)
            return server
        }
    }
}

/// One warm, streaming, multimodal Antigravity ACP conversation (`AntigravityBrain.open()`).
///
/// Turns are serialized through an ordered `AsyncStream<Command>` pump keyed by `TurnHandle`. Each turn stays active
/// until its `promptCompleted` or `promptFailed` arrives (or `interruptTimeout` elapses after `session/cancel`),
/// absorbing trailing deltas/completions so Turn 1 never leaks into Turn 2 and Turn 1's late cancellation can never
/// cancel Turn 2. Per-turn LLM timeouts cancel and close only this session without disturbing the shared server.
public actor AntigravityACPSession: BrainSession {
    public nonisolated let model: String
    public nonisolated let effort: String
    public nonisolated let sessionID: String
    public nonisolated var supportsWarmCarryOver: Bool { true }
    public nonisolated var supportsPerTurnEffort: Bool { true }
    public nonisolated let telemetry: AsyncStream<BrainTelemetry>
    /// `session/prompt` requests sent so far.
    public private(set) var turnsSent = 0
    /// `session/cancel` notifications sent so far for dropped, superseded, or closed turns.
    public private(set) var interruptsSent = 0
    /// Whether this session was handed out from `AntigravityBrain`'s warm spare slot.
    public private(set) var usedWarmSpare = false
    /// Currently active `thought_level` effort configured on this ACP session.
    public private(set) var currentEffort: String

    private let server: AntigravityACPServer
    private let events: AsyncStream<AntigravityACPEvent>
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private let supportsImages: Bool
    private let timeout: Duration
    /// How long an interrupted turn may take to report completion before this session closes.
    nonisolated let interruptTimeout: Duration
    private let settleTimeout: Duration
    private let maxSteps: Int
    private let imageMaxSide: Int
    /// Default effort for turns on this session; updatable before Turn 1 when a warm spare is adopted for another effort.
    private var defaultEffort: String
    private var reader: Task<Void, Never>?
    /// The turn currently running on this ACP session: `session/prompt` sent and `promptCompleted`/`promptFailed` not
    /// yet seen. Stays active after consumer end/failure/drop/supersede to absorb trailing events.
    private var current: Turn?
    private var closed = false
    private var serverGone = false
    private var failure: SuperdiveError?
    private var turnNumbers = 0
    private var sentTask: String?
    private var sentHistoryCount = 0
    private var sentHeard: String?
    private var sentRouteContext: RouteContext?
    private var sentInstalledApps: [String] = []
    private var recordedTurnUsages: [Int: BrainUsage] = [:]
    /// `begin` and `drainTelemetry` waiting for the current turn's `promptCompleted`/`promptFailed`.
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var waiterTokens = 0
    /// New turns and dropped streams in the order they happened, handled one at a time.
    private nonisolated let commands: AsyncStream<Command>
    private nonisolated let commandSink: AsyncStream<Command>.Continuation
    private nonisolated let pumpStarted = Mutex(false)

    static let missingEndLine = SuperdiveError.invalidOutput("Antigravity's answer ended without its end line.")

    enum Command: Sendable {
        case begin(PendingTurn)
        case abandon(TurnHandle)
    }

    struct PendingTurn: Sendable {
        let request: BrainRequest
        let continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation
        let handle: TurnHandle
    }

    /// Identifies one `turn(_:)` call to its stream's termination handler.
    final class TurnHandle: Sendable {
        private let flag = Atomic(false)

        var dropped: Bool { flag.load(ordering: .acquiring) }
        func drop() { flag.store(true, ordering: .releasing) }
    }

    private final class Turn {
        let number: Int
        let handle: TurnHandle
        var continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation?
        var assembler = PlanLineAssembler()
        var fullText = ""
        var steps = 0
        /// Whether the end line (or single-object plan) was delivered to the consumer.
        var ended = false
        /// Whether `promptCompleted` or `promptFailed` arrived for this turn.
        var completed = false
        /// Whether `session/cancel` was sent for this turn (at most once per turn).
        var interrupted = false
        let imageSize: CGSize?
        /// Per-turn LLM timeout while the consumer waits for an answer.
        var timer: Task<Void, Never>?
        /// Once interrupted, deadline for `promptCompleted`/`promptFailed`.
        var interruptTimer: Task<Void, Never>?

        init(number: Int, handle: TurnHandle, continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation,
             imageSize: CGSize?) {
            self.number = number
            self.handle = handle
            self.continuation = continuation
            self.imageSize = imageSize
        }

        func stopTimers() {
            timer?.cancel()
            timer = nil
            interruptTimer?.cancel()
            interruptTimer = nil
        }
    }

    init(server: AntigravityACPServer, sessionID: String, events: AsyncStream<AntigravityACPEvent>,
         model: String, effort: String, supportsImages: Bool = true, timeout: Duration,
         interruptTimeout: Duration? = nil, settleTimeout: Duration = .seconds(2),
         maxSteps: Int, imageMaxSide: Int = BrainImage.replanMaxSide) {
        self.server = server
        self.events = events
        self.sessionID = sessionID
        self.model = model
        self.effort = effort
        self.defaultEffort = effort
        self.currentEffort = effort
        self.supportsImages = supportsImages
        self.timeout = timeout
        self.interruptTimeout = interruptTimeout ?? min(timeout, .seconds(15))
        self.settleTimeout = settleTimeout
        self.maxSteps = maxSteps
        self.imageMaxSide = imageMaxSide
        (commands, commandSink) = AsyncStream.makeStream(of: Command.self)
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    func startReading() {
        guard reader == nil, !closed else { return }
        let stream = events
        reader = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handle(event)
            }
            await self?.streamEnded()
        }
    }

    isolated deinit {
        commandSink.finish()
        telemetrySink.finish()
        for waiter in waiters.values { waiter.resume() }
        waiters.removeAll()
        reader?.cancel()
        let turn = current
        if let turn {
            turn.stopTimers()
            turn.continuation?.onTermination = nil
            turn.continuation?.finish(throwing: CancellationError())
        }
        guard !closed, !serverGone else { return }
        let server = server, id = sessionID
        let cancelActive = turn.map { !$0.completed && !$0.interrupted } ?? false
        Task { await server.release(sessionID: id, cancelActive: cancelActive) }
    }

    /// Whether the session can take another turn.
    public var isOpen: Bool {
        get async {
            guard !closed, !serverGone, failure == nil else { return false }
            return await server.isRunning
        }
    }

    public var diagnosticWarmSpare: Bool? { usedWarmSpare }
    public var turnUsages: [Int: BrainUsage] { recordedTurnUsages }
    public var turnsSentCount: Int { turnsSent }

    func markUsedWarmSpare() { usedWarmSpare = true }

    /// Updates the session's default effort before Turn 1 when a warm spare is adopted for another effort.
    func setDefaultEffort(_ value: String) {
        guard turnsSent == 0 else { return }
        defaultEffort = value
    }

    /// Whether a turn is still running on this session, including a dropped or ended one awaiting completion.
    var isTurnRunning: Bool { current != nil }

    /// Waits briefly after a completed turn for trailing `promptCompleted` usage metadata before closing.
    public func drainTelemetry(within timeout: Duration) async {
        guard !closed, failure == nil, timeout > .zero, let turn = current, !turn.completed else { return }
        _ = await completion(of: turn, within: timeout)
    }

    public nonisolated func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: PlanEvent.self, throwing: (any Error).self)
        let handle = TurnHandle()
        // Holds the session strongly until the turn finishes, which releases this handler.
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            handle.drop()
            self.commandSink.yield(.abandon(handle))
        }
        startPump()
        commandSink.yield(.begin(PendingTurn(request: request, continuation: continuation, handle: handle)))
        return stream
    }

    private nonisolated func startPump() {
        guard pumpStarted.withLock({ started in
            defer { started = true }
            return !started
        }) else { return }
        let commands = commands
        Task { [weak self] in
            for await command in commands {
                guard let self else {
                    if case .begin(let pending) = command { pending.continuation.finish(throwing: CancellationError()) }
                    continue
                }
                switch command {
                case .begin(let pending): await self.begin(pending)
                case .abandon(let handle): await self.abandon(handle)
                }
            }
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        let turn = current
        current = nil
        var shouldCancel = false
        if let turn {
            turn.stopTimers()
            if !turn.completed && !turn.interrupted {
                turn.interrupted = true
                interruptsSent += 1
                shouldCancel = true
            }
        }
        sentTask = nil
        sentHeard = nil
        sentRouteContext = nil
        sentInstalledApps.removeAll(keepingCapacity: false)
        wake()
        reader?.cancel()
        reader = nil
        telemetrySink.finish()
        if !serverGone {
            await server.release(sessionID: sessionID, cancelActive: shouldCancel)
        }
        if let turn {
            finish(turn, throwing: failure ?? CancellationError())
        }
    }

    // MARK: - Turn lifecycle

    private struct PreparedTurn {
        let promptText: String
        let image: (data: Data, mimeType: String, size: CGSize)?
        let task: String
        let historyCount: Int
        let heard: String?
        let routeContext: RouteContext?
        let installedApps: [String]?
    }

    private func prepareTurn(for request: BrainRequest) -> PreparedTurn {
        let isFirst = sentTask == nil
        let fitted: (data: Data, mimeType: String, size: CGSize)? = if supportsImages,
                                                                       let frame = request.observation?.frame,
                                                                       !frame.image.isEmpty {
            {
                let maxSide = request.sharpLook ? 1024 : imageMaxSide
                let image = BrainImage.fitted(frame, maxSide: maxSide)
                return (image.data, image.format.mimeType, image.size)
            }()
        } else {
            nil
        }

        let heard = request.heard?.trimmingCharacters(in: .whitespacesAndNewlines)
        let heardChanged = heard?.isEmpty == false && heard != sentHeard
        let routeChanged = request.routeContext != nil && request.routeContext != sentRouteContext
        let taskChanged = request.isFollowUpTask || (sentTask != nil && sentTask != request.task)
        let includeInstalledApps = request.isFollowUpTask
            && !request.installedApps.isEmpty
            && request.installedApps != sentInstalledApps

        let promptText: String
        if isFirst {
            let user = BrainPrompt.user(for: request, screenshotAttached: fitted != nil, format: .lines, imageSize: fitted?.size)
            promptText = [
                BrainPrompt.streamingSystem,
                "Do not use any tools, do not read or edit files, and do not run commands. Plan only.",
                user,
            ].joined(separator: "\n\n")
        } else {
            let addedHistory = (request.isFollowUpTask || request.history.count < sentHistoryCount)
                ? request.history
                : Array(request.history.dropFirst(sentHistoryCount))
            promptText = BrainPrompt.followUp(
                for: request,
                newHistory: addedHistory,
                heard: heardChanged ? heard : nil,
                taskChanged: taskChanged,
                screenshotAttached: fitted != nil,
                imageSize: fitted?.size,
                routeContext: routeChanged ? request.routeContext : nil,
                includeInstalledApps: includeInstalledApps
            )
        }

        return PreparedTurn(
            promptText: promptText,
            image: fitted,
            task: request.task,
            historyCount: request.history.count,
            heard: isFirst ? (heard?.isEmpty == false ? heard : nil) : (heardChanged ? heard : nil),
            routeContext: (isFirst || routeChanged) ? request.routeContext : nil,
            installedApps: (isFirst || includeInstalledApps) ? request.installedApps : nil
        )
    }

    private func begin(_ pending: PendingTurn) async {
        // Dropped before it started: nothing to send, and its `.abandon` finds nothing to cancel.
        if pending.handle.dropped { return }
        let continuation = pending.continuation
        if let refusal = refusal() {
            continuation.finish(throwing: refusal)
            return
        }
        startReading()

        let prepared: PreparedTurn
        if let older = current {
            finish(older, throwing: CancellationError())
            if !older.ended {
                await interrupt(older)
            }
            if let refusal = refusal() {
                continuation.finish(throwing: refusal)
                return
            }
            if pending.handle.dropped { return }
            // Overlap screenshot fitting and prompt assembly while waiting for the older turn to settle.
            prepared = prepareTurn(for: pending.request)
            await settle(older)
            if let refusal = refusal() {
                continuation.finish(throwing: refusal)
                return
            }
            if pending.handle.dropped { return }
        } else {
            prepared = prepareTurn(for: pending.request)
        }

        let request = pending.request
        let targetEffort = request.effort.flatMap(BrainEffort.init(rawValue:))?.rawValue ?? defaultEffort
        if !targetEffort.isEmpty, targetEffort != currentEffort {
            do {
                if try await server.setConfigOption(sessionID: sessionID, configID: "thought_level", value: targetEffort) {
                    currentEffort = targetEffort
                }
            } catch {
                if pending.handle.dropped { return }
                continuation.finish(throwing: Self.classifyACPError(error, model: model))
                return
            }
            if let refusal = refusal() {
                continuation.finish(throwing: refusal)
                return
            }
            if pending.handle.dropped { return }
        }

        sentTask = prepared.task
        sentHistoryCount = prepared.historyCount
        if let heard = prepared.heard { sentHeard = heard }
        if let route = prepared.routeContext { sentRouteContext = route }
        if let installedApps = prepared.installedApps { sentInstalledApps = installedApps }

        turnNumbers += 1
        turnsSent += 1
        let turnNumber = turnNumbers
        let turn = Turn(number: turnNumber, handle: pending.handle, continuation: continuation, imageSize: prepared.image?.size)
        current = turn
        let turnTimeout = timeout
        turn.timer = Task { [weak self] in
            do { try await Task.sleep(for: turnTimeout) } catch { return }
            await self?.timedOut(turnNumber)
        }

        await server.sendPrompt(
            sessionID: sessionID,
            text: prepared.promptText,
            image: prepared.image.map { ($0.data, $0.mimeType) }
        )
    }

    /// Waits for `older`'s `promptCompleted`/`promptFailed` before the next turn starts, preventing Turn 1's trailing
    /// deltas or completion from leaking into Turn 2. An unanswered older turn is cancelled immediately; an already
    /// answered turn gets `settleTimeout` to complete on its own before `session/cancel` is sent.
    private func settle(_ older: Turn) async {
        if !older.ended {
            await interrupt(older)
        } else if !(await completion(of: older, within: settleTimeout)) {
            await interrupt(older)
        }
        while !older.completed, refusal() == nil {
            await completion(of: older, within: nil)
        }
    }

    @discardableResult
    private func completion(of turn: Turn, within limit: Duration?) async -> Bool {
        guard !turn.completed, refusal() == nil else { return turn.completed }
        waiterTokens += 1
        let token = waiterTokens
        var timer: Task<Void, Never>?
        if let limit {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: limit) } catch { return }
                await self?.wake(token)
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if turn.completed || refusal() != nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[token] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.wake(token) }
        }
        timer?.cancel()
        return turn.completed
    }

    private func wake(_ token: Int? = nil) {
        if let token {
            waiters.removeValue(forKey: token)?.resume()
            return
        }
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }

    /// A turn's consumer dropped its stream before the end. Keyed strictly by `handle` so a late cancel for Turn 1
    /// can never cancel Turn 2. Keeps `current` active to absorb trailing deltas and completion.
    private func abandon(_ handle: TurnHandle) async {
        guard let turn = current, turn.handle === handle else { return }
        finish(turn, throwing: CancellationError())
        guard !turn.ended else { return }
        await interrupt(turn)
    }

    /// Sends at most one `session/cancel` for `turn` and arms `interruptTimeout` for its completion.
    private func interrupt(_ turn: Turn) async {
        guard !turn.interrupted, !turn.completed else { return }
        turn.interrupted = true
        interruptsSent += 1
        let number = turn.number, deadline = interruptTimeout
        turn.interruptTimer = Task { [weak self] in
            do { try await Task.sleep(for: deadline) } catch { return }
            await self?.interruptTimedOut(number)
        }
        await server.cancel(sessionID: sessionID)
    }

    private func timedOut(_ number: Int) async {
        guard let turn = current, turn.number == number, turn.continuation != nil else { return }
        let err = SuperdiveError.timeout(HarnessKind.antigravity.label)
        failure = failure ?? err
        await close()
    }

    private func interruptTimedOut(_ number: Int) async {
        guard let turn = current, turn.number == number, !turn.completed else { return }
        failure = failure ?? .timeout(HarnessKind.antigravity.label)
        await close()
    }

    private func refusal() -> (any Error)? {
        if let failure { return failure }
        return closed ? CancellationError() : nil
    }

    // MARK: - Event handling

    private func handle(_ event: AntigravityACPEvent) {
        switch event {
        case .textDelta(let delta):
            guard let turn = current, turn.continuation != nil, !turn.ended else { return }
            turn.fullText += delta
            for line in turn.assembler.append(delta) {
                consume(line: line, in: turn)
                if turn.ended || turn.continuation == nil { return }
            }
        case .usage(let usage):
            if let turn = current, !turn.interrupted {
                recordUsage(usage, forTurn: turn.number)
            }
        case .promptCompleted(let usage):
            guard let turn = current else { return }
            turn.completed = true
            turn.stopTimers()
            current = nil
            if let usage, !turn.interrupted {
                recordUsage(usage, forTurn: turn.number)
            }
            wake()
            finishTurnAfterPrompt(turn)
        case .promptFailed(let error):
            guard let turn = current else { return }
            turn.completed = true
            turn.stopTimers()
            current = nil
            wake()
            if turn.continuation != nil {
                finish(turn, throwing: Self.classifyACPError(error, model: model))
            }
        case .serverEnded(let end):
            serverGone = true
            switch end {
            case .shutdown:
                closed = true
            case .unresponsive:
                failure = failure ?? .timeout(HarnessKind.antigravity.label)
            case .died(let stderr):
                failure = failure ?? HarnessErrors.classify(stderr, kind: .antigravity, model: model, markers: .antigravity)
            }
            if let turn = current {
                turn.stopTimers()
                finish(turn, throwing: refusal() ?? CancellationError())
            }
            current = nil
            sentTask = nil
            sentHeard = nil
            sentRouteContext = nil
            sentInstalledApps.removeAll(keepingCapacity: false)
            wake()
            telemetrySink.finish()
        }
    }

    private func streamEnded() {
        serverGone = true
        if let turn = current {
            turn.stopTimers()
            finish(turn, throwing: refusal() ?? SuperdiveError.brain("Antigravity ACP stream ended."))
        }
        current = nil
        sentTask = nil
        sentHeard = nil
        sentRouteContext = nil
        sentInstalledApps.removeAll(keepingCapacity: false)
        wake()
        telemetrySink.finish()
    }

    private func consume(line: String, in turn: Turn) {
        guard let continuation = turn.continuation else { return }
        do {
            let parsed = try PlanLine.parse(line, index: turn.steps, maxSteps: maxSteps,
                                            kind: .antigravity, imageSize: turn.imageSize)
            switch parsed {
            case .skip:
                break
            case .step(let step):
                turn.steps += 1
                continuation.yield(.step(step))
            case .end(let reply, let more):
                end(turn, reply: reply, more: more)
            case .plan(let plan):
                guard turn.steps == 0 else {
                    finish(turn, throwing: SuperdiveError.invalidOutput("Antigravity mixed two plan formats."))
                    return
                }
                for step in plan.steps {
                    turn.steps += 1
                    continuation.yield(.step(step))
                }
                end(turn, reply: plan.reply, more: plan.more)
            }
        } catch {
            finish(turn, throwing: error)
        }
    }

    /// Detaches the consumer stream before yielding `.end`, keeping `current` active until `promptCompleted` arrives.
    private func end(_ turn: Turn, reply: String?, more: Bool) {
        turn.ended = true
        turn.timer?.cancel()
        turn.timer = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        continuation.onTermination = nil
        continuation.yield(.end(reply: reply, more: more))
        continuation.finish()
    }

    private func finish(_ turn: Turn, throwing error: (any Error)?) {
        turn.timer?.cancel()
        turn.timer = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        continuation.onTermination = nil
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    private func finishTurnAfterPrompt(_ turn: Turn) {
        guard turn.continuation != nil, !turn.ended else { return }
        if let tail = turn.assembler.flush() {
            consume(line: tail, in: turn)
            if turn.ended || turn.continuation == nil { return }
        }
        // Fallback: if the model replied with a multi-line JSON object instead of NDJSON lines, parse the whole reply.
        if turn.steps == 0, let object = HarnessJSON.extractObject(turn.fullText),
           let plan = try? PlanDecoding.plan(from: object, kind: .antigravity, maxSteps: maxSteps, imageSize: turn.imageSize) {
            guard let continuation = turn.continuation else { return }
            for step in plan.steps {
                turn.steps += 1
                continuation.yield(.step(step))
            }
            end(turn, reply: plan.reply, more: plan.more)
            return
        }
        finish(turn, throwing: Self.missingEndLine)
    }

    private func recordUsage(_ usage: BrainUsage, forTurn turnNumber: Int) {
        recordedTurnUsages[turnNumber] = usage
        telemetrySink.yield(.usage(usage))
    }

    /// Classifies ACP transport and JSON-RPC errors into user-facing `SuperdiveError`s while passing cancellations and
    /// runner errors through cleanly.
    static func classifyACPError(_ error: any Error, model: String) -> any Error {
        if error is CancellationError { return error }
        if let superdive = error as? SuperdiveError { return superdive }
        switch error {
        case AntigravityACPError.timedOut:
            return SuperdiveError.timeout(HarnessKind.antigravity.label)
        case AntigravityACPError.response(_, let message):
            return HarnessErrors.classify(message, kind: .antigravity, model: model, markers: .antigravity)
        case AntigravityACPError.ended(let stderr):
            return HarnessErrors.classify(stderr, kind: .antigravity, model: model, markers: .antigravity)
        case AntigravityACPError.unavailable:
            return SuperdiveError.brain("Antigravity ACP server isn't running.")
        default:
            return HarnessErrors.map(error, kind: .antigravity)
        }
    }
}
