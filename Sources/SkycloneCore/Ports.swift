import CoreGraphics
import Foundation

/// The frame source plus Accessibility snapshot. Implemented with ScreenCaptureKit in SkycloneMac.
public protocol Eyes: Sendable {
    /// The newest observation whose frame was captured strictly after `after` (any frame when nil).
    /// Waits for a new frame when the latest one is too old.
    func observe(after: ContinuousClock.Instant?) async throws -> Observation
    /// Returns once the screen stops changing after `after`, or when `timeout` passes. Never throws for a timeout.
    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws
}

/// Jev: fast typed decisions.
public protocol Reflexes: Sendable {
    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict
    /// Sorts a request into a fast-path intent. `apps` are installed app names, most used first.
    func route(_ request: String, apps: [String]) async throws -> Route
}

public struct BrainRequest: Sendable, Equatable {
    /// What the user asked for.
    public var task: String
    /// The current screen. Harnesses that accept images send `observation.frame.image`.
    public var observation: Observation?
    /// Steps already done and what went wrong, oldest first, as short lines.
    public var history: [String]
    /// Why the Pilot is asking again, e.g. "an unexpected dialog appeared". Nil for the first plan.
    public var replanReason: String?
    /// What the computer said recently (system-audio transcript from Scribe), oldest first. Nil when not listening.
    public var heard: String?

    public init(task: String, observation: Observation? = nil, history: [String] = [], replanReason: String? = nil,
                heard: String? = nil) {
        self.task = task
        self.observation = observation
        self.history = history
        self.replanReason = replanReason
        self.heard = heard
    }
}

/// The frontier model behind a harness (Claude Code, Codex, Antigravity).
public protocol Brain: Sendable {
    func plan(_ request: BrainRequest) async throws -> Plan
}

/// Synthetic input.
public protocol Hands: Sendable {
    func perform(_ action: Action) async throws
}

/// Review gate for risky steps. Returns true to go ahead.
public protocol ActionGuard: Sendable {
    func confirm(_ step: Step, countdown: Duration) async -> Bool
}

/// Installed app names for the Router, most used first.
public protocol AppCatalog: Sendable {
    func appNames() async -> [String]
}
