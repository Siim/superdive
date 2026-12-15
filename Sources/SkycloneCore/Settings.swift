import Foundation

public enum ApprovalMode: Sendable, Equatable, Codable {
    /// Risky steps wait for an explicit OK. The default.
    case explicit
    /// Risky steps go ahead after a countdown unless cancelled. Never used for steps first seen in a re-plan
    /// or in sensitive apps.
    case countdown(seconds: Int)
}

/// Thresholds and limits for the Pilot. Every value is a user setting.
public struct PilotSettings: Sendable, Equatable, Codable {
    /// Act only when `targetVisible` is at least this.
    public var visibleThreshold: Double = 0.6
    /// Act only when the box confidence is at least this. Correct small boxes measured 0.52–0.57 live.
    public var boxConfidence: Double = 0.45
    /// Act only when p(screen is ready) is at least this.
    public var readyThreshold: Double = 0.7
    /// A step is done when `done` is at least this.
    public var doneThreshold: Double = 0.8
    /// Below this a step is clearly not done.
    public var notDoneThreshold: Double = 0.3
    /// Steps whose risk probability is at least this go through the Guard.
    public var riskThreshold: Double = 0.3
    /// A Jev route is used without the Brain only when its intent probability is at least this.
    public var routeThreshold: Double = 0.9
    /// ... and the companion "exactly one action" Noul is at least this.
    public var singleThreshold: Double = 0.7
    /// Boxes narrower or shorter than this fraction of the frame get a crop-refine when no element matches.
    public var refineBelow: Double = 0.03
    public var maxSteps: Int = 25
    public var timeLimit: Duration = .seconds(180)
    /// Fresh-frame grounding retries before re-planning.
    public var maxRetries: Int = 3
    public var maxReplans: Int = 2
    /// Brain turns per task, counting the first plan, re-plans and continuations.
    public var maxTurns: Int = 6
    /// How long the screen may keep loading before the step re-plans.
    public var loadingCap: Duration = .seconds(8)
    /// Upper bound on waiting for the screen to settle after an action.
    public var settleTimeout: Duration = .milliseconds(600)
    /// How long to keep checking `doneWhen` after an action before a re-fire or re-plan.
    public var verifyTimeout: Duration = .milliseconds(2500)
    /// How long a `wait` step may wait.
    public var waitTimeout: Duration = .seconds(15)
    public var approval: ApprovalMode = .explicit
    /// Brain effort when re-planning; nil keeps the task effort. Raising it on Claude forces slow thinking (measured).
    public var replanEffort: String? = nil
    /// Brain effort for requests that start with "think hard" or "carefully".
    public var deepEffort: String = "xhigh"
    /// Bundle IDs where every action needs an explicit OK (terminals, password managers, System Settings).
    public var sensitiveApps: [String] = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "com.apple.systempreferences", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.apple.keychainaccess",
    ]

    public init() {}
}

/// Model and service choices.
public struct ServiceSettings: Sendable, Equatable, Codable {
    /// Pinned because Box questions need Jev 1.14 and the alias can move.
    public var jevModel: String = "jev-1.14.0"
    public var brain: HarnessKind = .claudeCode
    public var brainModel: String = "claude-sonnet-5-5"
    public var brainEffort: String = "low"
    public var scribeModel: String = "scribe_v3_live"
    /// Long side in pixels for `FrameDetail.look` and `.glance`.
    public var lookPixels: Int = 1024
    public var glancePixels: Int = 768
    public var framesPerSecond: Int = 24

    public init() {}
}

public enum HarnessKind: String, Sendable, Equatable, Codable, CaseIterable {
    case claudeCode = "claude-code"
    case codex
    case antigravity

    public var label: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }
}
