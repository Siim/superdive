import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct BrainAntigravityTests {
    static let conversation = "00000000-0000-0000-0000-000000000000"

    /// A fake `~` with the agentapi wrapper and a hub file for a live pid (this test process).
    static func makeHome(pid: Int32 = getpid(), withCLI: Bool = true) throws -> URL {
        let home = brainTempDirectory()
        let root = home.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("daemon"), withIntermediateDirectories: true)
        if withCLI {
            let cli = root.appendingPathComponent("bin/agentapi")
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        }
        let hub = #"{"pid":\#(pid),"httpsPort":52201,"httpPort":52202,"lsVersion":"2.39.0","csrfToken":"test-token"}"#
        try Data(hub.utf8).write(to: root.appendingPathComponent("daemon/hub_52202.json"))
        return home
    }

    static func writeTranscript(_ text: String, home: URL, conversation: String = conversation) throws {
        let url = AntigravityBrain.transcript(home, conversation: conversation)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func buildsTheExactArgumentList() {
        #expect(AntigravityBrain.arguments(model: "pro", prompt: "P") ==
                ["new-conversation", "--model=pro", "--title=superdive", "P"])
    }

    @Test func promptLeadsWithTheSystemPromptAndSchemaAndSaysNoScreenshot() {
        let observation = Observation(frame: brainTestFrame(), app: AppInfo(name: "Notes"),
                                      elements: [UIElement(id: 0, role: "AXButton", label: "New Note", frame: CGRect(x: 1, y: 2, width: 3, height: 4))])
        let prompt = AntigravityBrain.prompt(for: BrainRequest(task: "make a note", observation: observation))
        #expect(prompt.hasPrefix(BrainPrompt.system))
        #expect(prompt.contains(PlanSchema.json))
        #expect(prompt.contains("Do not use any tools"))
        #expect(prompt.contains("Task: make a note"))
        #expect(prompt.contains("Button \"New Note\" 1,2 3×4"))
        #expect(prompt.contains("No screenshot is attached."))
        #expect(!prompt.contains(observation.frame.image.base64EncodedString()))
    }

    @Test func readsTheRunningHubAndIgnoresDeadOnes() throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let hub = try #require(AntigravityBrain.runningHub(home: home))
        #expect(hub.httpPort == 52202)
        #expect(hub.csrfToken == "test-token")
        #expect(hub.lsVersion == "2.39.0")
        #expect(AntigravityBrain.runningHub(home: home, isAlive: { _ in false }) == nil)
        let environment = AntigravityBrain.environment(["PATH": "/bin"], hub: hub)
        #expect(environment == ["PATH": "/bin", "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:52202", "ANTIGRAVITY_CSRF_TOKEN": "test-token"])
    }

    @Test func plansFromTheCapturedConversationAndTranscript() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(respond: { request in
            try Self.writeTranscript(BrainFixtures.antigravityTranscript, home: home)
            return fakeResult(BrainFixtures.antigravityNewConversation)
        })
        let brain = AntigravityBrain(model: "flash", runner: runner, home: home)
        let plan = try await brain.plan(BrainRequest(task: "open Calculator and compute 12 times 7",
                                                     observation: Observation(frame: brainTestFrame())))
        #expect(plan == Plan(reply: nil, steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .type, text: "12*7"),
            Step(kind: .key, keys: "return", doneWhen: "the Calculator display shows 84"),
        ]))
        let request = try #require(runner.runs.first)
        #expect(request.executable == AntigravityBrain.cli(home))
        #expect(request.arguments.prefix(3) == ["new-conversation", "--model=flash", "--title=superdive"])
        #expect(request.environment["ANTIGRAVITY_LS_ADDRESS"] == "127.0.0.1:52202")
        #expect(request.environment["ANTIGRAVITY_CSRF_TOKEN"] == "test-token")
        #expect(request.stdin.isEmpty)
    }

    @Test func pollsUntilTheReplyIsDone() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let user = #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"x"}"#
        let reply = #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"{\"reply\":\"hi\",\"steps\":[]}"}"#
        let runner = FakeRunner(respond: { _ in
            try Self.writeTranscript(user + "\n", home: home)
            Task {
                try? await Task.sleep(for: .milliseconds(250))
                try? Self.writeTranscript(user + "\n" + reply + "\n", home: home)
            }
            return fakeResult(BrainFixtures.antigravityNewConversation)
        })
        let started = ContinuousClock.now
        let plan = try await AntigravityBrain(runner: runner, pollInterval: .milliseconds(20), home: home).plan(BrainRequest(task: "hi"))
        #expect(plan == Plan(reply: "hi", steps: []))
        #expect(ContinuousClock.now - started >= .milliseconds(250))
    }

    @Test func pollingTimesOut() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(respond: { _ in fakeResult(BrainFixtures.antigravityNewConversation) })
        // Long enough that a starved runner's lateness fits inside six timeouts, which is still far short of the 90 s
        // default a brain that ignored it would use.
        let timeout = Duration.milliseconds(400)
        let brain = AntigravityBrain(runner: runner, timeout: timeout, pollInterval: .milliseconds(50), home: home)
        let started = ContinuousClock.now
        await #expect(throws: SuperdiveError.timeout("Antigravity")) { try await brain.plan(BrainRequest(task: "x")) }
        #expect(ContinuousClock.now - started < timeout + Starved.lag)
    }

    @Test func transcriptStates() {
        let toolCall = #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Let me look.","tool_calls":[{"name":"read_file","args":{}}]}"#
        let generic = #"{"source":"MODEL","type":"GENERIC","status":"DONE","content":"file contents"}"#
        let running = #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"RUNNING","content":"{\"re"}"#
        let done = #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"PONG"}"#
        let partial = #"{"source":"MODEL","type":"PLANNER_RES"#
        let failed = #"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","content":"quota exceeded"}"#
        #expect(AntigravityBrain.state(ofTranscript: "") == .pending)
        #expect(AntigravityBrain.state(ofTranscript: [toolCall, generic, running, partial].joined(separator: "\n")) == .pending)
        #expect(AntigravityBrain.state(ofTranscript: [toolCall, generic, done].joined(separator: "\n")) == .reply("PONG"))
        #expect(AntigravityBrain.state(ofTranscript: failed) == .failed("quota exceeded"))
        #expect(AntigravityBrain.state(ofTranscript: BrainFixtures.antigravityTranscript) != .pending)
    }

    @Test func failedTranscriptStepIsClassified() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(respond: { _ in
            try Self.writeTranscript(#"{"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","content":"RESOURCE_EXHAUSTED: quota"}"#, home: home)
            return fakeResult(BrainFixtures.antigravityNewConversation)
        })
        await #expect(throws: SuperdiveError.brain("Antigravity hit its usage limit. Try again later or switch the Brain.")) {
            try await AntigravityBrain(runner: runner, home: home).plan(BrainRequest(task: "x"))
        }
    }

    @Test func cliErrorJSONIsReported() async throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(respond: { _ in fakeResult(BrainFixtures.antigravityNoAddress, exit: 1) })
        await #expect(throws: SuperdiveError.brain("Antigravity: ANTIGRAVITY_LS_ADDRESS is not set")) {
            try await AntigravityBrain(runner: runner, home: home).plan(BrainRequest(task: "x"))
        }
    }

    @Test func conversationIDsMustBeSafePathComponents() throws {
        let bad = fakeResult(#"{"response":{"newConversation":{"conversationId":"../../etc"}}}"#)
        #expect(throws: SuperdiveError.invalidOutput("Antigravity returned an unexpected conversation id.")) {
            try AntigravityBrain.conversationID(bad, model: "flash")
        }
        let id = try AntigravityBrain.conversationID(fakeResult(BrainFixtures.antigravityNewConversation), model: "flash")
        #expect(id == Self.conversation)
    }

    @Test func status() async throws {
        let ready = try Self.makeHome()
        let noHub = try Self.makeHome(pid: 0)
        let noCLI = try Self.makeHome(withCLI: false)
        defer { for home in [ready, noHub, noCLI] { try? FileManager.default.removeItem(at: home) } }
        #expect(await AntigravityBrain(runner: FakeRunner(), home: ready).status() == .ready(version: "2.39.0"))
        #expect(await AntigravityBrain(runner: FakeRunner(), home: noHub).status() == .unavailable(reason: AntigravityBrain.notRunning))
        #expect(await AntigravityBrain(runner: FakeRunner(), home: noCLI).status() == .missing(hint: AntigravityBrain.installHint))
        await #expect(throws: SuperdiveError.brain(AntigravityBrain.notRunning)) {
            try await AntigravityBrain(runner: FakeRunner(), home: noHub).plan(BrainRequest(task: "x"))
        }
    }
}
