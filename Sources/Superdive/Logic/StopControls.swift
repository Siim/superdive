/// Stop works at every moment: the Stop button, and Escape twice within a second. Nothing else stops: not the Talk
/// shortcut (`TalkShortcut`), nor Type.
///
/// Escape twice is heard by the takeover tap (`TakeoverMonitor`), which runs whenever there is something to stop: while a
/// task runs (planning, acting, waiting on a review, paused, and while the user types a correction in the HUD, where one
/// Escape only clears the field) it watches everything, and any other input is a takeover; from the moment a task is
/// asked for until its takeover starts, and while the user talks a request in with no task, it hears only Escape twice,
/// which stops the task or drops what was said (`change`). With neither, it is off: nothing
/// listens to the keyboard. (Typing a new request in the HUD's field needs no tap: Escape there drops the draft and
/// closes the field, and there is nothing else to stop.)
enum StopWatch: Equatable {
    case off
    /// Only Escape twice counts (`TakeoverMonitor.escapeOnly`).
    case escapeOnly
    /// Takeover and Escape twice, for a task (`LiveSessionController.prepare` starts it).
    case takeover

    static func mode(taskRunning: Bool, micLive: Bool) -> StopWatch {
        if taskRunning { return .takeover }
        return micLive ? .escapeOnly : .off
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

/// What the Talk shortcut does (push to talk). Decision (#22, #23): Talk never stops a task and never discards what
/// was said. With the mic off it starts listening: for a new request, or during a task for a correction by voice, which
/// pauses the task as the HUD's mic button does. Pressed again, it sends what was said at once: the words still in
/// flight are committed first (`SessionController.stopListening`). Stop is Escape twice or the HUD's Stop button.
///
/// The Type shortcut never stops anything either: it opens the HUD's text field (during a task it pauses the task for a
/// correction) and, pressed again, closes it.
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
