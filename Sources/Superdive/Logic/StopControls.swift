/// Stop works at every moment: the Stop button, Escape twice within a second, and the Talk shortcut.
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

/// What the Talk shortcut does. Decision (Skydive: "using the same keyboard shortcut for starting a session" stops it):
/// pressed while anything is under way, listening included, it stops and discards. A request that was being dictated is
/// dropped, not sent; a task is stopped, also while it waits on a review or is paused, and also while the user dictates
/// a correction. With nothing under way it starts listening. A sentence is still sent by finishing it (silence commits
/// it) or by the HUD's mic button.
///
/// The Type shortcut never stops anything: it opens the HUD's text field (during a task it pauses the task for a
/// correction) and, pressed again, closes it.
enum TalkShortcut: Equatable {
    case listen
    case stop

    static func action(micLive: Bool, taskActive: Bool) -> TalkShortcut {
        micLive || taskActive ? .stop : .listen
    }
}
