import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore
@testable import SuperdiveMac

/// A lock-guarded box, as the Core tests have (`CoreTestsSharedAgentFakes` uses it).
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    @discardableResult func mutate<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

/// A coding agent as it really is: a program at the other end of two pipes, which are `superdive mcp`'s stdin and stdout.
private final class PipedClient: Sendable {
    private let input = Pipe(), output = Pipe()
    private let received = Locked<[MCPValue]>([])
    let serving: Task<Void, Never>

    init(app: AgentApp) {
        let read = input.fileHandleForReading.fileDescriptor, write = output.fileHandleForWriting.fileDescriptor
        let (input, output, received) = (input, output, received)
        serving = Task {
            await MCPCommand.serve(input: read, output: write, app: app)
            try? output.fileHandleForWriting.close()
            _ = input
        }
        Task {
            for await line in LineReader.lines(from: output.fileHandleForReading.fileDescriptor, limit: AgentWire.maxLine) {
                if case .line(let data) = line, let value = MCPValue(line: data) { received.mutate { $0.append(value) } }
            }
            _ = output
        }
    }

    func send(_ message: MCPValue) { input.fileHandleForWriting.write(message.line + Data([0x0A])) }
    func send(raw: Data) { input.fileHandleForWriting.write(raw) }
    func close() { try? input.fileHandleForWriting.close() }
    var messages: [MCPValue] { received.get() }

    func answer(to id: MCPValue) async -> MCPValue? {
        _ = await soon(within: .seconds(10)) { self.messages.contains { $0["id"] == id && $0["method"] == nil } }
        return messages.first { $0["id"] == id && $0["method"] == nil }
    }

    func shakeHands(_ name: String = "claude-code") {
        send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
            "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": .string(name), "version": "1"],
        ]])
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    func call(_ tool: String, _ arguments: MCPValue = [:], id: MCPValue) {
        send(["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": .string(tool), "arguments": arguments]])
    }
}

private func socketPath() -> String {
    FileManager.default.temporaryDirectory.appending(path: "sd-\(UUID().uuidString.prefix(8)).sock").path
}

extension AgentApp {
    /// The app, listening (or not) at `path`.
    fileprivate static func at(_ path: String, enabled: Bool = true, running: Bool = true, patience: Duration = .milliseconds(300),
                               start: @escaping @Sendable () async -> Bool = { false }) -> AgentApp {
        AgentApp(connect: { UnixSocket.connect(path: path) }, isEnabled: { enabled }, isRunning: { running }, start: start, patience: patience)
    }
}

/// `superdive mcp` whole: pipes at one end, a real socket at the other, and a fake app behind it.
@Suite(.serialized) struct MCPCommandTests {
    let host = FakeAgentHost()
    let path = socketPath()

    @Test func aToolCallGoesAllTheWayAndBack() async throws {
        let clients = Locked<[[String]]>([])
        let server = AgentServer(desk: AgentDesk(host: host, timing: .quick), path: path) { names in clients.mutate { $0.append(names) } }
        try server.start()
        defer { server.stop() }
        let client = PipedClient(app: .at(path))
        client.shakeHands()
        #expect(await client.answer(to: 0)?["result"]?["protocolVersion"] == "2025-06-18")
        #expect(await soon { clients.get().last == ["Claude Code"] }, "Settings shows who is here before any tool is used")
        client.call("steps", ["app": "MyApp", "steps": [["action": "key", "keys": "cmd+s"]]], id: 1)
        #expect(await client.answer(to: 1)?.toolFields?["outcome"] == "done")
        client.call("see", ["app": "MyApp"], id: 2)
        #expect(await client.answer(to: 2)?["result"]?["content"]?.array?.first?["type"] == "image")
        #expect(host.runs.get().map(\.client) == ["Claude Code"])

        client.close()
        await client.serving.value
        #expect(await soon { clients.get().last == [] }, "gone from Settings when it is gone")
    }

