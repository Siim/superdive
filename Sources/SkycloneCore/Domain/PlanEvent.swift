import Foundation

/// What a Brain turn streams: steps as soon as each one is written, then one trailer.
/// A turn that ends without `.end` (cut off, bad line, process died) is a failure, never "done".
public enum PlanEvent: Sendable, Equatable {
    case step(Step)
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
public protocol BrainSession: Sendable {
    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error>
    func close() async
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
