import CoreGraphics
import Foundation

public enum ApprovalMode: Sendable, Equatable, Codable {
    /// Risky steps wait for an explicit OK.
    case explicit
    /// Risky steps go ahead after a countdown unless cancelled, also those of a re-plan. Never used in sensitive apps or
    /// background mode, for payments, new recipients, sensitive data or deleting several items, for steps beyond what was
    /// asked for, or once the user corrected the task.
    case countdown(seconds: Int)
    /// Fully automated mode: execute actions immediately without showing confirmation dialogs (hard catastrophic
    /// safety refusals and macOS system password prompts still apply).
    case automatic

    /// The Skydive-style default countdown for risky steps in non-sensitive apps (G11).
    public static let defaultCountdownSeconds = 5
}

/// Model and loop speed preset (G17). Controls effective Brain model/effort, frame detail/size, and settle timings.
public enum SpeedPreset: String, Sendable, Equatable, Codable, CaseIterable {
    /// Balanced model, standard effort, full 1024 px look frames, and standard 85 ms settle quiet window.
    case `default`
    /// Faster harness model, low effort, compact 768 px glance-size frames, and shorter 40 ms settle quiet window.
    case fastest
    /// Preserves the user's custom model, effort, image-size, and settle overrides.
    case custom

    public var label: String {
        switch self {
        case .default: "Default"
        case .fastest: "Fastest"
        case .custom: "Custom"
        }
    }

    public static let defaultLookPixels = 1024
    public static let defaultGlancePixels = 768
    public static let fastestLookPixels = 768
    public static let fastestGlancePixels = 768
    public static let defaultSettleQuietDuration: Duration = EyesLimits.defaultQuietDuration
    public static let fastestSettleQuietDuration: Duration = EyesLimits.fastestQuietDuration
    public static let defaultSettleTimeout: Duration = .milliseconds(600)
    public static let fastestSettleTimeout: Duration = .milliseconds(300)
    /// Allowed custom settle quiet window range in milliseconds.
    public static let customSettleQuietRangeMs = 20...200
}

/// Priority / fast-mode tier requested from the Brain harness, independent of reasoning effort.
public enum BrainSpeedTier: String, Sendable, Equatable, Codable, CaseIterable {
    /// Standard service tier.
    case standard
    /// Priority / fast mode (Codex `serviceTier: "priority"`, Claude Code `fastMode: true`).
    case fast
    /// Codex ultrafast service tier (`serviceTier: "ultrafast"`); maps to `.fast` on Claude Code.
    case ultrafast

    public var label: String {
        switch self {
        case .standard: "Standard"
        case .fast: "Fast"
        case .ultrafast: "Ultrafast"
        }
    }

    /// Codex `serviceTier` / `service_tier` value, or nil for the standard tier.
    public var codexServiceTier: String? {
        switch self {
        case .standard: nil
        case .fast: "priority"
        case .ultrafast: "ultrafast"
        }
    }

    /// Whether Claude Code enables Fast mode (`--settings '{"fastMode":true}'`).
    public var claudeFastMode: Bool {
        switch self {
        case .standard: false
        case .fast, .ultrafast: true
        }
    }

    public static func supported(for kind: HarnessKind) -> [BrainSpeedTier] {
        switch kind {
        case .codex: [.standard, .fast, .ultrafast]
        case .claudeCode: [.standard, .fast]
        case .antigravity: [.standard]
        }
    }

    public func effective(for kind: HarnessKind) -> BrainSpeedTier {
        switch kind {
        case .codex: self
        case .claudeCode: self == .ultrafast ? .fast : self
        case .antigravity: .standard
        }
    }
}

/// Effective model, effort, speed tier, frame-sizing, and settle parameters resolved from `SpeedPreset` and user overrides.
public struct SpeedProfile: Sendable, Equatable {
    public var preset: SpeedPreset
    public var model: String
    public var effort: String
    public var speedTier: BrainSpeedTier
    public var lookPixels: Int
    public var glancePixels: Int
    public var locateDetail: FrameDetail
    public var verificationDetail: FrameDetail
    public var settleQuietDuration: Duration
    public var settleTimeout: Duration

