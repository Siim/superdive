import enum SkycloneCore.PilotEvent
import enum SkycloneCore.PilotState
import struct SkycloneCore.Step
import enum SkycloneCore.StepKind

/// What the session follows in the Pilot's events besides passing them on.
///
/// - Paused: from `.state(.paused)` until Resume or the run's closing state. The Pilot blocks only right before it
///   acts, so while paused it may still plan, wait for the screen and ask for a review. Its routing, planning, acting
///   and waiting states are held back meanwhile, so the HUD keeps "Paused · You're in control" and its Resume button.
/// - Teaching: a teach or point step is under way, which only points and never acts, so takeover ignores the user's
///   input (Escape twice still stops). It covers the whole step: locating its target, the user's turn, and the move on
///   to the next step of a lesson, so a user who keeps moving the pointer after doing a step isn't paused. A point step
///   counts when it waits for the user (`doneWhen`) or the plan so far only points and talks (a lesson, "Show me the
///   Apple menu"). It ends the moment the Pilot may act itself: a step of another kind, a target, a review, or any
///   note (a contingency or a scroll to find the target is announced by one). The point's annotation starts it again.
/// - A review the gate had already declined when its `.confirm` came through (the task was being stopped) shows no
///   card: `dropReview` holds back its `.state(.confirming)` too.
struct TaskWatch {
    private(set) var paused = false
    /// The step under way, and whether the plan so far only points and talks.
    private var step: Step?
    private var onlyPoints = false
    /// The Pilot announced it may act inside the point step (a note); its next annotation ends that.
    private var interrupted = false
    private var dropsConfirming = false

    /// Takeover ignores the user's input: see the type's doc.
    var teaching: Bool {
        guard let step, step.kind == .point, !interrupted else { return false }
        return step.doneWhen != nil || onlyPoints
    }

    /// Follows `event` and says whether it may reach the HUD.
    mutating func passes(_ event: PilotEvent) -> Bool {
        switch event {
        case .plan(let plan):
            onlyPoints = !plan.steps.isEmpty && plan.steps.allSatisfy { $0.kind == .point || $0.kind == .say }
        case .step(_, let next):
            step = next
            interrupted = false
        case .annotation:
            interrupted = false
        case .target, .confirm, .note:
            interrupted = true
        case .state(.routing), .state(.idle), .state(.done), .state(.failed), .state(.stopped):
            // A new run, or the run's end: nothing is under way.
            step = nil
            onlyPoints = false
            interrupted = false
        default:
            break
        }
        switch event {
        case .state(.paused):
            paused = true
        case .state(.done), .state(.failed), .state(.stopped):
            paused = false
        case .state(.confirming) where dropsConfirming:
            dropsConfirming = false
            return false
        case .state(.routing), .state(.planning), .state(.acting), .state(.waiting):
            return !paused
        default:
            break
        }
        return true
    }

    /// The user pressed Resume: the Pilot's states show again.
    mutating func resumed() {
        paused = false
    }

    /// The session keeps the task paused without a `.state(.paused)` from the Pilot (it was paused already): the user
    /// took over again before Resume could go on, or left a review card shown again after Resume.
    mutating func hold() {
        paused = true
    }

    /// The `.confirm` just seen was declined before it could be shown: its `.state(.confirming)` is held back too.
    mutating func dropReview() {
        dropsConfirming = true
    }

    mutating func reset() {
        self = TaskWatch()
    }
}
