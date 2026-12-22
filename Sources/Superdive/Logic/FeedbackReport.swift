import Foundation
import SuperdiveCore

/// Send Feedback…: a prefilled GitHub issue with the app and macOS versions, the settings with nothing personal in them
/// and a redacted log of the last events: kinds of events plus timings and counts, never words. Never keys, requests,
/// transcripts, typed text, replies, targets, notes or custom instructions.
struct FeedbackReport: Equatable {
    static let newIssue = URL(string: "https://github.com/Siim/superdive/issues/new")!
    /// GitHub's new-issue links stop working well before 8 KB.
    static let maxURLLength = 7000

    var version: String
    var system: String
    var settings: [String]
    var log: [String]

    var title: String { "Feedback: Superdive \(version)" }

    var body: String { body(logLines: log) }

    func body(logLines: [String]) -> String {
        let fence = "```"
        return """
        **What happened, and what did you expect?**



        ---
        Superdive \(version) · \(system)

        <details><summary>Settings (nothing personal)</summary>

        \(fence)
        \(settings.joined(separator: "\n"))
        \(fence)
        </details>

        <details><summary>Redacted log, last \(logLines.count) events: kinds of events plus timings and counts, never words</summary>

        \(fence)
        \(logLines.isEmpty ? "(no events yet)" : logLines.joined(separator: "\n"))
        \(fence)
        </details>
        """
    }

    /// The new-issue link. The oldest log lines go until it fits.
    var url: URL {
        var lines = log
        while true {
            let url = Self.issueURL(title: title, body: body(logLines: lines))
            if url.absoluteString.count <= Self.maxURLLength || lines.isEmpty { return url }
            lines.removeFirst(max(1, lines.count / 4))
        }
    }

    static func issueURL(title: String, body: String) -> URL {
        var components = URLComponents(url: newIssue, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body)]
        // URLComponents leaves "+" as it is, which a query reads as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url ?? newIssue
    }

    /// "0.1.0 (1)" from the bundle's Info.plist.
    static func version(info: [String: Any]?) -> String {
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String else { return short }
        return "\(short) (\(build))"
    }

    /// The settings that shape behaviour, with nothing the user wrote: the custom instructions show only as a length,
    /// cross-session memory only as on/off and a fact count, the sensitive apps as a count, models and effort by name
    /// only when Settings suggests them (a typed one is `custom`), and thresholds only when changed from their defaults.
    static func settingsLines(pilot: PilotSettings, service: ServiceSettings, app: AppPreferences,
                              soundTriggers: SoundTriggerSettings = SoundTriggerSettings(),
                              memoryCount: Int? = nil) -> [String] {
        let defaults = PilotSettings()
        let approval: String
        switch pilot.approval {
        case .explicit: approval = "ask every time"
        case .countdown(let seconds): approval = "countdown \(seconds) s"
        case .automatic: approval = "never ask (automatic)"
        }
        func onOff(_ value: Bool) -> String { value ? "on" : "off" }
        // Free text fields: a private model id or a pasted key never goes in the link.
        func suggested(_ value: String, _ known: [String]) -> String { known.contains(value) ? value : "custom" }
        let jevModels = ["jev-1.13.0", "jev-1.14.0", "jev-1.16.0"]
        let speed = service.resolvedSpeed(pilot: pilot)
        let model = suggested(speed.model, BrainFactory.suggestedModels.values.flatMap { $0 })
        let effort = speed.effort.isEmpty ? "none" : suggested(speed.effort, BrainFactory.efforts.values.flatMap { $0 })
        let localVision = service.localVision
        let visionSummary = "\(localVision.backend.rawValue)"
            + (localVision.backend == .localMLX ? " (\(localVision.mlxProfile.rawValue))" : "")
            + ", ocr \(onOff(localVision.visionOCREnabled)), fast planner \(onOff(localVision.fastPlannerEnabled))"
        // The built-in ones count whatever was saved.
        let builtIn = Set(PilotSettings.builtInSensitiveApps), sensitive = builtIn.union(pilot.sensitiveApps)
        var lines = [
            "brain: \(service.brain.rawValue), model \(model), effort \(effort)",
            "jev: \(suggested(service.jevModel, jevModels)), open mic \(suggested(service.jevVoiceModel, jevModels)), \(service.framesPerSecond) fps",
            "vision: \(visionSummary)",
            "speed preset: \(service.speedPreset.rawValue)",
            "approval: \(approval)",
            "keep focus: \(pilot.keepFocus.rawValue)",
            "action speed: \(app.actionSpeed.rawValue)",
            "computer audio: \(onOff(app.listenToComputerAudio))",
            "sound triggers: \(onOff(soundTriggers.soundTriggersEnabled)) (\(soundTriggers.standingRules.count) rules)",
            "show in Dock: \(onOff(app.showInDock))",
            "panel: \(app.panelAnchor.rawValue)",
            "text style: \(app.textStyle.isDefault ? "default" : "custom")",
            "debug strip: \(onOff(app.showDebugStrip))",
            "shortcuts: talk \(app.talkShortcut.display), type \(app.typeShortcut.display)",
            "custom instructions: " + (app.brainInstructions.map { "set (\($0.count) characters)" } ?? "none"),
            "memory: \(onOff(pilot.memoryEnabled))"
                + (memoryCount.map { $0 == 1 ? " (1 fact)" : " (\($0) facts)" } ?? ""),
            "reuse steps: \(onOff(pilot.reuseSteps))",
            "sensitive apps: \(sensitive.count)\(sensitive == builtIn ? " (default)" : "")",
            "background mode: \(onOff(pilot.backgroundModeEnabled)), private clicks \(onOff(pilot.allowPrivateBackgroundClicks)), always in front \(pilot.alwaysInFrontApps.count)",
            "limits: \(pilot.maxSteps) steps, \(pilot.timeLimit.components.seconds) s, \(pilot.maxReplans) re-plans, "
                + "\(pilot.maxTurns) turns",
        ]
        let thresholds: [(String, Double, Double)] = [
            ("visible", pilot.visibleThreshold, defaults.visibleThreshold),
            ("box", pilot.boxConfidence, defaults.boxConfidence),
            ("ready", pilot.readyThreshold, defaults.readyThreshold),
            ("done", pilot.doneThreshold, defaults.doneThreshold),
            ("not done", pilot.notDoneThreshold, defaults.notDoneThreshold),
            ("risk", pilot.riskThreshold, defaults.riskThreshold),
            ("route", pilot.routeThreshold, defaults.routeThreshold),
            ("single", pilot.singleThreshold, defaults.singleThreshold),
        ]
        let changed = thresholds.filter { $0.1 != $0.2 }.map { "\($0.0) \(String(format: "%.2f", $0.1))" }
        lines.append("thresholds: " + (changed.isEmpty ? "defaults" : changed.joined(separator: ", ")))
        return lines
    }
}

