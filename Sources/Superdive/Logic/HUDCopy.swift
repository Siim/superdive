import Foundation
import SuperdiveCore

/// Every status string the HUD shows or announces, from the accepted UX review (astra-ux.md).
enum HUDCopy {
    /// A coding agent's words on the HUD: always with its name first, so they are never taken for the user's own.
    static func asked(by agent: String, _ text: String) -> String { "\(agent): \(text)" }

    /// The short label of the status pill.
    static func pill(_ state: PilotState) -> String {
        switch state {
        case .idle: ""
        case .routing, .planning: "Planning"
        case .acting: "Acting"
        case .waiting: "Waiting"
        case .confirming: "Needs you"
        case .paused: "Paused"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    static let listening = "Listening…"
    static let planning = "Planning your request…"
    static let paused = "You're in control."
    static let pausedDetail = "Superdive will look at the screen again before it continues."
    static let pausedReviewWaiting = "Review waiting. Press \(showReview)."
    /// The review card, once the user touched the mouse during its countdown.
    static let countdownStopped = "Countdown stopped. Waiting for your answer."

    /// What paused the task, after "Paused: ". Nil when there is nothing to say beyond "You're in control.". `app`: where
    /// the user clicked, scrolled or typed, when known.
    static func pauseReason(_ cause: DiagnosticPauseCause, app: String? = nil) -> String? {
        let place = nonEmpty(app).map { " in \($0)" } ?? ""
        return switch cause {
        case .moved: "you moved the mouse"
        case .clicked: "you clicked\(place)"
        case .dragged: "you dragged something\(place)"
        case .scrolled: "you scrolled\(place)"
        case .key: place.isEmpty ? "you pressed a key" : "you typed\(place)"
        case .modifier: "you pressed a key\(place)"
        case .appActivated: nonEmpty(app).map { "you went to \($0)" } ?? "you went to the app it works in"
        case .asked: "you asked it to wait"
        case .passwordField: "a password field is open"
        case .correcting, .locked, .other: nil
        }
    }

    /// "Paused: you clicked in Mail", as announced.
    static func paused(_ reason: String?) -> String {
        reason.map { "Paused: \($0)." } ?? "Paused. \(paused)"
    }

    // MARK: Review cards by voice

    /// The line on a review card that says how to answer it by voice. Nil when voice can't answer now: the open mic is
    /// muted, so Talk opens it first and the line comes with it.
    static func reviewHint(_ card: SpokenReview, mode: VoiceMode, micLive: Bool, estonian: Bool) -> String? {
        guard micLive || mode == .pushToTalk else { return nil }
        let words = card.words(estonian: estonian)
        let lead = micLive ? "Say" : "Press Talk and say"
        if let hand = card.hand { return "\(needsClick(hand)) \(lead) “\(words.decline)” to cancel." }
        let approve = mode == .wakePhrase ? "Superdive, \(words.approve)" : words.approve
        return "\(lead) “\(approve)” or “\(words.decline)”"
    }

    /// Why voice can't approve a card.
    static func needsClick(_ hand: ReviewHand) -> String {
        switch hand {
        case .payment: "Paying needs a click."
        case .severalItems: "Deleting several items needs a click."
        case .sensitiveApp: "This app needs a click for every step."
        case .offScope: "You didn't ask for this step, so it needs a click."
        case .secret: "This holds sensitive data, so it needs a click."
        case .call: "Calling someone needs a click."
        case .askedForYou: "This task wasn't started by you just now, so it needs a click."
        case .hiddenApp: "Showing Superdive a hidden app needs a click."
        }
    }

    static let answerOnCall = "You're on a call, so that may not have been for Superdive. Click to approve."
    static let listeningForAnswer = "Listening…"
    /// The countdown, while someone is talking.
    static let countdownHeld = "Waiting while you talk"

    static func sayAgain(_ words: String) -> String { "Didn't count that one. Say just “\(words)” again, or click." }
    static func sayToApprove(_ words: String) -> String { "Say just “\(words)” to go ahead." }

    /// Said when something else was said while a card that voice can answer waited.
    static func answerFirst(_ card: SpokenReview) -> String {
        guard card.hand == nil else { return VoiceRouting.reviewWaitingNotice }
        let words = card.words(estonian: false)
        return "Answer the card first: say “\(words.approve)” or “\(words.decline)”, or click. Then say that again."
    }

    static let showReview = "Show review"
    /// The strip, while the user types and the task's card waits for them to finish.
    static func waitingForAnswer(_ title: String) -> String { "Waiting for your answer: \(title)" }
    /// The strip, while a step of the task waits until the text field closes.
    static let waitsForTyping = "Waiting until you finish typing"
    /// The same for the phone: whoever holds it may not be at the Mac.
    static let fieldHoldsTask = "Superdive waits: its text field is open on your Mac."
    /// The phone, while it isn't clear yet whether the task has to wait.
    static func sentUnderField(to machine: String) -> String {
        "Sent to \(machine). Its text field is open there, so Superdive may have to wait."
    }
    /// Why a yes typed here, or sent from the phone, approves nothing.
    static let typedYes = "Typing doesn't approve a step. Click the card."
    /// Why a yes said while a pause has put the card away approves nothing.
    static let yesWhileAway = "Nothing was approved. Press \(showReview) to see the card again."
    static let correctionPrompt = "What should change?"
    static let correctionPlaceholder = "Type a correction…"
    static let requestPlaceholder = "What should Superdive do?"
    static let yourTurn = "Your turn"
    static let planUpdated = "Plan updated"
    /// A task asked before runs its saved steps, without waiting for the Brain.
    static let reusingSteps = "Reusing last time's steps"
    /// The open session panel's idle line and the orb's name.
    static let controlComputer = "Control computer"
    /// The hover X's tooltip: the X is the only way to minimize the panel.
    static let minimize = "Minimize to the orb"
    static let openSession = "Open Superdive"
    /// Brief confirmation shown after the user chooses "Forget recent tasks".
    static let forgotRecentTasks = "Recent tasks forgotten."

    /// Two copies of Superdive are open, and this is the later one (`SoleCopy`). Said once, and in Settings › Later.
    static let otherCopy = "\(otherCopyOpen). It has your schedules and shortcuts. Quit one of the two, or both may act on what you say."
    static let otherCopyOpen = "Another copy of Superdive is open"

    /// The paused strip while auto-resume waits for the user to let go.
    static func resuming(in seconds: Int) -> String {
        "Going on in \(max(seconds, 1)) s. Click or press a key to stay in control."
    }

    /// The paused strip when auto-resume ran out with another app in front: it doesn't bring the task's app forward.
    static func notResumingElsewhere(app: String?) -> String {
        guard let app, !app.isEmpty else { return "Not going on by itself here. Press Resume to go on." }
        return "Not going on by itself while \(app) isn't in front. Click it, or press Resume."
    }

    static func waiting(app: String?) -> String {
        guard let app, !app.isEmpty else { return "Waiting for the screen to load…" }
        return "Waiting for \(app) to load…"
    }

    /// Background mode: acting in `app` behind the user's windows.
    static func workingInBackground(app: String) -> String {
        "Working in \(app), behind your windows."
    }

    /// Background mode: finished in `app` (shown with "Show <app>").
    static func doneInBackground(app: String) -> String {
        "Done in \(app)."
    }

    /// Button title that activates a background target app on explicit user click.
    static func showApp(_ app: String) -> String {
        "Show \(app)"
    }

    /// Card question when a task needs an app the user hides from Superdive (`ActionGuard.allowHidden`).
    static func allowHiddenTitle(app: String, inTheWay: Bool) -> String {
        inTheWay ? "\(app) is in the way, and it is hidden from Superdive. Allow it for this task?"
            : "\(app) is hidden from Superdive. Allow it for this task?"
    }

    /// Card question for "stop hiding Signal".
    static func showAgainTitle(app: String) -> String { "Show \(app) to Superdive again?" }
    static func showAgainDetail(app: String) -> String { "Superdive can see \(app) and act in it, in every task." }

    /// Bring-forward card question (`ActionGuard.allowForeground`).
    static func bringForwardTitle(app: String, reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "This step needs \(app) in front. Bring it forward?" }
        let clause = trimmed.hasSuffix(".") || trimmed.hasSuffix("?") || trimmed.hasSuffix("!") ? trimmed : "\(trimmed)."
        return "This step needs \(app) in front: \(clause) Bring it forward?"
    }

    /// "3 of 4" for the zero-based `index`.
    static func progress(index: Int, count: Int) -> String {
        "\(min(index + 1, max(count, 1))) of \(max(count, 1))"
    }

    /// The line for a finished task. Stopped copy comes from the Pilot, which only says "Nothing sent." when it verified that.
    static func outcome(_ outcome: Outcome) -> String {
        switch outcome {
        case .done(let summary): nonEmpty(summary) ?? "Done."
        case .failed(let reason): nonEmpty(reason) ?? "Couldn't finish."
        case .stopped(let message): nonEmpty(message) ?? "Stopped."
        }
    }

    /// Outcome line, using "Done in <app>." when a background task finishes without a custom summary.
    static func outcome(_ outcome: Outcome, backgroundApp: String?) -> String {
        if case .done(let summary) = outcome, let app = nonEmpty(backgroundApp), nonEmpty(summary) == nil {
            return doneInBackground(app: app)
        }
        return Self.outcome(outcome)
    }

    /// "Your turn · Click Mask"
    static func teach(_ label: String) -> String { "\(yourTurn) · \(label)" }

    /// "1,204 in · 36 out"
    static func usage(_ usage: Usage) -> String {
        "\(usage.input.formatted()) in · \(usage.output.formatted()) out"
    }

    /// "3,201 in · 281 out"
    static func brainUsage(_ usage: BrainUsage) -> String {
        "\(usage.inputTokens.formatted()) in · \(usage.outputTokens.formatted()) out"
    }

    /// Formats a duration in seconds with one decimal place, e.g. "2.4s".
    static func seconds(_ duration: Duration) -> String {
        let total = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return formatSeconds(total)
    }

    static func formatSeconds(_ value: Double) -> String {
        String(format: "%.1fs", max(0, value))
    }

    /// One decision's stages that took any time: "obs 42 jev 286 hit 3 act 18 ms" (capture and encode, Jev's answer,
    /// finding the control: hit-tests, label lookups, a sharper look; the action). A Brain turn's time to its first step
    /// and to its end: "first 2900 end 5200 ms". Short, so the strip's row keeps the act time on one line in the task
    /// HUD even with four-digit stages.
    static func timing(_ timing: Timing) -> String {
        if timing.kind == .brain {
            func shown(_ duration: Duration?) -> String { duration.map { String(milliseconds($0)) } ?? "–" }
            let tag = timing.carriedSession == true ? "warm " : ""
            return "\(tag)first \(shown(timing.firstStep)) end \(shown(timing.turn)) ms"
        }
        let stages = [("obs", timing.observe), ("jev", timing.reflex), ("hit", timing.ground),
                      ("act", timing.act)].filter { $0.1 > .zero }
        guard !stages.isEmpty else { return "0 ms" }
        return stages.map { "\($0.0) \(milliseconds($0.1))" }.joined(separator: " ") + " ms"
    }

    /// The debug strip's first row: the last decision, numbered, and what it was for.
    /// "#3 click · obs 42 jev 286 act 18 ms"
    static func decision(_ stats: TaskStats) -> String {
        guard let last = stats.decision else { return "obs – jev – act – ms" }
        return "#\(stats.decisions) \(last.kind.rawValue) · \(timing(last))"
    }

    /// The second row: the last Brain wait and the last step. "brain 3140 · step 812 ms"
    static func waits(_ stats: TaskStats) -> String {
        func shown(_ duration: Duration?) -> String { duration.map { String(milliseconds($0)) } ?? "–" }
        return "brain \(shown(stats.brain)) · step \(shown(stats.step)) ms"
    }

    /// "jev 1,204 in · 36 out", or "jev –" until the Pilot reports a decision's usage.
    static func jevUsage(_ spent: Usage?) -> String {
        spent.map { "jev \(usage($0))" } ?? "jev –"
    }

    /// The debug strip's third row (left): per-task Brain time and tokens where the harness reports them.
    /// e.g. "brain 2.4s · 3,201 in · 281 out", "brain 2.4s", or "brain –".
    static func brainSummary(_ stats: TaskStats) -> String {
        let time = (stats.brainTime ?? stats.brain).map(seconds)
        let tokens = stats.brainUsage.map(brainUsage)
        switch (time, tokens) {
        case let (time?, tokens?): return "brain \(time) · \(tokens)"
        case let (time?, nil): return "brain \(time)"
        case let (nil, tokens?): return "brain \(tokens)"
        case (nil, nil): return "brain –"
        }
    }

    /// The debug strip's third row (right): transmitted Scribe audio seconds, or "scribe –" when none sent.
    static func scribeUsage(_ seconds: Double) -> String {
        guard seconds > 0 else { return "scribe –" }
        return "scribe \(formatSeconds(seconds))"
    }

    /// Compact usage line for the answer card footer: Brain time/tokens, Jev tokens, and Scribe seconds when present.
    static func answerUsage(stats: TaskStats, scribeSeconds: Double) -> String? {
        var parts: [String] = []
        let brainTime = stats.brainTime ?? stats.brain
        if brainTime != nil || stats.brainUsage != nil {
            parts.append("Brain " + String(brainSummary(stats).dropFirst("brain ".count)))
        }
        if let jev = stats.usage, jev.input + jev.output > 0 {
            parts.append("Jev \(usage(jev))")
        }
        if scribeSeconds > 0 {
            parts.append("Scribe \(formatSeconds(scribeSeconds))")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// Sanitized HUD notice for a harness rate-limit update (e.g. Codex `account/rateLimits/updated`).
    static func rateLimit(_ status: RateLimitStatus, now: Date = Date()) -> String {
        let label = status.harness.label
        if status.limitReached {
            if let reset = status.peakWindow?.resetsAt.flatMap({ resetCountdown(until: $0, now: now) }) {
                return "\(label) usage limit reached · resets in \(reset)"
            }
            return "\(label) usage limit reached."
        }
        let windows = [status.primary, status.secondary].compactMap { window -> String? in
            guard let window else { return nil }
            if let span = window.windowMinutes.map(rateLimitWindowLabel) {
                return "\(window.usedPercent)% (\(span))"
            }
            return "\(window.usedPercent)%"
        }
        guard !windows.isEmpty else { return "\(label) usage updated." }
        var text = "\(label) usage: \(windows.joined(separator: " · "))"
        if let peak = status.peakWindow, peak.usedPercent >= 80,
           let reset = peak.resetsAt.flatMap({ resetCountdown(until: $0, now: now) }) {
            text += " · resets in \(reset)"
        }
        return text
    }

    static func rateLimitWindowLabel(_ minutes: Int) -> String {
        if minutes >= 1440, minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes >= 60, minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    static func resetCountdown(until epochSeconds: Int, now: Date = Date()) -> String? {
        let remaining = Int((Double(epochSeconds) - now.timeIntervalSince1970).rounded(.up))
        guard remaining > 0 else { return nil }
        let totalMinutes = max(1, (remaining + 59) / 60)
        let days = totalMinutes / 1440
        let hours = (totalMinutes % 1440) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(minutes)m"
    }

    /// HUD reminder when computer audio or the session mic has been on past the reminder threshold.
    static func sessionReminder(_ reminder: SessionReminder) -> String {
        let span: String
        if reminder.elapsed >= .seconds(60) {
            let minutes = Int(reminder.elapsed.components.seconds / 60)
            span = minutes == 1 ? "1 minute" : "\(minutes) minutes"
        } else {
            let seconds = max(1, Int(reminder.elapsed.components.seconds))
            span = "\(seconds)s"
        }
        switch reminder.kind {
        case .computerAudio: return "Computer audio has been on for \(span)."
        case .microphone: return "The microphone has been on for \(span)."
        case .both: return "Mic and computer audio have been on for \(span)."
        }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
