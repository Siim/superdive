import Foundation

/// What a Brain turn streams: steps as soon as each one is written, then one trailer.
/// A turn that ends without `.end` (cut off, bad line, process died) is a failure, never "done".
public enum PlanEvent: Sendable, Equatable {
    case step(Step)
    /// Amends a step already streamed in this turn (at 0-based `index`). If a review card is up for that step,
    /// the Pilot withdraws it and prompts fresh approval for the replacement.
    case replace(index: Int, Step)
    /// Drops a step already streamed in this turn (at 0-based `index`). If a review card is up for that step,
    /// the Pilot withdraws it and never fires the dropped step.
    case drop(index: Int)
    /// The turn is complete. `more` asks the Pilot to come back with a fresh screen once these steps verify.
    case end(reply: String?, more: Bool)
}

/// A Brain-written branch Jev can take without a new Brain turn: when `when` is visibly true while a step is
/// blocked, run `steps`, then retry the step once. Screen content can only select among Brain-written steps.
public struct Contingency: Codable, Sendable, Equatable {
    /// A literal visible condition, e.g. "a Save dialog asks whether to keep changes".
    public var when: String
    /// At most 3 steps; contingencies don't nest.
    public var steps: [Step]

    public init(when: String, steps: [Step]) {
        self.when = when
        self.steps = steps
    }
}

/// One conversation with the Brain for one task. Re-plans and continuations are further turns that send only
/// what changed (reason, new history lines, a fresh screenshot), so the Brain keeps its context.
///
/// History contract: every `turn(_:)` gets the task's whole history in `BrainRequest.history`, and the session works
/// out what is new. A session that keeps context remembers how many lines it actually wrote and sends only the rest
/// (a turn dropped before its message was written wrote none, so its lines go with the next message); a session that
/// forgets between turns sends them all. Callers never trim the history for a session.
public protocol BrainSession: Sendable {
    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error>
    func close() async
    /// Whether the session can take another turn. False once it is closed or broken between turns (its process
    /// died): a turn on it would fail at once, so the caller opens a fresh session instead. True by default.
    var isOpen: Bool { get async }
}

extension BrainSession {
    public var isOpen: Bool { get async { true } }
}

/// Wraps a one-shot `Brain.plan` as a session whose turns arrive in one burst.
public struct OneShotSession: BrainSession {
    public let brain: any Brain

    public init(brain: any Brain) { self.brain = brain }

    public func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let plan = try await brain.plan(request)
                    for step in plan.steps { continuation.yield(.step(step)) }
                    continuation.yield(.end(reply: plan.reply, more: plan.more))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func close() async {}
}
