import struct SuperdiveCore.BrainUsage
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.Timing
import struct SuperdiveCore.Usage

/// Where the task's time went and what it cost, folded from Pilot events as they arrive. The debug strip shows it;
/// the answer card shows the usage.
///
/// The Pilot reports every decision as it makes it (`.timing`): each Jev verdict and what came of it (observe, reflex,
/// ground and act times), each action, the Router and each Brain turn (to its first step and to its end), with the run's
/// Jev usage so far. The wait the user sees for the Brain is measured here: from a turn's `.planning` to the first plan
/// it sends. Each step's time is measured from its start to its check passing.
struct TaskStats: Equatable {
    /// The last decision's times.
    private(set) var decision: Timing?
    /// Decisions so far in this task, so the strip visibly moves even when two take the same time.
    private(set) var decisions = 0
    /// How long the last Brain turn kept the user waiting for its first step.
    private(set) var brain: Duration?
    /// Total time the Brain spent across completed turns in this task (and its corrections).
    private(set) var brainTime: Duration?
    /// Total Brain tokens reported by the harness across turns in this task (and its corrections).
    private(set) var brainUsage: BrainUsage?
    /// Whether the last Brain turn ran on a carried warm session (`true`) or a fresh cold session (`false`).
    private(set) var brainCarriedSession: Bool?
    /// The last Brain turn's time to first step as reported by the turn itself.
    private(set) var brainFirstStep: Duration?
    /// How long the last finished step took, from starting it to its check passing.
    private(set) var step: Duration?
    /// The Jev tokens of the task's runs that ended: the Pilot reports each run's total as it ends, and a corrected
    /// task's runs add up.
    private var settled: Usage?
    /// The running run's tokens so far, as its decisions report them.
    private var running: Usage?
    private var planningSince: ContinuousClock.Instant?
    private var stepSince: ContinuousClock.Instant?

    /// The task's Jev tokens so far. Nil until a decision or a run's end reports any.
    var usage: Usage? {
        guard settled != nil || running != nil else { return nil }
        return Self.sum(settled, running)
    }

    /// Spelled out: the selective import doesn't bring `Usage`'s `+`.
    private static func sum(_ a: Usage?, _ b: Usage?) -> Usage {
        let a = a ?? Usage(), b = b ?? Usage()
        return Usage(input: a.input + b.input, output: a.output + b.output)
    }

    /// Spelled out: the selective import doesn't bring `BrainUsage`'s `+`.
    private static func sumBrain(_ a: BrainUsage?, _ b: BrainUsage) -> BrainUsage {
        let a = a ?? BrainUsage()
        return BrainUsage(inputTokens: a.inputTokens + b.inputTokens,
                          outputTokens: a.outputTokens + b.outputTokens,
                          cachedInputTokens: a.cachedInputTokens + b.cachedInputTokens)
    }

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
            if timing.kind == .brain {
                if let carried = timing.carriedSession { brainCarriedSession = carried }
                if let first = timing.firstStep { brainFirstStep = first }
            }
            if let spent = timing.usage { running = spent }
            if timing.kind == .brain, let turn = timing.turn {
                brainTime = (brainTime ?? .zero) + turn
            }
        case .usage(let spent):
            // The run's total, which its decisions' running count was part of.
            settled = Self.sum(settled, spent)
            running = nil
        case .brainUsage(let spent):
            brainUsage = Self.sumBrain(brainUsage, spent)
        default:
            break
        }
    }
}
