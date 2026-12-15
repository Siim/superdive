import Foundation

/// Plans through Codex (`codex exec`), one process per plan. The prompt goes on stdin.
public actor CodexBrain: HarnessBrain {
    public nonisolated let kind = HarnessKind.codex
    public nonisolated let model: String
    public nonisolated let effort: String

    private let runner: any ProcessRunner
    private let executableOverride: URL?
    private let home: URL
    private let timeout: Duration
    private let maxSteps: Int
    private var executable: URL?

    static let knownPaths = [
        "/opt/homebrew/bin/codex", "/usr/local/bin/codex", "~/.local/bin/codex", "~/.npm-global/bin/codex",
        "~/.bun/bin/codex", "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "~/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
    ]
    static let requiredFlags = [
        "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules", "--sandbox", "--cd",
        "--model", "--config", "--output-schema", "--output-last-message", "--image",
    ]
    static let installHint = "Install Codex (developers.openai.com/codex), then run codex login in Terminal."
    static let signInHint = "Open Terminal and run codex login."

    public init(model: String = "gpt-6.2-sol", effort: String = "low", runner: any ProcessRunner = FoundationProcessRunner(),
                executable: URL? = nil, timeout: Duration = .seconds(120), maxSteps: Int = PlanSchema.maxSteps,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.model = model
        self.effort = effort
        self.runner = runner
        self.executableOverride = executable
        self.timeout = timeout
        self.maxSteps = maxSteps
        self.home = home
    }

    /// The exact argument list (after the executable). `--image` takes one or more files, so it goes before the
    /// other flags; placed right before the final `-`, Codex would read that `-` as a second image.
    public static func arguments(model: String, effort: String, cwd: URL, schemaFile: URL, lastMessageFile: URL,
                                 imageFile: URL?) -> [String] {
        var arguments = [
            "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
            "--sandbox", "read-only", "--cd", cwd.path, "-m", model,
            "-c", "model_reasoning_effort=" + harnessTOMLString(effort),
            "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"", "-c", "mcp_servers={}",
            "-c", "developer_instructions=" + harnessTOMLString(BrainPrompt.system),
        ]
        if let imageFile { arguments += ["--image", imageFile.path] }
        arguments += ["--output-schema", schemaFile.path, "--output-last-message", lastMessageFile.path, "-"]
        return arguments
    }

    public func plan(_ request: BrainRequest) async throws -> Plan {
        do {
            try ClaudeCodeBrain.checkModel(model)
            let executable = try await resolveExecutable()
            let environment = await runner.environment()
            let workspace = try HarnessWorkspace.make()
            // Removing the workspace deletes the screenshot as soon as the call returns. This is the only place a
            // frame touches disk: Codex reads images only from files. The folder is 0700 and the file 0600.
            defer { workspace.remove() }
            let schemaFile = try workspace.write(Data(PlanSchema.json.utf8), named: "plan-schema.json")
            var imageFile: URL?
            if let frame = request.observation?.frame {
                imageFile = try workspace.write(frame.image, named: "screen." + frame.format.rawValue)
            }
            let lastMessageFile = workspace.io.appendingPathComponent("last-message.json")
            let prompt = BrainPrompt.user(for: request, screenshotAttached: imageFile != nil)
            let processRequest = ProcessRequest(
                executable: executable,
                arguments: Self.arguments(model: model, effort: effort, cwd: workspace.cwd, schemaFile: schemaFile,
                                          lastMessageFile: lastMessageFile, imageFile: imageFile),
                environment: environment, workingDirectory: workspace.cwd, stdin: Data(prompt.utf8), timeout: timeout)
            let result: ProcessResult
            do { result = try await runner.run(processRequest) } catch ProcessFailure.timedOut(let stdout, let stderr) {
                throw Self.timeoutError(stdout: stdout, stderr: stderr, model: model)
            } catch ProcessFailure.notFound(let path) {
                self.executable = nil // moved or uninstalled: look again next time
                throw ProcessFailure.notFound(path)
            }
            try Task.checkCancellation()
            return try Self.parse(result, lastMessage: Self.readSmallFile(lastMessageFile), model: model, maxSteps: maxSteps)
        } catch {
            throw HarnessErrors.map(error, kind: kind)
        }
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
            return .unavailable(reason: "Codex didn't report its version. Reinstall it and try again.")
        }
        guard let help = await probe(["exec", "--help"]) else {
            return .unavailable(reason: "Codex didn't start. Run codex in Terminal to check it.")
        }
        let flags = HarnessLocator.flags(in: help.stdoutText + "\n" + help.stderrText)
        let missing = Self.requiredFlags.filter { !flags.contains($0) }
        if !missing.isEmpty {
            return .unavailable(reason: "Codex \(version) is too old (no \(missing.joined(separator: ", "))). Update it.")
        }
        guard let login = await probe(["login", "status"]) else {
            return .unavailable(reason: "Codex didn't report its sign-in state.")
        }
        return Self.loginStatus(login, version: version)
    }

    /// `codex login status` prints "Logged in using ChatGPT" (exit 0) or "Not logged in" (exit 1).
    static func loginStatus(_ result: ProcessResult, version: String) -> HarnessStatus {
        let text = result.stdoutText + "\n" + result.stderrText
        if result.exitCode != 0 || text.localizedCaseInsensitiveContains("not logged in") { return .signedOut(hint: signInHint) }
        return .ready(version: version)
    }

    private func locate(_ environment: [String: String]) -> URL? {
        if let executableOverride { return executableOverride }
        return HarnessLocator.locate("codex", environment: environment, knownPaths: Self.knownPaths, home: home)
    }

    private func resolveExecutable() async throws -> URL {
        if let executable { return executable }
        guard let found = locate(await runner.environment()) else { throw SkycloneError.harnessMissing(kind.label) }
        executable = found
        return found
    }

    // MARK: Output

    /// Reads the JSONL events (`turn.completed`, `turn.failed`, `error`, `item.completed` agent messages) and the
    /// last-message file, which wins over the streamed agent message.
    static func parse(_ result: ProcessResult, lastMessage: String?, model: String, maxSteps: Int) throws -> Plan {
        let kind = HarnessKind.codex
        var completed = false
        var failure: String?
        var lastError: String?
        var agentMessage: String?
        for line in result.stdoutText.split(separator: "\n") {
            guard let event = HarnessJSON.object(line) else { continue }
            switch event["type"] as? String {
            case "turn.completed": completed = true
            case "turn.failed": failure = (event["error"] as? [String: Any])?["message"] as? String ?? "turn failed"
            case "error":
                if let message = event["message"] as? String, !message.hasPrefix("Reconnecting...") { lastError = message }
            case "item.completed":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "agent_message" {
                    agentMessage = item["text"] as? String
                }
            default: break
            }
        }
        guard result.exitCode == 0, completed, failure == nil else {
            if let message = failure ?? lastError { throw classify(message, model: model) }
            throw HarnessErrors.classify(result.stderrText, kind: kind, model: model, markers: .codex)
        }
        let fileText = lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = fileText?.isEmpty == false ? fileText : agentMessage
        guard let text, let object = HarnessJSON.extractObject(text) else {
            throw SkycloneError.invalidOutput("Codex answered without a plan.")
        }
        return try PlanDecoding.plan(from: object, kind: kind, maxSteps: maxSteps)
    }

    /// Codex error messages often embed the API error as JSON: `{"type":"error","status":400,"error":{…}}`.
    static func classify(_ message: String, model: String) -> SkycloneError {
        let embedded = HarnessJSON.object(message)
        let status = HarnessJSON.int(embedded?["status"])
        let inner = (embedded?["error"] as? [String: Any]).map { [$0["message"] as? String, $0["code"] as? String] }?
            .compactMap { $0 }.joined(separator: " ")
        return HarnessErrors.classify(inner.map { $0 + " " + message } ?? message, status: status, kind: .codex, model: model,
                                      markers: .codex)
    }

    /// A timeout still reports the cause when Codex said why it kept retrying (signed out, network down).
    static func timeoutError(stdout: Data, stderr: Data, model: String) -> SkycloneError {
        var messages = [String(decoding: stderr, as: UTF8.self)]
        for line in String(decoding: stdout, as: UTF8.self).split(separator: "\n") {
            guard let event = HarnessJSON.object(line) else { continue }
            if event["type"] as? String == "error", let message = event["message"] as? String { messages.append(message) }
        }
        let error = HarnessErrors.classify(messages.joined(separator: "\n"), kind: .codex, model: model, markers: .codex)
        if case .harnessSignedOut = error { return error }
        if case .brain(let message) = error, message.contains("network") || message.contains("usage limit") { return error }
        return .timeout(HarnessKind.codex.label)
    }

    static func readSmallFile(_ url: URL, limit: Int = 4 << 20) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit), data.count < limit else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// A TOML basic string, for `-c key=value` overrides.
func harnessTOMLString(_ text: String) -> String {
    var encoded = "\""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 0x22: encoded += "\\\""
        case 0x5c: encoded += "\\\\"
        case 0x08: encoded += "\\b"
        case 0x09: encoded += "\\t"
        case 0x0a: encoded += "\\n"
        case 0x0c: encoded += "\\f"
        case 0x0d: encoded += "\\r"
        case 0x00...0x1f, 0x7f: encoded += String(format: "\\u%04X", scalar.value)
        default: encoded.unicodeScalars.append(scalar)
        }
    }
    return encoded + "\""
}