    public init(
        preset: SpeedPreset,
        model: String,
        effort: String,
        speedTier: BrainSpeedTier = .standard,
        lookPixels: Int,
        glancePixels: Int,
        locateDetail: FrameDetail,
        verificationDetail: FrameDetail,
        settleQuietDuration: Duration,
        settleTimeout: Duration
    ) {
        self.preset = preset
        self.model = model
        self.effort = effort
        self.speedTier = speedTier
        self.lookPixels = lookPixels
        self.glancePixels = glancePixels
        self.locateDetail = locateDetail
        self.verificationDetail = verificationDetail
        self.settleQuietDuration = settleQuietDuration
        self.settleTimeout = settleTimeout
    }

    /// Short description of the resolved settings for Settings UI footers.
    public func summary(for harness: HarnessKind) -> String {
        let quietMs = Int((Double(settleQuietDuration.components.seconds) * 1000
                           + Double(settleQuietDuration.components.attoseconds) / 1e15).rounded())
        var parts = [model]
        if !effort.isEmpty, BrainFactory.efforts[harness]?.isEmpty == false {
            parts.append("\(effort) effort")
        }
        let effectiveTier = speedTier.effective(for: harness)
        if effectiveTier != .standard {
            parts.append(effectiveTier.label)
        }
        parts.append("\(lookPixels) px")
        parts.append("\(quietMs) ms settle")
        return "\(preset.label): \(parts.joined(separator: ", "))."
    }
}

/// How visibly and quickly Superdive paces pointer movement, clicks, typing, and key presses (G17).
public enum ActionSpeed: String, Sendable, Equatable, Codable, CaseIterable {
    /// Slow, easy-to-follow cursor glide, click holds, and typing cadence.
    case deliberate
    /// Crisp, visible glide (~20–45 ms) with natural click and typing pacing. The default.
    case balanced
    /// Instant pointer jumps and minimal delays for maximum throughput.
    case fast

    public var label: String {
        switch self {
        case .deliberate: "Deliberate"
        case .balanced: "Balanced"
        case .fast: "Fast"
        }
    }

    public var detail: String {
        switch self {
        case .deliberate: "Moves, clicks and types slowly enough to follow every step."
        case .balanced: "Quick cursor glide with balanced click and typing pace."
        case .fast: "Jumps straight to targets with minimal click and typing delays."
        }
    }

    public func pacing(reduceMotion: Bool = false) -> ActionPacing {
        ActionPacing.forSpeed(self, reduceMotion: reduceMotion)
    }
}

/// Concrete timing table derived from `ActionSpeed` (and macOS Reduce Motion). Pure and deterministic.
public struct ActionPacing: Sendable, Equatable {
    /// Base glide duration for a move longer than 1 pt (when `reduceMotion` is false).
    public var glideBase: Duration
    /// Maximum glide duration across a large display (when `reduceMotion` is false).
    public var glideMax: Duration
    /// Distance divisor (points per ms added above `glideBase`); 0 when moves are instant.
    public var glidePointsPerMillisecond: Double
    /// Brief settle pause after moving the pointer before clicking so hover/hit-test state updates cleanly.
    public var postMoveDwell: Duration
    /// How long a mouse button stays down in a click.
    public var clickHold: Duration
    /// Pause between consecutive clicks in a double or triple click.
    public var multiClickGap: Duration
    /// Pause between typed graphemes or chunks in a single typing action.
    public var typingInterval: Duration
    /// How long a pressed key stays down before releasing.
    public var keyTapDuration: Duration
    /// Pause between chord modifier presses and before/after tapped keys in a sequence.
    public var interKeyDelay: Duration
    /// Number of wheel ticks in a standard scroll gesture.
    public var scrollSteps: Int
    /// Pixels per wheel tick in a standard scroll gesture.
    public var scrollStepDelta: Int32
    /// Interval between consecutive scroll ticks (no sleep after the final tick).
    public var scrollStepInterval: Duration
    /// How long a drag holds the button down before moving.
    public var dragHold: Duration
    /// How long a drag holds still at its final point before releasing.
    public var dragDwell: Duration
    /// Target point spacing between consecutive drag samples.
    public var dragSpacing: CGFloat
    /// Maximum number of drag samples along a path.
    public var dragMaxSamples: Int
    /// When true (macOS Reduce Motion), pointer glides collapse to `.zero` while click and key pacing stays intact.
    public var reduceMotion: Bool