/// The last Pilot events, redacted for Send Feedback. Kept in memory only and never written anywhere.
struct FeedbackLog: Equatable {
    static let capacity = 80

    private(set) var lines: [String] = []
    private var start: ContinuousClock.Instant?

    mutating func record(_ event: PilotEvent, at now: ContinuousClock.Instant = .now) {
        let start = self.start ?? now
        self.start = start
        let elapsed = start.duration(to: now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        lines.append(String(format: "%7.1f s  ", seconds) + Self.line(event))
        if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
    }

    /// An event by its kind, plus timings and counts (numbers and enum names only, so never words): states, step kinds,
    /// route probabilities, token and step counts, timings and outcome kinds. Anything that can hold what the user said,
    /// typed or has on screen (requests, step text and targets, replies, notes, outcome messages) is left out.
    static func line(_ event: PilotEvent) -> String {
        switch event {
        case .state(let state): return "state \(state.rawValue)"
        case .route(let route): return "route \(route.intent.rawValue) \(String(format: "%.2f", route.probability))"
        case .plan(let plan):
            let kinds = plan.steps.map { $0.kind.rawValue + ($0.risky ? "!" : "") }.joined(separator: ", ")
            return "plan \(plan.steps.count) steps" + (kinds.isEmpty ? "" : ": \(kinds)") + (plan.more ? " (more)" : "")
        case .step(let index, let step): return "step \(index + 1) \(step.kind.rawValue)" + (step.risky ? " risky" : "")
        case .stepFinished(let index): return "step \(index + 1) finished"
        case .target: return "target"
        case .annotation: return "annotation"
        case .drawing(let drawing):
            let badge = drawing.stepNumber.map { " #\($0)" } ?? ""
            return "drawing \(drawing.shape.rawValue)\(badge)"
        case .clearDrawings: return "clear drawings"
        case .reply: return "reply"
        case .confirm(let step): return "review \(step.kind.rawValue)"
        case .confirmWithdrawn: return "review withdrawn"
        case .timing(let timing):
            if timing.kind == .brain {
                func shown(_ duration: Duration?) -> String { duration.map { "\(ms($0)) ms" } ?? "-" }
                let tag = timing.carriedSession.map { $0 ? " (warm)" : " (cold)" } ?? ""
                return "timing brain\(tag) first step \(shown(timing.firstStep)), end \(shown(timing.turn))"
            }
            return "timing \(timing.kind.rawValue) observe \(ms(timing.observe)), decide \(ms(timing.reflex)), "
                + "ground \(ms(timing.ground)), act \(ms(timing.act)) ms"
        case .usage(let usage): return "usage \(usage.input) in / \(usage.output) out"
        case .brainUsage(let usage):
            return "brain usage \(usage.inputTokens) in / \(usage.outputTokens) out"
                + (usage.cachedInputTokens > 0 ? " (\(usage.cachedInputTokens) cached)" : "")
        case .rateLimit(let status):
            var parts = ["rate limit", status.harness.rawValue]
            if let primary = status.primary { parts.append("primary \(primary.usedPercent)%") }
            if let secondary = status.secondary { parts.append("secondary \(secondary.usedPercent)%") }
            if status.limitReached { parts.append("reached") }
            return parts.joined(separator: " ")
        case .note: return "note"
        case .reminder: return "reminder"
        case .outcome(let outcome):
            switch outcome {
            case .done: return "outcome done"
            case .failed: return "outcome failed"
            case .stopped: return "outcome stopped"
            }
        // Background mode: where the task runs and the agent cursor's gesture, never the app, window, point or crop.
        case .venue(.foreground): return "venue front"
        case .venue(.background): return "venue background"
        case .agentCursor(_, let gesture): return "agent cursor \(gesture.rawValue)"
        case .preview: return "preview"
        case .textStyle(let style): return style.isDefault ? "text style default" : "text style custom"
        }
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }
}

/// The app's own menu items: the menu-bar menu has all of them, the Dock menu (with Show in Dock) the four in `dock`.
enum AppMenuItem: CaseIterable, Equatable {
    case talk, type, forgetRecentTasks, sendFeedback, settings, quit

    var title: String {
        switch self {
        case .talk: "Talk"
        case .type: "Type"
        case .forgetRecentTasks: "Forget recent tasks"
        case .sendFeedback: "Send Feedback…"
        case .settings: "Settings…"
        case .quit: "Quit Superdive"
        }
    }

    /// The Dock menu's items. macOS adds Quit (and Options, Show All Windows, Hide) below them on every Dock menu, so
    /// it isn't added twice.
    static let dock: [AppMenuItem] = [.talk, .type, .sendFeedback, .settings]
}
