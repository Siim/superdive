/// Setup's harmless first task. The Grammar reads "show me …" as a point step, so it circles the Apple menu without
/// asking the Brain. The session runs it point-only: should the Pilot try to act anyway (scroll to look for the menu when
/// it can't see it, a re-plan's click), the action is refused and the task fails, so it never clicks or scrolls.
enum FirstTask {
    static let request = "Show me the Apple menu"
}
