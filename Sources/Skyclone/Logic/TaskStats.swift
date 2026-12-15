import enum SkycloneCore.PilotEvent
import struct SkycloneCore.Timing
import struct SkycloneCore.Usage

/// Where the task's time went and what it cost, folded from Pilot events as they arrive. The debug strip shows it;
/// the answer card shows the usage.
///
/// The Pilot reports observe, reflex and act times with each click it decides (`.timing`). The Brain's time isn't in
/// an event, so it is measured here: from a turn's `.planning` to the first plan it sends, which is the wait the user
/// sees. Steps without a decision (typing, keys, opening an app) still show how long they took.
struct TaskStats: Equatable {
    /// The last decision's times.
    private(set) var decision: Timing?
    /// Decisions so far in this task, so the strip visibly moves even when two take the same time.
    private(set) var decisions = 0
    /// How long the last Brain turn took to send its first step.
    private(set) var brain: Duration?
    /// How long the last finished step took, from starting it to its check passing.
    private(set) var step: Duration?
    /// The task's Jev tokens. The Pilot reports them when a run ends; a corrected task's runs add up. Nil until then.
    private(set) var usage: Usage?
    private var planningSince: ContinuousClock.Instant?
    private var stepSince: ContinuousClock.Instant?

    mutating func receive(_ event: PilotEvent, at now: ContinuousClock.Instant) {
        switch event {
        case .state(.planning):
            // Each Brain turn starts with one `.planning`.
            planningSince = now
        case .plan:
            // The plan is sent again as each step streams in: only the first one ends the wait.
            if let since = planningSince { brain = now - since }
            planningSince = nil
        case .step:
            stepSince = now
        case .stepFinished:
            if let since = stepSince { step = now - since }
            stepSince = nil
        case .timing(let timing):
            decision = timing
            decisions += 1
        case .usage(let spent):
            let before = usage ?? Usage()
            usage = Usage(input: before.input + spent.input, output: before.output + spent.output)
        default:
            break
        }
    }
}
