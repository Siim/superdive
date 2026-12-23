import Foundation

/// The two ends of a connection between `superdive mcp` and the app, as lines of JSON. In the app only the socket is
/// real; tests join the ends in memory.
public struct AgentWire: Sendable {
    /// What the other end sends. Ends when it is gone.
    public var lines: AsyncStream<LineBuffer.Line>
    /// False when the other end is gone.
    public var send: @Sendable (Data) -> Bool
    public var close: @Sendable () -> Void

    public init(lines: AsyncStream<LineBuffer.Line>, send: @escaping @Sendable (Data) -> Bool,
                close: @escaping @Sendable () -> Void) {
        self.lines = lines
        self.send = send
        self.close = close
    }

    /// The longest line either end takes: a picture of a large window is well under this.
    public static let maxLine = 16 * 1024 * 1024
}

/// What the two ends say to each other. `superdive mcp` may be older or newer than the app (an update replaces the app
/// while an agent keeps its old process), so what an end doesn't know it leaves alone.
enum AgentLinkMessage: Sendable, Equatable {
    /// Who uses this connection, for Settings.
    case hello(client: String)
    case call(id: Int, tool: String, arguments: [String: MCPValue], client: String)
    case cancel(id: Int)
    case progress(id: Int, message: String)
    case answer(id: Int, AgentAnswer)
    /// The app hangs up. An idle connection makes room for another agent's and is opened again when it is needed; `full`:
    /// this one found no room, as everyone else is working. An older `superdive mcp` only sees the connection end.
    case bye(full: Bool)

    var line: Data {
        let value: MCPValue = switch self {
        case .hello(let client): ["type": "hello", "client": .string(client)]
        case .call(let id, let tool, let arguments, let client):
            ["type": "call", "id": .int(Int64(id)), "tool": .string(tool), "arguments": .object(arguments), "client": .string(client)]
        case .cancel(let id): ["type": "cancel", "id": .int(Int64(id))]
        case .progress(let id, let message): ["type": "progress", "id": .int(Int64(id)), "message": .string(message)]
        case .answer(let id, let answer): ["type": "answer", "id": .int(Int64(id)), "answer": answer.value]
        case .bye(let full): ["type": "bye", "full": .bool(full)]
        }
        return value.line
    }

    init?(_ line: LineBuffer.Line) {
        guard case .line(let data) = line, let value = MCPValue(line: data), let type = value["type"]?.string else { return nil }
        let id = value["id"]?.int
        switch type {
        case "hello": self = .hello(client: value["client"]?.string ?? "")
        case "call":
            guard let id, let tool = value["tool"]?.string else { return nil }
            self = .call(id: id, tool: tool, arguments: value["arguments"]?.object ?? [:], client: value["client"]?.string ?? "")
        case "cancel":
            guard let id else { return nil }
            self = .cancel(id: id)
        case "progress":
            guard let id, let message = value["message"]?.string else { return nil }
            self = .progress(id: id, message: message)
        case "answer":
            guard let id, let answer = AgentAnswer(value["answer"]) else { return nil }
            self = .answer(id: id, answer)
        case "bye": self = .bye(full: value["full"]?.bool ?? false)
        default: return nil
        }
    }
}

/// The app's end of one connection: hands calls to the desk, and stops them all when the other end goes away.
public actor AgentLinkSession {
    private let id = UUID()
    private let desk: AgentDesk
    private let wire: AgentWire
    private let onClient: @Sendable (String) -> Void
    private var calls: [Int: Task<Void, Never>] = [:]
    private var gone = false
    /// One client can't pile up more than this at once.
    static let maxCalls = 32

    public init(desk: AgentDesk, wire: AgentWire, onClient: @escaping @Sendable (String) -> Void = { _ in }) {
        self.desk = desk
        self.wire = wire
        self.onClient = onClient
    }

    /// Serves the connection until the other end is gone, and returns once everything it started has stopped.
    public func serve() async {
        for await line in wire.lines { receive(line) }
        gone = true
        let left = calls.values
        for call in left { call.cancel() }
        for call in left { await call.value }
        wire.close()
    }

    /// Hangs up to make room for another agent, unless something runs here. The other end connects again, and sends once
    /// more what it had sent just before. False when it is busy, or gone already.
    public func letGo() -> Bool {
        guard calls.isEmpty, !gone else { return false }
        gone = true
        _ = wire.send(AgentLinkMessage.bye(full: false).line)
        wire.close()
        return true
    }

    /// Tells an agent that there is no room for it. It hangs up when it has read that; one that doesn't know the word is
    /// hung up on.
    public static func turnAway(_ wire: AgentWire, patience: Duration = .seconds(2)) async {
        _ = wire.send(AgentLinkMessage.bye(full: true).line)
        let limit = Task {
            try? await Task.sleep(for: patience)
            wire.close()
        }
        for await _ in wire.lines {}
        limit.cancel()
        wire.close()
    }

    private func receive(_ line: LineBuffer.Line) {
        guard !gone else { return }
        switch AgentLinkMessage(line) {
        case .hello(let client):
            onClient(AgentName.clean(name: client))
        case .call(let id, let name, let arguments, let client):
            // The name is cleaned again here: whoever is at the other end needn't be `superdive mcp`.
            let client = AgentName.clean(name: client)
            onClient(client)
            guard let tool = AgentTool(rawValue: name) else {
                return reply(id, .problem("This Superdive has no tool called \(name.prefix(40)). It may need an update.", outcome: "invalid"))
            }
            guard calls[id] == nil, calls.count < Self.maxCalls else {
                return reply(id, .problem("Too many calls at once. Wait for some to finish.", outcome: "busy"))
            }
            let desk = desk, link = self.id, wire = wire
            calls[id] = Task {
                let answer = await desk.handle(tool, arguments, client: client, link: link) { message in
                    _ = wire.send(AgentLinkMessage.progress(id: id, message: message).line)
                }
                self.finish(id, answer)
            }
        case .cancel(let id):
            calls[id]?.cancel()
        case .progress, .answer, .bye, nil:
            break
        }
    }

    private func finish(_ id: Int, _ answer: AgentAnswer) {
        calls[id] = nil
        reply(id, answer)
    }

    private func reply(_ id: Int, _ answer: AgentAnswer) {
        _ = wire.send(AgentLinkMessage.answer(id: id, answer).line)
    }
}

