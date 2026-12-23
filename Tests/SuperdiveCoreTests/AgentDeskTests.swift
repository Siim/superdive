import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// The whole way a coding agent's call takes, but for the real socket and the real app: MCP client, `superdive mcp`, the
/// link, the desk, and a fake app.
@Suite struct AgentDeskTests {
    let host = FakeAgentHost()

    private func connect(_ timing: AgentDesk.Timing = .quick, name: String = "claude-code") async -> ScriptedClient {
        let client = ScriptedClient(desk: AgentDesk(host: host, timing: timing))
        await client.shakeHands(name: name)
        return client
    }

    // MARK: do and steps

    @Test func aTaskIsRunAndToldAsItWent() async throws {
        host.onRun.set { _, event in
            event(.state(.planning))
            event(.step(index: 0, Step(kind: .click, target: "the Save button", doneWhen: "the sheet is gone")))
            event(.stepFinished(index: 0))
            event(.step(index: 1, Step(kind: .say, text: "Saved.")))
            event(.stepFinished(index: 1))
            return .ended(.done("Saved."))
        }
        let client = await connect()
        await client.call("do", ["task": "Save the file", "app": "MyApp"], id: 1, progressToken: "p")
        let answer = try #require(await client.answer(to: 1))
        #expect(answer["result"]?["isError"] == false)
        let fields = try #require(answer.toolFields)
        #expect(fields["outcome"] == "done" && fields["verified"] == true && fields["reply"] == "Saved." && fields["app"] == "MyApp")
        #expect(fields["steps"] == [["step": "Click the Save button", "result": "done", "checked": true]])
        #expect(answer.toolText.hasPrefix("DONE in MyApp."))
        let run = try #require(host.runs.get().first)
        #expect(run.client == "Claude Code" && run.app?.pid == 100 && run.task.plan == nil)
        #expect(client.messages.compactMap { $0["params"]?["message"]?.string } == ["Planning", "Step 1: Click the Save button", "Step 2: Saved."])
    }

    @Test func doneIsNotCalledVerifiedWhenNobodyLooked() async throws {
        host.onRun.set { _, event in
            event(.step(index: 0, Step(kind: .key, keys: "cmd+s")))
            event(.stepFinished(index: 0))
            return .ended(.done(nil))
        }
        let client = await connect()
        await client.call("steps", ["app": "MyApp", "steps": [["action": "key", "keys": "⌘S"]]], id: 1)
        let answer = try #require(await client.answer(to: 1))
        #expect(answer.toolFields?["outcome"] == "done" && answer.toolFields?["verified"] == false)
        #expect(answer.toolText.contains("Not verified"))
        #expect(host.runs.get().first?.task.plan?.steps == [Step(kind: .key, keys: "cmd+s")])
    }

    @Test func aFinalCheckDecides() async throws {
        host.probabilities.set(["the title is Bad": 0.05, "the title is Hazy": 0.5])
        let client = await connect()
        for (id, statement, passes) in [(Int64(1), "the title is Good", true), (2, "the title is Bad", false), (3, "the title is Hazy", false)] {
            await client.call("do", ["task": "x", "app": "MyApp", "expect": [.string(statement)]], id: .int(id))
            let answer = try #require(await client.answer(to: .int(id)))
            #expect(answer.toolFields?["verified"] == .bool(passes))
            #expect(answer["result"]?["isError"] == .bool(!passes), "a test that failed must look like one")
        }
        host.lookFailure.set(SuperdiveError.refused("MyApp's window closed."))
        await client.call("do", ["task": "x", "app": "MyApp", "expect": "it is open"], id: 4)
        let blind = try #require(await client.answer(to: 4))
        #expect(blind.toolFields?["verified"] == false && blind["result"]?["isError"] == true)
        #expect(blind.toolText.contains("couldn't look") && blind.toolText.contains("unsure"))
    }

