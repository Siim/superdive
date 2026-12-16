import Foundation
import Synchronization

/// Token usage of one Brain turn (or accumulated across a task), where the harness reports it.
/// Token counts reported by a Brain harness (Claude Code, Codex, Antigravity) for a turn or task.
public struct BrainUsage: Codable, Sendable, Equatable {
    /// Total input tokens (including cached and cache-write input tokens, when reported).
    public var inputTokens: Int
    public var outputTokens: Int
    /// Subset of input tokens served from prompt cache.
    public var cachedInputTokens: Int
    /// Input tokens written into prompt cache (Claude Code, Codex exec).
    public var cacheWriteInputTokens: Int

    public var input: Int {
        get { inputTokens }
        set { inputTokens = newValue }
    }
    public var output: Int {
        get { outputTokens }
        set { outputTokens = newValue }
    }
    public var cachedInput: Int {
        get { cachedInputTokens }
        set { cachedInputTokens = newValue }
    }
    public var cacheWriteInput: Int {
        get { cacheWriteInputTokens }
        set { cacheWriteInputTokens = newValue }
    }

    public init(inputTokens: Int = 0, outputTokens: Int = 0, cachedInputTokens: Int = 0, cacheWriteInputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens
    }

    public init(input: Int, cachedInput: Int = 0, cacheWriteInput: Int = 0, output: Int = 0) {
        self.inputTokens = input
        self.outputTokens = output
        self.cachedInputTokens = cachedInput
        self.cacheWriteInputTokens = cacheWriteInput
    }

    private enum CodingKeys: String, CodingKey {
        case input, cachedInput, cacheWriteInput, output
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
        cachedInputTokens = try c.decodeIfPresent(Int.self, forKey: .cachedInput) ?? 0
        cacheWriteInputTokens = try c.decodeIfPresent(Int.self, forKey: .cacheWriteInput) ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .output) ?? 0
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(inputTokens, forKey: .input)
        try c.encode(cachedInputTokens, forKey: .cachedInput)
        try c.encode(cacheWriteInputTokens, forKey: .cacheWriteInput)
        try c.encode(outputTokens, forKey: .output)
    }

    public static func + (lhs: BrainUsage, rhs: BrainUsage) -> BrainUsage {
        BrainUsage(inputTokens: lhs.inputTokens + rhs.inputTokens,
                   outputTokens: lhs.outputTokens + rhs.outputTokens,
                   cachedInputTokens: lhs.cachedInputTokens + rhs.cachedInputTokens,
                   cacheWriteInputTokens: lhs.cacheWriteInputTokens + rhs.cacheWriteInputTokens)
    }
}

/// One rate-limit window reported by a Brain harness (e.g. Codex's 5-hour or weekly quota window).
public struct RateLimitWindow: Sendable, Equatable {
    /// Percentage of the window's quota used (0...100).
    public var usedPercent: Int
    /// Window length in minutes, when reported.
    public var windowMinutes: Int?
    /// Unix epoch seconds when this window resets, when reported.
    public var resetsAt: Int?

    public init(usedPercent: Int, windowMinutes: Int? = nil, resetsAt: Int? = nil) {
        self.usedPercent = min(100, max(0, usedPercent))
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
    }
}

/// Sanitized rate-limit status from a Brain harness. Keeps only percentages, reset windows and the reached flag;
/// never account IDs, plan names, credits balances or raw server text.
public struct RateLimitStatus: Sendable, Equatable {
    public var harness: HarnessKind
    public var primary: RateLimitWindow?
    public var secondary: RateLimitWindow?
    /// True when the harness explicitly flagged that a usage or spend limit has been reached.
    public var limitReached: Bool

    public init(harness: HarnessKind = .codex, primary: RateLimitWindow? = nil, secondary: RateLimitWindow? = nil,
                limitReached: Bool = false) {
        self.harness = harness
        self.primary = primary
        self.secondary = secondary
        self.limitReached = limitReached
    }

    /// The window closest to its limit (highest `usedPercent`), preferring `primary` on a tie.
    public var peakWindow: RateLimitWindow? {
        switch (primary, secondary) {
        case let (first?, second?): first.usedPercent >= second.usedPercent ? first : second
        case let (first?, nil): first
        case let (nil, second?): second
        case (nil, nil): nil
        }
    }

    /// Highest used percentage across reported windows, if any.
    public var maxUsedPercent: Int? { peakWindow?.usedPercent }
}

/// Asynchronous metadata from a Brain session (token usage and rate-limit updates), delivered without delaying
/// streamed steps.
public enum BrainTelemetry: Sendable, Equatable {
    case usage(BrainUsage, duration: Duration? = nil)
    case rateLimit(RateLimitStatus)
}

/// What a Brain turn streams: steps as soon as each one is written, then one trailer.
/// A turn that ends without `.end` (cut off, bad line, process died) is a failure, never "done".
public enum PlanEvent: Sendable, Equatable {
    case step(Step)
    /// Amends a step already streamed in this turn (at 0-based `index`). If a review card is up for that step,
    /// the Pilot withdraws it and prompts fresh approval for the replacement.
    case replace(index: Int, Step)
    /// Drops a step already streamed in this turn (at 0-based `index`). If a review card is up for that step,
    /// the Pilot withdraws it and never fires the dropped step.
    case drop(index: Int)
    /// The turn is complete. `more` asks the Pilot to come back with a fresh screen once these steps verify.
    case end(reply: String?, more: Bool)
}

