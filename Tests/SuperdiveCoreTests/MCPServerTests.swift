import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct MCPServerTests {
    static let meta: MCPValue = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": ["name": "codex-mcp-client", "version": "0.178.0"],
        "io.modelcontextprotocol/clientCapabilities": [:],
    ]

    private func client() -> ScriptedClient {
        ScriptedClient { tool, _, client, _ in AgentAnswer("\(tool.rawValue) for \(client)") }
    }

    // MARK: Versions

    @Test(arguments: ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
    func agreesToEachHandshakeVersion(version: String) async throws {
        let client = client()
        await client.shakeHands(version: version)
        let result = try #require(await client.answer(to: "hello")?["result"])
        #expect(result["protocolVersion"]?.string == version)
        #expect(result["serverInfo"]?["name"]?.string == "superdive")
        #expect(result["serverInfo"]?["version"]?.string == "9.9")
        #expect(result["capabilities"]?["tools"] != nil)
        #expect(result["instructions"]?.string?.isEmpty == false)
        #expect(result["resultType"] == nil, "a field of the newer protocol")
    }

    @Test(arguments: ["2026-07-28", "2099-01-01", "", "nonsense"])
    func offersTheNewestHandshakeVersionForOthers(version: String) async throws {
        let client = client()
        await client.shakeHands(version: version)
        #expect(await client.answer(to: "hello")?["result"]?["protocolVersion"]?.string == "2025-11-25")
    }

    @Test func theNewestProtocolNeedsNoHandshake() async throws {
        let client = client()
        await client.send(["jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": ["_meta": Self.meta]])
        let found = try #require(await client.answer(to: 1)?["result"])
        #expect(found["supportedVersions"]?.array?.first == "2026-07-28")
        #expect(found["resultType"] == "complete")
        #expect(found["ttlMs"]?.int != nil && found["cacheScope"] == "public")
        #expect(found["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "superdive")

        await client.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": ["_meta": Self.meta]])
        let list = try #require(await client.answer(to: 2)?["result"])
        #expect(list["resultType"] == "complete" && list["ttlMs"]?.int != nil && list["cacheScope"] != nil)

        await client.send(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["_meta": Self.meta, "name": "status"]])
        let answer = try #require(await client.answer(to: 3))
        #expect(answer["result"]?["resultType"] == "complete")
        #expect(answer.toolText == "status for Codex", "each request says who asks")
    }

    @Test func refusesAVersionItDoesNotKnowAndSaysWhichItDoes() async throws {
        let client = client()
        await client.send(["jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": ["_meta": [
            "io.modelcontextprotocol/protocolVersion": "1900-01-01", "io.modelcontextprotocol/clientCapabilities": [:],
        ]]])
        let error = try #require(await client.answer(to: 1)?["error"])
        #expect(error["code"]?.int == -32022)
        #expect(error["data"]?["requested"] == "1900-01-01")
        #expect(error["data"]?["supported"]?.array?.contains("2026-07-28") == true)
    }

    @Test func refusesARequestThatSaysNoVersionBeforeAHandshake() async throws {
        let client = client()
        await client.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        #expect(await client.answer(to: 1)?["error"]?["code"]?.int == -32602)
        // The newer protocol's required fields are required.
        await client.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list",
                           "params": ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]]])
        #expect(await client.answer(to: 2)?["error"]?["code"]?.int == -32602)
    }

    @Test func aSubscriptionIsAcknowledgedAndStaysOpen() async throws {
        let client = client()
        await client.send(["jsonrpc": "2.0", "id": 7, "method": "subscriptions/listen",
                           "params": ["_meta": Self.meta, "notifications": ["toolsListChanged": true]]])
        let first = try #require(client.messages.first)
        #expect(first["method"] == "notifications/subscriptions/acknowledged")
        #expect(first["params"]?["_meta"]?["io.modelcontextprotocol/subscriptionId"] == 7)
        #expect(first["params"]?["notifications"] == [:], "nothing here ever changes, so nothing is promised")
        #expect(client.messages.count == 1)
    }

    // MARK: Tools

    @Test func listsAFewToolsWithUsableSchemas() async throws {
        let client = client()
        await client.shakeHands()
        await client.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = try #require(await client.answer(to: 1)?["result"]?["tools"]?.array)
        #expect(tools.compactMap { $0["name"]?.string } == ["do", "steps", "check", "see", "status", "stop"])
        for tool in tools {
            #expect(tool["inputSchema"]?["type"] == "object")
            let properties = try #require(tool["inputSchema"]?["properties"]?.object)
            for name in tool["inputSchema"]?["required"]?.array ?? [] { #expect(properties[name.string ?? ""] != nil) }
            #expect((tool["description"]?.string?.count ?? 0) > 40)
        }
        #expect(tools.filter { $0["annotations"]?["readOnlyHint"] == true }.compactMap { $0["name"]?.string } == ["check", "see", "status"])
        #expect(AgentTool.definitions.line.count < 9000, "an agent pays for every word of these in every conversation")
        #expect(AgentTool.definitions.line == AgentTool.definitions.line, "the same each time, so a client's cache holds")
    }

    @Test func ordinaryRequestsAndMistakesAreAnswered() async throws {
        let client = client()
        await client.shakeHands()
        await client.send(["jsonrpc": "2.0", "id": 1, "method": "ping"])
        #expect(await client.answer(to: 1)?["result"] == [:])
        await client.send(["jsonrpc": "2.0", "id": 2, "method": "resources/list"])
        #expect(await client.answer(to: 2)?["error"]?["code"]?.int == -32601)
        await client.call("launch_rockets", id: 3)
        #expect(await client.answer(to: 3)?["error"]?["code"]?.int == -32602)
        await client.send(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "see", "arguments": [1]]])
        #expect(await client.answer(to: 4)?["error"]?["code"]?.int == -32602)
        await client.send(["jsonrpc": "2.0", "id": 5, "method": "tools/call"])
        #expect(await client.answer(to: 5)?["error"]?["code"]?.int == -32602)
    }

    @Test func malformedInputNeverStopsTheServer() async throws {
        let client = client()
        await client.shakeHands()
        let before = client.messages.count
        for line in ["{", "not json", "\u{0}\u{1}", "{\"a\":", String(repeating: "[", count: 5000)] { await client.send(raw: line) }
        #expect(client.messages.dropFirst(before).allSatisfy { $0["error"]?["code"]?.int == -32700 && $0["id"] == nil })
        for line in ["[]", "3", "\"text\"", "null", "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}",
                     "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"ping\"}",
                     "{\"id\":9,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":10}"] { await client.send(raw: line) }
        #expect(client.messages.dropFirst(before + 5).allSatisfy { $0["error"]?["code"]?.int == -32600 })
        #expect(client.messages.count == before + 14, "each is answered once")
        await client.server.receive(.tooLong)
        #expect(client.messages.last?["error"]?["code"]?.int == -32600)

        // Nothing at all is said to answers and notifications, known or not.
        let quiet = client.messages.count
        for line in ["{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/whatever\"}",
                     "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"never sent\"}}",
                     "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}"] { await client.send(raw: line) }
        #expect(client.messages.count == quiet)

        await client.send(["jsonrpc": "2.0", "id": "after", "method": "ping"])
        #expect(await client.answer(to: "after")?["result"] != nil)
    }

    @Test func aBatchFromTheOldProtocolIsAnsweredOneByOne() async throws {
        let client = client()
        await client.shakeHands(version: "2025-03-26")
        await client.send([["jsonrpc": "2.0", "id": 1, "method": "ping"], ["jsonrpc": "2.0", "id": 2, "method": "ping"]])
        #expect(await client.answer(to: 1) != nil)
        #expect(await client.answer(to: 2) != nil)
    }

    // MARK: Calls that take time

    @Test func severalCallsRunAtOnceAndAnswerInTheirOwnOrder() async throws {
        let slowMayEnd = Locked(false)
        let client = ScriptedClient { tool, _, _, _ in
            while tool == .do, !slowMayEnd.get() { try? await Task.sleep(for: .milliseconds(2)) }
            return AgentAnswer(tool.rawValue)
        }
        await client.shakeHands()
        await client.call("do", id: "slow")
        await client.call("status", id: "quick")
        #expect(await client.answer(to: "quick")?.toolText == "status")
        #expect(!client.messages.contains { $0["id"] == "slow" })
        slowMayEnd.set(true)
        #expect(await client.answer(to: "slow")?.toolText == "do")
    }

    @Test func anIdInUseIsRefused() async throws {
        let mayEnd = Locked(false)
        let client = ScriptedClient { _, _, _, _ in
            while !mayEnd.get() { try? await Task.sleep(for: .milliseconds(2)) }
            return AgentAnswer("over")
        }
        await client.shakeHands()
        await client.call("status", id: 5)
        await client.call("status", id: 5)
        #expect(await client.answer(to: 5)?["error"]?["code"]?.int == -32600)
        mayEnd.set(true)
        #expect(await soon { client.messages.contains { $0.toolText == "over" } })
    }

    @Test func aCancelledCallStopsAndIsNeverAnswered() async throws {
        let stopped = Locked(false)
        let client = ScriptedClient { _, _, _, progress in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            progress("too late")
            stopped.set(true)
            return AgentAnswer("too late")
        }
        await client.shakeHands()
        await client.call("do", ["task": "x"], id: 1, progressToken: "p")
        await client.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1, "reason": "changed my mind"]])
        #expect(await soon { stopped.get() })
        #expect(await client.answer(to: 1, within: .milliseconds(100)) == nil)
        #expect(!client.messages.contains { $0["method"] == "notifications/progress" })
    }

    @Test func progressCountsUpAndStopsWithTheAnswer() async throws {
        let client = ScriptedClient { _, _, _, progress in
            for step in 1...5 { progress("step \(step)") }
            return AgentAnswer("over")
        }
        await client.shakeHands()
        await client.call("do", id: 1, progressToken: 42)
        _ = await client.answer(to: 1)
        let progress = client.messages.filter { $0["method"] == "notifications/progress" }
        #expect(progress.allSatisfy { $0["params"]?["progressToken"] == 42 })
        #expect(progress.compactMap { $0["params"]?["progress"]?.int } == [1, 2, 3, 4, 5])
        #expect(progress.compactMap { $0["params"]?["message"]?.string } == (1...5).map { "step \($0)" })
        #expect(client.messages.last?["id"] == 1, "nothing after the answer")

        // Without a token the client doesn't want any.
        await client.call("do", id: 2)
        _ = await client.answer(to: 2)
        #expect(client.messages.filter { $0["method"] == "notifications/progress" }.count == 5)
    }

    @Test func closingStopsEveryCall() async throws {
        let stopped = Locked(0)
        let client = ScriptedClient { _, _, _, _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            stopped.mutate { $0 += 1 }
            return AgentAnswer("too late")
        }
        await client.shakeHands()
        for id in 1...3 { await client.call("status", id: .int(Int64(id))) }
        await client.server.close()
        #expect(stopped.get() == 3)
        #expect(!client.messages.contains { $0["result"]?["content"] != nil })
    }

    // MARK: Small parts

    @Test func requestIdsComeBackExactly() async throws {
        let client = client()
        await client.shakeHands()
        for id in ["9007199254740993", "-4", "\"a \\\"quoted\\\" õ\\n id\""] {
            await client.send(raw: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}")
            #expect(client.messages.last?["id"] == MCPValue(line: Data(id.utf8)))
        }
    }

    @Test func linesAreCutWhereverTheBytesBreak() {
        let text = Data("{\"a\":\"õ\"}\r\n\n{\"b\":2}\nrest".utf8)
        for size in 1...text.count {
            var buffer = LineBuffer(limit: 100)
            var lines: [LineBuffer.Line] = []
            var start = 0
            while start < text.count {
                lines += buffer.add(text[start..<min(start + size, text.count)])
                start += size
            }
            #expect(lines == [.line(Data("{\"a\":\"õ\"}".utf8)), .line(Data("{\"b\":2}".utf8))])
        }
    }

    @Test func aLineTooLongIsSkippedWholeAndOnlyIt() {
        for size in [1, 3, 7, 64] {
            var buffer = LineBuffer(limit: 10)
            let text = Data((String(repeating: "x", count: 50) + "\nok\n" + String(repeating: "y", count: 11) + "\nfine\n").utf8)
            var lines: [LineBuffer.Line] = []
            for start in stride(from: 0, to: text.count, by: size) { lines += buffer.add(text[start..<min(start + size, text.count)]) }
            #expect(lines == [.tooLong, .line(Data("ok".utf8)), .tooLong, .line(Data("fine".utf8))])
        }
    }

    @Test(arguments: [
        ("claude-code", nil, "Claude Code"), ("codex-mcp-client", "Codex", "Codex"), ("cursor-vscode", nil, "Cursor"),
        ("t3-code", nil, "T3 Code"), ("zedmail", nil, "Zedmail"), ("my-test_agent", nil, "My Test Agent"),
        ("x", "Põder", "Põder"), (nil, nil, "A coding agent"), ("", "  ", "A coding agent"),
        ("Superdive", nil, "A coding agent"), ("macOS", nil, "A coding agent"), ("you", nil, "A coding agent"),
        ("a\u{202E}evil\nPress Send", nil, "Aevil Press Send"), ("🚀🚀", nil, "A coding agent"),
        (String(repeating: "long ", count: 40), nil, "Long Long Long Long Long"), ("“Anna”: hi", nil, "Anna Hi"),
        ("ＳＹＳＴＥＭ", nil, "ＳＹＳＴＥＭ"),
    ] as [(String?, String?, String)])
    func namesAreCleaned(name: String?, title: String?, shown: String) {
        #expect(AgentName.clean(name: name, title: title) == shown)
    }
}