    @Test func theFailingStepIsNamedAndSoAreTheOnesThatNeverRan() async throws {
        host.onRun.set { task, event in
            let steps = task.plan?.steps ?? []
            event(.step(index: 0, steps[0]))
            event(.stepFinished(index: 0))
            event(.step(index: 1, steps[1]))
            return .ended(.failed("Couldn't find the Export button."))
        }
        let client = await connect()
        await client.call("steps", ["app": "MyApp", "steps": [
            ["action": "click", "target": "File", "expect": "the menu is open"], ["action": "click", "target": "the Export button"],
            ["action": "type", "target": "the name field", "text": "a.png"],
        ]], id: 1)
        let answer = try #require(await client.answer(to: 1))
        #expect(answer.toolText.hasPrefix("FAILED in MyApp at step 2: Couldn't find the Export button."))
        #expect(answer.toolFields?["steps"]?.array?.compactMap { $0["result"]?.string } == ["done", "failed", "not run"])
        #expect(answer.toolFields?["verified"] == false)
    }

    @Test(arguments: [
        (AgentEnd.userStopped, "The user stopped it"), (.declined("Click Delete"), "The user said no to this step: Click Delete"),
        (.userTookOver, "The user started a task of their own"),
    ])
    func theAgentLearnsWhatTheUserDid(end: AgentEnd, words: String) async throws {
        host.onRun.set { _, _ in end }
        let client = await connect()
        await client.call("do", ["task": "x"], id: 1)
        let answer = try #require(await client.answer(to: 1))
        #expect(answer.toolFields?["outcome"] == "stopped" && answer["result"]?["isError"] == true)
        #expect(answer.toolText.contains(words))
    }

    // MARK: Turns

    @Test func whileTheUserHasSuperdiveAnAgentWaitsThenHearsBusy() async throws {
        host.activity.set("The user's own task is running.")
        let client = await connect()
        for (id, tool, arguments) in [(Int64(1), "do", ["task": "x"]), (2, "see", ["app": "MyApp"]),
                                      (3, "check", ["app": "MyApp", "statements": ["a"]])] as [(Int64, String, MCPValue)] {
            await client.call(tool, arguments, id: .int(id), progressToken: .int(id))
            let answer = try #require(await client.answer(to: .int(id)))
            #expect(answer.toolFields?["outcome"] == "busy" && answer["result"]?["isError"] == true)
            #expect(answer.toolText.contains("The user's own task is running."))
        }
        #expect(host.runs.get().isEmpty && host.checks.get().isEmpty)
        #expect(client.messages.contains { $0["params"]?["message"]?.string?.hasPrefix("Waiting.") == true })
        // Asking how things are never waits.
        await client.call("status", id: 9)
        #expect(await client.answer(to: 9)?.toolFields?["state"] == "busy")
    }

    @Test func aCallGoesAheadWhenTheUserIsDoneInTime() async throws {
        host.activity.set("The user is talking to Superdive.")
        var timing = AgentDesk.Timing.quick
        timing.patience = Starved.patience
        let client = await connect(timing)
        await client.call("do", ["task": "x"], id: 1)
        #expect(await client.answer(to: 1, within: .milliseconds(50)) == nil)
        host.activity.set(nil)
        #expect(await client.answer(to: 1)?.toolFields?["outcome"] == "done")
    }

    @Test func theUserGettingInFirstMeansNothingWasDone() async throws {
        host.onRun.set { _, _ in .busy }
        let client = await connect()
        await client.call("do", ["task": "x"], id: 1)
        #expect(await client.answer(to: 1)?.toolFields?["outcome"] == "busy")
    }

