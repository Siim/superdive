import Foundation
import Synchronization

/// One Brain turn as the Pilot reads it: a background consumer buffers the turn's steps as they stream in, so the
/// Pilot can act on step 1 while step 2 is still being written, show a review card as soon as a risky step is grounded,
/// and verify the trailer (`.end`) before firing while withdrawing the card if the turn amends, drops or fails that step.
///
/// Safety rules it enforces:
/// - Once the turn fails (the stream throws, ends without `.end`, or sends a step that doesn't validate), every read
///   returns `.failed`, even for steps that already arrived: unexecuted steps of a dead turn never run.
/// - Each step carries a monotonic `id`, and `.replace` / `.drop` record the replaced/dropped `id`, so `watchStep` and
///   `stepStatus` immediately detect if the step currently being reviewed or executed was amended or dropped.
/// - Anything after `.end` is ignored, so a turn that finished cleanly can't be killed afterwards.
/// - While not `live` (speculation) it emits nothing; once live it emits the plan so far each time a step arrives or
///   changes, and the turn's timing (`Timing.Kind.brain`) when its first step and its trailer arrive. The turn's reply
///   is never emitted on its own: the Pilot shows it with the outcome, once the steps verified.
/// - After `cancel()` it emits nothing and stops consuming the stream (which cancels the Brain's turn).
/// - The reader may give up on a turn that went quiet (`abandon`): it then fails like any other dead turn. A turn that
///   already ended cleanly can't be given up.
final class TurnFeed: Sendable {
    enum Item: Sendable, Equatable {
        case step(Step)
        case end(reply: String?, more: Bool)
        case failed(String)
    }

    /// Like `Item`, carrying each step's monotonic `id` so the Pilot can detect if the step at `index` is amended or
    /// dropped while it is grounded or reviewed.
    enum EntryItem: Sendable, Equatable {
        case step(Step, id: Int)
        case end(reply: String?, more: Bool)
        case failed(String)
    }

    /// Outcome of watching a streamed step `(index, id)` until the turn confirms, amends, drops or fails it.
    enum StepWatch: Sendable, Equatable {
        /// `.end` arrived and `(index, id)` is still intact.
        case confirmed
        /// The step at `index` was replaced by an amended step.
        case changed
        /// The step was dropped from the turn.
        case dropped
        /// The turn died (stream error, cut off without trailer, invalid step, stall, or cancelled).
        case failed(String)
    }

    private struct Entry: Sendable, Equatable {
        let id: Int
        var step: Step
    }

    private struct Trailer: Sendable {
        var reply: String?
        var more: Bool
    }

    private struct State: Sendable {
        var entries: [Entry] = []
        var nextStepID = 1
        var replacedIDs: Set<Int> = []
        var droppedIDs: Set<Int> = []
        var trailer: Trailer?
        var failure: String?
        var fatalFailure = false
        var live: Bool
        var cancelled = false
        /// When the turn last sent something (a step or its trailer), or started.
        var lastEvent = ContinuousClock.now
        /// When the turn started, and when its first step and its trailer arrived: the Brain's timing.
        let startedAt = ContinuousClock.now
        var firstStepAt: ContinuousClock.Instant?
        var endedAt: ContinuousClock.Instant?
        /// True when this turn ran on a carried warm session from a prior finished task.
        let carriedSession: Bool
        /// The turn has sent something.
        var heard = false
        /// Bumped on every change; a waiter only sleeps if nothing changed since it last looked.
        var version = 0
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var nextWaiter = 0

        var finished: Bool { trailer != nil || failure != nil || cancelled }

        var steps: [Step] { entries.map(\.step) }

        var planSoFar: Plan {
            Plan(reply: trailer?.reply.map(SensitiveDataScanner.redact(in:)),
                 steps: steps.map { step in
                     guard step.kind == .say, let text = step.text else { return step }
                     var safe = step
                     safe.text = SensitiveDataScanner.redact(in: text)
                     return safe
                 },
                 more: trailer?.more ?? false)
        }

        /// The turn's times so far, as a Brain decision.
        var timing: Timing {
            Timing(.brain, firstStep: firstStepAt.map { startedAt.duration(to: $0) },
                   turn: endedAt.map { startedAt.duration(to: $0) }, carriedSession: carriedSession)
        }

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
    /// The turn asked the Brain to think harder than its default ("think hard", a raised re-plan effort). Its silence
    /// before the first step may be thinking: a streamed turn can't say it is still thinking.
    let patient: Bool

    private init(live: Bool, maxSteps: Int, patient: Bool, carriedSession: Bool = false,
                 emit: @escaping @Sendable (PilotEvent) -> Void) {
        state = Mutex(State(live: live, carriedSession: carriedSession))
        self.maxSteps = maxSteps
        self.patient = patient
        self.emit = emit
    }