    public init(
        glideBase: Duration,
        glideMax: Duration,
        glidePointsPerMillisecond: Double,
        postMoveDwell: Duration = .milliseconds(6),
        clickHold: Duration,
        multiClickGap: Duration,
        typingInterval: Duration,
        keyTapDuration: Duration,
        interKeyDelay: Duration,
        scrollSteps: Int = 4,
        scrollStepDelta: Int32 = 72,
        scrollStepInterval: Duration = .milliseconds(5),
        dragHold: Duration = .milliseconds(30),
        dragDwell: Duration = .milliseconds(30),
        dragSpacing: CGFloat = 18,
        dragMaxSamples: Int = 36,
        reduceMotion: Bool = false
    ) {
        self.glideBase = glideBase
        self.glideMax = glideMax
        self.glidePointsPerMillisecond = glidePointsPerMillisecond
        self.postMoveDwell = postMoveDwell
        self.clickHold = clickHold
        self.multiClickGap = multiClickGap
        self.typingInterval = typingInterval
        self.keyTapDuration = keyTapDuration
        self.interKeyDelay = interKeyDelay
        self.scrollSteps = scrollSteps
        self.scrollStepDelta = scrollStepDelta
        self.scrollStepInterval = scrollStepInterval
        self.dragHold = dragHold
        self.dragDwell = dragDwell
        self.dragSpacing = dragSpacing
        self.dragMaxSamples = dragMaxSamples
        self.reduceMotion = reduceMotion
    }

    /// Deliberate pacing: ~140–280 ms cursor glide, 12 ms post-move dwell, 25 ms click hold, 14 ms typing interval, 16 ms key tap.
    public static let deliberate = ActionPacing(
        glideBase: .milliseconds(140),
        glideMax: .milliseconds(280),
        glidePointsPerMillisecond: 12,
        postMoveDwell: .milliseconds(12),
        clickHold: .milliseconds(25),
        multiClickGap: .milliseconds(35),
        typingInterval: .milliseconds(14),
        keyTapDuration: .milliseconds(16),
        interKeyDelay: .milliseconds(12),
        scrollSteps: 6,
        scrollStepDelta: 48,
        scrollStepInterval: .milliseconds(6),
        dragHold: .milliseconds(40),
        dragDwell: .milliseconds(50),
        dragSpacing: 10,
        dragMaxSamples: 60
    )

    /// Balanced pacing (default): ~20–45 ms cursor glide, 6 ms post-move dwell, 12 ms click hold, 2 ms typing interval, 6 ms key tap.
    public static let balanced = ActionPacing(
        glideBase: .milliseconds(20),
        glideMax: .milliseconds(45),
        glidePointsPerMillisecond: 35,
        postMoveDwell: .milliseconds(6),
        clickHold: .milliseconds(12),
        multiClickGap: .milliseconds(20),
        typingInterval: .milliseconds(2),
        keyTapDuration: .milliseconds(6),
        interKeyDelay: .milliseconds(2),
        scrollSteps: 4,
        scrollStepDelta: 72,
        scrollStepInterval: .milliseconds(5),
        dragHold: .milliseconds(30),
        dragDwell: .milliseconds(30),
        dragSpacing: 18,
        dragMaxSamples: 36
    )

    /// Fast pacing: instant pointer moves (0 ms), 5 ms post-move dwell, 12 ms click hold, 1 ms typing interval, 4 ms key tap.
    public static let fast = ActionPacing(
        glideBase: .zero,
        glideMax: .zero,
        glidePointsPerMillisecond: 0,
        postMoveDwell: .milliseconds(5),
        clickHold: .milliseconds(12),
        multiClickGap: .milliseconds(14),
        typingInterval: .milliseconds(1),
        keyTapDuration: .milliseconds(4),
        interKeyDelay: .milliseconds(1),
        scrollSteps: 3,
        scrollStepDelta: 96,
        scrollStepInterval: .milliseconds(3),
        dragHold: .milliseconds(20),
        dragDwell: .milliseconds(20),
        dragSpacing: 32,
        dragMaxSamples: 20
    )