    @Test func twoClientsTakeTurnsAndOnlyLookAtOnce() async throws {
        var timing = AgentDesk.Timing.quick
        timing.patience = Starved.patience
        let desk = AgentDesk(host: host, timing: timing)
        let claude = ScriptedClient(desk: desk), codex = ScriptedClient(desk: desk)
        await claude.shakeHands(name: "claude-code")
        await codex.shakeHands(name: "codex-mcp-client")
        host.runsUntilStopped()
        await claude.call("do", ["task": "a secret plan"], id: 1)
        #expect(await soon { host.runs.get().count == 1 })
        await codex.call("do", ["task": "second"], id: 1)
        await codex.call("see", ["app": "MyApp"], id: 2)
        #expect(await codex.answer(to: 2)?["result"]?["content"]?.array?.first?["type"] == "image", "looking disturbs nobody")
        await codex.call("status", id: 3)
        let status = try #require(await codex.answer(to: 3))
        #expect(status.toolText.contains("Claude Code has a task running") && !status.toolText.contains("secret"))
        // Only its own.
        await codex.call("stop", id: 4)
        #expect(await codex.answer(to: 4)?.toolFields?["stopped"] == false)
        #expect(host.runs.get().count == 1)
        host.released.set(true)
        #expect(await claude.answer(to: 1)?.toolFields?["outcome"] == "done")
        #expect(await codex.answer(to: 1)?.toolFields?["outcome"] == "done")
        #expect(host.runs.get().map(\.client) == ["Claude Code", "Codex"])
    }

    @Test(arguments: [("Press OK.", "Your task is running: Press OK. Starting."), ("press OK", "Your task is running: press OK. Starting."),
                      ("Is it open?", "Your task is running: Is it open? Starting.")])
    func statusSaysTheTaskWithOneFullStop(words: String, says: String) async throws {
        host.runsUntilStopped()
        let client = await connect()
        await client.call("do", ["task": .string(words)], id: 1)
        #expect(await soon { host.runs.get().count == 1 })
        await client.call("status", id: 2)
        let text = try #require(await client.answer(to: 2)?.toolText)
        #expect(text.contains(says) && !text.contains(".."))
        host.released.set(true)
        _ = await client.answer(to: 1)
    }

