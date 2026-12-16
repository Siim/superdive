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
    public var maxSteps: Int = 100
    public var timeLimit: Duration = .seconds(600)
    /// Fresh-frame grounding retries before re-planning.
    public var maxRetries: Int = 3
    public var maxReplans: Int = 5
    /// Brain turns per task, counting the first plan, re-plans and continuations.
    public var maxTurns: Int = 20
    /// Active running time after which the Pilot emits a gentle HUD reminder, excluding time paused or waiting on a
    /// review. Zero or less turns the reminder off.
    public var runningReminder: Duration = .seconds(300)
    /// A streaming Brain turn that sends nothing (no step, no trailer) for this long is given up and re-planned.
    /// Streaming keeps the harness process alive, so its own timeout never fires. A turn at raised effort ("think
    /// hard", a raised re-plan effort) gets three times this before its first step, since it thinks before writing.
    /// Zero or less turns the check off; `timeLimit` still applies.
    public var turnStallTimeout: Duration = .seconds(30)
    /// How long the screen may keep loading before the step re-plans.
    public var loadingCap: Duration = .seconds(8)
    /// A screen Jev calls loading whose pixels haven't changed for this long since it first said so is ready: a blank or
    /// half-drawn page that is still (an empty canvas) isn't loading. Spinners and pages still drawing change pixels.
    public var stillLoadingGrace: Duration = .milliseconds(1500)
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
    /// Bundle IDs where every action needs an explicit OK (terminals, password managers, System Settings), whether the
    /// app is frontmost, owns the control acted on or has keyboard focus, or owns the window a click lands on. A bundle
    /// ID under a listed one ("com.apple.Passwords.MenuBarExtra") counts as that app. The built-in ones
    /// (`builtInSensitiveApps`) count whatever this says: a copy saved before one was added lacks it.
    public var sensitiveApps: [String] = PilotSettings.builtInSensitiveApps
    /// The apps that are always sensitive.
    public static let builtInSensitiveApps: [String] = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "com.apple.systempreferences", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.apple.keychainaccess",
        "com.apple.DiskUtility", "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
    ]
    /// Bundle IDs of apps that drop characters typed at full speed: typing there goes one character at a time, 20 ms
    /// apart. Elsewhere, characters found missing after typing re-plan: nothing is selected and typed over by itself.
    public var slowTypingApps: [String] = []
    /// Work in another app's window behind the user's windows when possible, using Accessibility and per-process events.
    /// Off by default.
    public var backgroundModeEnabled: Bool = false
    /// Allow background mode to post private window-routed mouse clicks to native views without AXPress, only after the
    /// launch self-test passes. Off by default.
    public var allowPrivateBackgroundClicks: Bool = false
    /// User-editable bundle IDs or app names that always run in front even when background mode is on. Sensitive apps,
    /// games and remote displays (Screen Sharing, VMs) stay in front regardless.
    public var alwaysInFrontApps: [String] = []

    /// Alias for `backgroundModeEnabled`.
    public var backgroundMode: Bool {
        get { backgroundModeEnabled }
        set { backgroundModeEnabled = newValue }
    }

    /// Alias for `allowPrivateBackgroundClicks`.
    public var privateBackgroundClicksEnabled: Bool {
        get { allowPrivateBackgroundClicks }
        set { allowPrivateBackgroundClicks = newValue }
    }

    public init() {}

    /// Whether `app` is on the user's "Always in front" list (matching its bundle ID, a bundle ID prefix for bundled
    /// helpers, or its display name, case-insensitively).
    public func keepsInFront(_ app: AppInfo) -> Bool {
        for raw in alwaysInFrontApps {
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            if let bundleID = app.bundleID,
               bundleID.caseInsensitiveCompare(entry) == .orderedSame
               || bundleID.lowercased().hasPrefix(entry.lowercased() + ".") {
                return true
            }
            if app.name.caseInsensitiveCompare(entry) == .orderedSame {
                return true
            }
        }
        return false
    }
}

extension PilotSettings {
    /// Reads saved settings. A key the saved copy lacks (it predates that setting) keeps its default.
    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ key: CodingKeys, _ value: inout Value) throws {
            if let found = try saved.decodeIfPresent(Value.self, forKey: key) { value = found }
        }
        try read(.visibleThreshold, &visibleThreshold)
        try read(.boxConfidence, &boxConfidence)
        try read(.readyThreshold, &readyThreshold)
        try read(.doneThreshold, &doneThreshold)
        try read(.notDoneThreshold, &notDoneThreshold)
        try read(.riskThreshold, &riskThreshold)
        try read(.routeThreshold, &routeThreshold)
        try read(.singleThreshold, &singleThreshold)
        try read(.refineBelow, &refineBelow)
        try read(.maxSteps, &maxSteps)
        try read(.timeLimit, &timeLimit)
        try read(.maxRetries, &maxRetries)
        try read(.maxReplans, &maxReplans)
        try read(.maxTurns, &maxTurns)
        try read(.runningReminder, &runningReminder)
        try read(.turnStallTimeout, &turnStallTimeout)
        try read(.loadingCap, &loadingCap)
        try read(.stillLoadingGrace, &stillLoadingGrace)
        try read(.settleTimeout, &settleTimeout)
        try read(.verifyTimeout, &verifyTimeout)
        try read(.waitTimeout, &waitTimeout)
        try read(.approval, &approval)
        try read(.replanEffort, &replanEffort)
        try read(.deepEffort, &deepEffort)
        try read(.sensitiveApps, &sensitiveApps)
        try read(.slowTypingApps, &slowTypingApps)
        try read(.backgroundModeEnabled, &backgroundModeEnabled)
        try read(.allowPrivateBackgroundClicks, &allowPrivateBackgroundClicks)
        try read(.alwaysInFrontApps, &alwaysInFrontApps)
        if let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self) {
            if !saved.contains(.backgroundModeEnabled),
               let value = try legacy.decodeIfPresent(Bool.self, forKey: .backgroundMode) {
                backgroundModeEnabled = value
            }
            if !saved.contains(.allowPrivateBackgroundClicks),
               let value = try legacy.decodeIfPresent(Bool.self, forKey: .privateBackgroundClicksEnabled) {
                allowPrivateBackgroundClicks = value
            }
        }
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case backgroundMode
        case privateBackgroundClicksEnabled
    }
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

/// Opt-in settings for on-device sound triggers and standing rules (G33). Off by default.
public struct SoundTriggerSettings: Sendable, Equatable, Codable {
    public var soundTriggersEnabled: Bool = false
    public var standingRules: [StandingRule] = []

    public init(soundTriggersEnabled: Bool = false, standingRules: [StandingRule] = []) {
        self.soundTriggersEnabled = soundTriggersEnabled
        self.standingRules = standingRules
    }

    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        if let enabled = try saved.decodeIfPresent(Bool.self, forKey: .soundTriggersEnabled) {
            soundTriggersEnabled = enabled
        }
        if let decoded = try? saved.decodeIfPresent([LossyStandingRule].self, forKey: .standingRules) {
            standingRules = decoded.compactMap(\.rule)
        }
    }
}

/// Decodes an array element without letting one unknown `SoundKind` from a newer build drop the rest of the rules.
private struct LossyStandingRule: Decodable {
    let rule: StandingRule?

    init(from decoder: any Decoder) throws {
        rule = try? StandingRule(from: decoder)
    }
}