    public static func forSpeed(_ speed: ActionSpeed, reduceMotion: Bool = false) -> ActionPacing {
        var pacing: ActionPacing
        switch speed {
        case .deliberate: pacing = .deliberate
        case .balanced: pacing = .balanced
        case .fast: pacing = .fast
        }
        pacing.reduceMotion = reduceMotion
        return pacing
    }

    /// Pointer travel duration for a move of `distance` points. Always `.zero` when `reduceMotion` is on, for
    /// `.fast` (instant), or for sub-point moves.
    public func glideDuration(forDistance distance: CGFloat) -> Duration {
        guard !reduceMotion, distance > 1, glideMax > .zero else { return .zero }
        let baseMs = Self.milliseconds(glideBase)
        let maxMs = Self.milliseconds(glideMax)
        let added = glidePointsPerMillisecond > 0 ? Double(distance) / glidePointsPerMillisecond : 0
        let ms = min(maxMs, baseMs + added)
        return .milliseconds(Int(ms.rounded()))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}

/// How Superdive handles keyboard focus when the user opens the HUD correction field during a running task.
///
/// Strategy (see `docs/background-mode.md` for macOS delivery measurements):
/// - `postToPid` key events inherit the user's real held modifiers (e.g. Shift while typing in the HUD) and
///   cannot deliver `⌘` key equivalents to a non-key window.
/// - Setting `AXValue`/`AXSelectedText` skips `NSDocument` dirty state and Undo registration in native apps,
///   and clicking a field steals key focus away from the HUD panel.
/// - Under `.automatic`, Superdive therefore keeps the task running without pausing while the HUD field holds
///   focus, lets non-keyboard steps (`observe`, `plan`, `open_app`, `click`, `scroll`, `wait`, `point`, `drag`,
///   `say`) continue, and holds only `type`/`key` steps until the correction submits (re-planning cleanly and
///   dropping stale held steps) or the HUD yields focus (verifying focus and flushing).
/// - Under `.off`, opening the HUD correction field pauses the task immediately as before.
public enum KeepFocusMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// Keep the task running while typing in the HUD; hold only `type`/`key` steps until focus yields or steer submits.
    case automatic
    /// Pause the task whenever the HUD correction field opens.
    case off

