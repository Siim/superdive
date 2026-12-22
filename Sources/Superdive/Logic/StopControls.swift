import SuperdiveMac

/// Stop works at every moment: the Stop button, and Escape twice within a second. Nothing else stops: not the Talk
/// shortcut (`TalkShortcut`), nor Type.
///
/// Escape twice is heard by the takeover tap (`TakeoverMonitor`), which runs whenever there is something to stop: while a
/// task runs (planning, acting, waiting on a review, paused, and while the user types a correction in the HUD, where one
/// Escape only clears the draft and arms the 1.0 s window) it watches everything, and any other input is a takeover;
/// from the moment a task is asked for until its takeover starts, while the user talks a request in with no task, and
/// while the user types a new request in the HUD (`composing`), it hears only Escape twice, which stops the task, drops
/// what was said, or closes composing (`change`). With none of those, it is off: nothing listens to the keyboard.
enum StopWatch: Equatable {
    case off
    /// Only Escape twice counts (`TakeoverMonitor.escapeOnly`).
    case escapeOnly
    /// Takeover and Escape twice, for a task (`LiveSessionController.prepare` starts it).
    case takeover

    static func mode(taskRunning: Bool, micLive: Bool, composing: Bool = false) -> StopWatch {
        if taskRunning { return .takeover }
        return micLive || composing ? .escapeOnly : .off
    }

    /// What to do to the tap.
    enum Change: Equatable {
        /// Leave it as it runs.
        case keep
        /// Hear only Escape twice, starting the tap if it isn't running.
        case escapeOnly
        case stop
    }

    /// What `mode` asks of the tap while it runs (`armed`) or not. A task that has only just begun (planning while
    /// capture starts, the permission and key checks) has no takeover yet, which `prepare` starts: Escape twice already
    /// stops it meanwhile. Running for a task, the tap is left as it is: full takeover, or Escape alone until then.
    static func change(for mode: StopWatch, armed: Bool) -> Change {
        switch mode {
        case .off: .stop
        case .escapeOnly: .escapeOnly
        case .takeover: armed ? .keep : .escapeOnly
        }
    }
}

/// What Escape in the HUD's text field does (G3, #22):
/// - With a non-empty draft, the first Escape clears the draft and arms the 1.0 s double-Escape window without stopping
///   or closing composing.
/// - With an empty field, the first Escape arms the 1.0 s window (matching listening, planning, acting, reviewing and
///   paused).
/// - A second Escape within 1.0 s (without other input between the two) triggers stop / closes composing cleanly.
/// - An Escape after more than 1.0 s does not stop: it re-arms the 1.0 s window.
struct ComposeEscape: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// Cleared a non-empty draft and armed the double-Escape window.
        case clearedDraft
        /// Armed (or re-armed) the double-Escape window on an empty field.
        case armed
        /// Second Escape within `window`: stop the task (if any) and close composing.
        case stop
    }

    /// Same 1.0 s window as `TakeoverFilter.defaultEscapeWindow`.
    static let defaultWindow: Duration = .seconds(TakeoverFilter.defaultEscapeWindow)

    var window: Duration
    /// When the pending first Escape was pressed, or nil when disarmed.
    private(set) var armedAt: ContinuousClock.Instant?

    init(window: Duration = defaultWindow) {
        self.window = window
    }

    var isArmed: Bool { armedAt != nil }

    func isArmed(at now: ContinuousClock.Instant) -> Bool {
        guard let armedAt, now >= armedAt else { return false }
        return armedAt.duration(to: now) <= window
    }

    /// Records one Escape press at `now` while the field's draft is non-empty (`hasDraft`) or empty.
    mutating func press(hasDraft: Bool, at now: ContinuousClock.Instant) -> Outcome {
        if hasDraft {
            armedAt = now
            return .clearedDraft
        }
        if let first = armedAt, now >= first, first.duration(to: now) <= window {
            armedAt = nil
            return .stop
        }
        armedAt = now
        return .armed
    }

    /// Any non-Escape input or leaving the field breaks a pending Escape pair.
    mutating func disarm() {
        armedAt = nil
    }
}

/// What the Talk shortcut does (push to talk). Decision (#22, #23): Talk never stops a task and never discards what
/// was said. With the mic off it starts listening: for a new request, or during a task for a correction by voice, which
/// pauses the task as the HUD's mic button does. Pressed again, it sends what was said at once: the words still in
/// flight are committed first (`SessionController.stopListening`). Stop is Escape twice or the HUD's Stop button.
///
/// The Type shortcut never stops anything either: it opens the HUD's text field and, pressed again, closes it. During a
/// task that is for a correction: the task goes on meanwhile, except with Keep focus off, when it pauses
/// (`KeepFocusMode`).
enum TalkShortcut: Equatable {
    /// Open the mic for a new request.
    case listen
    /// Pause the task and open the mic for a correction (`HUDModel.correctByVoice`).
    case correct
    /// Close the mic and send what was said.
    case send

    static func action(micLive: Bool, taskActive: Bool) -> TalkShortcut {
        if micLive { return .send }
        return taskActive ? .correct : .listen
    }
}