    /// Starts consuming `stream` in the background.
    static func streaming(_ stream: AsyncThrowingStream<PlanEvent, any Error>, live: Bool, maxSteps: Int,
                          patient: Bool = false, carriedSession: Bool = false,
                          emit: @escaping @Sendable (PilotEvent) -> Void) -> TurnFeed {
        let feed = TurnFeed(live: live, maxSteps: maxSteps, patient: patient, carriedSession: carriedSession, emit: emit)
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
        let feed = TurnFeed(live: true, maxSteps: .max, patient: false, emit: emit)
        feed.state.withLock { state in
            state.entries = plan.steps.map { step in
                defer { state.nextStepID += 1 }
                return Entry(id: state.nextStepID, step: step)
            }
            state.trailer = Trailer(reply: plan.reply, more: plan.more)
            emit(.plan(state.planSoFar))
        }
        return feed
    }

    // MARK: - Reading

    /// The item at `index`: the step, the trailer once every step was read, or the failure. Waits until known, or
    /// until `deadline` passes (nil).
    func item(at index: Int, until deadline: ContinuousClock.Instant? = nil) async throws -> Item? {
        try await read(until: deadline) { state in
            if index < state.entries.count, state.failure == nil, !state.cancelled {
                return .step(state.entries[index].step)
            }
            return Self.ending(of: state)
        }
    }

    /// Like `item(at:until:)`, returning the step together with its monotonic `id`.
    func entry(at index: Int, until deadline: ContinuousClock.Instant? = nil) async throws -> EntryItem? {
        try await read(until: deadline) { state in
            if index < state.entries.count, state.failure == nil, !state.cancelled {
                let entry = state.entries[index]
                return .step(entry.step, id: entry.id)
            }
            switch Self.ending(of: state) {
            case .end(let reply, let more): return .end(reply: reply, more: more)
            case .failed(let reason): return .failed(reason)
            case .step, nil: return nil
            }
        }
    }

    /// Returns the step at `index` if it has already arrived (and the turn hasn't failed or been cancelled), else nil.
    func peek(at index: Int) -> Step? {
        state.withLock { state in
            guard state.failure == nil, !state.cancelled, index < state.entries.count else { return nil }
            return state.entries[index].step
        }
    }

    /// How the turn ended: `.end` once its trailer arrived, or `.failed`. Waits until known, or until `deadline`
    /// passes (nil).
    func awaitEnd(until deadline: ContinuousClock.Instant? = nil) async throws -> Item? {
        try await read(until: deadline, Self.ending(of:))
    }

    /// Current status of step `(index, id)`, or nil while the turn is still streaming with that step intact.
    func stepStatus(at index: Int, id: Int) -> StepWatch? {
        state.withLock { Self.stepWatch(of: $0, index: index, id: id) }
    }

    /// Waits until step `(index, id)` is confirmed by `.end`, amended, dropped, or failed, or until `deadline` passes.
    func watchStep(at index: Int, id: Int, until deadline: ContinuousClock.Instant? = nil) async throws -> StepWatch? {
        try await read(until: deadline) { Self.stepWatch(of: $0, index: index, id: id) }
    }

    /// Why the turn died, or nil while it is alive or after it ended cleanly.
    var failure: String? { state.withLock { $0.failure } }

    /// Whether the turn died with a non-retryable Brain error (such as an invalid model, sign-out or usage limit).
    var isFatalFailure: Bool { state.withLock { $0.fatalFailure } }

    var hasEnded: Bool { state.withLock { $0.trailer != nil } }

    /// Snapshot of timing and counts for diagnostic logging.
    struct Stats: Sendable, Equatable {
        var firstStep: Duration?
        var turn: Duration?
        var elapsed: Duration
        var steps: Int
        var more: Bool
        var failed: Bool
        var cancelled: Bool
        var hasEnded: Bool
    }

    var stats: Stats {
        state.withLock { state in
            Stats(
                firstStep: state.firstStepAt.map { state.startedAt.duration(to: $0) },
                turn: state.endedAt.map { state.startedAt.duration(to: $0) },
                elapsed: state.startedAt.duration(to: .now),
                steps: state.steps.count,
                more: state.trailer?.more ?? false,
                failed: state.failure != nil,
                cancelled: state.cancelled,
                hasEnded: state.trailer != nil
            )
        }
    }

    /// Since when the turn has been silent: its last event (a step or its trailer), or its start. `thinking` while a
    /// `patient` turn hasn't sent anything yet, so its silence may be thinking.
    var silence: (since: ContinuousClock.Instant, thinking: Bool) {
        state.withLock { state in (state.lastEvent, patient && !state.heard) }
    }

    private static func ending(of state: State) -> Item? {
        if let failure = state.failure { return .failed(failure) }
        if state.cancelled { return .failed("The plan was cancelled.") }
        if let trailer = state.trailer { return .end(reply: trailer.reply, more: trailer.more) }
        return nil
    }

