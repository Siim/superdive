import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

@Suite struct BrainClaudeCodeTests {
    static let claude = URL(fileURLWithPath: "/opt/fake/bin/claude")

    static func brain(_ runner: FakeRunner, spare: Bool = false, timeout: Duration = Starved.never,
                      refillDelay: Duration? = nil) -> ClaudeCodeBrain {
        if let refillDelay {
            return ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: claude,
                                   timeout: timeout, keepsWarmSpare: spare, spareLifetime: .seconds(30 * 60),
                                   sessionLifetime: .seconds(30 * 60), refillDelay: refillDelay,
                                   maxSteps: PlanSchema.maxSteps, home: FileManager.default.homeDirectoryForCurrentUser)
        }
        return ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: claude,
                               timeout: timeout, keepsWarmSpare: spare)
    }

    static let expectedPlan = Plan(reply: "Opening Calculator and computing 12 × 7 (84).", steps: [
        Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
        Step(kind: .type, text: "12*7"),
        Step(kind: .key, keys: "return", doneWhen: "the Calculator display shows 84"),
    ])

    @Test func buildsTheExactArgumentList() {
        #expect(ClaudeCodeBrain.arguments(model: "claude-haiku-5-5", effort: "medium") == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--system-prompt", BrainPrompt.streamingSystem, "--tools", "",
            "--no-session-persistence", "--safe-mode", "--model", "claude-haiku-5-5", "--effort", "medium",
            "--strict-mcp-config", "--disable-slash-commands", "--no-chrome",
        ])
    }

    @Test func isolatesTheEnvironmentFromNonessentialTrafficAndIDEIntegration() {
        let base = [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "HOME": "/Users/test",
            "ENABLE_IDE_INTEGRATION": "true",
            "CLAUDE_CODE_AUTO_CONNECT_IDE": "true",
            "CLAUDE_CODE_SSE_PORT": "51234",
            "CLAUDE_CODE_IDE_HOST_OVERRIDE": "192.168.1.5",
            "CLAUDE_CODE_ENABLE_TELEMETRY": "1",
        ]
        let isolated = ClaudeCodeBrain.environment(base)
        #expect(isolated["PATH"] == "/opt/homebrew/bin:/usr/bin")
        #expect(isolated["HOME"] == "/Users/test")
        #expect(isolated["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1")
        #expect(isolated["DISABLE_AUTOUPDATER"] == "1")
        #expect(isolated["DISABLE_TELEMETRY"] == "1")
        #expect(isolated["DISABLE_ERROR_REPORTING"] == "1")
        #expect(isolated["CLAUDE_CODE_AUTO_CONNECT_IDE"] == "false")
        #expect(isolated["CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL"] == "1")
        #expect(isolated["ENABLE_IDE_INTEGRATION"] == "false")
        #expect(isolated["CLAUDE_CODE_SSE_PORT"] == nil)
        #expect(isolated["CLAUDE_CODE_IDE_HOST_OVERRIDE"] == nil)
        #expect(isolated["CLAUDE_CODE_ENABLE_TELEMETRY"] == nil)
    }

    @Test func messageWithImageIsOneUserLineWithThePromptThenTheImage() throws {
        let frame = brainTestFrame()
        let data = try ClaudeCodeBrain.message(prompt: "Task: x", image: frame)
        #expect(data.last == 10)
        #expect(!data.dropLast().contains(10))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "user")
        let message = try #require(object["message"] as? [String: Any])
        #expect(message["role"] as? String == "user")
        let content = try #require(message["content"] as? [[String: Any]])
        #expect(content.count == 2)
        #expect(content[0]["type"] as? String == "text")
        #expect(content[0]["text"] as? String == "Task: x")
        #expect(content[1]["type"] as? String == "image")
        let source = try #require(content[1]["source"] as? [String: Any])
        #expect(source["type"] as? String == "base64")
        #expect(source["media_type"] as? String == "image/jpeg")
        #expect(source["data"] as? String == frame.image.base64EncodedString())
        #expect(Set(content[1].keys) == ["type", "source"])
    }

    @Test func messageWithoutImageHasOnlyThePrompt() throws {
        let data = try ClaudeCodeBrain.message(prompt: "Task: \"quoted\"\nline", image: nil)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let content = try #require((object["message"] as? [String: Any])?["content"] as? [[String: Any]])
        #expect(content.count == 1)
        #expect(content[0]["text"] as? String == "Task: \"quoted\"\nline")
        #expect(!data.dropLast().contains(10))
    }

    @Test func pngFramesUseThePNGMediaType() throws {
        let data = try ClaudeCodeBrain.message(prompt: "p", image: brainTestFrame(format: .png))
        #expect(String(decoding: data, as: UTF8.self).contains("\"media_type\":\"image/png\""))
    }

    /// The captured `--json-schema` run has no text deltas: the result's `structured_output` is the fallback.
    @Test func plansFromTheCapturedStream() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: brainFixtureLines(BrainFixtures.claudeStream)) })
        let brain = Self.brain(runner)
        let frame = brainTestFrame()
        let plan = try await brain.plan(BrainRequest(task: "open Calculator and compute 12 times 7",
                                                     observation: Observation(frame: frame)))
        #expect(plan == Self.expectedPlan)
        let request = try #require(runner.starts.first)
        #expect(request.executable == Self.claude)
        #expect(request.arguments == ClaudeCodeBrain.arguments(model: "claude-sonnet-5-5", effort: "low"))
        #expect(request.environment == ClaudeCodeBrain.environment(runner.env))
        #expect(request.stdin.isEmpty)
        #expect(request.workingDirectory.path.contains("Superdive-brain"))
        // The working folder is gone once the plan returns.
        #expect(!FileManager.default.fileExists(atPath: request.workingDirectory.path))
        let process = try #require(runner.processes.first)
        #expect(process.writes.count == 1)
        #expect(String(decoding: process.writes[0], as: UTF8.self).contains("Reply with the step lines and the end line only."))
        #expect(String(decoding: process.writes[0], as: UTF8.self).contains(frame.image.base64EncodedString()))
        #expect(process.stdinClosed)
        #expect(process.terminated)
        #expect(runner.starts.count == 1) // no spare when disabled
    }

    @Test func fallsBackToJSONInTheResultText() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: [BrainFixtures.claudeTextOnly]) })
        let plan = try await Self.brain(runner).plan(BrainRequest(task: "open notes"))
        #expect(plan.reply == "Done soon")
        #expect(plan.steps.map(\.kind) == [.openApp])
    }

    @Test func warmSpareServesTheNextPlanAndIsReplaced() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: brainFixtureLines(BrainFixtures.claudeStream)) })
        let brain = Self.brain(runner, spare: true, refillDelay: .zero)
        _ = try await brain.plan(BrainRequest(task: "a"))
        #expect(await brain.lastPlanUsedWarmSpare == false)
        // Warm-spare refill runs asynchronously after `openSession()` hands out a process.
        try #require(await brainEventually { await brain.hasWarmSpare && runner.starts.count == 2 })
        let spare = runner.processes[1]
        #expect(spare.writes.isEmpty)
        _ = try await brain.plan(BrainRequest(task: "b"))
        #expect(await brain.lastPlanUsedWarmSpare)
        #expect(spare.writes.count == 1)
        #expect(String(decoding: spare.writes[0], as: UTF8.self).contains("Task: b"))
        try #require(await brainEventually { await brain.hasWarmSpare && runner.starts.count == 3 })
        await brain.shutdown()
        #expect(runner.processes[2].terminated)
    }

    @Test func prewarmMakesTheFirstPlanWarm() async throws {
        let runner = FakeRunner(env: [
            "PATH": "/opt/fake/bin",
            "CLAUDE_CODE_SSE_PORT": "9999",
            "ENABLE_IDE_INTEGRATION": "true",
        ], makeProcess: { _ in FakeProcess(reply: brainFixtureLines(BrainFixtures.claudeStream)) })
        let brain = Self.brain(runner, spare: true)
        await brain.prewarm()
        #expect(runner.starts.count == 1)
        let spareStart = try #require(runner.starts.first)
        #expect(spareStart.arguments.contains("--no-chrome"))
        #expect(spareStart.environment == ClaudeCodeBrain.environment(runner.env))
        _ = try await brain.plan(BrainRequest(task: "a"))
        #expect(await brain.lastPlanUsedWarmSpare)
        await brain.shutdown()
    }

    @Test func deadSpareIsReplacedByAColdStart() async throws {
        let first = FakeProcess(reply: [], alive: false)
        let counter = BrainCounter()
        let runner = FakeRunner(makeProcess: { _ in
            counter.next() == 0 ? first : FakeProcess(reply: brainFixtureLines(BrainFixtures.claudeStream))
        })
        let brain = Self.brain(runner, spare: true)
        await brain.prewarm()
        let plan = try await brain.plan(BrainRequest(task: "a"))
        #expect(plan == Self.expectedPlan)
        #expect(await brain.lastPlanUsedWarmSpare == false)
        #expect(first.terminated)
        await brain.shutdown()
    }

    @Test(arguments: [
        (BrainFixtures.claudeSignedOut, SuperdiveError.harnessSignedOut("Claude Code")),
        (BrainFixtures.claudeForbidden, SuperdiveError.harnessSignedOut("Claude Code")),
        (BrainFixtures.claudeRateLimited, SuperdiveError.brain("Claude Code hit its usage limit. Try again later or switch the Brain.")),
        (BrainFixtures.claudeOverloaded, SuperdiveError.brain("Claude Code is overloaded. Try again in a moment.")),
    ])
    func classifiesErrorResults(line: String, expected: SuperdiveError) async {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: [line]) })
        await #expect(throws: expected) { try await Self.brain(runner).plan(BrainRequest(task: "x")) }
    }

    @Test(arguments: [
        ("Not logged in · Please run /login", SuperdiveError.harnessSignedOut("Claude Code")),
        ("Error: connect ECONNREFUSED 127.0.0.1:443", SuperdiveError.brain("Claude Code can't reach the network.")),
        ("", SuperdiveError.brain("Claude Code stopped without a plan.")),
        ("error: unknown option '--bogus'\nmore help", SuperdiveError.brain("Claude Code: error: unknown option '--bogus'")),
    ])
    func classifiesStderrWhenNoResultArrives(stderr: String, expected: SuperdiveError) async {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: [#"{"type":"system","subtype":"init"}"#], stderr: stderr) })
        await #expect(throws: expected) { try await Self.brain(runner).plan(BrainRequest(task: "x")) }
    }

    @Test func rejectsAPlanThatFailsValidation() async {
        let structured = #"{"reply":null,"steps":[{"kind":"click","target":null,"text":null,"keys":null,"app":null,"direction":null,"doneWhen":null,"risky":false}]}"#
        let line = BrainFixtures.claudeResult(isError: false, status: nil, result: structured, structured: structured)
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: [line]) })
        await #expect(throws: SuperdiveError.invalidOutput("step 1 of the plan has no target")) {
            try await Self.brain(runner).plan(BrainRequest(task: "x"))
        }
    }

    @Test func timesOutAndTerminates() async throws {
        let process = FakeProcess(reply: [])
        let runner = FakeRunner(makeProcess: { _ in process })
        await #expect(throws: SuperdiveError.timeout("Claude Code")) {
            try await Self.brain(runner, timeout: .milliseconds(100)).plan(BrainRequest(task: "x"))
        }
        #expect(process.terminated)
    }

    @Test(.enabled(if: !ClaudeCodeBrain.knownPaths.contains { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }))
    func missingExecutableIsHarnessMissing() async {
        let home = brainTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(env: ["PATH": home.path])
        let brain = ClaudeCodeBrain(runner: runner, keepsWarmSpare: false, home: home)
        await #expect(throws: SuperdiveError.harnessMissing("Claude Code")) { try await brain.plan(BrainRequest(task: "x")) }
        #expect(await brain.status() == .missing(hint: ClaudeCodeBrain.installHint))
    }

    @Test func locatesTheCLIOnThePath() throws {
        let directory = brainTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let found = HarnessLocator.locate("claude", environment: ["PATH": "/nonexistent:\(directory.path)"], knownPaths: [],
                                          home: directory)
        #expect(found?.path == file.path)
        #expect(HarnessLocator.locate("claude", environment: ["PATH": "relative/bin"], knownPaths: ["~/claude"],
                                      home: directory)?.path == file.path)
    }

    @Test func statusIsReadyWhenVersionFlagsAndAuthCheckOut() async {
        let runner = FakeRunner(respond: { request in
            switch request.arguments {
            case ["--version"]: fakeResult(BrainFixtures.claudeVersion)
            case ["--help"]: fakeResult(BrainFixtures.claudeHelp)
            case ["auth", "status", "--json"]: fakeResult(BrainFixtures.claudeAuthStatus)
            default: fakeResult("", exit: 2)
            }
        })
        #expect(await Self.brain(runner).status() == .ready(version: "2.1.347"))
        #expect(runner.runs.map(\.arguments) == [["--version"], ["--help"], ["auth", "status", "--json"]])
        #expect(runner.runs.allSatisfy { $0.environment == ClaudeCodeBrain.environment(runner.env) })
    }

    @Test func statusReportsSignedOutAndOldVersions() async {
        let signedOut = FakeRunner(respond: { request in
            switch request.arguments {
            case ["--version"]: fakeResult(BrainFixtures.claudeVersion)
            case ["--help"]: fakeResult(BrainFixtures.claudeHelp)
            default: fakeResult(BrainFixtures.claudeNotLoggedIn, exit: 1)
            }
        })
        #expect(await Self.brain(signedOut).status() == .signedOut(hint: ClaudeCodeBrain.signInHint))

        let old = FakeRunner(respond: { request in
            request.arguments == ["--version"] ? fakeResult("1.0.0 (Claude Code)") : fakeResult("--print --model --tools")
        })
        guard case .unavailable(let reason) = await Self.brain(old).status() else { Issue.record("expected unavailable"); return }
        #expect(reason.contains("1.0.0"))
        #expect(reason.contains("--include-partial-messages"))
    }

    @Test func authStatusParsing() {
        #expect(ClaudeCodeBrain.authStatus(fakeResult(BrainFixtures.claudeAuthStatus), version: "2") == .ready(version: "2"))
        #expect(ClaudeCodeBrain.authStatus(fakeResult(BrainFixtures.claudeNotLoggedIn), version: "2")
                == .signedOut(hint: ClaudeCodeBrain.signInHint))
        #expect(ClaudeCodeBrain.authStatus(fakeResult("", exit: 1), version: "2") == .signedOut(hint: ClaudeCodeBrain.signInHint))
        #expect(ClaudeCodeBrain.authStatus(fakeResult("garbage"), version: "2")
                == .unavailable(reason: "Claude Code didn't report its sign-in state."))
    }

    @Test func rejectsModelNamesThatLookLikeFlags() async {
        let runner = FakeRunner()
        let brain = ClaudeCodeBrain(model: "--dangerously-skip-permissions", runner: runner, executable: Self.claude,
                                    keepsWarmSpare: false)
        await #expect(throws: SuperdiveError.self) { try await brain.plan(BrainRequest(task: "x")) }
        #expect(runner.starts.isEmpty)
    }
}

final class BrainCounter: Sendable {
    private let value = Mutex(0)
    func next() -> Int {
        value.withLock { value in
            defer { value += 1 }
            return value
        }
    }
}
