import Foundation
import Synchronization

/// How Codex is reached.
public enum CodexTransport: Sendable, Equatable {
    /// `codex app-server` when the CLI has it (`app-server --help` lists `--listen` and `--config`), else `codex exec`.
    case automatic
    case appServer
    case exec
}

/// Plans through Codex.
///
/// `open()` returns a `CodexSession`: one ephemeral thread per task on one `codex app-server` process shared for the
/// app run (`CodexAppServer`), whose turns stream NDJSON steps (see `BrainPrompt.streamingSystem`). `plan(_:)` is one
/// turn on a fresh session, collected into a `Plan`. A CLI without app-server falls back to `codex exec`, one process
/// per plan with the prompt on stdin, and `open()` then wraps `plan` in one burst per turn.
///
/// Warm spare: `thread/start` answers at once, but Codex then sets the thread up in the background (it connects to the
/// model's websocket and sends a warm-up request, about 1.3 s on 0.164.0), and the thread's first turn waits for that
/// before it reaches the model. The Brain keeps one thread already started (`prewarm()`, then after every `open()`),
/// hands it to the next session and starts a replacement `refillDelay` later, once the new session's first turn is
/// under way. A spare is used while its server is up, it is younger than `spareLifetime` and it was started today (the
/// environment context carries the date); otherwise it is let go and the session starts cold.
public actor CodexBrain: HarnessBrain, UsageReportingBrain {
    public nonisolated let kind = HarnessKind.codex
    public var supportsStreaming: Bool {
        get async { (try? await usesAppServer()) ?? false }
    }
    public nonisolated let model: String
    public nonisolated let effort: String
    public nonisolated let speedTier: BrainSpeedTier
    public nonisolated var sessionFingerprint: BrainSessionFingerprint {
        BrainSessionFingerprint(harness: kind, brainType: String(reflecting: Self.self), model: model, effort: effort,
                                speedTier: speedTier)
    }
    public nonisolated func preferredImageDetail(isFirstSessionTurn: Bool, sharpLook: Bool) -> FrameDetail {
        .glance
    }
    /// Whether the most recent plan or session ran on the warm spare thread.
    public private(set) var lastPlanUsedWarmSpare = false
    /// Token usage of the most recent `codex exec` plan, when reported.
    public private(set) var lastPlanUsage: BrainUsage?

    private let runner: any ProcessRunner
    private let executableOverride: URL?
    private let home: URL
    private let timeout: Duration
    private let maxSteps: Int
    private let transport: CodexTransport
    private let serverOverride: CodexAppServer?
    private let keepsWarmSpare: Bool
    private let spareLifetime: Duration
    private let refillDelay: Duration
    private var executable: URL?
    private var server: CodexAppServer?
    /// The capability check's answer for `executable`.
    private var hasAppServer: Bool?
    /// The capability check in flight.
    private var checking: Task<Bool?, Never>?
    private var spare: Spare?
    /// The spare being started, or waiting out `refillDelay`.
    private var refilling: Task<Void, Never>?
    /// True while `refilling` is sleeping out `refillDelay` before calling `startSession()`.
    private var refillingDelayed = false
    /// Monotonic token so a cancelled delayed refill never clears a newer immediate refill's handle.
    private var refillID = 0
    /// Bumped by `shutdown()`, so a spare that finishes starting afterwards is let go.
    private var spareGeneration = 0

    private struct AppServerProbeKey: Hashable, Sendable {
        let path: String
        let mtime: Date
    }

    private static let appServerProbeCache = Mutex<[AppServerProbeKey: Bool]>([:])

    struct Spare {
        let session: CodexSession
        let startedAt: ContinuousClock.Instant
        let startedOn: Date
    }

    static let knownPaths = [
        "/opt/homebrew/bin/codex", "/usr/local/bin/codex", "~/.local/bin/codex", "~/.npm-global/bin/codex",
        "~/.bun/bin/codex", "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "~/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
    ]
    static let requiredFlags = [
        "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules", "--sandbox", "--cd",
        "--model", "--config", "--output-schema", "--output-last-message", "--image",
    ]
    /// Flags `codex app-server --help` lists on a CLI whose app-server Superdive can drive (0.164.0 has both).
    static let appServerFlags = ["--listen", "--config"]
    static let installHint = "Install Codex (developers.openai.com/codex), then run codex login in Terminal."
    static let signInHint = "Open Terminal and run codex login."

    public init(model: String = "gpt-6-sol", effort: String = "low", speedTier: BrainSpeedTier = .standard,
                runner: any ProcessRunner = FoundationProcessRunner.shared,
                executable: URL? = nil, timeout: Duration = .seconds(120), maxSteps: Int = PlanSchema.maxSteps,
                home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true), transport: CodexTransport = .automatic,
                keepsWarmSpare: Bool = true, spareLifetime: Duration = .seconds(30 * 60)) {
        self.init(model: model, effort: effort, speedTier: speedTier, runner: runner, executable: executable,
                  timeout: timeout, maxSteps: maxSteps, home: home, transport: transport, server: nil,
                  keepsWarmSpare: keepsWarmSpare, spareLifetime: spareLifetime)
    }

    /// `server` replaces the shared app-server process.
    init(model: String, effort: String, speedTier: BrainSpeedTier = .standard, runner: any ProcessRunner,
         executable: URL?, timeout: Duration, maxSteps: Int, home: URL, transport: CodexTransport,
         server: CodexAppServer?, keepsWarmSpare: Bool = true, spareLifetime: Duration = .seconds(30 * 60),
         refillDelay: Duration = .milliseconds(300)) {
        self.model = model
        self.effort = effort
        self.speedTier = speedTier
        self.runner = runner
        self.executableOverride = executable
        self.timeout = timeout
        self.maxSteps = maxSteps
        self.home = home
        self.transport = transport
        self.serverOverride = server
        self.keepsWarmSpare = keepsWarmSpare
        self.spareLifetime = spareLifetime
        self.refillDelay = refillDelay
    }

    isolated deinit {
        refilling?.cancel()
    }

    /// The exact argument list (after the executable). `--image` takes one or more files, so it goes before the
    /// other flags; placed right before the final `-`, Codex would read that `-` as a second image.
    public static func arguments(model: String, effort: String, cwd: URL, schemaFile: URL, lastMessageFile: URL,
                                 imageFile: URL?, serviceTier: String? = nil) -> [String] {
        var arguments = [
            "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
            "--sandbox", "read-only", "--cd", cwd.path, "-m", model,
            "-c", "model_reasoning_effort=" + harnessTOMLString(effort),
            "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"", "-c", "mcp_servers={}",
            "-c", "developer_instructions=" + harnessTOMLString(BrainPrompt.system),
        ]
        if let serviceTier, !serviceTier.isEmpty {
            arguments += ["-c", "service_tier=" + harnessTOMLString(serviceTier)]
        }
        if let imageFile { arguments += ["--image", imageFile.path] }
        arguments += ["--output-schema", schemaFile.path, "--output-last-message", lastMessageFile.path, "-"]
        return arguments
    }

    /// One turn on a fresh session, collected; the session closes when the plan returns. `codex exec` when the CLI
    /// has no app-server.
    public func plan(_ request: BrainRequest) async throws -> Plan {
        try await planDetailed(request).plan
    }

    /// One turn on a fresh session, returning both the plan and the reported token usage (when available).
    public func planDetailed(_ request: BrainRequest) async throws -> (plan: Plan, usage: BrainUsage?) {
        do {
            try ClaudeCodeBrain.checkModel(model)
            guard try await usesAppServer() else { return try await planWithExecDetailed(request) }
            let session = try await openSession(effort: request.effort)
            do {
                let plan = try await ClaudeCodeBrain.collect(session.turn(request), missingEnd: CodexSession.missingEndLine)
                await session.drainTelemetry(within: .milliseconds(250))
                let usage = await session.lastUsage.map {
                    BrainUsage(inputTokens: $0.inputTokens, outputTokens: $0.outputTokens, cachedInputTokens: $0.cachedInputTokens)
                }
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

    /// A session on the warm spare thread (or a new thread) of the shared app-server, or the burst wrapper over
    /// `codex exec` when the CLI has no app-server. When Codex can't start, every turn fails with why.
    public func open() async -> any BrainSession {
        await open(effort: nil)
    }

    /// A session configured for `effort` (reusing the warm spare thread when `effort` is nil or matches the Brain's
    /// default, or starting a fresh thread on the shared app-server at `effort`).
    public func open(effort requested: String?) async -> any BrainSession {
        do {
            try ClaudeCodeBrain.checkModel(model)
            guard try await usesAppServer() else { return OneShotSession(brain: self) }
            return try await openSession(effort: requested)
        } catch {
            let mapped = HarnessErrors.map(error, kind: kind)
            return FailedBrainSession(error: mapped as? SuperdiveError ?? .brain("\(kind.label) couldn't be started."))
        }
    }

    /// A session on the warm spare thread, or on a new thread, starting the app-server first when it isn't running (or
    /// died). Any requested effort reuses the warm spare (configuring its default effort before Turn 1) and schedules a
    /// replacement spare `refillDelay` later.
    public func openSession(effort requested: String? = nil) async throws -> CodexSession {
        try ClaudeCodeBrain.checkModel(model)
        let targetEffort = requested.flatMap(BrainEffort.init(rawValue:))?.rawValue ?? effort
        if let warm = try await takeSpare() {
            if targetEffort != effort {
                await warm.setDefaultEffort(targetEffort)
            }
            await warm.markUsedWarmSpare()
            lastPlanUsedWarmSpare = true
            refillSoon()
            return warm
        }
        lastPlanUsedWarmSpare = false
        let session = try await startSession(effort: targetEffort)
        refillSoon()
        return session
    }

    private func startSession(effort sessionEffort: String? = nil) async throws -> CodexSession {
        let server = try await appServer()
        do {
            return try await CodexSession.open(on: server, model: model, effort: sessionEffort ?? effort,
                                               speedTier: speedTier, timeout: timeout, maxSteps: maxSteps)
        } catch {
            if case ProcessFailure.notFound = error { // moved or uninstalled: look again next time
                if let previousPath = executable?.standardizedFileURL.path {
                    Self.invalidateAppServerProbeCache(forPath: previousPath)
                }
                executable = nil
                hasAppServer = nil
                self.server = nil
            }
            throw CodexSession.map(error, model: model)
        }
    }

    /// Starts the app-server and the warm spare thread, so the first task's first turn goes straight to the model.
    public func prewarm() async {
        guard (try? await usesAppServer()) == true, let server = try? await appServer() else { return }
        try? await server.ready()
        if let candidate = spare, !(await isValid(candidate)) {
            if spare?.session === candidate.session { spare = nil }
            await candidate.session.close()
        }
        await refillSoon(after: .zero)?.value
    }

    /// Lets the spare thread go and ends the app-server process (shared with any other Codex Brain on the same
    /// runner). Its sessions end; the next `open()` starts a new process.
    public func shutdown() async {
        spareGeneration += 1
        refillID += 1
        refilling?.cancel()
        refilling = nil
        refillingDelayed = false
        if let spare {
            self.spare = nil
            await spare.session.close()
        }
        await server?.shutdown()
    }

    /// Whether a spare thread is ready for the next session. For diagnostics and tests.
    var hasWarmSpare: Bool { spare != nil }

    private func isValid(_ candidate: Spare) async -> Bool {
        guard await candidate.session.isOpen else { return false }
        guard let server, await server.isRunning else { return false }
        return ContinuousClock.now - candidate.startedAt < spareLifetime
            && Calendar.current.isDate(candidate.startedOn, inSameDayAs: Date())
    }

    /// The spare when its server is up, it is younger than `spareLifetime` and it was started today; else adopts an
    /// active in-flight refill (or cancels a sleeping delayed refill so we never double-spawn). A spare that can't be
    /// used is let go. The process is checked too: a session learns that it ended a moment later.
    private func takeSpare() async throws -> CodexSession? {
        if let valid = await consumeValidSpare() {
            return valid
        }
        if let inFlight = refilling {
            if refillingDelayed {
                refillID += 1
                inFlight.cancel()
                refilling = nil
                refillingDelayed = false
            } else {
                try await awaitInFlightRefill(inFlight)
                return await consumeValidSpare()
            }
        }
        return nil
    }

    private func consumeValidSpare() async -> CodexSession? {
        guard let spare else { return nil }
        self.spare = nil
        if await isValid(spare) {
            return spare.session
        }
        await spare.session.close()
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

    /// Starts a spare thread after `delay` unless one is ready or on its way. Passing `.zero` cancels any sleeping
    /// delayed refill so `prewarm()` starts immediately. Returns the start in flight.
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

    /// A failed start leaves no spare: the next session starts cold and reports why.
    private func refill(id: Int) async {
        if refillID == id { refillingDelayed = false }
        defer { clearRefill(id: id) }
        let generation = spareGeneration
        guard !Task.isCancelled, spare == nil, let session = try? await startSession() else { return }
        guard spare == nil, generation == spareGeneration, !Task.isCancelled else { return await session.close() }
        spare = Spare(session: session, startedAt: .now, startedOn: Date())
    }

    /// Whether plans go through app-server: the transport, or for `.automatic` the capability check, answered once per
    /// executable. Concurrent callers share one check, which a caller's cancellation doesn't stop. A check that
    /// couldn't tell (it timed out or didn't start) isn't kept: that call uses `codex exec` and the next one asks again.
    func usesAppServer() async throws -> Bool {
        switch transport {
        case .appServer: return true
        case .exec: return false
        case .automatic: break
        }
        if let hasAppServer { return hasAppServer }
        let executable = try await resolveExecutable()
        if let hasAppServer { return hasAppServer }
        let cacheKey: AppServerProbeKey? = (runner is FoundationProcessRunner)
            ? Self.appServerProbeKey(for: executable)
            : nil
        if let cacheKey, let cached = Self.appServerProbeCache.withLock({ $0[cacheKey] }) {
            hasAppServer = cached
            return cached
        }
        let check: Task<Bool?, Never>
        if let checking { check = checking } else {
            let runner = runner
            check = Task {
                let environment = await runner.environment()
                guard let help = try? await runner.run(ProcessRequest(
                    executable: executable, arguments: ["app-server", "--help"], environment: environment,
                    workingDirectory: URL(fileURLWithPath: NSTemporaryDirectory()), timeout: .seconds(10),
                    maxOutputBytes: 1 << 20)) else { return nil }
                return Self.supportsAppServer(help)
            }
            checking = check
        }
        let found = await check.value
        if checking == check {
            checking = nil
            if let found {
                hasAppServer = found
                if let cacheKey {
                    Self.appServerProbeCache.withLock { cache in
                        if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
                        cache[cacheKey] = found
                    }
                }
            }
        }
        try Task.checkCancellation()
        return found ?? false
    }

    private static func appServerProbeKey(for executable: URL) -> AppServerProbeKey? {
        let resolved = executable.standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }
        return AppServerProbeKey(path: resolved.path, mtime: mtime)
    }

    private static func invalidateAppServerProbeCache(forPath path: String) {
        appServerProbeCache.withLock { cache in
            cache = cache.filter { $0.key.path != path }
        }
    }

    /// `codex app-server --help` exits 0 and lists every flag in `appServerFlags`.
    static func supportsAppServer(_ help: ProcessResult) -> Bool {
        let flags = HarnessLocator.flags(in: help.stdoutText + "\n" + help.stderrText)
        return help.exitCode == 0 && appServerFlags.allSatisfy(flags.contains)
    }

    private func appServer() async throws -> CodexAppServer {
        if let server { return server }
        let made: CodexAppServer
        if let serverOverride { made = serverOverride } else {
            made = CodexAppServer.shared(executable: try await resolveExecutable(), runner: runner)
        }
        server = made
        return made
    }

    /// One `codex exec` process: the prompt on stdin, the screenshot as a private file removed when the call returns.
    private func planWithExecDetailed(_ request: BrainRequest) async throws -> (plan: Plan, usage: BrainUsage?) {
        let executable = try await resolveExecutable()
        let environment = await runner.environment()
        let workspace = try HarnessWorkspace.make()
        // Removing the workspace deletes the screenshot as soon as the call returns. `codex exec` reads images only
        // from files. The folder is 0700 and the file 0600.
        defer { workspace.remove() }
        let schemaFile = try workspace.write(Data(PlanSchema.json.utf8), named: "plan-schema.json")
        var imageFile: URL?
        var imageSize: CGSize?
        if let frame = request.observation?.frame {
            // Fitted as the app-server path does: codex resizes larger images itself, which would move `at` and `path`.
            let fitted = BrainImage.fitted(frame, maxSide: BrainImage.replanMaxSide)
            imageFile = try workspace.write(fitted.data, named: "screen." + fitted.format.rawValue)
            imageSize = fitted.size
        }
        let lastMessageFile = workspace.io.appendingPathComponent("last-message.json")
        let prompt = BrainPrompt.user(for: request, screenshotAttached: imageFile != nil, imageSize: imageSize)
        let targetEffort = request.effort.flatMap(BrainEffort.init(rawValue:))?.rawValue ?? effort
        let processRequest = ProcessRequest(
            executable: executable,
            arguments: Self.arguments(model: model, effort: targetEffort, cwd: workspace.cwd, schemaFile: schemaFile,
                                      lastMessageFile: lastMessageFile, imageFile: imageFile,
                                      serviceTier: speedTier.codexServiceTier),
            environment: environment, workingDirectory: workspace.cwd, stdin: Data(prompt.utf8), timeout: timeout)
        let result: ProcessResult
        do { result = try await runner.run(processRequest) } catch ProcessFailure.timedOut(let stdout, let stderr) {
            throw Self.timeoutError(stdout: stdout, stderr: stderr, model: model)
        } catch ProcessFailure.notFound(let path) {
            self.executable = nil // moved or uninstalled: look again next time
            hasAppServer = nil
            throw ProcessFailure.notFound(path)
        }
        try Task.checkCancellation()
        let parsed = try Self.parseDetailed(result, lastMessage: Self.readSmallFile(lastMessageFile), model: model,
                                            maxSteps: maxSteps, imageSize: imageSize)
        lastPlanUsage = parsed.usage ?? Self.parseUsage(result)
        return parsed
    }

    /// Version, then app-server (or, without it, the `codex exec` flags), then the sign-in state.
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
        var appServer = false
        if transport != .exec, let help = await probe(["app-server", "--help"]) { appServer = Self.supportsAppServer(help) }
        if transport == .appServer, !appServer {
            return .unavailable(reason: "Codex \(version) has no app-server Superdive can use. Update it.")
        }
        if !appServer {
            guard let help = await probe(["exec", "--help"]) else {
                return .unavailable(reason: "Codex didn't start. Run codex in Terminal to check it.")
            }
            let flags = HarnessLocator.flags(in: help.stdoutText + "\n" + help.stderrText)
            let missing = Self.requiredFlags.filter { !flags.contains($0) }
            if !missing.isEmpty {
                return .unavailable(reason: "Codex \(version) is too old (no \(missing.joined(separator: ", "))). Update it.")
            }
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
        guard let found = locate(await runner.environment()) else { throw SuperdiveError.harnessMissing(kind.label) }
        executable = found
        return found
    }

    // MARK: Output

    /// Reads the JSONL events (`turn.completed`, `turn.failed`, `error`, `item.completed` agent messages) and the
    /// last-message file, which wins over the streamed agent message. `imageSize` is the pixel size of the screenshot
    /// file it was given, nil when none.
    static func parse(_ result: ProcessResult, lastMessage: String?, model: String, maxSteps: Int,
                      imageSize: CGSize? = nil) throws -> Plan {
        try parseDetailed(result, lastMessage: lastMessage, model: model, maxSteps: maxSteps, imageSize: imageSize).plan
    }

    static func parseDetailed(_ result: ProcessResult, lastMessage: String?, model: String, maxSteps: Int,
                              imageSize: CGSize? = nil) throws -> (plan: Plan, usage: BrainUsage?) {
        let kind = HarnessKind.codex
        var completed = false
        var failure: String?
        var lastError: String?
        var agentMessage: String?
        var reportedUsage: BrainUsage?
        for line in result.stdoutText.split(separator: "\n") {
            guard let event = HarnessJSON.object(line) else { continue }
            switch event["type"] as? String {
            case "turn.completed":
                completed = true
                if let usage = Self.usage(in: event) { reportedUsage = usage }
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
            throw SuperdiveError.invalidOutput("Codex answered without a plan.")
        }
        let plan = try PlanDecoding.plan(from: object, kind: kind, maxSteps: maxSteps, imageSize: imageSize)
        return (plan, reportedUsage)
    }

    /// Token usage from a `codex exec` `turn.completed` event (`usage.input_tokens`, `cached_input_tokens`, `output_tokens`).
    static func usage(in event: [String: Any]) -> BrainUsage? {
        guard let usage = event["usage"] as? [String: Any] else { return nil }
        let input = HarnessJSON.int(usage["input_tokens"])
        let cached = HarnessJSON.int(usage["cached_input_tokens"])
        let output = HarnessJSON.int(usage["output_tokens"])
        guard input != nil || cached != nil || output != nil else { return nil }
        return BrainUsage(inputTokens: input ?? 0, outputTokens: output ?? 0, cachedInputTokens: cached ?? 0)
    }

    /// Reads token usage from `codex exec`'s `turn.completed` JSONL event, when present.
    static func parseUsage(_ result: ProcessResult) -> BrainUsage? {
        for line in result.stdoutText.split(separator: "\n") {
            guard let event = HarnessJSON.object(line),
                  event["type"] as? String == "turn.completed",
                  let usage = event["usage"] as? [String: Any] else { continue }
            let input = HarnessJSON.int(usage["input_tokens"])
            let cached = HarnessJSON.int(usage["cached_input_tokens"])
            let cacheWrite = HarnessJSON.int(usage["cache_write_input_tokens"])
            let output = HarnessJSON.int(usage["output_tokens"])
            guard input != nil || cached != nil || cacheWrite != nil || output != nil else { continue }
            return BrainUsage(
                input: input ?? 0,
                cachedInput: cached ?? 0,
                cacheWriteInput: cacheWrite ?? 0,
                output: output ?? 0
            )
        }
        return nil
    }

    /// Codex error messages often embed the API error as JSON: `{"type":"error","status":400,"error":{…}}`. `details`
    /// (app-server's `additionalDetails`) is searched too; `status` wins over the embedded one.
    static func classify(_ message: String, details: String? = nil, status: Int? = nil, model: String) -> SuperdiveError {
        let embedded = HarnessJSON.object(message)
        let inner = (embedded?["error"] as? [String: Any]).map { [$0["message"] as? String, $0["code"] as? String] }?
            .compactMap { $0 }.joined(separator: " ")
        var text = inner.map { $0 + " " + message } ?? message
        if let details, !details.isEmpty { text += "\n" + details }
        return HarnessErrors.classify(text, status: status ?? HarnessJSON.int(embedded?["status"]), kind: .codex,
                                      model: model, markers: .codex)
    }

    /// A timeout still reports the cause when Codex said why it kept retrying (signed out, network down).
    static func timeoutError(stdout: Data, stderr: Data, model: String) -> SuperdiveError {
        var messages = [String(decoding: stderr, as: UTF8.self)]
        for line in String(decoding: stdout, as: UTF8.self).split(separator: "\n") {
            guard let event = HarnessJSON.object(line) else { continue }
            if event["type"] as? String == "error", let message = event["message"] as? String { messages.append(message) }
        }
        let error = HarnessErrors.classify(messages.joined(separator: "\n"), kind: .codex, model: model, markers: .codex)
        if case .harnessSignedOut = error { return error }
        if case .brain(let message) = error,
           message.contains("network") || message.contains("usage limit") || message.contains("can't use the model") {
            return error
        }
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
