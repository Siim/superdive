import Foundation
import Synchronization

/// One Brain turn as the Pilot reads it: a background consumer buffers the turn's steps as they stream in, so the
/// Pilot can act on step 1 while step 2 is still being written, and can wait for the trailer (`.end`) before a risky
/// step without losing the steps behind it.
///
/// Safety rules it enforces:
/// - Once the turn fails (the stream throws, ends without `.end`, or sends a step that doesn't validate), every read
///   returns `.failed`, even for steps that already arrived: unexecuted steps of a dead turn never run.
/// - Anything after `.end` is ignored, so a turn that finished cleanly can't be killed afterwards.
/// - While not `live` (speculation) it emits nothing; once live it emits the plan so far each time a step arrives.
/// - After `cancel()` it emits nothing and stops consuming the stream (which cancels the Brain's turn).
final class TurnFeed: Sendable {
    enum Item: Sendable, Equatable {
        case step(Step)
        case end(reply: String?, more: Bool)
        case failed(String)
    }

    private struct Trailer: Sendable {
        var reply: String?
        var more: Bool
    }

    private struct State: Sendable {
        var steps: [Step] = []
        var trailer: Trailer?
        var failure: String?
        var live: Bool
        var cancelled = false
        /// Bumped on every change; a waiter only sleeps if nothing changed since it last looked.
        var version = 0
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var nextWaiter = 0

        var finished: Bool { trailer != nil || failure != nil || cancelled }

        var planSoFar: Plan { Plan(reply: trailer?.reply, steps: steps, more: trailer?.more ?? false) }

        /// Marks a change and hands back the waiters to wake (outside the lock).
        mutating func changed() -> [CheckedContinuation<Void, Never>] {
            version += 1
            let pending = Array(waiters.values)
            waiters.removeAll()
            return pending
        }
    }

    private let state: Mutex<State>
    private let consumer = Mutex<Task<Void, Never>?>(nil)
    private let emit: @Sendable (PilotEvent) -> Void
    private let maxSteps: Int

    private init(live: Bool, maxSteps: Int, emit: @escaping @Sendable (PilotEvent) -> Void) {
        state = Mutex(State(live: live))
        self.maxSteps = maxSteps
        self.emit = emit
    }

    /// Starts consuming `stream` in the background.
    static func streaming(_ stream: AsyncThrowingStream<PlanEvent, any Error>, live: Bool, maxSteps: Int,
                          emit: @escaping @Sendable (PilotEvent) -> Void) -> TurnFeed {
        let feed = TurnFeed(live: live, maxSteps: maxSteps, emit: emit)
        let task = Task { [feed] in
            do {
                for try await event in stream {
                    if Task.isCancelled { break }
                    guard feed.receive(event) else { break }
                }
                feed.streamEnded(error: nil)
            } catch {
                feed.streamEnded(error: error)
            }
        }
        feed.consumer.withLock { $0 = task }
        return feed
    }

    /// A plan that is already complete (the Grammar or Router fast path).
    static func finished(_ plan: Plan, emit: @escaping @Sendable (PilotEvent) -> Void) -> TurnFeed {
        let feed = TurnFeed(live: true, maxSteps: .max, emit: emit)
        feed.state.withLock { state in
            state.steps = plan.steps
            state.trailer = Trailer(reply: plan.reply, more: plan.more)
            emit(.plan(state.planSoFar))
            if let reply = plan.reply { emit(.reply(reply)) }
        }
        return feed
    }

    // MARK: - Reading

    /// The item at `index`: the step, the trailer once every step was read, or the failure. Waits until known.
    func item(at index: Int) async throws -> Item {
        while true {
            try Task.checkCancellation()
            let (found, version) = state.withLock { state -> (Item?, Int) in
                if let failure = state.failure { return (.failed(failure), state.version) }
                if state.cancelled { return (.failed("The plan was cancelled."), state.version) }
                if index < state.steps.count { return (.step(state.steps[index]), state.version) }
                if let trailer = state.trailer { return (.end(reply: trailer.reply, more: trailer.more), state.version) }
                return (nil, state.version)
            }
            if let found { return found }
            await waitForChange(since: version)
        }
    }

