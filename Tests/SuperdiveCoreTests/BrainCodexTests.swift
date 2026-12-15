import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

@Suite struct BrainCodexTests {
    static let codex = URL(fileURLWithPath: "/opt/fake/bin/codex")

    /// The `codex exec` fallback (a CLI without app-server).
    static func brain(_ runner: FakeRunner) -> CodexBrain {
        CodexBrain(model: "gpt-6-luna", effort: "low", runner: runner, executable: codex, transport: .exec)
    }

    static func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).map { arguments[$0 + 1] }
    }

    @Test func buildsTheExactArgumentListWithoutAnImage() {
        let cwd = URL(fileURLWithPath: "/tmp/w/cwd")
        let arguments = CodexBrain.arguments(model: "gpt-6-luna", effort: "low", cwd: cwd,
                                             schemaFile: URL(fileURLWithPath: "/tmp/w/io/plan-schema.json"),
                                             lastMessageFile: URL(fileURLWithPath: "/tmp/w/io/last-message.json"), imageFile: nil)
        #expect(arguments == [
            "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
            "--sandbox", "read-only", "--cd", "/tmp/w/cwd", "-m", "gpt-6-luna",
            "-c", "model_reasoning_effort=\"low\"", "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"",
            "-c", "mcp_servers={}", "-c", "developer_instructions=" + harnessTOMLString(BrainPrompt.system),
            "--output-schema", "/tmp/w/io/plan-schema.json", "--output-last-message", "/tmp/w/io/last-message.json", "-",
        ])
    }

    @Test func imageGoesBeforeTheOtherFlagsSoTheDashStaysThePrompt() {
        let arguments = CodexBrain.arguments(model: "m", effort: "high", cwd: URL(fileURLWithPath: "/c"),
                                             schemaFile: URL(fileURLWithPath: "/s"), lastMessageFile: URL(fileURLWithPath: "/l"),
                                             imageFile: URL(fileURLWithPath: "/io/screen.jpg"))
        #expect(Array(arguments.suffix(7)) == ["--image", "/io/screen.jpg", "--output-schema", "/s", "--output-last-message", "/l", "-"])
    }

    @Test func tomlStringsEscapeQuotesBackslashesAndControls() {
        #expect(harnessTOMLString("a \"b\" \\ c\nd\te\u{1}") == #""a \"b\" \\ c\nd\te\u0001""#)
    }

    @Test func plansFromCapturedOutputAndCleansUpTheScreenshot() async throws {
        let seen = Mutex<(schema: String?, image: Data?, imageMode: Int?, stdin: String?)>((nil, nil, nil, nil))
        let frame = brainTestFrame(bytes: [0xFF, 0xD8, 9, 9, 9])
        let runner = FakeRunner(respond: { request in
            let schema = Self.value(after: "--output-schema", in: request.arguments)!
            let image = Self.value(after: "--image", in: request.arguments)!
            let attributes = try FileManager.default.attributesOfItem(atPath: image)
            seen.withLock {
                $0 = (try? String(contentsOfFile: schema, encoding: .utf8), FileManager.default.contents(atPath: image),
                      (attributes[.posixPermissions] as? NSNumber)?.intValue, String(decoding: request.stdin, as: UTF8.self))
            }
            try Data(BrainFixtures.codexSuccessLastMessage.utf8)
                .write(to: URL(fileURLWithPath: Self.value(after: "--output-last-message", in: request.arguments)!))
            return fakeResult(BrainFixtures.codexSuccessStdout)
        })
        let plan = try await Self.brain(runner).plan(BrainRequest(task: "open Calculator and compute 12 times 7",
                                                                  observation: Observation(frame: frame)))
        #expect(plan == BrainFixtures.calculatorPlan)
        let snapshot = seen.withLock { $0 }
        #expect(snapshot.schema == PlanSchema.json)
        #expect(snapshot.image == frame.image)
        #expect(snapshot.imageMode == 0o600)
        #expect(snapshot.stdin?.hasPrefix("Task: open Calculator and compute 12 times 7") == true)
        #expect(snapshot.stdin?.contains("A screenshot of the current screen is attached.") == true)
        let request = try #require(runner.runs.first)
        #expect(request.executable == Self.codex)
        #expect(Self.value(after: "--cd", in: request.arguments) == request.workingDirectory.path)
        let image = try #require(Self.value(after: "--image", in: request.arguments))
        #expect(!FileManager.default.fileExists(atPath: image))
        #expect(!FileManager.default.fileExists(atPath: request.workingDirectory.deletingLastPathComponent().path))
        let workspaceMode = try? FileManager.default.attributesOfItem(atPath: request.workingDirectory.path)
        #expect(workspaceMode == nil)
    }

    @Test func noImageFlagWithoutAFrame() async throws {
        let runner = FakeRunner(respond: { _ in fakeResult(BrainFixtures.codexSuccessStdout) })
        let plan = try await Self.brain(runner).plan(BrainRequest(task: "x"))
        #expect(plan == BrainFixtures.calculatorPlan) // from the agent_message: no last-message file was written
        #expect(runner.runs.first?.arguments.contains("--image") == false)
    }

    @Test func modelNotFoundIsReportedAsAModelProblem() async {
        let runner = FakeRunner(respond: { _ in fakeResult(BrainFixtures.codexModelNotFoundStdout, exit: 1) })
        await #expect(throws: SuperdiveError.brain("Codex can't use the model gpt-6-luna. Pick another in Settings.")) {
            try await Self.brain(runner).plan(BrainRequest(task: "x"))
        }
    }

    @Test func signedOutIsReportedAsSignedOut() async {
        let runner = FakeRunner(respond: { _ in
            fakeResult(BrainFixtures.codexSignedOutStdout, stderr: BrainFixtures.codexSignedOutStderr, exit: 1)
        })
        await #expect(throws: SuperdiveError.harnessSignedOut("Codex")) { try await Self.brain(runner).plan(BrainRequest(task: "x")) }
    }

    @Test(arguments: [
        ("{\"type\":\"turn.failed\",\"error\":{\"message\":\"You've hit your usage limit.\"}}", SuperdiveError.brain("Codex hit its usage limit. Try again later or switch the Brain.")),
        ("{\"type\":\"error\",\"message\":\"stream error: error sending request for url (https://api.openai.com)\"}", SuperdiveError.brain("Codex can't reach the network.")),
        ("{\"type\":\"turn.failed\",\"error\":{\"message\":\"{\\\"type\\\":\\\"error\\\",\\\"status\\\":429,\\\"error\\\":{\\\"message\\\":\\\"slow down\\\"}}\"}}", SuperdiveError.brain("Codex hit its usage limit. Try again later or switch the Brain.")),
    ])
    func classifiesTurnFailures(stdout: String, expected: SuperdiveError) async {
        let runner = FakeRunner(respond: { _ in fakeResult(stdout, exit: 1) })
        await #expect(throws: expected) { try await Self.brain(runner).plan(BrainRequest(task: "x")) }
    }

    @Test func emptyOutputClassifiesStderr() async {
        let runner = FakeRunner(respond: { _ in fakeResult("", stderr: "Error: Not logged in", exit: 1) })
        await #expect(throws: SuperdiveError.harnessSignedOut("Codex")) { try await Self.brain(runner).plan(BrainRequest(task: "x")) }
    }

    @Test func timeoutKeepsTheCauseWhenCodexSaidWhy() async {
        let signedOut = FakeRunner(respond: { _ in
            throw ProcessFailure.timedOut(stdout: Data(BrainFixtures.codexSignedOutStdout.utf8), stderr: Data())
        })
        await #expect(throws: SuperdiveError.harnessSignedOut("Codex")) { try await Self.brain(signedOut).plan(BrainRequest(task: "x")) }
        let slow = FakeRunner(respond: { _ in throw ProcessFailure.timedOut(stdout: Data(), stderr: Data()) })
        await #expect(throws: SuperdiveError.timeout("Codex")) { try await Self.brain(slow).plan(BrainRequest(task: "x")) }
    }

    @Test func answerWithoutJSONIsInvalidOutput() async {
        let stdout = #"{"type":"item.completed","item":{"type":"agent_message","text":"I can't help with that."}}"# + "\n"
            + #"{"type":"turn.completed","usage":{}}"#
        let runner = FakeRunner(respond: { _ in fakeResult(stdout) })
        await #expect(throws: SuperdiveError.invalidOutput("Codex answered without a plan.")) {
            try await Self.brain(runner).plan(BrainRequest(task: "x"))
        }
    }

    @Test func statusChecksVersionAppServerAndLogin() async {
        let loggedIn = FakeRunner(respond: { request in
            switch request.arguments {
            case ["--version"]: fakeResult(BrainFixtures.codexVersion)
            case ["app-server", "--help"]: fakeResult(CodexServerRunner.appServerHelp)
            case ["login", "status"]: fakeResult(BrainFixtures.codexLoggedIn)
            default: fakeResult("", exit: 2)
            }
        })
        let brain = CodexBrain(model: "gpt-6-sol", runner: loggedIn, executable: Self.codex)
        #expect(await brain.status() == .ready(version: "0.164.0"))
        #expect(loggedIn.runs.map(\.arguments) == [["--version"], ["app-server", "--help"], ["login", "status"]])

        let loggedOut = FakeRunner(respond: { request in
            switch request.arguments {
            case ["--version"]: fakeResult(BrainFixtures.codexVersion)
            case ["app-server", "--help"]: fakeResult(CodexServerRunner.appServerHelp)
            default: fakeResult(BrainFixtures.codexLoggedOut, exit: 1)
            }
        })
        #expect(await CodexBrain(runner: loggedOut, executable: Self.codex).status() == .signedOut(hint: CodexBrain.signInHint))
    }

    /// Without app-server, status checks the `codex exec` flags the fallback needs.
    @Test func statusWithoutAppServerChecksTheExecFlags() async {
        func runner(execHelp: String) -> FakeRunner {
            FakeRunner(respond: { request in
                switch request.arguments {
                case ["--version"]: fakeResult(BrainFixtures.codexVersion)
                case ["app-server", "--help"]: fakeResult("", stderr: "error: unrecognized subcommand 'app-server'", exit: 2)
                case ["exec", "--help"]: fakeResult(execHelp)
                case ["login", "status"]: fakeResult(BrainFixtures.codexLoggedIn)
                default: fakeResult("", exit: 2)
                }
            })
        }
        let complete = runner(execHelp: BrainFixtures.codexExecHelp)
        #expect(await CodexBrain(runner: complete, executable: Self.codex).status() == .ready(version: "0.164.0"))
        #expect(complete.runs.map(\.arguments) == [["--version"], ["app-server", "--help"], ["exec", "--help"], ["login", "status"]])
        let old = runner(execHelp: "Usage: codex exec [OPTIONS]\n  --json\n")
        guard case .unavailable(let reason) = await CodexBrain(runner: old, executable: Self.codex).status() else {
            Issue.record("an old CLI should be unavailable")
            return
        }
        #expect(reason.hasPrefix("Codex 0.164.0 is too old (no --ephemeral"))
        // A Brain that requires app-server says so.
        let required = CodexBrain(runner: complete, executable: Self.codex, transport: .appServer)
        #expect(await required.status() == .unavailable(reason: "Codex 0.164.0 has no app-server Superdive can use. Update it."))
    }

    @Test func helpFlagsIncludeShortAndLongForms() {
        let help = "  -c, --config <key=value>\n  -i, --image <FILE>...\n      --ignore-rules\n"
        #expect(HarnessLocator.flags(in: help) == ["--config", "--image", "--ignore-rules"])
        #expect(HarnessLocator.version(in: "codex-cli 0.164.0") == "0.164.0")
        #expect(HarnessLocator.version(in: "2.1.347 (Claude Code)") == "2.1.347")
    }
}