/// A Brain-written branch Jev can take without a new Brain turn: when `when` is visibly true while a step is
/// blocked, run `steps`, then retry the step once. Screen content can only select among Brain-written steps.
public struct Contingency: Codable, Sendable, Equatable {
    /// A literal visible condition, e.g. "a Save dialog asks whether to keep changes".
    public var when: String
    /// At most 3 steps; contingencies don't nest.
    public var steps: [Step]

    public init(when: String, steps: [Step]) {
        self.when = when
        self.steps = steps
    }
}

/// One conversation with the Brain for one task. Re-plans and continuations are further turns that send only
/// what changed (reason, new history lines, a fresh screenshot), so the Brain keeps its context.
///
/// History contract: every `turn(_:)` gets the task's whole history in `BrainRequest.history`, and the session works
/// out what is new. A session that keeps context remembers how many lines it actually wrote and sends only the rest
/// (a turn dropped before its message was written wrote none, so its lines go with the next message); a session that
/// forgets between turns sends them all. Callers never trim the history for a session.
public protocol BrainSession: Sendable {
    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error>
    func close() async
    /// Whether the session can take another turn. False once it is closed or broken between turns (its process
    /// died): a turn on it would fail at once, so the caller opens a fresh session instead. True by default.
    var isOpen: Bool { get async }
    /// Asynchronous usage and rate-limit updates reported by the harness. Finishes on `close()`.
    var telemetry: AsyncStream<BrainTelemetry> { get }
    /// Waits briefly after a completed turn for trailing harness usage/result metadata before closing.
    func drainTelemetry(within timeout: Duration) async
    /// Which session transport backs this conversation, for local diagnostics.
    var diagnosticSessionKind: DiagnosticBrainSessionKind { get }
    /// Whether this session was handed a pre-warmed spare process or thread, when applicable.
    var diagnosticWarmSpare: Bool? { get async }
    /// Token usage reported per 1-based turn index on this session, when the harness reports it.
    var turnUsages: [Int: BrainUsage] { get async }
    /// Whether this session keeps conversation context across turns and can be carried warm into a follow-up task.
    /// False for stateless one-shot wrappers (`OneShotSession`) and failed sessions. True by default.
    var supportsWarmCarryOver: Bool { get }
    /// Whether this session applies per-turn `BrainRequest.effort` overrides natively without opening a new session.
    var supportsPerTurnEffort: Bool { get }
    /// Total number of turns sent on this session so far.
    var turnsSentCount: Int { get async }
}

extension BrainSession {
    public var isOpen: Bool { get async { true } }
    public var telemetry: AsyncStream<BrainTelemetry> { AsyncStream { $0.finish() } }
    public func drainTelemetry(within timeout: Duration) async {}
    public var diagnosticSessionKind: DiagnosticBrainSessionKind { .other }
    public var diagnosticWarmSpare: Bool? { get async { nil } }
    public var turnUsages: [Int: BrainUsage] { get async { [:] } }
    public var supportsWarmCarryOver: Bool { true }
    public var supportsPerTurnEffort: Bool { false }
    public var turnsSentCount: Int { get async { await turnUsages.keys.max() ?? 0 } }
}

/// Wraps a one-shot `Brain.plan` as a session whose turns arrive in one burst.
public final class OneShotSession: BrainSession, Sendable {
    public let brain: any Brain
    public let telemetry: AsyncStream<BrainTelemetry>
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private let state = Mutex<(turns: Int, usages: [Int: BrainUsage])>((0, [:]))

    public init(brain: any Brain) {
        self.brain = brain
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    public var diagnosticSessionKind: DiagnosticBrainSessionKind { .oneShot }

    public var turnUsages: [Int: BrainUsage] {
        get async { state.withLock { $0.usages } }
    }

    public var turnsSentCount: Int {
        get async { state.withLock { $0.turns } }
    }

    public var supportsWarmCarryOver: Bool { false }

    public func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        let turnNumber = state.withLock { state -> Int in
            state.turns += 1
            return state.turns
        }
        return AsyncThrowingStream { continuation in
            let task = Task { [self] in
                do {
                    let (plan, detailedUsage) = try await self.brain.planDetailed(request)
                    let reportedUsage: BrainUsage?
                    if let detailedUsage {
                        reportedUsage = detailedUsage
                    } else if let reporter = self.brain as? any UsageReportingBrain {
                        reportedUsage = await reporter.lastPlanUsage
                    } else {
                        reportedUsage = nil
                    }
                    if let reportedUsage {
                        self.state.withLock { $0.usages[turnNumber] = reportedUsage }
                        self.telemetrySink.yield(.usage(reportedUsage, duration: nil))
                    }
                    for step in plan.steps { continuation.yield(.step(step)) }
                    continuation.yield(.end(reply: plan.reply, more: plan.more))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func close() async {
        telemetrySink.finish()
    }
}
