import Foundation

/// How Antigravity is reached.
public enum AntigravityTransport: Sendable, Equatable {
    /// Prefers the official `agy acp` (Agent Client Protocol) JSON-RPC streaming server with full vision support,
    /// falling back to the legacy Antigravity desktop app daemon (`~/.gemini/antigravity/bin/agentapi`).
    case automatic
    /// Official `agy acp` JSON-RPC 2.0 over stdio (streaming NDJSON steps, inline JPEG screenshots, warm sessions).
    case acp
    /// Legacy Antigravity desktop app daemon via `agentapi` + hub transcript polling (text-only fallback).
    case agentAPI
}

/// Plans through Antigravity.
///
/// Supports two transports:
/// 1. **ACP (`agy acp`, primary):** long-lived JSON-RPC 2.0 stdio server with multimodal screenshot blocks,
///    streaming NDJSON step plans, Gemini 4 model/effort (`thought_level`) selection, and warm session carry-over.
/// 2. **Legacy desktop daemon (`agentapi`, fallback):** reads `~/.gemini/antigravity/daemon/hub_<port>.json`, runs
///    `agentapi new-conversation` with the hub's address and CSRF token, then polls the transcript JSONL (text-only).
public actor AntigravityBrain: HarnessBrain, UsageReportingBrain {
    public nonisolated let kind = HarnessKind.antigravity
    public nonisolated let model: String
    public nonisolated let effort: String
    /// Token usage of the most recent Antigravity plan, when reported in ACP or the transcript.
    public private(set) var lastPlanUsage: BrainUsage?
    public nonisolated var sessionFingerprint: BrainSessionFingerprint {
        BrainSessionFingerprint(harness: kind, brainType: String(reflecting: Self.self), model: model, effort: effort)
    }

    public var supportsStreaming: Bool {
        get async {
            if serverOverride != nil { return true }
            guard transport != .agentAPI else { return false }
            return await resolveACPExecutable() != nil
        }
    }

    private let runner: any ProcessRunner
    private let home: URL
    private let timeout: Duration
    private let pollInterval: Duration
    private let maxSteps: Int
    private let transport: AntigravityTransport
    private let executableOverride: URL?
    private let serverOverride: AntigravityACPServer?
    private var acpExecutable: URL?
    private var searchedACP = false
    private var acpServer: AntigravityACPServer?

    static let knownACPPaths = [
        "~/.local/bin/agy",
        "~/.antigravity/bin/agy",
        "~/.gemini/antigravity/bin/agy",
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
        "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
        "~/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
    ]
    static let homeRelativeACPPaths = [
        "~/.local/bin/agy",
        "~/.antigravity/bin/agy",
        "~/.gemini/antigravity/bin/agy",
    ]

    static let installHint = "Install Antigravity CLI (agy) from antigravity.google/docs/cli, or open Antigravity.app once."
    static let notRunning = "Antigravity isn't running. Open the Antigravity app (or install the agy CLI), then try again."

    public init(model: String = "gemini-4-neon", effort: String = "low",
                runner: any ProcessRunner = FoundationProcessRunner(),
                executable: URL? = nil,
                transport: AntigravityTransport = .automatic,
                timeout: Duration = .seconds(90), pollInterval: Duration = .milliseconds(100),
                maxSteps: Int = PlanSchema.maxSteps, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.init(model: model, effort: effort, runner: runner, executable: executable, transport: transport,
                  server: nil, timeout: timeout, pollInterval: pollInterval, maxSteps: maxSteps, home: home)
    }

    init(model: String, effort: String, runner: any ProcessRunner, executable: URL?,
         transport: AntigravityTransport, server: AntigravityACPServer?,
         timeout: Duration, pollInterval: Duration, maxSteps: Int, home: URL) {
        self.model = model
        self.effort = effort
        self.runner = runner
        self.executableOverride = executable
        self.transport = transport
        self.serverOverride = server
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.maxSteps = maxSteps
        self.home = home
    }

    public func prewarm() async {
        guard let server = await activeACPServer() else { return }
        try? await server.ready()
    }

    public func shutdown() async {
        if let server = acpServer ?? serverOverride {
            await server.shutdown()
        }
        acpServer = nil
    }

    public func open() async -> any BrainSession {
        await open(effort: nil)
    }

    public func open(effort: String?) async -> any BrainSession {
        if let server = await activeACPServer() {
            let effectiveEffort = effort ?? self.effort
            do {
                try ClaudeCodeBrain.checkModel(model)
                let started = try await server.startSession(model: model, effort: effectiveEffort)
                return AntigravityACPSession(
                    server: server,
                    sessionID: started.id,
                    events: started.events,
                    model: model,
                    effort: effectiveEffort,
                    timeout: timeout,
                    maxSteps: maxSteps
                )
            } catch {
                let mapped = HarnessErrors.map(error, kind: kind) as? SuperdiveError
                    ?? .brain("\(kind.label) couldn't be started.")
                return FailedBrainSession(error: mapped)
            }
        }
        return OneShotSession(brain: self)
    }

    private func resolveACPExecutable() async -> URL? {
        if let executableOverride { return executableOverride }
        guard transport != .agentAPI else { return nil }
        if searchedACP { return acpExecutable }
        searchedACP = true
        let isRealHome = home.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        if transport == .acp || isRealHome {
            let env = await runner.environment()
            acpExecutable = HarnessLocator.locate("agy", environment: env, knownPaths: Self.knownACPPaths, home: home)
        } else {
            acpExecutable = HarnessLocator.locate("agy", environment: [:], knownPaths: Self.homeRelativeACPPaths, home: home)
        }
        return acpExecutable
    }

    private func activeACPServer() async -> AntigravityACPServer? {
        if let serverOverride { return serverOverride }
        guard let executable = await resolveACPExecutable() else { return nil }
        if let acpServer { return acpServer }
        let created = AntigravityACPServer(executable: executable, runner: runner)
        acpServer = created
        return created
    }

    /// The running language server's hub file.
    struct Hub: Sendable, Equatable, Decodable {
        var pid: Int32
        var httpsPort: Int?
        var httpPort: Int
        var lsVersion: String?
        var csrfToken: String
    }

    static func root(_ home: URL) -> URL { home.appendingPathComponent(".gemini/antigravity", isDirectory: true) }
    static func cli(_ home: URL) -> URL { root(home).appendingPathComponent("bin/agentapi") }

    static func transcript(_ home: URL, conversation: String) -> URL {
        root(home).appendingPathComponent("brain/\(conversation)/.system_generated/logs/transcript.jsonl")
    }

    /// The newest hub file whose pid is alive.
    static func runningHub(home: URL, isAlive: (Int32) -> Bool = processIsAlive) -> Hub? {
        let directory = root(home).appendingPathComponent("daemon", isDirectory: true)
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return nil }
        let hubs = names.filter { $0.hasPrefix("hub_") && $0.hasSuffix(".json") }.compactMap { name -> (Hub, Date)? in
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), let hub = try? JSONDecoder().decode(Hub.self, from: data),
                  hub.httpPort > 0, hub.httpPort < 65536, !hub.csrfToken.isEmpty, isAlive(hub.pid) else { return nil }
            let modified = (try? manager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
            return (hub, modified)
        }
        return hubs.max { $0.1 < $1.1 }?.0
    }

    static func processIsAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// The exact argument list (after the executable).
    public static func arguments(model: String, prompt: String) -> [String] {
        ["new-conversation", "--model=\(model)", "--title=superdive", prompt]
    }

    static func environment(_ base: [String: String], hub: Hub) -> [String: String] {
        var environment = base
        environment["ANTIGRAVITY_LS_ADDRESS"] = "127.0.0.1:\(hub.httpPort)"
        environment["ANTIGRAVITY_CSRF_TOKEN"] = hub.csrfToken
        return environment
    }

    /// No system-prompt flag exists, so the system prompt and an output contract with the schema lead the prompt.
    public static func prompt(for request: BrainRequest) -> String {
        """
        \(BrainPrompt.system)

        RESPONSE FORMAT. Do not use any tools: don't read or write files, run commands or browse. Answer in this \
        single message with one JSON object that matches this JSON Schema, and nothing else:
        \(PlanSchema.json)

        \(BrainPrompt.user(for: request, screenshotAttached: false))
        """
    }

    public func plan(_ request: BrainRequest) async throws -> Plan {
        try await planDetailed(request).plan
    }

    public func planDetailed(_ request: BrainRequest) async throws -> (plan: Plan, usage: BrainUsage?) {
        do {
            try ClaudeCodeBrain.checkModel(model)
            if let server = await activeACPServer() {
                let effectiveEffort = request.effort ?? effort
                let started = try await server.startSession(model: model, effort: effectiveEffort)
                let session = AntigravityACPSession(
                    server: server,
                    sessionID: started.id,
                    events: started.events,
                    model: model,
                    effort: effectiveEffort,
                    timeout: timeout,
                    maxSteps: maxSteps
                )
                do {
                    let plan = try await ClaudeCodeBrain.collect(
                        session.turn(request),
                        missingEnd: SuperdiveError.invalidOutput("Antigravity's answer ended without its end line.")
                    )
                    let usage = await session.turnUsages[1]
                    lastPlanUsage = usage
                    await session.close()
                    return (plan, usage)
                } catch {
                    await session.close()
                    throw error
                }
            }
            let cli = Self.cli(home)
            guard FileManager.default.isExecutableFile(atPath: cli.path) else { throw SuperdiveError.harnessMissing(kind.label) }
            guard let hub = Self.runningHub(home: home) else { throw SuperdiveError.brain(Self.notRunning) }
            let workspace = try HarnessWorkspace.make()
            defer { workspace.remove() }
            let deadline = ContinuousClock.now + timeout
            let result = try await runner.run(ProcessRequest(
                executable: cli, arguments: Self.arguments(model: model, prompt: Self.prompt(for: request)),
                environment: Self.environment(await runner.environment(), hub: hub), workingDirectory: workspace.cwd,
                timeout: min(timeout, .seconds(20)), maxOutputBytes: 1 << 20))
            let conversation = try Self.conversationID(result, model: model)
            let transcriptURL = Self.transcript(home, conversation: conversation)
            let (content, usage) = try await Self.pollReplyDetailed(
                at: transcriptURL, until: deadline, every: pollInterval, model: model)
            lastPlanUsage = usage
            guard let object = HarnessJSON.extractObject(content) else {
                throw SuperdiveError.invalidOutput("Antigravity answered without a plan.")
            }
            return (try PlanDecoding.plan(from: object, kind: kind, maxSteps: maxSteps), usage)
        } catch {
            throw HarnessErrors.map(error, kind: kind)
        }
    }

    public func status() async -> HarnessStatus {
        if let executable = await resolveACPExecutable() {
            let env = await runner.environment()
            if let versionOut = try? await runner.run(ProcessRequest(
                executable: executable, arguments: ["--version"], environment: env,
                workingDirectory: FileManager.default.temporaryDirectory, timeout: .seconds(5)
            )), versionOut.exitCode == 0 {
                let text = String(decoding: versionOut.stdout, as: UTF8.self)
                let version = HarnessLocator.version(in: text) ?? "ACP"
                return .ready(version: "ACP \(version)")
            }
            return .ready(version: "ACP")
        }
        guard FileManager.default.isExecutableFile(atPath: Self.cli(home).path) else { return .missing(hint: Self.installHint) }
        guard let hub = Self.runningHub(home: home) else { return .unavailable(reason: Self.notRunning) }
        return .ready(version: hub.lsVersion ?? "unknown")
    }

    // MARK: Output

    /// `{"response":{"newConversation":{"conversationId":"…"}}}` or `{"error":"…"}`.
    static func conversationID(_ result: ProcessResult, model: String) throws -> String {
        let object = HarnessJSON.extractObject(result.stdoutText)
        if let error = object?["error"] as? String {
            throw HarnessErrors.classify(error, kind: .antigravity, model: model, markers: .antigravity)
        }
        let conversation = ((object?["response"] as? [String: Any])?["newConversation"] as? [String: Any])?["conversationId"]
        guard result.exitCode == 0, let id = conversation as? String else {
            throw HarnessErrors.classify(result.stderrText.isEmpty ? result.stdoutText : result.stderrText,
                                         kind: .antigravity, model: model, markers: .antigravity)
        }
        // The id becomes a path component.
        guard id.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil else {
            throw SuperdiveError.invalidOutput("Antigravity returned an unexpected conversation id.")
        }
        return id
    }

    enum TranscriptState: Equatable {
        case pending
        case reply(String)
        case failed(String)
    }

    /// The model's final answer: the first `MODEL` `PLANNER_RESPONSE` that is `DONE`, has content and calls no tools.
    /// Lines that don't parse (one still being written) are skipped.
    static func state(ofTranscript text: String) -> TranscriptState {
        for line in text.split(separator: "\n") {
            guard let step = HarnessJSON.object(line), step["source"] as? String == "MODEL" else { continue }
            let type = step["type"] as? String ?? ""
            let status = step["status"] as? String ?? ""
            let content = step["content"] as? String ?? ""
            if ["ERROR", "FAILED", "CANCELED", "CANCELLED"].contains(where: status.uppercased().contains)
                || type.uppercased().contains("ERROR") {
                return .failed(content.isEmpty ? "\(type) \(status)" : content)
            }
            let toolCalls = step["tool_calls"] as? [Any] ?? []
            if type == "PLANNER_RESPONSE", status == "DONE", toolCalls.isEmpty,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .reply(content)
            }
        }
        return .pending
    }

    /// Token usage from the first completed `PLANNER_RESPONSE` in `text`, or nil when absent.
    static func usage(inTranscript text: String) -> BrainUsage? {
        for line in text.split(separator: "\n") {
            guard let step = HarnessJSON.object(line), step["source"] as? String == "MODEL",
                  step["type"] as? String == "PLANNER_RESPONSE", step["status"] as? String == "DONE",
                  (step["tool_calls"] as? [Any] ?? []).isEmpty,
                  !(step["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let input = HarnessJSON.int(step["input_tokens"])
            let cacheRead = HarnessJSON.int(step["cache_read_tokens"])
            let output = HarnessJSON.int(step["output_tokens"])
            guard input != nil || cacheRead != nil || output != nil else { return nil }
            return BrainUsage(inputTokens: (input ?? 0) + (cacheRead ?? 0),
                              outputTokens: output ?? 0,
                              cachedInputTokens: cacheRead ?? 0)
        }
        return nil
    }

    static func usage(ofTranscript text: String) -> BrainUsage? { usage(inTranscript: text) }

    /// Polls the transcript every `interval` until the reply is done or `deadline` passes.
    static func pollReply(at url: URL, until deadline: ContinuousClock.Instant, every interval: Duration,
                          model: String) async throws -> String {
        try await pollReplyDetailed(at: url, until: deadline, every: interval, model: model).content
    }

    static func pollReplyDetailed(at url: URL, until deadline: ContinuousClock.Instant, every interval: Duration,
                                  model: String) async throws -> (content: String, usage: BrainUsage?) {
        while true {
            if let text = CodexBrain.readSmallFile(url, limit: 16 << 20) {
                switch state(ofTranscript: text) {
                case .reply(let content): return (content, usage(inTranscript: text))
                case .failed(let message):
                    throw HarnessErrors.classify(message, kind: .antigravity, model: model, markers: .antigravity)
                case .pending: break
                }
            }
            guard ContinuousClock.now < deadline else { throw SuperdiveError.timeout(HarnessKind.antigravity.label) }
            try await Task.sleep(for: interval)
        }
    }
}