    /// Waits for the trailer. Returns nil once the turn ended cleanly, or why it didn't.
    func awaitEnd() async throws -> String? {
        while true {
            try Task.checkCancellation()
            let (result, version) = state.withLock { state -> (String??, Int) in
                if let failure = state.failure { return (.some(failure), state.version) }
                if state.cancelled { return (.some("The plan was cancelled."), state.version) }
                if state.trailer != nil { return (.some(nil), state.version) }
                return (nil, state.version)
            }
            if let result { return result }
            await waitForChange(since: version)
        }
    }

    /// Why the turn died, or nil while it is alive or after it ended cleanly.
    var failure: String? { state.withLock { $0.failure } }

    var hasEnded: Bool { state.withLock { $0.trailer != nil } }

    // MARK: - Control

    /// Speculation is adopted: from now on emit the plan as it grows, starting with what is buffered.
    func adopt() {
        state.withLock { state in
            guard !state.live, !state.cancelled else { return }
            state.live = true
            if !state.steps.isEmpty || state.trailer != nil { emit(.plan(state.planSoFar)) }
            if let reply = state.trailer?.reply { emit(.reply(reply)) }
        }
    }

    /// Stops reading the turn: no more events, no more steps. Cancelling the consumer cancels the Brain's turn.
    func cancel() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.cancelled = true
            return state.changed()
        }
        for waiter in waiters { waiter.resume() }
        consumer.withLock { $0?.cancel() }
    }

    // MARK: - Consumer side

    /// Returns false when the consumer should stop reading.
    private func receive(_ event: PlanEvent) -> Bool {
        let (keepGoing, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard !state.finished else { return (false, []) }
            switch event {
            case .step(let step):
                guard state.steps.count < maxSteps else {
                    state.failure = "The plan had more than \(maxSteps) steps."
                    return (false, state.changed())
                }
                do {
                    state.steps.append(try Self.validated(step))
                } catch {
                    state.failure = "The plan had a step that couldn't be used (\(error))."
                    return (false, state.changed())
                }
                if state.live { emit(.plan(state.planSoFar)) }
                return (true, state.changed())
            case .end(let reply, let more):
                let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
                state.trailer = Trailer(reply: trimmed?.isEmpty == false ? trimmed : nil, more: more)
                if state.live {
                    emit(.plan(state.planSoFar))
                    if let reply = state.trailer?.reply { emit(.reply(reply)) }
                }
                return (false, state.changed())
            }
        }
        for waiter in waiters { waiter.resume() }
        return keepGoing
    }

    private func streamEnded(error: (any Error)?) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.finished else { return [] }
            if let error {
                let detail = (error as? SkycloneError)?.description ?? "\(error)"
                state.failure = "The Brain stopped mid-plan (\(detail))."
            } else {
                state.failure = "The plan was cut off before it finished."
            }
            return state.changed()
        }
        for waiter in waiters { waiter.resume() }
    }

    private func waitForChange(since version: Int) async {
        let id = state.withLock { state -> Int in
            state.nextWaiter += 1
            return state.nextWaiter
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state -> Bool in
                    if state.version != version || Task.isCancelled { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    // MARK: - Validation

    /// Trims and checks one streamed step the same way whole plans are validated. Contingencies that don't validate
    /// are dropped (at most 2, each with 1–3 steps); they never nest.
    static func validated(_ step: Step) throws -> Step {
        var clean = try Plan(steps: [step]).validated(maxSteps: 1).steps[0]
        clean.unless = step.unless.prefix(2).compactMap { contingency in
            let when = contingency.when.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !when.isEmpty, (1...3).contains(contingency.steps.count),
                  let steps = try? Plan(steps: contingency.steps).validated(maxSteps: 3).steps else { return nil }
            return Contingency(when: when, steps: steps.map { branch in
                var flat = branch
                flat.unless = []
                return flat
            })
        }
        return clean
    }
}
