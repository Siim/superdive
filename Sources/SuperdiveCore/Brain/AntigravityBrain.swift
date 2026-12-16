import Foundation

/// Plans through the running Antigravity app's local agent API. Text only: the screenshot is not sent (no image
/// path is verified yet), so the prompt leans on the Accessibility summary.
///
/// Flow: read the running hub (`~/.gemini/antigravity/daemon/hub_<port>.json`, live pid), run
/// `agentapi new-conversation` with the hub's address and CSRF token in the environment, then poll the new
/// conversation's transcript until the model's final `PLANNER_RESPONSE` is `DONE`.
public actor AntigravityBrain: HarnessBrain, UsageReportingBrain {
    public nonisolated let kind = HarnessKind.antigravity
    public nonisolated let model: String
    /// Token usage of the most recent Antigravity plan, when reported in the transcript.
    public private(set) var lastPlanUsage: BrainUsage?
    public nonisolated var sessionFingerprint: BrainSessionFingerprint {
        BrainSessionFingerprint(harness: kind, brainType: String(reflecting: Self.self), model: model)
    }

    private let runner: any ProcessRunner
    private let home: URL
    private let timeout: Duration
    private let pollInterval: Duration
    private let maxSteps: Int

    static let installHint = "Install Antigravity from antigravity.google and open it once."
    static let notRunning = "Antigravity isn't running. Open the Antigravity app, then try again."

    public init(model: String = "flash", runner: any ProcessRunner = FoundationProcessRunner(),
                timeout: Duration = .seconds(90), pollInterval: Duration = .milliseconds(100),
                maxSteps: Int = PlanSchema.maxSteps, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.model = model
        self.runner = runner
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.maxSteps = maxSteps
        self.home = home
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