    public var label: String {
        switch self {
        case .automatic: "Automatic"
        case .off: "Off"
        }
    }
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
    /// How long after a task ends read-only follow-up questions can be answered quickly by Jev.
    public var followUpWindow: Duration = .seconds(120)
    /// A Jev follow-up route (`sent_status` or `recall_detail`) is trusted only when its probability is at least this.
    public var followUpThreshold: Double = 0.85
    /// Companion `acts` Noul veto: if p(request asks to do or change anything) is at least this, go to the Brain.
    public var followUpActsVeto: Double = 0.2
    /// Forward and reversed `fact` choices must agree with at least this probability to answer a detail recall.
    public var followUpFactThreshold: Double = 0.8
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
    public var settleTimeout: Duration = SpeedPreset.defaultSettleTimeout
    /// How long to keep checking `doneWhen` after an action before a re-fire or re-plan.
    public var verifyTimeout: Duration = .milliseconds(2500)
    /// How long a `wait` step may wait.
    public var waitTimeout: Duration = .seconds(15)
    public var approval: ApprovalMode = .countdown(seconds: ApprovalMode.defaultCountdownSeconds)
    /// Brain effort when re-planning; nil keeps the task effort. Raising it on Claude forces slow thinking (measured).
    public var replanEffort: String? = nil
    /// Brain effort for requests that start with "think hard" or "carefully".
    public var deepEffort: String = "xhigh"
    /// Frame detail used when locating targets and taking the Brain's look (`.look` in Default, `.glance` in Fastest).
    public var locateDetail: FrameDetail = .look
    /// Frame detail used when verifying `doneWhen` and screen readiness (`.glance`).
    public var verifyDetail: FrameDetail = .glance
    /// Bundle IDs where every action needs an explicit OK (terminals, password managers, System Settings), whether the
    /// app is frontmost, owns the control acted on or has keyboard focus, or owns the window a click lands on. A bundle
    /// ID under a listed one ("com.apple.Passwords.MenuBarExtra") counts as that app. The built-in ones
    /// (`builtInSensitiveApps`) count whatever this says: a copy saved before one was added lacks it.
    public var sensitiveApps: [String] = PilotSettings.builtInSensitiveApps
    /// The apps that are always sensitive.
    public static let builtInSensitiveApps: [String] = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "com.apple.systempreferences",
        "com.apple.DiskUtility", "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
    ] + passwordManagers
    /// The password managers Superdive knows: always sensitive, and offered to be hidden when they are on this Mac.
    /// `ScopeGuard` knows each by name too.
    public static let passwordManagers: [String] = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "com.lastpass.lastpassmacdesktop",
        "me.proton.pass.electron", "me.proton.pass.catalyst", "org.keepassxc.keepassxc", "in.sinew.Enpass-Desktop",
        "in.sinew.Enpass-Desktop.App", "com.callpod.keepermac.lite", "com.keepersecurity.passwordmanager",
        "com.nordpass.macos.NordPass", "com.nordpass.macos", "com.markmcguill.strongbox.mac",
        "com.markmcguill.strongbox.mac.pro", "com.roboform.roboform-mac",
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
    /// Opt-in cross-session memory (`MemoryStore`): remembers user-confirmed facts locally across sessions.
    /// Off by default; nothing is saved or sent to the Brain while off.
    public var memoryEnabled: Bool = false
    /// Recipients the user has already trusted (names or email addresses, matched case-insensitively). Sending to any
    /// recipient not in this list or already approved in the session always requires an explicit OK (no countdown).
    public var knownRecipients: [String] = []
    /// Whether opening the HUD correction field during a running task keeps keyboard focus in Superdive without
    /// pausing (`.automatic`, holding `type`/`key` steps while non-keyboard steps continue) or pauses the task (`.off`).
    public var keepFocus: KeepFocusMode = .automatic
    /// Tier 0 Apple Vision OCR fast-path grounding for unambiguous labeled non-risky clicks (~25 ms, zero VLM/Jev call).
    public var visionOCREnabled: Bool = true
    /// Reuse the steps that finished a Brain-planned task when the same request comes again from the same app
    /// (`Recipe`), skipping the Brain. Kept privately on this Mac. On by default.
    public var reuseSteps: Bool = true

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

    /// Whether `app` is on the user's "Always in front" list, by its bundle ID (`AppClass.isBundleID`) or its display name.
    public func keepsInFront(_ app: AppInfo) -> Bool {
        alwaysInFrontApps.contains { entry in
            if let bundleID = app.bundleID, AppClass.isBundleID(bundleID, within: entry) { return true }
            let name = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            return !name.isEmpty && app.name.caseInsensitiveCompare(name) == .orderedSame
        }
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
        try read(.followUpWindow, &followUpWindow)
        try read(.followUpThreshold, &followUpThreshold)
        try read(.followUpActsVeto, &followUpActsVeto)
        try read(.followUpFactThreshold, &followUpFactThreshold)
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
        if let found = try? saved.decodeIfPresent(FrameDetail.self, forKey: .locateDetail) { locateDetail = found }
        if let found = try? saved.decodeIfPresent(FrameDetail.self, forKey: .verifyDetail) { verifyDetail = found }
        try read(.sensitiveApps, &sensitiveApps)
        try read(.slowTypingApps, &slowTypingApps)
        try read(.backgroundModeEnabled, &backgroundModeEnabled)
        try read(.allowPrivateBackgroundClicks, &allowPrivateBackgroundClicks)
        try read(.alwaysInFrontApps, &alwaysInFrontApps)
        try read(.memoryEnabled, &memoryEnabled)
        try read(.knownRecipients, &knownRecipients)
        // Missing keys (older saved settings) and unknown future modes fall back to the default (`.automatic`).
        if let found = (try? saved.decodeIfPresent(KeepFocusMode.self, forKey: .keepFocus)) ?? nil {
            keepFocus = found
        }
        try read(.visionOCREnabled, &visionOCREnabled)
        try read(.reuseSteps, &reuseSteps)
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
    /// The Jev that looks at the screen and reads requests. By its number, because an alias can move to one that answers
    /// differently, and the limits in `PilotSettings` are set for this one. Not 1.16: of 52 controls whose places are known it
    /// found 32 and 33 where 1.14 found 42 and 43, and it was sure of a wrong place twice as often (`JevSightLiveTests`).
    public var jevModel: String = "jev-1.14.0"
    /// The Jev that judges whether a sentence was said to Superdive; `AddressPolicy` has the limits for it. 1.16 tells
    /// commands and side talk further apart than 1.14 does (`OpenMicLiveTests`).
    public var jevVoiceModel: String = "jev-1.16.0"
    public var brain: HarnessKind = .claudeCode
    /// Speed preset governing effective Brain model/effort, frame sizing, and settle timings.
    public var speedPreset: SpeedPreset = .default
    /// Custom Brain model override (preserved across preset switches; used when `speedPreset == .custom`).
    public var brainModel: String = "claude-sonnet-5-5"
    /// Custom Brain effort override (preserved across preset switches; used when `speedPreset == .custom`).
    public var brainEffort: String = "low"
    /// Custom Brain speed tier override (preserved across preset switches; used when `speedPreset == .custom`).
    public var brainSpeedTier: BrainSpeedTier = .standard
    public var scribeModel: String = "scribe_v3_live"
    /// Custom long side in pixels for `FrameDetail.look` and `.glance` (used when `speedPreset == .custom`).
    public var lookPixels: Int = SpeedPreset.defaultLookPixels
    public var glancePixels: Int = SpeedPreset.defaultGlancePixels
    /// Custom quiet window required before reporting the screen settled (used when `speedPreset == .custom`).
    public var settleQuietDuration: Duration = SpeedPreset.defaultSettleQuietDuration
    public var framesPerSecond: Int = 60
    /// Local-first Apple Silicon Vision, OCR, Ollama, and Tier 1.5 fast planner settings.
    public var localVision = LocalVisionSettings()

    public init() {}
}

