import CoreGraphics
import Foundation
@testable import SuperdiveCore

/// The app as a coding agent's calls see it, scripted.
final class FakeAgentHost: AgentHost, @unchecked Sendable {
    let activity = Locked<String?>(nil)
    let trouble = Locked<String?>(nil)
    /// The vision engine's own trouble, which a plain look doesn't have.
    let blind = Locked<String?>(nil)
    let apps = Locked<[RunningApp]>([
        RunningApp(name: "MyApp", bundleID: "com.example.myapp", path: "/Users/dev/myapp/build/Debug/MyApp.app", pid: 100,
                   launched: Date(timeIntervalSince1970: 100)),
        RunningApp(name: "Terminal", bundleID: "com.apple.Terminal", path: "/System/Applications/Utilities/Terminal.app", pid: 101),
        RunningApp(name: "Superdive", bundleID: "com.haugas.superdive", path: "/Applications/Superdive.app", pid: 102),
    ])
    let privateApps = Locked<[String]>([])
    /// Every task started, with who asked and the app it is for.
    let runs = Locked<[(task: AgentTask, app: AppInfo?, client: String)]>([])
    /// Runs a task. By default it ends well at once.
    let onRun = Locked<@Sendable (AgentTask, @Sendable (PilotEvent) -> Void) async -> AgentEnd>({ _, _ in .ended(.done(nil)) })
    let probabilities = Locked<[String: Double]>([:])
    let checks = Locked<[(statements: [String], within: Duration)]>([])
    let lookFailure = Locked<(any Error)?>(nil)

    func userActivity() async -> String? { activity.get() }
    func problem(for need: AgentNeed) async -> String? { trouble.get() ?? (need == .look ? nil : blind.get()) }
    func runningApps() async -> [RunningApp] { apps.get() }
    func sensitiveApps() async -> [String] { privateApps.get() }

    func run(_ task: AgentTask, in app: AppInfo?, from client: String,
             onEvent: @escaping @Sendable (PilotEvent) -> Void) async -> AgentEnd {
        runs.mutate { $0.append((task, app, client)) }
        return await onRun.get()(task, onEvent)
    }

    func see(_ app: AppInfo, window: String?) async throws -> AgentView {
        if let failure = lookFailure.get() { throw failure }
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data([0xFF, 0xD8, 0xFF]), format: .jpeg,
                          pixelSize: CGSize(width: 800, height: 600), displayFrame: CGRect(x: 100, y: 50, width: 400, height: 300))
        return AgentView(observation: Observation(frame: frame, app: app, elements: [
            UIElement(id: 0, role: "AXButton", label: "Save", frame: CGRect(x: 110, y: 60, width: 40, height: 20), isEnabled: false),
            UIElement(id: 1, role: "AXTextField", label: "hunter2", frame: CGRect(x: 110, y: 90, width: 100, height: 20), isSecure: true),
        ]), title: window ?? "Untitled")
    }

    func check(_ statements: [String], in app: AppInfo, window: String?,
               within: Duration) async throws -> (results: [AgentCheck.Result], title: String?) {
        if let failure = lookFailure.get() { throw failure }
        checks.mutate { $0.append((statements, within)) }
        let known = probabilities.get()
        return (statements.map { AgentCheck.Result(statement: $0, probability: known[$0] ?? 0.97) }, "Untitled")
    }

    /// A task that goes on until it is cancelled, or `released`.
    let released = Locked(false)
    func runsUntilStopped() {
        onRun.set { [released] _, _ in
            while !released.get() {
                if Task.isCancelled { return .cancelled }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return .ended(.done(nil))
        }
    }
}

extension AgentDesk.Timing {
    static var quick: AgentDesk.Timing {
        var timing = AgentDesk.Timing()
        timing.patience = .milliseconds(200)
        timing.userLimit = .milliseconds(150)
        timing.heartbeat = .seconds(5)
        timing.poll = .milliseconds(5)
        return timing
    }
}

/// Two ends of one connection, joined in memory.
func joinedWires() -> (AgentWire, AgentWire) {
    let (linesA, feedA) = AsyncStream.makeStream(of: LineBuffer.Line.self)
    let (linesB, feedB) = AsyncStream.makeStream(of: LineBuffer.Line.self)
    let open = Locked(true)
    @Sendable func hangUp() {
        open.set(false)
        feedA.finish()
        feedB.finish()
    }
    func end(_ lines: AsyncStream<LineBuffer.Line>, to other: AsyncStream<LineBuffer.Line>.Continuation) -> AgentWire {
        AgentWire(lines: lines, send: { line in
            guard open.get() else { return false }
            other.yield(.line(line))
            return true
        }, close: hangUp)
    }
    return (end(linesA, to: feedB), end(linesB, to: feedA))
}

/// A coding agent's MCP client that sends what a test tells it, and keeps every line it gets.
final class ScriptedClient: Sendable {
    let server: MCPServer
    private let received: Locked<[MCPValue]>

    init(call: @escaping MCPServer.Call, onClient: @escaping @Sendable (String) -> Void = { _ in }) {
        let received = Locked<[MCPValue]>([])
        self.received = received
        server = MCPServer(version: "9.9", call: call, onClient: onClient) { line in
            // What goes out must be one line of JSON, whatever it holds.
            precondition(!line.contains(0x0A))
            received.mutate { $0.append(MCPValue(line: line) ?? .null) }
        }
    }

    /// All of `superdive mcp` and the app's end of the connection, with a fake app behind them.
    convenience init(desk: AgentDesk) {
        let link = AgentLinkClient { _ in
            let (app, agent) = joinedWires()
            let session = AgentLinkSession(desk: desk, wire: app)
            Task { await session.serve() }
            return .connected(agent)
        }
        self.init(call: { await link.call($0, $1, client: $2, progress: $3) })
    }

    func send(_ message: MCPValue) async { await server.receive(.line(message.line)) }
    func send(raw: String) async { await server.receive(.line(Data(raw.utf8))) }
    var messages: [MCPValue] { received.get() }

    /// The answer to a request, waiting for it. Nil when none comes.
    func answer(to id: MCPValue, within limit: Duration = Starved.patience) async -> MCPValue? {
        func found() -> MCPValue? { messages.first { $0["id"] == id && $0["method"] == nil } }
        // `soon` looks once more after the limit, for a test that woke up late on a busy Mac.
        _ = await soon(within: limit) { found() != nil }
        return found()
    }

    func shakeHands(version: String = "2025-11-25", name: String = "claude-code") async {
        await send(["jsonrpc": "2.0", "id": "hello", "method": "initialize", "params": [
            "protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": .string(name), "version": "1"],
        ]])
        await send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    func call(_ tool: String, _ arguments: MCPValue = [:], id: MCPValue, progressToken: MCPValue? = nil) async {
        var params: [String: MCPValue] = ["name": .string(tool), "arguments": arguments]
        if let progressToken { params["_meta"] = ["progressToken": progressToken] }
        await send(["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": .object(params)])
    }
}

extension MCPValue {
    /// The words of a tool result.
    var toolText: String {
        (self["result"]?["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
    }
    var toolFields: MCPValue? { self["result"]?["structuredContent"] }
}

func soon(within limit: Duration = Starved.patience, _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(3))
    }
    return await condition()
}
