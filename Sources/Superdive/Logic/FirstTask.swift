/// Setup's harmless first task. The Grammar reads "show me …" as a point step, so it circles the Apple menu without
/// asking the Brain. The session runs it point-only: should the Pilot try to act anyway (scroll to look for the menu when
/// it can't see it, a re-plan's click), the action is refused and the task fails, so it never clicks or scrolls.
///
/// It only ever starts as a fresh task from idle. During a task (running, paused, or still starting) a request is a
/// correction of that task, which would carry on with it, and act, without Resume.
enum FirstTask {
    static let request = "Show me the Apple menu"

    static let ready = "A harmless first task: Superdive circles the Apple menu and clicks nothing."
    static let notSetUp = "First allow the required permissions, and add your Jev key or set up another vision engine."
    static let busy = "Superdive is busy with a task. Stop it, then try this."

    /// Why Setup's Try it can't run now, or nil when it can. `ready`: the permissions and keys it needs are there.
    /// `taskRunning`: a task is under way (`SessionController.hasTask`).
    static func blocker(ready: Bool, taskRunning: Bool) -> String? {
        if taskRunning { return busy }
        return ready ? nil : notSetUp
    }
}
