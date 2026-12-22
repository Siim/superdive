import Foundation

/// The Model Context Protocol, server side, over one pair of streams: lines in through `receive`, lines out through
/// `send`. It knows the protocol and the tools' definitions; what a tool does is `call`.
///
/// Two kinds of client speak to it, told apart by how they ask (the specification's "dual-era" server):
/// - up to 2025-11-25, a client says `initialize` first and the version agreed there holds from then on;
/// - from 2026-07-28, there is no handshake: every request carries its version, and `server/discover` lists ours.
///
/// Every tool call runs on its own, so several go at once, and a call the client cancels is never answered. Nothing here
/// ever crashes or stops on what a client sends: it is answered with an error, or ignored where the protocol says so.
public actor MCPServer {
    /// Runs a tool. Cancelled when the client cancels the call or goes away. `progress` may be called at any time.
    public typealias Call = @Sendable (_ tool: AgentTool, _ arguments: [String: MCPValue], _ client: String,
                                       _ progress: @escaping @Sendable (String) -> Void) async -> AgentAnswer

    static let modernVersions = ["2026-07-28"]
    static let handshakeVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private enum Meta {
        static let version = "io.modelcontextprotocol/protocolVersion"
        static let client = "io.modelcontextprotocol/clientInfo"
        static let capabilities = "io.modelcontextprotocol/clientCapabilities"
        static let server = "io.modelcontextprotocol/serverInfo"
        static let subscription = "io.modelcontextprotocol/subscriptionId"
    }

    private struct Failure: Error {
        var code: Int64
        var message: String
        var data: MCPValue?

        static func invalidParams(_ message: String) -> Failure { Failure(code: -32602, message: message) }
        static func invalidRequest(_ message: String) -> Failure { Failure(code: -32600, message: message) }
    }

    private let version: String
    private let call: Call
    private let onClient: @Sendable (String) -> Void
    private let send: @Sendable (Data) -> Void
    /// Agreed with `initialize`; nil before it, and for clients that say their version with every request.
    private var agreedVersion: String?
    private var handshakeClient: String?
    private var lastClient: String?
    /// Requests being worked on, by id. A cancelled one is gone from here, so nothing is said about it any more.
    private var running: [MCPValue: Task<Void, Never>] = [:]
    /// Open `subscriptions/listen` requests. Nothing here ever changes, so they only stay open.
    private var subscriptions: Set<MCPValue> = []

    public init(version: String, call: @escaping Call, onClient: @escaping @Sendable (String) -> Void = { _ in },
                send: @escaping @Sendable (Data) -> Void) {
        self.version = version
        self.call = call
        self.onClient = onClient
        self.send = send
    }

    /// The client closed its end: every call is cancelled, and this returns once each has wound down.
    public func close() async {
        let calls = running.values
        running.removeAll()
        subscriptions.removeAll()
        for task in calls { task.cancel() }
        for task in calls { await task.value }
    }

    /// One line from the client.
    public func receive(_ line: LineBuffer.Line) {
        guard case .line(let data) = line else {
            return fail(id: nil, .invalidRequest("That message is too long."))
        }
        guard let message = MCPValue(line: data) else {
            return fail(id: nil, Failure(code: -32700, message: "That isn't JSON."))
        }
        // 2025-03-26 let a client send several at once. Each is answered on its own.
        if let batch = message.array {
            guard !batch.isEmpty else { return fail(id: nil, .invalidRequest("That list is empty.")) }
            for item in batch { receive(message: item) }
        } else {
            receive(message: message)
        }
    }

    private func receive(message: MCPValue) {
        guard message.object != nil else { return fail(id: nil, .invalidRequest("A message must be a JSON object.")) }
        // An answer to a request: Superdive asks none, so there is nothing to match it with.
        if message["method"] == nil, message["result"] != nil || message["error"] != nil { return }
        let params = message["params"]
        guard let id = message["id"] else {
            if let method = message["method"]?.string { notified(method, params) }
            return
        }
        switch id {
        case .string, .int: break
        default: return fail(id: nil, .invalidRequest("A request's id must be text or a whole number."))
        }
        guard message["jsonrpc"]?.string == "2.0", let method = message["method"]?.string else {
            return fail(id: id, .invalidRequest("A request needs \"jsonrpc\": \"2.0\" and a method."))
        }
        guard running[id] == nil, !subscriptions.contains(id) else {
            return fail(id: id, .invalidRequest("A request with this id is still running."))
        }
        do throws(Failure) {
            try requested(method, id: id, params: params)
        } catch {
            fail(id: id, error)
        }
    }

    private func notified(_ method: String, _ params: MCPValue?) {
        guard method == "notifications/cancelled", let id = params?["requestId"] else { return }
        subscriptions.remove(id)
        running.removeValue(forKey: id)?.cancel()
    }

    private func requested(_ method: String, id: MCPValue, params: MCPValue?) throws(Failure) {
        if method == "initialize" { return shakeHands(id: id, params: params) }
        // A ping says nothing about versions, and answering one is always right.
        if method == "ping" { return answer(id: id, [:], modern: params?["_meta"]?[Meta.version] != nil) }
        let modern = try readVersion(params?["_meta"])
        let client = client(in: params?["_meta"])
        switch method {
        case "server/discover" where modern:
            introduce(client)
            answer(id: id, cacheable([
                "supportedVersions": .array((Self.modernVersions + Self.handshakeVersions).map { .string($0) }),
                "capabilities": ["tools": [:]], "instructions": .string(AgentTool.instructions),
            ]), modern: true)
        case "tools/list":
            introduce(client)
            let result: [String: MCPValue] = ["tools": AgentTool.definitions]
            answer(id: id, modern ? cacheable(result) : result, modern: modern)
        case "tools/call":
            guard let name = params?["name"]?.string else { throw .invalidParams("`name` is missing.") }
            guard let tool = AgentTool(rawValue: name) else { throw .invalidParams("Unknown tool: \(name.prefix(60))") }
            let arguments: [String: MCPValue]
            switch params?["arguments"] {
            case nil, .null: arguments = [:]
            case .object(let fields): arguments = fields
            default: throw .invalidParams("`arguments` must be an object.")
            }
            introduce(client)
            start(tool, arguments, client: client, id: id, token: progressToken(params), modern: modern)
        case "subscriptions/listen" where modern:
            subscriptions.insert(id)
            // None of the things a client can follow ever changes here, so none is promised.
            write(["jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
                   "params": ["_meta": [Meta.subscription: id], "notifications": [:]]])
        default:
            throw Failure(code: -32601, message: "Method not found: \(method.prefix(80))")
        }
    }

    // MARK: Versions and clients

    private func shakeHands(id: MCPValue, params: MCPValue?) {
        let asked = params?["protocolVersion"]?.string
        // One Superdive knows is agreed to; otherwise the newest it can shake hands on, for the client to take or leave.
        let agreed = asked.flatMap { Self.handshakeVersions.contains($0) ? $0 : nil } ?? Self.handshakeVersions[0]
        agreedVersion = agreed
        let info = params?["clientInfo"]
        let client = AgentName.clean(name: info?["name"]?.string, title: info?["title"]?.string)
        handshakeClient = client
        introduce(client)
        answer(id: id, ["protocolVersion": .string(agreed), "capabilities": ["tools": [:]], "serverInfo": serverInfo,
                        "instructions": .string(AgentTool.instructions)], modern: false)
    }

    /// Whether the request is of the newer kind. Throws when it says a version Superdive doesn't know, or none at all.
    private func readVersion(_ meta: MCPValue?) throws(Failure) -> Bool {
        guard let version = meta?[Meta.version] else {
            guard agreedVersion != nil else {
                throw .invalidParams("Send `initialize` first, or `_meta` with \(Meta.version) in every request.")
            }
            return false
        }
        guard let version = version.string else { throw .invalidParams("\(Meta.version) must be text.") }
        guard Self.modernVersions.contains(version) else {
            throw Failure(code: -32022, message: "Unsupported protocol version", data: [
                "supported": .array((Self.modernVersions + Self.handshakeVersions).map { .string($0) }),
                "requested": .string(String(version.prefix(40))),
            ])
        }
        guard meta?[Meta.capabilities]?.object != nil else { throw .invalidParams("\(Meta.capabilities) is missing.") }
        return true
    }

    private func client(in meta: MCPValue?) -> String {
        guard let info = meta?[Meta.client] else { return handshakeClient ?? AgentName.unknown }
        return AgentName.clean(name: info["name"]?.string, title: info["title"]?.string)
    }

    private func introduce(_ client: String) {
        guard client != lastClient else { return }
        lastClient = client
        onClient(client)
    }

    private var serverInfo: MCPValue {
        ["name": "superdive", "title": "Superdive", "version": .string(version)]
    }

    // MARK: Tool calls

    private func progressToken(_ params: MCPValue?) -> MCPValue? {
        switch params?["_meta"]?["progressToken"] {
        case .string(let text): .string(text)
        case .int(let number): .int(number)
        default: nil
        }
    }

    private func start(_ tool: AgentTool, _ arguments: [String: MCPValue], client: String, id: MCPValue, token: MCPValue?,
                       modern: Bool) {
        let call = call
        running[id] = Task {
            let (messages, feed) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(16))
            // One reader, so progress goes out in order and none after the answer.
            let pump = Task {
                var count: Int64 = 0
                for await message in messages {
                    count += 1
                    self.report(message, count: count, token: token, id: id)
                }
            }
            let answer = await call(tool, arguments, client) { feed.yield($0) }
            feed.finish()
            await pump.value
            self.finish(id: id, answer, modern: modern)
        }
    }

    private func report(_ message: String, count: Int64, token: MCPValue?, id: MCPValue) {
        guard let token, running[id] != nil else { return }
        write(["jsonrpc": "2.0", "method": "notifications/progress",
               "params": ["progressToken": token, "progress": .int(count), "message": .string(message)]])
    }

    private func finish(id: MCPValue, _ result: AgentAnswer, modern: Bool) {
        // Cancelled meanwhile: the client doesn't want to hear about it.
        guard running.removeValue(forKey: id) != nil else { return }
        answer(id: id, result.result, modern: modern)
    }

    // MARK: Writing

    /// A list that never changes while this program runs. Not kept for long, as an update may change it.
    private func cacheable(_ result: [String: MCPValue]) -> [String: MCPValue] {
        result.merging(["ttlMs": 300_000, "cacheScope": "public"]) { own, _ in own }
    }

    private func answer(id: MCPValue, _ result: [String: MCPValue], modern: Bool) {
        var result = result
        if modern {
            result["resultType"] = "complete"
            result["_meta"] = [Meta.server: serverInfo]
        }
        write(["jsonrpc": "2.0", "id": id, "result": .object(result)])
    }

    private func fail(id: MCPValue?, _ failure: Failure) {
        var error: [String: MCPValue] = ["code": .int(failure.code), "message": .string(failure.message)]
        if let data = failure.data { error["data"] = data }
        var message: [String: MCPValue] = ["jsonrpc": "2.0", "error": .object(error)]
        if let id { message["id"] = id }
        write(.object(message))
    }

    private func write(_ message: MCPValue) { send(message.line) }
}