    @Test func aClientKilledMidTaskStopsItsTask() async throws {
        let ended = Locked(false)
        host.onRun.set { _, _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(3)) }
            ended.set(true)
            return .cancelled
        }
        let server = AgentServer(desk: AgentDesk(host: host, timing: .quick), path: path)
        try server.start()
        defer { server.stop() }
        let client = PipedClient(app: .at(path))
        client.shakeHands("codex-mcp-client")
        client.call("do", ["task": "x"], id: 1)
        #expect(await soon { host.runs.get().count == 1 })
        client.close()
        await client.serving.value
        #expect(await soon { ended.get() })
    }

    @Test func twoClientsAtOnceTakeTurns() async throws {
        var timing = AgentDesk.Timing.quick
        timing.patience = .seconds(10)
        host.runsUntilStopped()
        let server = AgentServer(desk: AgentDesk(host: host, timing: timing), path: path)
        try server.start()
        defer { server.stop() }
        let claude = PipedClient(app: .at(path)), codex = PipedClient(app: .at(path))
        claude.shakeHands()
        codex.shakeHands("codex-mcp-client")
        claude.call("do", ["task": "first"], id: 1)
        #expect(await soon { host.runs.get().count == 1 })
        codex.call("do", ["task": "second"], id: 1)
        codex.call("check", ["app": "MyApp", "statements": ["a"]], id: 2)
        #expect(await codex.answer(to: 2)?.toolFields?["passed"] == true)
        #expect(host.runs.get().count == 1)
        host.released.set(true)
        #expect(await claude.answer(to: 1)?.toolFields?["outcome"] == "done")
        #expect(await codex.answer(to: 1)?.toolFields?["outcome"] == "done")
        #expect(host.runs.get().map(\.client) == ["Claude Code", "Codex"])
        claude.close()
        codex.close()
    }

    @Test func garbageOnStdinIsAnsweredAndTheRestStillWorks() async throws {
        let client = PipedClient(app: .at(path, enabled: false))
        client.send(raw: Data("garbage\n\n\u{FEFF}{\n[1,2]\n".utf8) + Data([0xFF, 0xFE, 0x0A]))
        client.shakeHands()
        #expect(await client.answer(to: 0)?["result"] != nil)
        #expect(client.messages.filter { $0["error"] != nil }.count == 5)
        client.close()
        await client.serving.value
    }

    // MARK: Reaching the app

    @Test func offIsSaidWithoutStartingTheApp() async throws {
        let started = Locked(false)
        let client = PipedClient(app: .at(path, enabled: false, running: false) { started.set(true); return true })
        client.shakeHands()
        client.call("status", id: 1)
        #expect(await client.answer(to: 1)?.toolFields?["outcome"] == "off")
        #expect(!started.get())
        client.close()
    }

    @Test func theAppIsStartedForTheFirstCallOnly() async throws {
        let starts = Locked(0)
        let server = AgentServer(desk: AgentDesk(host: host, timing: .quick), path: path)
        defer { server.stop() }
        let client = PipedClient(app: .at(path, running: false, patience: .seconds(10)) {
            starts.mutate { $0 += 1 }
            // The app takes a moment to open its door.
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                try? server.start()
            }
            return true
        })
        client.shakeHands()
        _ = await client.answer(to: 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(starts.get() == 0, "opening the agent starts nothing")
        client.call("status", id: 1)
        #expect(await client.answer(to: 1)?.toolFields?["state"] == "free")
        client.call("status", id: 2)
        #expect(await client.answer(to: 2) != nil)
        #expect(starts.get() == 1)
        client.close()
    }

    @Test func anAppThatCannotBeReachedIsSaid() async throws {
        for app in [AgentApp.at(path, running: false), .at(path, running: true)] {
            guard case .unreachable(let answer) = await app.reach(mayStart: true) else { Issue.record("reached"); return }
            #expect(answer.isError && answer.text.contains("Ask the user"))
        }
    }

    // MARK: The socket

    @Test func onlyThisUserCanOpenTheSocket() throws {
        let server = AgentServer(desk: AgentDesk(host: host), path: path)
        try server.start()
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path), "off means there is nothing to connect to")
        #expect(UnixSocket.connect(path: path) == nil)
    }

    @Test func aFileLeftByACrashIsReplacedButALiveCopyIsNot() throws {
        FileManager.default.createFile(atPath: path, contents: Data())
        let first = AgentServer(desk: AgentDesk(host: host), path: path), second = AgentServer(desk: AgentDesk(host: host), path: path)
        try first.start()
        defer { first.stop() }
        #expect(throws: UnixSocket.Failure.self) { try second.start() }
        second.stop()
        let wire = try #require(UnixSocket.connect(path: path), "the failed copy must not take the first one's file away")
        wire.close()
        #expect(throws: UnixSocket.Failure.self) { try AgentServer(desk: AgentDesk(host: host), path: "/tmp/" + String(repeating: "x", count: 200)).start() }
    }

    @Test func turningItOffHangsUp() async throws {
        host.runsUntilStopped()
        let server = AgentServer(desk: AgentDesk(host: host, timing: .quick), path: path)
        try server.start()
        let link = AgentLinkClient { [path] _ in UnixSocket.connect(path: path).map { .connected($0) } ?? .unreachable(.off) }
        async let answer = link.call(.do, ["task": "x"], client: "Codex") { _ in }
        #expect(await soon { host.runs.get().count == 1 })
        server.stop()
        #expect(await answer == AgentLinkClient.lost)
        #expect(await link.call(.status, [:], client: "Codex") { _ in } == .off)
    }

    private func link() -> AgentLinkClient {
        AgentLinkClient { [path] _ in UnixSocket.connect(path: path).map { .connected($0) } ?? .unreachable(.off) }
    }

    /// Every open session of a coding agent holds a connection, most of them idle for days.
    @Test func anyNumberOfOpenSessionsCanCallAndTheIdleOnesMakeRoom() async throws {
        let clients = Locked<[[String]]>([])
        let server = AgentServer(desk: AgentDesk(host: host, timing: .quick), path: path) { names in clients.mutate { $0.append(names) } }
        try server.start()
        defer { server.stop() }
        let sessions = (0..<AgentServer.maxLinks + 6).map { _ in link() }
        for session in sessions { await session.hello("Claude Code") }
        for session in sessions.reversed() {
            #expect(await session.call(.status, [:], client: "Claude Code") { _ in }.fields?["state"] == "free")
        }
        // The one let go of longest ago, and one that never had a place, as if nothing had happened.
        #expect(await sessions[0].call(.see, ["app": "MyApp"], client: "Claude Code") { _ in }.picture != nil)
        #expect(clients.get().allSatisfy { $0.count <= AgentServer.maxLinks })
        for session in sessions { await session.close() }
        #expect(await soon { clients.get().last == [] })
    }

    @Test func withEveryConnectionWorkingTheNextIsToldSo() async throws {
        host.runsUntilStopped()
        var timing = AgentDesk.Timing.quick
        timing.patience = .seconds(60)
        let server = AgentServer(desk: AgentDesk(host: host, timing: timing), path: path)
        try server.start()
        defer { server.stop() }
        let working = (0..<AgentServer.maxLinks).map { _ in link() }
        let started = Locked(0)
        let calls = working.map { session in
            Task { await session.call(.do, ["task": "x"], client: "Codex") { _ in started.mutate { $0 += 1 } } }
        }
        #expect(await soon { host.runs.get().count == 1 && started.get() >= AgentServer.maxLinks - 1 })
        for _ in 0..<2 {
            let answer = await link().call(.status, [:], client: "Claude Code") { _ in }
            #expect(answer == AgentLinkClient.full, "\(answer.text)")
        }
        host.released.set(true)
        for call in calls { #expect(await call.value.fields?["outcome"] == "done") }
        #expect(await link().call(.status, [:], client: "Claude Code") { _ in }.fields?["state"] == "free")
    }

    @Test func anEndThatStopsReadingIsHungUpOnNotSentHalfLines() async throws {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        // Nobody reads the other end, so the line can't go out whole.
        let near = UnixSocket.wire(ends[0], patience: 1)
        #expect(!near.send(Data(count: 4_000_000)))
        var lines = near.lines.makeAsyncIterator()
        #expect(await lines.next() == nil, "the connection is over")
        #expect(!near.send(Data("{}".utf8)))
        Darwin.close(ends[1])
    }

    @Test func aLargePictureComesThroughWhole() async throws {
        let (near, far) = try pair()
        let picture = Data((0..<6_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let sent = Task.detached { near.send(AgentLinkMessage.answer(id: 1, AgentAnswer("here", picture: picture)).line) }
        var lines = far.lines.makeAsyncIterator()
        let line = try #require(await lines.next())
        guard case .answer(1, let answer) = AgentLinkMessage(line) else { Issue.record("not the answer"); return }
        #expect(answer.picture == picture)
        #expect(await sent.value)
        near.close()
        #expect(await lines.next() == nil)
        #expect(!far.send(Data("x".utf8)) || !far.send(Data("x".utf8)), "nobody there any more")
        far.close()
    }

    private func pair() throws -> (AgentWire, AgentWire) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        #expect(UnixSocket.isOwnUser(ends[0]))
        return (UnixSocket.wire(ends[0]), UnixSocket.wire(ends[1]))
    }
}

/// `see` and `check` over a scripted window.
@Suite struct AgentSightTests {
    private final class Judge: Reflexes, @unchecked Sendable {
        let answers: Locked<[Double]>
        let asked = Locked(0)
        init(_ answers: [Double]) { self.answers = Locked(answers) }
        func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
            asked.mutate { $0 += 1 }
            return Verdict(frameSequence: observation.frame.sequence, done: answers.mutate { $0.count > 1 ? $0.removeFirst() : $0[0] })
        }
        func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) { (0, 1) }
        func route(_ request: String, apps: [String]) async throws -> Route { throw SuperdiveError.refused("no") }
    }

    let source = FakeWindowSource()
    let app = AppInfo(name: "MyApp", bundleID: "com.example.myapp", pid: 7)

    private func sight(_ windows: [AgentSight.Window]? = nil, main: Bool = true) -> AgentSight {
        let target = TargetWindow(app: app, windowID: 1)
        let all = windows ?? [AgentSight.Window(target: target, title: "Untitled")]
        var sight = AgentSight(windows: { _ in all }, mainWindow: { _ in main ? all.first?.target : nil },
                               eyes: { [source] in WindowEyes(target: $0, source: source, minimized: { false }) },
                               controls: { _ in [UIElement(id: 0, role: "AXButton", label: "Save", frame: CGRect(x: 170, y: 470, width: 40, height: 20))] })
        sight.pause = .milliseconds(10)
        return sight
    }

    @Test func seesTheWindowWithItsControls() async throws {
        let view = try await sight().see(app, window: nil)
        #expect(view.title == "Untitled" && view.observation.elements.map(\.label) == ["Save"])
        #expect(view.observation.frame.displayFrame == CGRect(x: 163, y: 462, width: 230, height: 498))
        #expect(view.observation.frame.pixelSize.height >= 990, "as sharp as the window is, not a thumbnail")
        #expect(view.observation.frame.image.starts(with: [0xFF, 0xD8]))
    }

    @Test func findsAWindowByItsTitleAndSaysWhichThereAre() async throws {
        let windows = [AgentSight.Window(target: TargetWindow(app: app, windowID: 1), title: "Library"),
                       AgentSight.Window(target: TargetWindow(app: app, windowID: 2), title: "Export options"),
                       AgentSight.Window(target: TargetWindow(app: app, windowID: 3), title: "Log", isMinimized: true)]
        #expect(try await sight(windows).see(app, window: "export").title == "Export options")
        let unknown = await #expect(throws: AgentProblem.self) { try await sight(windows).see(app, window: "Inspector") }
        #expect(unknown?.message.contains("\"Library\", \"Export options\", \"Log\"") == true)
        let minimized = await #expect(throws: AgentProblem.self) { try await sight(windows).see(app, window: "log") }
        #expect(minimized?.message.contains("minimized") == true)
        let none = await #expect(throws: AgentProblem.self) { try await sight([], main: false).see(app, window: nil) }
        #expect(none?.message.contains("no window open") == true)
    }

    @Test func aCheckThatPassesAsksOnce() async throws {
        let judge = Judge([0.95])
        let (results, title) = try await sight().check(["it is open"], in: app, window: nil, within: .seconds(20), by: judge)
        #expect(results.map(\.answer) == [.yes] && title == "Untitled" && judge.asked.get() == 1)
    }

    @Test func aCheckWaitsForAChangeAndAsksAgainOnlyThen() async throws {
        let judge = Judge([0.05, 0.95])
        // Quiet for a while, then something shows.
        source.set { $0.beforeShot = { index, script in if index > 20 { script.patch = CGRect(x: 20, y: 40, width: 150, height: 200) } } }
        let results = try await sight().check(["3 rows"], in: app, window: nil, within: .seconds(20), by: judge).results
        #expect(results.map(\.answer) == [.yes])
        #expect(judge.asked.get() == 2, "not once for every look")
    }

    @Test func aCheckGivesUpWhenTheTimeIsUp() async throws {
        let judge = Judge([0.05])
        #expect(try await sight().check(["3 rows"], in: app, window: nil, within: .milliseconds(80), by: judge).results.map(\.answer) == [.no])
        #expect(judge.asked.get() == 1)
        #expect(try await sight().check(["3 rows"], in: app, window: nil, within: .zero, by: judge).results.map(\.answer) == [.no])
    }
}
