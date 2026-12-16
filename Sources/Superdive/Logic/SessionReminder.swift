import Foundation

/// Which long-running listening sensor triggered a session reminder.
enum SessionReminderKind: String, Equatable, Sendable {
    case computerAudio
    case microphone
    case both

    var stopTitle: String {
        switch self {
        case .computerAudio, .both: "Turn off"
        case .microphone: "Mute"
        }
    }
}

/// A reminder shown in the HUD when computer-audio listening or the session mic stays on past the threshold.
struct SessionReminder: Equatable, Sendable {
    var kind: SessionReminderKind
    /// Continuous duration the longest reminded channel has been on when the reminder fired.
    var elapsed: Duration
}

/// Tracks how long computer-audio listening and the session microphone have continuously been on, firing a reminder
/// once either passes `threshold` (30 minutes by default). Pure value type with injectable threshold and clock
/// instants so tests are completely deterministic.
struct SessionReminderTracker: Equatable, Sendable {
    static let defaultThreshold: Duration = .seconds(30 * 60)

    let threshold: Duration

    private(set) var computerAudioSince: ContinuousClock.Instant?
    private(set) var micSince: ContinuousClock.Instant?
    private var computerAudioNextDue: ContinuousClock.Instant?
    private var micNextDue: ContinuousClock.Instant?
    private(set) var active: SessionReminder?

    init(threshold: Duration = defaultThreshold) {
        self.threshold = threshold > .zero ? threshold : Self.defaultThreshold
    }

    /// Updates the live sensor states at `now`, clearing reminders for sensors that turned off and firing any reminder
    /// already due. Returns the active reminder, if any.
    @discardableResult
    mutating func update(micLive: Bool, computerAudioOn: Bool, at now: ContinuousClock.Instant) -> SessionReminder? {
        if computerAudioOn {
            if computerAudioSince == nil {
                computerAudioSince = now
                computerAudioNextDue = now + threshold
            }
        } else {
            computerAudioSince = nil
            computerAudioNextDue = nil
        }

        if micLive {
            if micSince == nil {
                micSince = now
                micNextDue = now + threshold
            }
        } else {
            micSince = nil
            micNextDue = nil
        }

        return evaluate(at: now)
    }

    /// Checks at `now` whether any active sensor has reached its reminder deadline.
    @discardableResult
    mutating func check(at now: ContinuousClock.Instant) -> SessionReminder? {
        evaluate(at: now)
    }

    /// Dismisses the current reminder at `now` and schedules the next reminder `threshold` later for each channel
    /// that was already due (if still on).
    mutating func dismiss(at now: ContinuousClock.Instant) {
        if let due = computerAudioNextDue, now >= due {
            computerAudioNextDue = now + threshold
        }
        if let due = micNextDue, now >= due {
            micNextDue = now + threshold
        }
        active = nil
    }

    /// Earliest future deadline at which another reminder should fire, or nil when nothing is pending.
    var nextDeadline: ContinuousClock.Instant? {
        var candidates: [ContinuousClock.Instant] = []
        if let due = computerAudioNextDue, !isShowing(.computerAudio) { candidates.append(due) }
        if let due = micNextDue, !isShowing(.microphone) { candidates.append(due) }
        return candidates.min()
    }

    private func isShowing(_ channel: SessionReminderKind) -> Bool {
        guard let active else { return false }
        switch (active.kind, channel) {
        case (.both, _): return true
        case (.computerAudio, .computerAudio), (.microphone, .microphone): return true
        default: return false
        }
    }

    private mutating func evaluate(at now: ContinuousClock.Instant) -> SessionReminder? {
        let computerDue = computerAudioSince != nil && computerAudioNextDue.map { now >= $0 } == true
        let micDue = micSince != nil && micNextDue.map { now >= $0 } == true
        let kind: SessionReminderKind? = switch (computerDue, micDue) {
        case (true, true): .both
        case (true, false): .computerAudio
        case (false, true): .microphone
        case (false, false): nil
        }
        guard let kind else {
            active = nil
            return nil
        }
        if active?.kind == kind { return active }
        let elapsed: Duration = switch kind {
        case .computerAudio: computerAudioSince.map { $0.duration(to: now) } ?? threshold
        case .microphone: micSince.map { $0.duration(to: now) } ?? threshold
        case .both: max(computerAudioSince.map { $0.duration(to: now) } ?? threshold,
                        micSince.map { $0.duration(to: now) } ?? threshold)
        }
        active = SessionReminder(kind: kind, elapsed: elapsed)
        return active
    }
}