    private static func stepWatch(of state: State, index: Int, id: Int) -> StepWatch? {
        if let failure = state.failure { return .failed(failure) }
        if state.cancelled { return .failed("The plan was cancelled.") }
        if state.replacedIDs.contains(id) { return .changed }
        if state.droppedIDs.contains(id) { return .dropped }
        guard state.entries.indices.contains(index), state.entries[index].id == id else { return .dropped }
        if state.trailer != nil { return .confirmed }
        return nil
    }

    /// Waits until `look` finds an answer in the state, or until `deadline` passes (nil).
    private func read<Result>(until deadline: ContinuousClock.Instant?, _ look: (State) -> Result?) async throws -> Result? {
        while true {
            try Task.checkCancellation()
            let (found, version) = state.withLock { state in (look(state), state.version) }
            if let found { return found }
            if let deadline, deadline <= .now { return nil }
            await waitForChange(since: version, until: deadline)
        }
    }

    // MARK: - Control

    /// Speculation is adopted: from now on emit the plan as it grows, starting with what is buffered.
    func adopt() {
        state.withLock { state in
            guard !state.live, !state.cancelled else { return }
            state.live = true
            if !state.steps.isEmpty || state.trailer != nil { emit(.plan(state.planSoFar)) }
            if state.firstStepAt != nil || state.endedAt != nil { emit(.timing(state.timing)) }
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

    /// Stops reading the turn and waits for its stream consumer to exit, so the session's stream cancellation
    /// handler (which interrupts the in-flight Brain turn) has deterministically run before returning.
    func cancelAndWait() async {
        cancel()
        if let task = consumer.withLock({ $0 }) {
            await task.value
        }
    }

    /// The reader gives up on the turn: unless it already finished, it fails with `reason` and the stream is no longer
    /// read (which cancels the Brain's turn).
    func abandon(_ reason: String) {
        let (abandoned, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard !state.finished else { return (false, []) }
            state.failure = reason
            return (true, state.changed())
        }
        for waiter in waiters { waiter.resume() }
        if abandoned { consumer.withLock { $0?.cancel() } }
    }

    // MARK: - Consumer side

    /// Returns false when the consumer should stop reading.
    private func receive(_ event: PlanEvent) -> Bool {
        let (keepGoing, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard !state.finished else { return (false, []) }
            state.lastEvent = .now
            state.heard = true
            switch event {
            case .step(let step):
                guard state.entries.count < maxSteps else {
                    state.failure = "The plan had more than \(maxSteps) steps."
                    return (false, state.changed())
                }
                do {
                    let clean = try Self.validated(step)
                    state.entries.append(Entry(id: state.nextStepID, step: clean))
                    state.nextStepID += 1
                } catch {
                    state.failure = "The plan had a step that couldn't be used (\(error))."
                    return (false, state.changed())
                }
                let first = state.firstStepAt == nil
                if first { state.firstStepAt = .now }
                if state.live {
                    emit(.plan(state.planSoFar))
                    if first { emit(.timing(state.timing)) }
                }
                return (true, state.changed())
            case .replace(let index, let step):
                guard state.entries.indices.contains(index) else {
                    state.failure = "The plan tried to change a step that doesn't exist."
                    return (false, state.changed())
                }
                do {
                    let clean = try Self.validated(step)
                    state.replacedIDs.insert(state.entries[index].id)
                    state.entries[index] = Entry(id: state.nextStepID, step: clean)
                    state.nextStepID += 1
                } catch {
                    state.failure = "The plan had a step that couldn't be used (\(error))."
                    return (false, state.changed())
                }
                if state.live { emit(.plan(state.planSoFar)) }
                return (true, state.changed())
            case .drop(let index):
                guard state.entries.indices.contains(index) else {
                    state.failure = "The plan tried to drop a step that doesn't exist."
                    return (false, state.changed())
                }
                let dropped = state.entries.remove(at: index)
                state.droppedIDs.insert(dropped.id)
                if state.live { emit(.plan(state.planSoFar)) }
                return (true, state.changed())
            case .end(let reply, let more):
                let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
                state.trailer = Trailer(reply: trimmed?.isEmpty == false ? trimmed : nil, more: more)
                state.endedAt = .now
                if state.live {
                    emit(.plan(state.planSoFar))
                    emit(.timing(state.timing))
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
                let detail = (error as? SuperdiveError)?.description ?? "\(error)"
                state.failure = "The Brain stopped mid-plan (\(detail))."
                state.fatalFailure = (error as? SuperdiveError)?.isNonRetryableBrainError == true
            } else {
                state.failure = "The plan was cut off before it finished."
            }
            return state.changed()
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once the state changes after `version`, or at `deadline`. Whichever comes second is cancelled, so
    /// neither a waiter nor a sleep outlives the call.
    private func waitForChange(since version: Int, until deadline: ContinuousClock.Instant?) async {
        guard let deadline else { return await waitForChange(since: version) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.waitForChange(since: version) }
            group.addTask { try? await Task.sleep(until: deadline, clock: .continuous) }
            await group.next()
            group.cancelAll()
        }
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