/// The end in `superdive mcp`: passes tool calls to the app, connecting (and starting the app) only when a call needs it.
public actor AgentLinkClient {
    public enum Reach: Sendable {
        case connected(AgentWire)
        /// Why there is no app to ask: off in Settings, or it didn't start.
        case unreachable(AgentAnswer)
    }

    private struct Pending {
        /// Nil: the call never reached anyone who took it, so it can go out again.
        var answer: CheckedContinuation<AgentAnswer?, Never>
        var progress: @Sendable (String) -> Void
    }

    private let connect: @Sendable (_ mayStartApp: Bool) async -> Reach
    private var wire: AgentWire?
    private var wireNumber = 0
    /// The connection the app had no room for, which a call may still be about to use.
    private var turnedAway: Int?
    private var connecting: Task<Reach, Never>?
    private var pending: [Int: Pending] = [:]
    private var nextID = 0

    static let lost = AgentAnswer.problem("""
        Superdive quit or restarted while it worked on this, so how it ended isn't known. Look with `see` or `check` \
        before you try again.
        """, outcome: "unknown")
    static let full = AgentAnswer.problem("""
        Busy: too many coding agents are connected to Superdive, and all of them are using it. Nothing was done. Try \
        again in a minute, or ask the user to close some.
        """, outcome: "busy")

    public init(connect: @escaping @Sendable (_ mayStartApp: Bool) async -> Reach) { self.connect = connect }

    /// Tells the app who is here, when it is running and open to agents. Never starts it: a coding agent starts all its
    /// servers each time it opens, long before it needs them.
    public func hello(_ client: String) async {
        guard case .connected(let wire) = await reach(mayStartApp: false) else { return }
        _ = wire.send(AgentLinkMessage.hello(client: client).line)
    }

    public func call(_ tool: AgentTool, _ arguments: [String: MCPValue], client: String,
                     progress: @escaping @Sendable (String) -> Void) async -> AgentAnswer {
        nextID += 1
        let id = nextID
        let line = AgentLinkMessage.call(id: id, tool: tool.rawValue, arguments: arguments, client: client).line
        // Twice at most: once more when the app had just let go of an idle connection, or quit.
        for _ in 0..<2 {
            let wire: AgentWire
            switch await reach(mayStartApp: true) {
            case .connected(let open): wire = open
            case .unreachable(let answer): return answer
            }
            let number = wireNumber
            let answer = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    pending[id] = Pending(answer: continuation, progress: progress)
                    guard !wire.send(line) else { return }
                    finish(id, turnedAway == number ? Self.full : nil)
                    dropped(number)
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            if let answer { return answer }
        }
        return Self.lost
    }

    public func close() { hangUp() }

    private func reach(mayStartApp: Bool) async -> Reach {
        if let wire { return .connected(wire) }
        // One that only looked whether the app is there doesn't count for a call that needs it.
        if let connecting {
            let reach = await connecting.value
            if case .connected = reach { return wire.map(Reach.connected) ?? reach }
            if !mayStartApp { return reach }
            if let wire { return .connected(wire) }
        }
        let connect = connect
        let attempt = Task { await connect(mayStartApp) }
        connecting = attempt
        let reach = await attempt.value
        if connecting == attempt { connecting = nil }
        if let wire {
            // Another call connected meanwhile: one connection is enough.
            if case .connected(let extra) = reach { extra.close() }
            return .connected(wire)
        }
        if case .connected(let fresh) = reach { adopt(fresh) }
        return reach
    }

    private func adopt(_ fresh: AgentWire) {
        wire = fresh
        wireNumber += 1
        let number = wireNumber
        Task {
            for await line in fresh.lines { self.receive(line, on: number) }
            self.dropped(number)
        }
    }

    private func receive(_ line: LineBuffer.Line, on number: Int) {
        switch AgentLinkMessage(line) {
        case .progress(let id, let message): pending[id]?.progress(message)
        case .answer(let id, let answer): finish(id, answer)
        case .bye(let full):
            guard number == wireNumber, wire != nil else { return }
            hangUp()
            if full { turnedAway = number }
            // The app reads nothing after that: none of it was begun.
            for id in Array(pending.keys) { finish(id, full ? Self.full : nil) }
        default: break
        }
    }

    /// Forgets the connection, so that the next call opens another.
    private func hangUp() {
        wire?.close()
        wire = nil
    }

    private func finish(_ id: Int, _ answer: AgentAnswer?) {
        pending.removeValue(forKey: id)?.answer.resume(returning: answer)
    }

    private func cancel(_ id: Int) {
        guard pending[id] != nil else { return }
        _ = wire?.send(AgentLinkMessage.cancel(id: id).line)
        finish(id, .problem("Cancelled.", outcome: "stopped"))
    }

    private func dropped(_ number: Int) {
        // Not when it said goodbye: what waits now waits for the next one.
        guard number == wireNumber, wire != nil else { return }
        hangUp()
        for id in Array(pending.keys) { finish(id, Self.lost) }
    }
}