    @Test func tasksOfOneClientRunInTheOrderSent() async throws {
        var timing = AgentDesk.Timing.quick
        timing.patience = Starved.patience
        host.onRun.set { _, _ in
            try? await Task.sleep(for: .milliseconds(10))
            return .ended(.done(nil))
        }
        let client = await connect(timing)
        for id in 1...4 {
            await client.call("do", ["task": .string("task \(id)")], id: .int(Int64(id)), progressToken: .int(Int64(id)))
            // Sent one after another, as a client does: the next goes once this one runs or stands in line.
            #expect(await soon {
                host.runs.get().contains { $0.task.words == "task \(id)" }
                    || client.messages.contains { $0["params"]?["progressToken"] == .int(Int64(id)) }
            })
        }
        for id in 1...4 { #expect(await client.answer(to: .int(Int64(id))) != nil) }
        #expect(host.runs.get().map(\.task.words) == ["task 1", "task 2", "task 3", "task 4"])
    }

    // MARK: Ending early

    @Test func stopEndsTheAgentsOwnTask() async throws {
        host.runsUntilStopped()
        let client = await connect()
        await client.call("do", ["task": "x"], id: 1)
        #expect(await soon { host.runs.get().count == 1 })
        await client.call("stop", id: 2)
        #expect(await client.answer(to: 2)?.toolFields?["stopped"] == true)
        let answer = try #require(await client.answer(to: 1))
        #expect(answer.toolFields?["outcome"] == "stopped" && answer.toolText.contains("as you asked"))
    }

    @Test func cancellingACallStopsItsTaskAndFreesSuperdive() async throws {
        host.runsUntilStopped()
        // The next waits its turn until the first is gone, however long that takes here; were it never freed, it gets no turn.
        var timing = AgentDesk.Timing.quick
        timing.patience = Starved.patience
        let client = await connect(timing)
        await client.call("do", ["task": "x"], id: 1)
        #expect(await soon { host.runs.get().count == 1 })
        await client.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1]])
        host.onRun.set { _, _ in .ended(.done(nil)) }
        await client.call("do", ["task": "next"], id: 2)
        #expect(await client.answer(to: 2)?.toolFields?["outcome"] == "done", "the first is gone, so the next has its turn")
        #expect(!client.messages.contains { $0["id"] == 1 })
    }

    @Test func aClientThatDisappearsLeavesNothingRunning() async throws {
        let ended = Locked(false)
        host.onRun.set { _, _ in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(3)) }
            ended.set(true)
            return .cancelled
        }
        let desk = AgentDesk(host: host, timing: .quick)
        let (app, agent) = joinedWires()
        let session = AgentLinkSession(desk: desk, wire: app)
        let serving = Task { await session.serve() }
        _ = agent.send(AgentLinkMessage.call(id: 1, tool: "do", arguments: ["task": "x"], client: "codex").line)
        #expect(await soon { host.runs.get().count == 1 })
        // Killed: no goodbye, the connection just ends.
        agent.close()
        await serving.value
        #expect(ended.get())
        let next = ScriptedClient(desk: desk)
        host.onRun.set { _, _ in .ended(.done(nil)) }
        await next.shakeHands()
        await next.call("do", ["task": "y"], id: 1)
        #expect(await next.answer(to: 1)?.toolFields?["outcome"] == "done")
    }

    @Test func aUserWhoWalkedAwayIsNotWaitedForForEver() async throws {
        for (event, words) in [(PilotEvent.confirm(Step(kind: .click, target: "Delete")), "Nobody answered the review card for this step in time: Click Delete"),
                               (.state(.paused), "didn't press Resume in time"),
                               (.note(Pilot.heldForTypingNote), "text field open")] {
            host.onRun.set { _, send in
                send(event)
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(3)) }
                return .cancelled
            }
            let client = await connect()
            await client.call("do", ["task": "x"], id: 1, progressToken: 1)
            let answer = try #require(await client.answer(to: 1))
            #expect(answer.toolFields?["outcome"] == "stopped" && answer.toolText.contains(words))
            #expect(client.messages.contains { $0["method"] == "notifications/progress" })
        }
    }

    @Test func aLongTaskKeepsSayingItIsAlive() async throws {
        host.runsUntilStopped()
        var timing = AgentDesk.Timing.quick
        timing.heartbeat = .milliseconds(20)
        timing.userLimit = .seconds(60)
        let client = await connect(timing)
        await client.call("do", ["task": "x"], id: 1, progressToken: 1)
        #expect(await soon { client.messages.filter { $0["method"] == "notifications/progress" }.count >= 3 })
        host.released.set(true)
        #expect(await client.answer(to: 1) != nil)
    }

    @Test func aUserWhoTypedForAWhileHasNotUsedUpTheTime() async throws {
        host.onRun.set { _, send in
            send(.note(Pilot.heldForTypingNote))
            send(.note(Pilot.typingOverNote))
            // Longer than a user is waited for.
            try? await Task.sleep(for: Starved.lag + .milliseconds(150))
            return Task.isCancelled ? .cancelled : .ended(.done(nil))
        }
        var timing = AgentDesk.Timing.quick
        timing.userLimit = Starved.lag
        let client = await connect(timing)
        await client.call("do", ["task": "x"], id: 1)
        #expect(await client.answer(to: 1)?.toolFields?["outcome"] == "done")
    }

    /// The field is still open after a pause that came and went: nobody waits for that for ever either.
    @Test func aPauseWhileTheUserTypesDoesNotEndTheWait() {
        var log = AgentRunLog()
        #expect(log.note(.note(Pilot.heldForTypingNote)) != nil && log.waiting == .typing)
        for event in [PilotEvent.state(.acting), .state(.planning), .confirmWithdrawn] {
            _ = log.note(.state(.paused))
            #expect(log.waiting == .paused)
            #expect(log.note(event) == AgentRunLog.Waiting.typing.message && log.waiting == .typing, "\(event)")
        }
        // Done typing while it is paused: the pause goes on.
        _ = log.note(.state(.paused))
        _ = log.note(.note(Pilot.typingOverNote))
        #expect(log.waiting == .paused)
        _ = log.note(.state(.acting))
        #expect(log.waiting == nil)
    }

    // MARK: What is missing

    @Test func aMissingVisionEngineIsSaidBeforeAnythingStarts() async throws {
        host.blind.set("Superdive has no vision engine yet. Add your Jev key in Setup first.")
        let client = await connect()
        await client.call("status", id: 1)
        let status = try #require(await client.answer(to: 1))
        #expect(status.toolFields?["state"] == "free" && status.toolFields?["problem"]?.string?.contains("Jev key") == true)
        #expect(status.toolText.contains("can't act yet"))
        await client.call("do", ["task": "x"], id: 2)
        await client.call("steps", ["app": "MyApp", "steps": [["action": "key", "keys": "cmd+s"]]], id: 3)
        await client.call("check", ["app": "MyApp", "statements": ["a"]], id: 4)
        for id in 2...4 {
            let answer = try #require(await client.answer(to: .int(Int64(id))))
            #expect(answer.toolText.contains("Jev key") && answer["result"]?["isError"] == true)
        }
        #expect(host.runs.get().isEmpty && host.checks.get().isEmpty)
        await client.call("see", ["app": "MyApp"], id: 5)
        #expect(await client.answer(to: 5)?["result"]?["content"]?.array?.first?["type"] == "image", "a picture needs nobody to judge it")
    }

    // MARK: The app at the other end

    @Test func aConnectionLetGoOfIsOpenedAgainAndNothingIsLost() async throws {
        let sessions = Locked<[AgentLinkSession]>([])
        let desk = AgentDesk(host: host, timing: .quick)
        let link = AgentLinkClient { _ in
            let (app, agent) = joinedWires()
            let session = AgentLinkSession(desk: desk, wire: app)
            sessions.mutate { $0.append(session) }
            Task { await session.serve() }
            return .connected(agent)
        }
        host.runsUntilStopped()
        async let working = link.call(.do, ["task": "x"], client: "Codex") { _ in }
        #expect(await soon { host.runs.get().count == 1 })
        let first = try #require(sessions.get().first)
        #expect(await !first.letGo(), "not while something runs on it")
        host.released.set(true)
        #expect(await working.fields?["outcome"] == "done")
        #expect(await soon { await first.letGo() })
        #expect(await !first.letGo(), "only once")
        #expect(await link.call(.status, [:], client: "Codex") { _ in }.fields?["state"] == "free")
        #expect(sessions.get().count == 2)
    }

    @Test func aCallOnItsWayAsTheConnectionEndsGoesOutAgain() async throws {
        let connections = Locked(0)
        let desk = AgentDesk(host: host, timing: .quick)
        let link = AgentLinkClient { _ in
            let (app, agent) = joinedWires()
            if connections.mutate({ $0 += 1; return $0 }) == 1 {
                // It lets go just as the call comes in, unread.
                Task {
                    for await _ in app.lines { break }
                    _ = app.send(AgentLinkMessage.bye(full: false).line)
                    app.close()
                }
            } else {
                let session = AgentLinkSession(desk: desk, wire: app)
                Task { await session.serve() }
            }
            return .connected(agent)
        }
        #expect(await link.call(.do, ["task": "x"], client: "Codex") { _ in }.fields?["outcome"] == "done")
        #expect(host.runs.get().count == 1 && connections.get() == 2)
    }

    @Test func noRoomIsSaidAsSuch() async throws {
        let link = AgentLinkClient { _ in
            let (app, agent) = joinedWires()
            Task { await AgentLinkSession.turnAway(app) }
            return .connected(agent)
        }
        for _ in 0..<2 {
            let answer = await link.call(.check, ["app": "MyApp", "statements": ["a"]], client: "Codex") { _ in }
            #expect(answer == AgentLinkClient.full && answer.fields?["outcome"] == "busy" && !answer.text.contains("quit or restarted"))
        }
        // One that doesn't know the word is hung up on all the same.
        let (app, agent) = joinedWires()
        await AgentLinkSession.turnAway(app, patience: .milliseconds(20))
        #expect(!agent.send(Data("{}".utf8)))
    }

    @Test func offSaysHowToTurnItOnAndToolsAreStillListed() async throws {
        let link = AgentLinkClient { _ in .unreachable(.off) }
        let client = ScriptedClient(call: { await link.call($0, $1, client: $2, progress: $3) },
                                    onClient: { name in Task { await link.hello(name) } })
        await client.shakeHands()
        await client.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        #expect(await client.answer(to: 1)?["result"]?["tools"]?.array?.count == 6)
        await client.call("see", ["app": "MyApp"], id: 2)
        let answer = try #require(await client.answer(to: 2))
        #expect(answer.toolFields?["outcome"] == "off" && answer["result"]?["isError"] == true)
        #expect(answer.toolText.contains("Settings > Coding agents") && answer.toolText.contains("Let coding agents use Superdive"))
    }

    @Test func theAppIsStartedOnlyForACallAndReachedAgainAfterItQuits() async throws {
        let asked = Locked<[Bool]>([])
        let lines = Locked<[AgentWire]>([])
        let desk = AgentDesk(host: host, timing: .quick)
        let link = AgentLinkClient { mayStart in
            asked.mutate { $0.append(mayStart) }
            guard mayStart else { return .unreachable(.off) }
            let (app, agent) = joinedWires()
            lines.mutate { $0.append(app) }
            let session = AgentLinkSession(desk: desk, wire: app)
            Task { await session.serve() }
            return .connected(agent)
        }
        await link.hello("Claude Code")
        #expect(asked.get() == [false], "saying hello never starts the app")
        host.runsUntilStopped()
        async let first = link.call(.do, ["task": "x"], client: "Claude Code") { _ in }
        #expect(await soon { host.runs.get().count == 1 })
        lines.get().last?.close()
        #expect(await first == AgentLinkClient.lost, "how it ended isn't known, and it says so")
        #expect(await link.call(.see, ["app": "MyApp"], client: "Claude Code") { _ in }.picture != nil)
        #expect(asked.get() == [false, true, true])
    }

    @Test func manyFirstCallsShareOneConnection() async throws {
        let connections = Locked(0)
        let desk = AgentDesk(host: host, timing: .quick)
        let link = AgentLinkClient { _ in
            connections.mutate { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(20))
            let (app, agent) = joinedWires()
            let session = AgentLinkSession(desk: desk, wire: app)
            Task { await session.serve() }
            return .connected(agent)
        }
        await withTaskGroup(of: AgentAnswer.self) { group in
            for _ in 0..<8 { group.addTask { await link.call(.status, [:], client: "Codex") { _ in } } }
            for await answer in group { #expect(answer.fields?["state"] == "free") }
        }
        #expect(connections.get() == 1)
    }

    @Test func nonsenseOnTheSocketIsIgnoredAndNamesAreCleanedThereToo() async throws {
        let names = Locked<[String]>([])
        let (app, agent) = joinedWires()
        let session = AgentLinkSession(desk: AgentDesk(host: host, timing: .quick), wire: app) { name in names.mutate { $0.append(name) } }
        let serving = Task { await session.serve() }
        for line in ["", "{}", "nonsense", "{\"type\":\"dance\"}", "{\"type\":\"call\"}", "{\"type\":\"cancel\",\"id\":99}",
                     "{\"type\":\"call\",\"id\":1,\"tool\":\"fly\"}", "{\"type\":\"hello\",\"client\":\"Superdive\\nSettings\"}"] {
            _ = agent.send(Data(line.utf8))
        }
        _ = agent.send(AgentLinkMessage.call(id: 2, tool: "status", arguments: [:], client: "macOS").line)
        var answers: [Int: AgentAnswer] = [:]
        for await line in agent.lines {
            if case .answer(let id, let answer) = AgentLinkMessage(line) { answers[id] = answer }
            if answers.count == 2 { break }
        }
        #expect(answers[1]?.isError == true && answers[2]?.fields?["state"] == "free")
        #expect(names.get().allSatisfy { !$0.contains("\n") && $0 != "macOS" })
        agent.close()
        await serving.value
    }

    // MARK: Looking

    @Test func checkAnswersEachStatementHonestly() async throws {
        host.probabilities.set(["the Save button is disabled": 0.98, "the list is empty": 0.1, "the title is blue": 0.6])
        let client = await connect()
        await client.call("check", ["app": "MyApp", "within": 5, "statements": [
            "the Save button is disabled", "the list is empty", "the title is blue",
        ]], id: 1)
        let answer = try #require(await client.answer(to: 1))
        #expect(answer.toolFields?["passed"] == false)
        #expect(answer.toolFields?["results"]?.array?.compactMap { $0["answer"]?.string } == ["true", "false", "unsure"])
        #expect(answer.toolFields?["results"]?.array?.first?["probability"] == 0.98)
        #expect(answer.toolText.hasPrefix("NOT PASSED: 2 of 3 not true in MyApp, window \"Untitled\"."))
        #expect(answer["result"]?["isError"] == false, "the check itself worked")
        #expect(host.checks.get().count == 1 && host.checks.get().first?.within == .seconds(5), "all at once")
    }

    @Test func seeGivesThePictureAndTheControlsButNoPassword() async throws {
        let client = await connect()
        await client.call("see", ["app": "com.example.myapp"], id: 1)
        let answer = try #require(await client.answer(to: 1))
        let picture = answer["result"]?["content"]?.array?.first
        #expect(picture?["mimeType"] == "image/jpeg" && picture?["data"]?.string == Data([0xFF, 0xD8, 0xFF]).base64EncodedString())
        #expect(answer.toolText.contains("- button \"Save\" (disabled) at 20,20 80x40"), "placed in the picture's own pixels")
        #expect(answer.toolText.contains("(password field)") && !answer.toolText.contains("hunter2"))
        #expect(answer.toolFields == nil, "some clients would show only the fields and drop the picture")
    }

    @Test func privateAppsAreNeverLookedAtOrUsed() async throws {
        host.privateApps.set(["com.example.myapp"])
        let client = await connect()
        var id: Int64 = 0
        for app in ["Terminal", "com.apple.terminal", "pid:101", "MyApp", "Superdive"] {
            for (tool, more) in [("see", [:]), ("check", ["statements": ["a"]]), ("do", ["task": "x"]),
                                 ("steps", ["steps": [["action": "key", "keys": "return"]]])] as [(String, [String: MCPValue])] {
                id += 1
                await client.call(tool, .object(more.merging(["app": .string(app)]) { own, _ in own }), id: .int(id))
                let answer = try #require(await client.answer(to: .int(id)))
                #expect(answer["result"]?["isError"] == true, "\(tool) \(app)")
                #expect(answer.toolText.contains("Superdive never looks at it") || answer.toolText.contains("its own windows"))
            }
        }
        #expect(host.runs.get().isEmpty && host.checks.get().isEmpty)
    }

    @Test func whatTheUserMustFixIsSaid() async throws {
        host.trouble.set("The Mac is locked.")
        let client = await connect()
        for (id, tool, arguments) in [(Int64(1), "do", ["task": "x"]), (2, "see", ["app": "MyApp"])] as [(Int64, String, MCPValue)] {
            await client.call(tool, arguments, id: .int(id))
            #expect(await client.answer(to: .int(id))?.toolText == "The Mac is locked.")
        }
        await client.call("status", id: 3)
        #expect(await client.answer(to: 3)?.toolFields?["problem"] == "The Mac is locked.")
        #expect(host.runs.get().isEmpty)
    }

    @Test func aVersionThatLacksAToolSaysSo() {
        #expect(AgentLinkMessage(.line(AgentLinkMessage.call(id: 3, tool: "x", arguments: ["a": [1, 2.5, .null, true]], client: "c").line))
                == .call(id: 3, tool: "x", arguments: ["a": [1, 2.5, .null, true]], client: "c"))
        let answer = AgentAnswer("õ\n\"x\"", fields: ["a": 1], picture: Data([1, 2, 3]), isError: true)
        #expect(AgentLinkMessage(.line(AgentLinkMessage.answer(id: 4, answer).line)) == .answer(id: 4, answer))
    }
}
