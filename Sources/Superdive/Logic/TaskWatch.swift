import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Step
import enum SuperdiveCore.StepKind
import enum SuperdiveCore.Venue

/// What the session follows in the Pilot's events besides passing them on.
///
/// - Paused: from `.state(.paused)` until Resume or the run's closing state. The Pilot blocks only right before it
///   acts, so while paused it may still plan, wait for the screen and ask for a review. Its routing, planning, acting
///   and waiting states are held back meanwhile, so the HUD keeps "Paused · You're in control" and its Resume button.
/// - Teaching: it is the user's turn in a teach or point step, so takeover ignores the user's input (Escape twice still
///   stops). It starts with the point's annotation, once the target is circled: while the Pilot is still looking for
///   it, the user's input pauses the task as usual, since a target it can't see leads it to scroll. It lasts until the
///   next step begins. A point step counts when it waits for the user (`doneWhen`) or the plan so far only points and
///   talks (a lesson, "Show me the Apple menu"). It ends the moment the Pilot may act itself: a step of another kind, a
///   target, a review, or any note (a contingency or a scroll to find the target is announced by one).
/// - Pointer free: in a lesson, while the Pilot looks for the next point step's target after the user's turn, so a
///   user who keeps moving the pointer after doing a step isn't paused; a click, scroll or key is a takeover, as the
///   Pilot may scroll to look. That scroll goes into the middle of the front window, not under the pointer
///   (`Pilot.scrollPoint`), so wherever the user moved the pointer meanwhile, it can't scroll another app. Its
///   annotation makes it the user's turn again; anything that ends teaching ends it.
///   A click, scroll or key the user's turn let through still counts against the Pilot's next action
///   (`TakeoverMonitor.passiveInputAt`): one decided on a look at the screen taken before that input is held back, and
///   the Pilot looks again first. Pointer moves don't count.
/// - Thinking: from the start of a run, and again whenever it plans or was resumed, until its next action. The pointer isn't Superdive's
///   then, so moving it doesn't pause the task (a click, scroll or key does). People move the mouse while they wait: that
///   paused tasks before they had done anything.
/// - A review the gate had already declined when its `.confirm` came through (the task was being stopped) shows no
///   card: `dropReview` holds back its `.state(.confirming)` too.
struct TaskWatch {
    private(set) var paused = false
    /// Where the task currently runs (`.foreground` or `.background(target)`), followed from `.venue` events.
    private(set) var venue: Venue = .foreground
    /// The step under way, and whether the plan so far only points and talks.
    private var step: Step?
    private var onlyPoints = false
    /// The user's turn: a point's annotation is up, and nothing since says the Pilot may act.
    private var usersTurn = false
    /// The user's turn has passed on to the lesson's next point step, whose target the Pilot is looking for.
    private var afterUsersTurn = false
    private var dropsConfirming = false
    private(set) var thinking = true

    /// Takeover ignores the user's input: see the type's doc.
    var teaching: Bool { usersTurn && inLesson }

    /// Takeover lets the user move the pointer, but a click, scroll or key pauses: see the type's doc.
    var pointerFree: Bool { afterUsersTurn && inLesson }

    /// A point or draw step under way that waits for the user, or is part of a plan that only points, draws and talks.
    private var inLesson: Bool {
        guard let step, step.kind == .point || step.kind == .draw else { return false }
        return step.doneWhen != nil || onlyPoints
    }

    /// Follows `event` and says whether it may reach the HUD.
    mutating func passes(_ event: PilotEvent) -> Bool {
        switch event {
        case .plan(let plan):
            onlyPoints = !plan.steps.isEmpty
                && plan.steps.allSatisfy { $0.kind == .point || $0.kind == .draw || $0.kind == .clearDrawings || $0.kind == .say }
        case .step(_, let next):
            step = next
            // A lesson's next point or draw step only looks for its target, so the user may move on from the step they
            // did; any other step acts.
            afterUsersTurn = usersTurn && (next.kind == .point || next.kind == .draw)
            usersTurn = false
        case .annotation, .drawing:
            usersTurn = true
            afterUsersTurn = false
        case .target, .confirm, .note:
            usersTurn = false
            afterUsersTurn = false
        case .venue(let next):
            venue = next
        case .state(.routing):
            // A new run: nothing is under way.
            step = nil
            onlyPoints = false
            usersTurn = false
            afterUsersTurn = false
        case .state(.idle), .state(.done), .state(.failed), .state(.stopped):
            // The run ended: back to foreground defaults.
            venue = .foreground
            step = nil
            onlyPoints = false
            usersTurn = false
            afterUsersTurn = false
        default:
            break
        }
        switch event {
        case .state(.paused):
            paused = true
            thinking = false
        case .state(.done), .state(.failed), .state(.stopped):
            paused = false
            thinking = false
        case .state(.confirming) where dropsConfirming:
            dropsConfirming = false
            return false
        case .state(.routing), .state(.planning):
            if !paused { thinking = true }
            return !paused
        case .state(.acting), .state(.waiting):
            return !paused
        default:
            break
        }
        return true
    }

    /// Superdive is about to act: from here on the pointer is its own.
    mutating func acts() {
        thinking = false
    }

    /// The user pressed Resume: the Pilot's states show again.
    mutating func resumed() {
        paused = false
        thinking = true
    }

    /// The session keeps the task paused without a `.state(.paused)` from the Pilot (it was paused already): the user
    /// took over again before Resume could go on, or left a review card shown again after Resume.
    mutating func hold() {
        paused = true
        thinking = false
    }

    /// The `.confirm` just seen was declined before it could be shown: its `.state(.confirming)` is held back too.
    mutating func dropReview() {
        dropsConfirming = true
    }

    mutating func reset() {
        self = TaskWatch()
    }
}
