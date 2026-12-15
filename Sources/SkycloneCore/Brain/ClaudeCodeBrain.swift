import Foundation

/// Plans through Claude Code (`claude -p`), one stream-json user message per plan.
///
/// Warm spare: Claude Code takes a few hundred ms to boot before it reads stdin. The Brain keeps one process
/// already started with the same flags and waiting on stdin, uses it for the next plan, and immediately starts a
/// replacement. Each process still answers exactly one message (stdin is closed after it), so no conversation
/// state carries over between plans. A spare lives at most `spareLifetime`; a dead or expired spare is replaced
/// by a cold start.
public actor ClaudeCodeBrain: HarnessBrain {
    public nonisolated let kind = HarnessKind.claudeCode
    public nonisolated let model: String
    public nonisolated let effort: String
    /// Whether the most recent plan ran on a warm spare.
    public private(set) var lastPlanUsedWarmSpare = false

    private let runner: any ProcessRunner
    private let executableOverride: URL?
    private let home: URL
    private let timeout: Duration
    private let keepsWarmSpare: Bool
    private let spareLifetime: Duration
    private let maxSteps: Int
    private var executable: URL?
    private var spare: Spare?

    struct Spare: Sendable {
        let process: any RunningProcess
        let workspace: HarnessWorkspace
    }

    static let knownPaths = [
        "~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "~/.npm-global/bin/claude",
        "~/.bun/bin/claude", "~/.claude/local/claude",
    ]
    static let requiredFlags = [
        "--print", "--input-format", "--output-format", "--verbose", "--json-schema", "--system-prompt", "--tools",
        "--no-session-persistence", "--safe-mode", "--model", "--effort", "--strict-mcp-config",
        "--disable-slash-commands",
    ]
    static let installHint = "Install Claude Code from claude.com/code, then run claude once in Terminal to sign in."
    static let signInHint = "Open Terminal, run claude, and sign in."

    public init(model: String = "claude-sonnet-5-5", effort: String = "low",
                runner: any ProcessRunner = FoundationProcessRunner(), executable: URL? = nil,
                timeout: Duration = .seconds(90), keepsWarmSpare: Bool = true, spareLifetime: Duration = .seconds(30 * 60),
                maxSteps: Int = PlanSchema.maxSteps,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.model = model
        self.effort = effort
        self.runner = runner
        self.executableOverride = executable
        self.timeout = timeout
        self.keepsWarmSpare = keepsWarmSpare
        self.spareLifetime = spareLifetime
        self.maxSteps = maxSteps
        self.home = home
    }

    deinit {
        spare?.process.terminate()
        spare?.workspace.remove()
    }

    /// The exact argument list (after the executable).
    public static func arguments(model: String, effort: String) -> [String] {
        [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--json-schema", PlanSchema.json, "--system-prompt", BrainPrompt.system, "--tools", "",
            "--no-session-persistence", "--safe-mode", "--model", model, "--effort", effort,
            "--strict-mcp-config", "--disable-slash-commands",
        ]
    }

    /// The one stream-json user message: the screenshot after its label when there is one, then the prompt. Ends in LF.
    public static func message(prompt: String, image: Frame?) throws -> Data {
        var content: [ClaudeStreamContent] = []
        if let image {
            content.append(.text("Screenshot of the current screen:"))
            content.append(.image(mediaType: image.format.mimeType, base64: image.image.base64EncodedString()))
        }
        content.append(.text(prompt))
        let envelope = ClaudeStreamMessage(message: .init(content: content))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do { return try encoder.encode(envelope) + Data("\n".utf8) } catch {
            throw SkycloneError.brain("Couldn't encode the Claude Code request.")
        }
    }

    public func plan(_ request: BrainRequest) async throws -> Plan {
        do {
            try Self.checkModel(model)
            let image = request.observation?.frame
            let message = try Self.message(prompt: BrainPrompt.user(for: request, screenshotAttached: image != nil), image: image)
            let current = try await take()
            defer {
                current.process.closeStdin()
                current.process.terminate()
                current.workspace.remove()
            }
            // A failed write means the process already exited; its stderr explains why.
            try? await current.process.write(message)
            current.process.closeStdin()
            if keepsWarmSpare { await refill() }
            let line = try await Self.resultLine(from: current.process, timeout: timeout)
            try Task.checkCancellation()
            return try Self.parse(resultLine: line, stderr: current.process.stderr(), model: model, maxSteps: maxSteps)
        } catch {
            throw HarnessErrors.map(error, kind: kind)
        }
    }

    public func prewarm() async {
        guard keepsWarmSpare else { return }
        await refill()
    }

    public func shutdown() async {
        spare?.process.terminate()
        spare?.workspace.remove()
        spare = nil
    }

    public func status() async -> HarnessStatus {
        let environment = await runner.environment()
        guard let executable = locate(environment) else { return .missing(hint: Self.installHint) }
        guard let workspace = try? HarnessWorkspace.make() else { return .unavailable(reason: "Couldn't create a private working folder.") }
        defer { workspace.remove() }
        func probe(_ arguments: [String]) async -> ProcessResult? {
            try? await runner.run(ProcessRequest(executable: executable, arguments: arguments, environment: environment,
                                                 workingDirectory: workspace.cwd, timeout: .seconds(10), maxOutputBytes: 1 << 20))
        }
        guard let versionResult = await probe(["--version"]), versionResult.exitCode == 0,
              let version = HarnessLocator.version(in: versionResult.stdoutText) else {
            return .unavailable(reason: "Claude Code didn't report its version. Reinstall it and try again.")
        }
        guard let help = await probe(["--help"]) else {
            return .unavailable(reason: "Claude Code didn't start. Run claude in Terminal to check it.")
        }
        let missing = Self.requiredFlags.filter { !HarnessLocator.flags(in: help.stdoutText + "\n" + help.stderrText).contains($0) }
        if !missing.isEmpty {
            return .unavailable(reason: "Claude Code \(version) is too old (no \(missing.joined(separator: ", "))). Update it with claude update.")
        }
        guard let auth = await probe(["auth", "status", "--json"]) else {
            return .unavailable(reason: "Claude Code didn't report its sign-in state.")
        }
        return Self.authStatus(auth, version: version)
    }

    /// `claude auth status --json` prints `{"loggedIn": true, "authMethod": …}`; exit 1 or loggedIn false is signed out.
    static func authStatus(_ result: ProcessResult, version: String) -> HarnessStatus {
        let object = HarnessJSON.extractObject(result.stdoutText)
        if result.exitCode != 0 || object?["loggedIn"] as? Bool == false
            || result.stdoutText.localizedCaseInsensitiveContains("not logged in") {
            return .signedOut(hint: signInHint)
        }
        guard object?["loggedIn"] as? Bool == true else {
            return .unavailable(reason: "Claude Code didn't report its sign-in state.")
        }
        return .ready(version: version)
    }

    // MARK: Processes

    private func locate(_ environment: [String: String]) -> URL? {
        if let executableOverride { return executableOverride }
        return HarnessLocator.locate("claude", environment: environment, knownPaths: Self.knownPaths, home: home)
    }

    private func resolveExecutable() async throws -> URL {
        if let executable { return executable }
        guard let found = locate(await runner.environment()) else { throw SkycloneError.harnessMissing(kind.label) }
        executable = found
        return found
    }

    private func spawn() async throws -> Spare {
        let executable = try await resolveExecutable()
        let environment = await runner.environment()
        let workspace = try HarnessWorkspace.make()
        do {
            let process = try await runner.start(ProcessRequest(
                executable: executable, arguments: Self.arguments(model: model, effort: effort), environment: environment,
                workingDirectory: workspace.cwd, timeout: spareLifetime))
            return Spare(process: process, workspace: workspace)
        } catch {
            workspace.remove()
            if case ProcessFailure.notFound = error { self.executable = nil } // moved or uninstalled: look again next time
            throw error
        }
    }

    /// The warm spare when it's still alive, else a cold start.
    private func take() async throws -> Spare {
        if let spare {
            self.spare = nil
            if spare.process.isRunning {
                lastPlanUsedWarmSpare = true
                return spare
            }
            spare.process.terminate()
            spare.workspace.remove()
        }
        lastPlanUsedWarmSpare = false
        return try await spawn()
    }

    private func refill() async {
        guard spare == nil, let fresh = try? await spawn() else { return }
        if spare == nil {
            spare = fresh
        } else {
            fresh.process.terminate()
            fresh.workspace.remove()
        }
    }

    // MARK: Output

    /// Reads stdout lines until the `{"type":"result",…}` event. Nil when stdout ends first.
    static func resultLine(from process: any RunningProcess, timeout: Duration) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                for await line in process.lines where line.contains("\"result\"") {
                    if HarnessJSON.object(line)?["type"] as? String == "result" { return line }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SkycloneError.timeout(HarnessKind.claudeCode.label)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    /// The result event as a validated Plan: `structured_output`, else JSON extracted from `result`.
    static func parse(resultLine: String?, stderr: Data, model: String, maxSteps: Int) throws -> Plan {
        let kind = HarnessKind.claudeCode
        let stderrText = String(decoding: stderr, as: UTF8.self)
        guard let resultLine, let object = HarnessJSON.object(resultLine) else {
            throw HarnessErrors.classify(stderrText, kind: kind, model: model, markers: .claude)
        }
        let isError = object["is_error"] as? Bool ?? false
        let subtype = object["subtype"] as? String ?? "success"
        let text = object["result"] as? String
        if isError || subtype != "success" {
            let errors = (object["errors"] as? [Any])?.compactMap { $0 as? String }.joined(separator: "\n")
            let message = [text, errors, HarnessErrors.firstLine(stderrText)].compactMap { $0 }.first { !$0.isEmpty }
                ?? (subtype == "success" ? "" : subtype)
            throw HarnessErrors.classify(message, status: HarnessJSON.int(object["api_error_status"]), kind: kind,
                                         model: model, markers: .claude)
        }
        if let structured = object["structured_output"] as? [String: Any] {
            return try PlanDecoding.plan(from: structured, kind: kind, maxSteps: maxSteps)
        }
        if let text, let extracted = HarnessJSON.extractObject(text) {
            return try PlanDecoding.plan(from: extracted, kind: kind, maxSteps: maxSteps)
        }
        if object["stop_reason"] as? String == "refusal" { throw SkycloneError.refused("Claude declined this task.") }
        throw SkycloneError.invalidOutput("Claude Code answered without a plan.")
    }

    static func checkModel(_ model: String) throws {
        guard !model.isEmpty, !model.hasPrefix("-"), !model.contains("\0"), model.count <= 200 else {
            throw SkycloneError.brain("The Brain model name isn't valid. Pick one in Settings.")
        }
    }
}

// MARK: - stream-json message

struct ClaudeStreamMessage: Encodable {
    var type = "user"
    var message: Body

    struct Body: Encodable {
        var role = "user"
        var content: [ClaudeStreamContent]
    }
}

enum ClaudeStreamContent: Encodable {
    case text(String)
    case image(mediaType: String, base64: String)

    private enum Keys: String, CodingKey { case type, text, source }
    private enum SourceKeys: String, CodingKey { case type, media_type, data }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .image(let mediaType, let base64):
            try container.encode("image", forKey: .type)
            var source = container.nestedContainer(keyedBy: SourceKeys.self, forKey: .source)
            try source.encode("base64", forKey: .type)
            try source.encode(mediaType, forKey: .media_type)
            try source.encode(base64, forKey: .data)
        }
    }
}
