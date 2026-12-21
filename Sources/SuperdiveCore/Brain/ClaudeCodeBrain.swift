import Foundation

/// Plans through Claude Code (`claude -p` with stream-json in and out and partial messages), one process per task.
///
/// `open()` returns a `ClaudeSession`: the process stays up for the task and each re-plan or continuation is another
/// message on its stdin. Steps stream as NDJSON lines (see `BrainPrompt.streamingSystem`). `plan(_:)` is one turn
/// on a fresh session, collected into a `Plan`.
///
/// Warm spare: Claude Code takes a few hundred ms to boot before it reads stdin. The Brain keeps one process
/// already started with the same flags and waiting on stdin, hands it to the next session, and immediately starts a
/// replacement. A spare is used while it is younger than `spareLifetime`; a dead or expired spare is replaced by a
/// cold start. A process lives at most `spareLifetime + sessionLifetime`.
public actor ClaudeCodeBrain: HarnessBrain {
    public nonisolated let kind = HarnessKind.claudeCode
    public nonisolated var supportsStreaming: Bool { true }
    public nonisolated let model: String
    public nonisolated let effort: String
    public nonisolated let speedTier: BrainSpeedTier
    public nonisolated var sessionFingerprint: BrainSessionFingerprint {
        BrainSessionFingerprint(harness: kind, brainType: String(reflecting: Self.self), model: model, effort: effort,
                                speedTier: speedTier.effective(for: .claudeCode))
    }
    public nonisolated func preferredImageDetail(isFirstSessionTurn: Bool, sharpLook: Bool) -> FrameDetail {
        sharpLook ? .look : .glance
    }
    /// Whether the most recent plan or session ran on a warm spare.
    public private(set) var lastPlanUsedWarmSpare = false

    private let runner: any ProcessRunner
    private let executableOverride: URL?
    private let home: URL
    private let timeout: Duration
    private let keepsWarmSpare: Bool
    private let spareLifetime: Duration
    private let sessionLifetime: Duration
    private let refillDelay: Duration
    private let maxSteps: Int
    private var executable: URL?
    private var spare: Spare?
    /// The spare being started, or waiting out `refillDelay`.
    private var refilling: Task<Void, Never>?
    /// True while `refilling` is sleeping out `refillDelay` before spawning.
    private var refillingDelayed = false
    /// Monotonic token so a cancelled delayed refill never clears a newer immediate refill's handle.
    private var refillID = 0
    /// Bumped by `shutdown()`, so a spare that finishes starting afterwards is discarded.
    private var generation = 0

    struct Spare: Sendable {
        let process: any RunningProcess
        let workspace: HarnessWorkspace
        let startedAt: ContinuousClock.Instant
    }

    static let knownPaths = [
        "~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "~/.npm-global/bin/claude",
        "~/.bun/bin/claude", "~/.claude/local/claude",
    ]
    static let requiredFlags = [
        "--print", "--input-format", "--output-format", "--verbose", "--include-partial-messages", "--system-prompt", "--tools",
        "--no-session-persistence", "--safe-mode", "--model", "--effort", "--strict-mcp-config",
        "--disable-slash-commands", "--no-chrome",
    ]
    /// Environment variables set on every `claude` process so it makes no non-essential background calls, IDE
    /// auto-connects or extension installs that could probe local networks or parent editors.
    static let isolatedEnvironment: [String: String] = [
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "DISABLE_AUTOUPDATER": "1",
        "DISABLE_TELEMETRY": "1",
        "DISABLE_ERROR_REPORTING": "1",
        "CLAUDE_CODE_AUTO_CONNECT_IDE": "false",
        "CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL": "1",
        "ENABLE_IDE_INTEGRATION": "false",
    ]
    /// Inherited editor/telemetry variables stripped so a `claude` child never dials a parent IDE bridge or local OTel
    /// collector.
    static let strippedEnvironmentKeys = [
        "CLAUDE_CODE_SSE_PORT",
        "CLAUDE_CODE_IDE_HOST_OVERRIDE",
        "CLAUDE_CODE_ENABLE_TELEMETRY",
    ]
    static let installHint = "Install Claude Code from claude.com/code, then run claude once in Terminal to sign in."
    static let signInHint = "Open Terminal, run claude, and sign in."

    public init(model: String = "claude-sonnet-5-5", effort: String = "low", speedTier: BrainSpeedTier = .standard,
                runner: any ProcessRunner = FoundationProcessRunner.shared, executable: URL? = nil,
                timeout: Duration = .seconds(90), keepsWarmSpare: Bool = true, spareLifetime: Duration = .seconds(30 * 60),
                sessionLifetime: Duration = .seconds(30 * 60), maxSteps: Int = PlanSchema.maxSteps,
                home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) {
        self.init(model: model, effort: effort, speedTier: speedTier, runner: runner, executable: executable,
                  timeout: timeout, keepsWarmSpare: keepsWarmSpare, spareLifetime: spareLifetime,
                  sessionLifetime: sessionLifetime, refillDelay: .milliseconds(250), maxSteps: maxSteps, home: home)
    }

    init(model: String, effort: String, speedTier: BrainSpeedTier = .standard, runner: any ProcessRunner,
         executable: URL?, timeout: Duration, keepsWarmSpare: Bool, spareLifetime: Duration,
         sessionLifetime: Duration, refillDelay: Duration, maxSteps: Int, home: URL) {
        self.model = model
        self.effort = effort
        self.speedTier = speedTier
        self.runner = runner
        self.executableOverride = executable
        self.timeout = timeout
        self.keepsWarmSpare = keepsWarmSpare
        self.spareLifetime = spareLifetime
        self.sessionLifetime = sessionLifetime
        self.refillDelay = refillDelay
        self.maxSteps = maxSteps
        self.home = home
    }

    isolated deinit {
        refilling?.cancel()
        spare?.process.terminate()
        spare?.workspace.remove()
    }

    /// The exact argument list (after the executable). No `--json-schema`: it turns the answer into one
    /// StructuredOutput tool call that arrives all at once, while plain text lines stream.
    public static func arguments(model: String, effort: String, fastMode: Bool = false) -> [String] {
        var arguments = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--system-prompt", BrainPrompt.streamingSystem, "--tools", "",
            "--no-session-persistence", "--safe-mode", "--model", model, "--effort", effort,
            "--strict-mcp-config", "--disable-slash-commands", "--no-chrome",
        ]
        if fastMode {
            arguments += ["--settings", #"{"fastMode":true}"#]
        }
        return arguments
    }

    /// `base` with non-essential background traffic, IDE auto-connect/install and inherited editor/telemetry bridges
    /// switched off, while keeping `PATH` and the user's auth environment intact.
    public static func environment(_ base: [String: String]) -> [String: String] {
        var environment = base
        for key in strippedEnvironmentKeys { environment.removeValue(forKey: key) }
        for (key, value) in isolatedEnvironment { environment[key] = value }
        return environment
    }

    /// One stream-json user message: the prompt, then the screenshot when there is one (dynamic content last).
    /// Ends in LF.
    public static func message(prompt: String, image: Frame?) throws -> Data {
        try message(prompt: prompt, attaching: image.map { ($0.image, $0.format) })
    }

    static func message(prompt: String, attaching image: (data: Data, format: ImageFormat)?) throws -> Data {
        var content: [ClaudeStreamContent] = [.text(prompt)]
        if let image {
            content.append(.image(mediaType: image.format.mimeType, base64: image.data.base64EncodedString()))
        }
        let envelope = ClaudeStreamMessage(message: .init(content: content))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do { return try encoder.encode(envelope) + Data("\n".utf8) } catch {
            throw SuperdiveError.brain("Couldn't encode the Claude Code request.")
        }
    }

    /// One turn on a fresh session, collected. The session closes when the plan returns.
    public func plan(_ request: BrainRequest) async throws -> Plan {
        try await planDetailed(request).plan
    }

    /// One turn on a fresh session, returning both the plan and the reported token usage (when available).
    public func planDetailed(_ request: BrainRequest) async throws -> (plan: Plan, usage: BrainUsage?) {
        do {
            let session = try await openSession(effort: request.effort)
            do {
                let plan = try await Self.collect(session.turn(request))
                await session.drainTelemetry(within: .milliseconds(250))
                let usage = await session.lastUsage
                await session.close()
                return (plan, usage)
            } catch {
                await session.close()
                throw error
            }
        } catch {
            throw HarnessErrors.map(error, kind: kind)
        }
    }

    /// A session on the warm spare (or a cold start). When the process can't start, every turn fails with why.
    public func open() async -> any BrainSession {
        await open(effort: nil)
    }

    /// A session configured for `effort` (reusing the warm spare when `effort` is nil or matches the Brain's default,
    /// or starting a fresh process at `effort` so higher-complexity tasks run with deeper reasoning).
    public func open(effort requested: String?) async -> any BrainSession {
        do { return try await openSession(effort: requested) } catch {
            let mapped = HarnessErrors.map(error, kind: kind)
            return FailedBrainSession(error: mapped as? SuperdiveError ?? .brain("\(kind.label) couldn't be started."))
        }
    }

    public func openSession(effort requested: String? = nil) async throws -> ClaudeSession {
        try Self.checkModel(model)
        let targetEffort = requested.flatMap(BrainEffort.init(rawValue:))?.rawValue ?? effort
        if targetEffort == effort {
            let (current, warm) = try await take()
            let session = ClaudeSession(process: current.process, workspace: current.workspace, model: model, effort: effort,
                                        usedWarmSpare: warm, timeout: timeout, maxSteps: maxSteps)
            if keepsWarmSpare { refillSoon() }
            return session
        }
        lastPlanUsedWarmSpare = false
        let current = try await spawn(effort: targetEffort)
        return ClaudeSession(process: current.process, workspace: current.workspace, model: model, effort: targetEffort,
                             usedWarmSpare: false, timeout: timeout, maxSteps: maxSteps)
    }

    /// Steps until the end line, as a Plan. A stream that ends without it throws `missingEnd`.
    static func collect(_ events: AsyncThrowingStream<PlanEvent, any Error>,
                        missingEnd: SuperdiveError = ClaudeSession.missingEndLine) async throws -> Plan {
        var steps: [Step] = []
        for try await event in events {
            switch event {
            case .step(let step): steps.append(step)
            case .replace(let index, let step):
                guard steps.indices.contains(index) else {
                    throw SuperdiveError.invalidOutput("The plan tried to change a step that doesn't exist.")
                }
                steps[index] = step
            case .drop(let index):
                guard steps.indices.contains(index) else {
                    throw SuperdiveError.invalidOutput("The plan tried to drop a step that doesn't exist.")
                }
                steps.remove(at: index)
            case .end(let reply, let more): return Plan(reply: reply, steps: steps, more: more)
            }
        }
        try Task.checkCancellation()
        throw missingEnd
    }

    public func prewarm() async {
        guard keepsWarmSpare else { return }
        if let existing = spare, !isValid(existing) {
            spare = nil
            existing.process.terminate()
            existing.workspace.remove()
        }
        await refillSoon(after: .zero)?.value
    }

    public func shutdown() async {
        generation += 1
        refillID += 1
        refilling?.cancel()
        refilling = nil
        refillingDelayed = false
        spare?.process.terminate()
        spare?.workspace.remove()
        spare = nil
    }

    /// Whether a spare process is currently ready. For diagnostics and tests.
    var hasWarmSpare: Bool { spare != nil }

    public func status() async -> HarnessStatus {
        let environment = Self.environment(await runner.environment())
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
        guard let found = locate(await runner.environment()) else { throw SuperdiveError.harnessMissing(kind.label) }
        executable = found
        return found
    }

    private func spawn(effort sessionEffort: String? = nil) async throws -> Spare {
        let executable = try await resolveExecutable()
        let environment = Self.environment(await runner.environment())
        let workspace = try (runner is FoundationProcessRunner
            ? HarnessWorkspace.makeStable(named: "claude-code")
            : HarnessWorkspace.make())
        do {
            let process = try await runner.start(ProcessRequest(
                executable: executable,
                arguments: Self.arguments(model: model, effort: sessionEffort ?? effort, fastMode: speedTier.claudeFastMode),
                environment: environment, workingDirectory: workspace.cwd, timeout: spareLifetime + sessionLifetime))
            return Spare(process: process, workspace: workspace, startedAt: .now)
        } catch {
            workspace.remove()
            if case ProcessFailure.notFound = error { self.executable = nil } // moved or uninstalled: look again next time
            throw error
        }
    }

    private func isValid(_ candidate: Spare) -> Bool {
        candidate.process.isRunning && ContinuousClock.now - candidate.startedAt < spareLifetime
    }

    /// The warm spare when it's alive and younger than `spareLifetime`, else adopts an active in-flight refill or
    /// performs a cold start (cancelling any sleeping delayed refill so we never double-spawn).
    private func take() async throws -> (Spare, warm: Bool) {
        if let spare = consumeValidSpare() {
            lastPlanUsedWarmSpare = true
            return (spare, true)
        }
        if let inFlight = refilling {
            if refillingDelayed {
                refillID += 1
                inFlight.cancel()
                refilling = nil
                refillingDelayed = false
            } else {
                try await awaitInFlightRefill(inFlight)
                if let adopted = consumeValidSpare() {
                    lastPlanUsedWarmSpare = true
                    return (adopted, true)
                }
            }
        }
        lastPlanUsedWarmSpare = false
        return (try await spawn(), false)
    }

    private func consumeValidSpare() -> Spare? {
        guard let spare else { return nil }
        self.spare = nil
        if isValid(spare) {
            return spare
        }
        spare.process.terminate()
        spare.workspace.remove()
        return nil
    }

    private func awaitInFlightRefill(_ task: Task<Void, Never>) async throws {
        try Task.checkCancellation()
        let (done, finish) = AsyncStream.makeStream(of: Void.self)
        let bridge = Task {
            await task.value
            finish.finish()
        }
        defer { bridge.cancel() }
        for await _ in done {}
        try Task.checkCancellation()
    }

    @discardableResult
    private func refillSoon(after delay: Duration? = nil) -> Task<Void, Never>? {
        guard keepsWarmSpare, spare == nil else { return nil }
        let delay = delay ?? refillDelay
        if let refilling {
            if delay == .zero && refillingDelayed {
                refilling.cancel()
                self.refilling = nil
                self.refillingDelayed = false
            } else {
                return refilling
            }
        }
        refillID += 1
        let id = refillID
        let delayed = delay > .zero
        refillingDelayed = delayed
        let task = Task { [weak self] in
            if delayed {
                do { try await Task.sleep(for: delay) } catch {
                    await self?.clearRefill(id: id)
                    return
                }
            }
            await self?.refill(id: id)
        }
        refilling = task
        return task
    }

    private func clearRefill(id: Int) {
        guard refillID == id else { return }
        refilling = nil
        refillingDelayed = false
    }

    private func refill(id: Int) async {
        if refillID == id { refillingDelayed = false }
        defer { clearRefill(id: id) }
        let started = generation
        guard !Task.isCancelled, spare == nil, let fresh = try? await spawn() else { return }
        if spare == nil, generation == started, !Task.isCancelled {
            spare = fresh
        } else {
            fresh.process.terminate()
            fresh.workspace.remove()
        }
    }

    // MARK: Output

    /// The error a `{"type":"result",…}` event reports, or nil for a successful turn.
    static func resultError(_ object: [String: Any], stderr: Data, model: String) -> SuperdiveError? {
        let isError = object["is_error"] as? Bool ?? false
        let subtype = object["subtype"] as? String ?? "success"
        guard isError || subtype != "success" else { return nil }
        let text = object["result"] as? String
        let errors = (object["errors"] as? [Any])?.compactMap { $0 as? String }.joined(separator: "\n")
        let stderrText = String(decoding: stderr, as: UTF8.self)
        let parts = [text, errors, HarnessErrors.firstLine(stderrText)].compactMap { $0 }.filter { !$0.isEmpty }
        let message = parts.isEmpty ? (subtype == "success" ? "" : subtype) : parts.joined(separator: "\n")
        return HarnessErrors.classify(message, status: HarnessJSON.int(object["api_error_status"]), kind: .claudeCode,
                                      model: model, markers: .claude)
    }

    /// Token usage from a `{"type":"result",…}` event's `usage` object, or nil when absent.
    /// Anthropic reports `input_tokens`, `cache_creation_input_tokens` and `cache_read_input_tokens` separately, so
    /// `inputTokens` sums all three (matching Codex's total-input convention) and `cachedInputTokens` is the cache read.
    static func usage(in object: [String: Any]) -> BrainUsage? {
        guard let usage = object["usage"] as? [String: Any] else { return nil }
        let input = HarnessJSON.int(usage["input_tokens"])
        let cacheCreation = HarnessJSON.int(usage["cache_creation_input_tokens"])
        let cacheRead = HarnessJSON.int(usage["cache_read_input_tokens"])
        let output = HarnessJSON.int(usage["output_tokens"])
        guard input != nil || cacheCreation != nil || cacheRead != nil || output != nil else { return nil }
        return BrainUsage(inputTokens: (input ?? 0) + (cacheCreation ?? 0) + (cacheRead ?? 0),
                          outputTokens: output ?? 0,
                          cachedInputTokens: cacheRead ?? 0,
                          cacheWriteInputTokens: cacheCreation ?? 0)
    }

    /// Turn duration from a `{"type":"result",…}` event (`duration_ms`), or nil when absent.
    static func duration(in object: [String: Any]) -> Duration? {
        guard let ms = HarnessJSON.int(object["duration_ms"]), ms >= 0 else { return nil }
        return .milliseconds(ms)
    }

    static func checkModel(_ model: String) throws {
        guard !model.isEmpty, !model.hasPrefix("-"), !model.contains("\0"), model.count <= 200 else {
            throw SuperdiveError.brain("The Brain model name isn't valid. Pick one in Settings.")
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