extension ServiceSettings {
    /// Reads saved service settings. Missing keys keep their defaults; an older copy without `speedPreset` that saved
    /// custom model, effort, speed tier, image-size, or settle overrides migrates to `.custom` so those choices are preserved.
    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ key: CodingKeys, _ value: inout Value) throws {
            if let found = try saved.decodeIfPresent(Value.self, forKey: key) { value = found }
        }
        try read(.jevModel, &jevModel)
        try read(.jevVoiceModel, &jevVoiceModel)
        try read(.brain, &brain)
        let savedModel = try saved.decodeIfPresent(String.self, forKey: .brainModel)
        if let savedModel {
            brainModel = savedModel
        } else {
            brainModel = BrainFactory.defaultModel(for: brain)
        }
        let savedEffort = try saved.decodeIfPresent(String.self, forKey: .brainEffort)
        if let savedEffort { brainEffort = savedEffort }
        let savedSpeedTier: BrainSpeedTier?
        if saved.contains(.brainSpeedTier) {
            savedSpeedTier = try? saved.decode(BrainSpeedTier.self, forKey: .brainSpeedTier)
            if let savedSpeedTier { brainSpeedTier = savedSpeedTier }
        } else {
            savedSpeedTier = nil
        }
        try read(.scribeModel, &scribeModel)
        try read(.lookPixels, &lookPixels)
        try read(.glancePixels, &glancePixels)
        try read(.settleQuietDuration, &settleQuietDuration)
        try read(.framesPerSecond, &framesPerSecond)
        if let decodedLocalVision = (try? saved.decodeIfPresent(LocalVisionSettings.self, forKey: .localVision)) ?? nil {
            localVision = decodedLocalVision
        }

        if saved.contains(.speedPreset) {
            // An unknown preset from a newer build falls back to `.default` rather than dropping every setting.
            speedPreset = (try? saved.decode(SpeedPreset.self, forKey: .speedPreset)) ?? .default
        } else {
            let hasEffort = BrainFactory.efforts[brain]?.isEmpty == false
            let defaultModel = BrainFactory.defaultModel(for: brain)
            let defaultEffort = BrainFactory.defaultEffort(for: brain)
            let customModel = savedModel.map {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && trimmed != defaultModel
            } ?? false
            let customEffort = hasEffort && (savedEffort.map {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && trimmed != defaultEffort
            } ?? false)
            let customSpeedTier = (savedSpeedTier ?? .standard) != .standard
            let customSizing = lookPixels != SpeedPreset.defaultLookPixels
                || glancePixels != SpeedPreset.defaultGlancePixels
                || settleQuietDuration != SpeedPreset.defaultSettleQuietDuration
            speedPreset = (customModel || customEffort || customSpeedTier || customSizing) ? .custom : .default
        }
    }

    /// Resolves effective model, effort, speed tier, image sizing, and settle timings for the active `speedPreset`.
    public func resolvedSpeed(pilot: PilotSettings = PilotSettings()) -> SpeedProfile {
        let harnessHasEffort = BrainFactory.efforts[brain]?.isEmpty == false
        switch speedPreset {
        case .default:
            return SpeedProfile(
                preset: .default,
                model: BrainFactory.defaultModel(for: brain),
                effort: BrainFactory.defaultEffort(for: brain),
                speedTier: .standard,
                lookPixels: SpeedPreset.defaultLookPixels,
                glancePixels: SpeedPreset.defaultGlancePixels,
                locateDetail: .look,
                verificationDetail: .glance,
                settleQuietDuration: SpeedPreset.defaultSettleQuietDuration,
                settleTimeout: SpeedPreset.defaultSettleTimeout
            )
        case .fastest:
            return SpeedProfile(
                preset: .fastest,
                model: BrainFactory.fastestModel(for: brain),
                effort: BrainFactory.fastestEffort(for: brain),
                speedTier: BrainFactory.fastestSpeedTier(for: brain),
                lookPixels: SpeedPreset.fastestLookPixels,
                glancePixels: SpeedPreset.fastestGlancePixels,
                locateDetail: .glance,
                verificationDetail: .glance,
                settleQuietDuration: SpeedPreset.fastestSettleQuietDuration,
                settleTimeout: SpeedPreset.fastestSettleTimeout
            )
        case .custom:
            let trimmedModel = brainModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = trimmedModel.isEmpty ? BrainFactory.defaultModel(for: brain) : trimmedModel
            let trimmedEffort = brainEffort.trimmingCharacters(in: .whitespacesAndNewlines)
            let effort = harnessHasEffort ? (trimmedEffort.isEmpty ? BrainFactory.defaultEffort(for: brain) : trimmedEffort) : ""
            return SpeedProfile(
                preset: .custom,
                model: model,
                effort: effort,
                speedTier: brainSpeedTier.effective(for: brain),
                lookPixels: lookPixels,
                glancePixels: glancePixels,
                locateDetail: pilot.locateDetail,
                verificationDetail: pilot.verifyDetail,
                settleQuietDuration: max(.zero, settleQuietDuration),
                settleTimeout: pilot.settleTimeout
            )
        }
    }

    public var resolvedSpeed: SpeedProfile { resolvedSpeed(pilot: PilotSettings()) }
    public var effectiveBrainModel: String { resolvedSpeed.model }
    public var effectiveBrainEffort: String { resolvedSpeed.effort }
    public var effectiveBrainSpeedTier: BrainSpeedTier { resolvedSpeed.speedTier }
    public var effectiveLookPixels: Int { resolvedSpeed.lookPixels }
    public var effectiveGlancePixels: Int { resolvedSpeed.glancePixels }
    public var effectiveSettleQuietDuration: Duration { resolvedSpeed.settleQuietDuration }

    /// Applies `speedPreset`'s verification detail and settle overrides onto `base` without mutating stored preferences.
    public func effectivePilotSettings(from base: PilotSettings) -> PilotSettings {
        let profile = resolvedSpeed(pilot: base)
        var effective = base
        switch speedPreset {
        case .default:
            effective.locateDetail = profile.locateDetail
            effective.verifyDetail = profile.verificationDetail
            effective.settleTimeout = profile.settleTimeout
        case .fastest:
            effective.locateDetail = profile.locateDetail
            effective.verifyDetail = profile.verificationDetail
            effective.settleTimeout = profile.settleTimeout
            effective.replanEffort = nil
        case .custom:
            break
        }
        effective.visionOCREnabled = localVision.visionOCREnabled
        return effective
    }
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
