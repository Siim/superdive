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
        /// Pre-redacted text for `.say` steps when sensitive data was found, else `nil` (meaning `step` itself is safe).
        var redactedSayText: String?

        @inline(__always)
        var displayStep: Step {
            guard let redactedSayText else { return step }
            var safe = step
            safe.text = redactedSayText
            return safe
        }
    }

    /// Indexed step buffer with O(1) append, O(1) random access/replace, and O(1) front/back drop via a
    /// head-index cursor (compacting only when `head` exceeds threshold or the buffer empties).
    private struct StepBuffer: Sendable {
        private static let compactHeadThreshold = 16

        private var storage: [Entry] = []
        private var head = 0

        var count: Int { storage.count - head }
        var isEmpty: Bool { head == storage.count }

        @inline(__always)
        func contains(index: Int) -> Bool {
            index >= 0 && index < count
        }

        subscript(index: Int) -> Entry {
            get { storage[head + index] }
            set { storage[head + index] = newValue }
        }

        mutating func reserveCapacity(_ minimumCapacity: Int) {
            storage.reserveCapacity(minimumCapacity)
        }

        mutating func append(_ entry: Entry) {
            storage.append(entry)
        }

        mutating func remove(at index: Int) -> Entry {
            if index == 0 {
                let removed = storage[head]
                head += 1
                if head == storage.count {
                    storage.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= Self.compactHeadThreshold, head * 2 >= storage.count {
                    storage.removeFirst(head)
                    head = 0
                }
                return removed
            }
            if index == count - 1 {
                return storage.removeLast()
            }
            return storage.remove(at: head + index)
        }

        /// Single-pass projection into redacted display steps with exact pre-sized capacity.
        func makeDisplaySteps() -> [Step] {
            let total = count
            guard total > 0 else { return [] }
            var steps: [Step] = []
            steps.reserveCapacity(total)
            for i in head..<storage.count {
                steps.append(storage[i].displayStep)
            }
            return steps
        }
    }

    private struct Trailer: Sendable {
        var reply: String?
        var redactedReply: String?
        var more: Bool
    }

    private struct Waiter: Sendable {
        let id: Int
        let continuation: CheckedContinuation<Void, Never>
        var timer: Task<Void, Never>?
    }

    private enum WokenWaiters: Sendable {
        case none
        case one(Waiter)
        case many([Waiter])

        @inline(__always)
        func wakeAll() {
            switch self {
            case .none:
                break
            case .one(let waiter):
                waiter.timer?.cancel()
                waiter.continuation.resume()
            case .many(let waiters):
                for waiter in waiters {
                    waiter.timer?.cancel()
                    waiter.continuation.resume()
                }
            }
        }
    }

    private enum PreparedEvent {
        case step(Result<(clean: Step, redactedSayText: String?), any Error>)
        case replace(index: Int, Result<(clean: Step, redactedSayText: String?), any Error>)
        case drop(index: Int)
        case end(reply: String?, redactedReply: String?, more: Bool)
    }

    private struct State: Sendable {
        var entries = StepBuffer()
        /// Maintained incrementally only while `live == true` so speculative turns allocate nothing until adopted,
        /// and live `.plan` emissions share the array buffer via CoW with zero per-step `.map` or re-redaction.
        var displaySteps: [Step] = []
        var nextStepID = 1
        var replacedIDs: Set<Int> = []
        var droppedIDs: Set<Int> = []
        var trailer: Trailer?
        var failure: String?
        var fatalFailure = false
        var live: Bool
        var cancelled = false
        var consumer: Task<Void, Never>?
        /// When the turn last sent something (a step or its trailer), or started.
        var lastEvent: ContinuousClock.Instant
        /// When the turn started, and when its first step and its trailer arrived: the Brain's timing.
        let startedAt: ContinuousClock.Instant
        var firstStepAt: ContinuousClock.Instant?
        var endedAt: ContinuousClock.Instant?
        /// True when this turn ran on a carried warm session from a prior finished task.
        let carriedSession: Bool
        /// The turn has sent something.
        var heard = false
        /// Bumped on every change; a waiter only sleeps if nothing changed since it last looked.
        var version = 0
        /// Inline single-waiter fast path (0 or 1 concurrent reader = zero heap allocations); overflow spills to `extraWaiters`.
        var primaryWaiter: Waiter?
        var extraWaiters: [Waiter] = []

        init(live: Bool, carriedSession: Bool) {
            let now = ContinuousClock.now
            self.live = live
            self.carriedSession = carriedSession
            self.startedAt = now
            self.lastEvent = now
        }

        var finished: Bool { trailer != nil || failure != nil || cancelled }

        var planSoFar: Plan {
            Plan(reply: trailer?.redactedReply, steps: displaySteps, more: trailer?.more ?? false)
        }

        /// The turn's times so far, as a Brain decision.
        var timing: Timing {
            Timing(.brain, firstStep: firstStepAt.map { startedAt.duration(to: $0) },
                   turn: endedAt.map { startedAt.duration(to: $0) }, carriedSession: carriedSession)
        }

        mutating func addWaiter(_ waiter: Waiter) {
            if primaryWaiter == nil {
                primaryWaiter = waiter
            } else {
                extraWaiters.append(waiter)
            }
        }

        mutating func attachTimer(_ timer: Task<Void, Never>, toWaiterID id: Int) -> Bool {
            if primaryWaiter?.id == id {
                primaryWaiter?.timer = timer
                return true
            }
            if !extraWaiters.isEmpty, let index = extraWaiters.firstIndex(where: { $0.id == id }) {
                extraWaiters[index].timer = timer
                return true
            }
            return false
        }

        mutating func removeWaiter(id: Int) -> Waiter? {
            if let primary = primaryWaiter, primary.id == id {
                primaryWaiter = extraWaiters.isEmpty ? nil : extraWaiters.removeLast()
                return primary
            }
            if !extraWaiters.isEmpty, let index = extraWaiters.firstIndex(where: { $0.id == id }) {
                let last = extraWaiters.count - 1
                if index != last {
                    extraWaiters.swapAt(index, last)
                }
                return extraWaiters.removeLast()
            }
            return nil
        }

        /// Marks a change and hands back the waiters to wake (outside the lock).
        mutating func changed() -> WokenWaiters {
            version += 1
            guard let primary = primaryWaiter else { return .none }
            primaryWaiter = nil
            if extraWaiters.isEmpty {
                return .one(primary)
            }
            var pending: [Waiter] = []
            pending.reserveCapacity(extraWaiters.count + 1)
            pending.append(primary)
            pending.append(contentsOf: extraWaiters)
            extraWaiters.removeAll(keepingCapacity: true)
            return .many(pending)
        }
    }

    private let state: Mutex<State>
    private let nextWaiterID = Atomic<Int>(0)
    private let emit: @Sendable (PilotEvent) -> Void
    private let maxSteps: Int
    /// The turn asked the Brain to think harder than its default ("think hard", a raised re-plan effort). Its silence
    /// before the first step may be thinking: a streamed turn can't say it is still thinking.
    let patient: Bool

    private init(initialState: State, maxSteps: Int, patient: Bool,
                 emit: @escaping @Sendable (PilotEvent) -> Void) {
        state = Mutex(initialState)
        self.maxSteps = maxSteps
        self.patient = patient
        self.emit = emit
    }

    /// Starts consuming `stream` in the background.
    static func streaming(_ stream: AsyncThrowingStream<PlanEvent, any Error>, live: Bool, maxSteps: Int,
                          patient: Bool = false, carriedSession: Bool = false,
                          emit: @escaping @Sendable (PilotEvent) -> Void) -> TurnFeed {
        let feed = TurnFeed(initialState: State(live: live, carriedSession: carriedSession),
                            maxSteps: maxSteps, patient: patient, emit: emit)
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
        feed.state.withLock { $0.consumer = task }
        return feed
    }

    /// A plan that is already complete (the Grammar or Router fast path).
    static func finished(_ plan: Plan, emit: @escaping @Sendable (PilotEvent) -> Void) -> TurnFeed {
        var entries = StepBuffer()
        entries.reserveCapacity(plan.steps.count)
        var displaySteps = plan.steps
        var nextID = 1
        for index in plan.steps.indices {
            let step = plan.steps[index]
            let redacted = Self.redactedSayText(for: step)
            entries.append(Entry(id: nextID, step: step, redactedSayText: redacted))
            if let redacted {
                displaySteps[index].text = redacted
            }
            nextID += 1
        }
        let redactedReply = plan.reply.map(SensitiveDataScanner.redact(in:))
        var initial = State(live: true, carriedSession: false)
        initial.entries = entries
        initial.displaySteps = displaySteps
        initial.nextStepID = nextID
        initial.trailer = Trailer(reply: plan.reply, redactedReply: redactedReply, more: plan.more)
        let initialPlan = initial.planSoFar
        let feed = TurnFeed(initialState: initial, maxSteps: .max, patient: false, emit: emit)
        emit(.plan(initialPlan))
        return feed
    }

    // MARK: - Reading

    /// The item at `index`: the step, the trailer once every step was read, or the failure. Waits until known, or
    /// until `deadline` passes (nil).
    func item(at index: Int, until deadline: ContinuousClock.Instant? = nil) async throws -> Item? {
        try await read(until: deadline) { state in
            if state.entries.contains(index: index), state.failure == nil, !state.cancelled {
                return .step(state.entries[index].step)
            }
            return Self.ending(of: state)
        }
    }

    /// Like `item(at:until:)`, returning the step together with its monotonic `id`.
    func entry(at index: Int, until deadline: ContinuousClock.Instant? = nil) async throws -> EntryItem? {
        try await read(until: deadline) { state in
            if state.entries.contains(index: index), state.failure == nil, !state.cancelled {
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
            guard state.failure == nil, !state.cancelled, state.entries.contains(index: index) else { return nil }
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

    /// True once the Brain stream closed cleanly with `.end(..., more: false)` and no failure or cancellation.
    var endedWithNoMore: Bool {
        state.withLock { state in
            guard state.failure == nil, !state.cancelled, let trailer = state.trailer else { return false }
            return !trailer.more
        }
    }

    /// Number of valid steps currently buffered in this turn (0 if failed or cancelled).
    var bufferedStepCount: Int {
        state.withLock { state in
            guard state.failure == nil, !state.cancelled else { return 0 }
            return state.entries.count
        }
    }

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
                steps: state.entries.count,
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
        if !state.replacedIDs.isEmpty, state.replacedIDs.contains(id) { return .changed }
        if !state.droppedIDs.isEmpty, state.droppedIDs.contains(id) { return .dropped }
        guard state.entries.contains(index: index), state.entries[index].id == id else { return .dropped }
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
            if !state.entries.isEmpty {
                state.displaySteps = state.entries.makeDisplaySteps()
            }
            if !state.entries.isEmpty || state.trailer != nil {
                emit(.plan(state.planSoFar))
            }
            if state.firstStepAt != nil || state.endedAt != nil {
                emit(.timing(state.timing))
            }
        }
    }

    /// Stops reading the turn: no more events, no more steps. Cancelling the consumer cancels the Brain's turn.
    func cancel() {
        let (waiters, task) = state.withLock { state -> (WokenWaiters, Task<Void, Never>?) in
            state.cancelled = true
            state.displaySteps.removeAll(keepingCapacity: false)
            return (state.changed(), state.consumer)
        }
        waiters.wakeAll()
        task?.cancel()
    }

    /// Stops reading the turn and waits for its stream consumer to exit, so the session's stream cancellation
    /// handler (which interrupts the in-flight Brain turn) has deterministically run before returning.
    func cancelAndWait() async {
        let (waiters, task) = state.withLock { state -> (WokenWaiters, Task<Void, Never>?) in
            state.cancelled = true
            state.displaySteps.removeAll(keepingCapacity: false)
            return (state.changed(), state.consumer)
        }
        waiters.wakeAll()
        if let task {
            task.cancel()
            await task.value
        }
    }

    /// The reader gives up on the turn: unless it already finished, it fails with `reason` and the stream is no longer
    /// read (which cancels the Brain's turn).
    func abandon(_ reason: String) {
        let (task, waiters) = state.withLock { state -> (Task<Void, Never>?, WokenWaiters) in
            guard !state.finished else { return (nil, .none) }
            state.failure = reason
            state.displaySteps.removeAll(keepingCapacity: false)
            return (state.consumer, state.changed())
        }
        waiters.wakeAll()
        task?.cancel()
    }

    // MARK: - Consumer side

    /// Returns false when the consumer should stop reading.
    private func receive(_ event: PlanEvent) -> Bool {
        // Validate and redact off-lock so readers never contend with step validation or sensitive-data scanning.
        let prepared: PreparedEvent
        switch event {
        case .step(let step):
            do {
                let clean = try Self.validated(step)
                prepared = .step(.success((clean, Self.redactedSayText(for: clean))))
            } catch {
                prepared = .step(.failure(error))
            }
        case .replace(let index, let step):
            do {
                let clean = try Self.validated(step)
                prepared = .replace(index: index, .success((clean, Self.redactedSayText(for: clean))))
            } catch {
                prepared = .replace(index: index, .failure(error))
            }
        case .drop(let index):
            prepared = .drop(index: index)
        case .end(let reply, let more):
            let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanReply: String? = (trimmed?.isEmpty == false) ? trimmed : nil
            prepared = .end(reply: cleanReply, redactedReply: cleanReply.map(SensitiveDataScanner.redact(in:)), more: more)
        }

        let (keepGoing, waiters) = state.withLock { state -> (Bool, WokenWaiters) in
            guard !state.finished else { return (false, .none) }
            let now = ContinuousClock.now
            state.lastEvent = now
            state.heard = true
            switch prepared {
            case .step(let result):
                guard state.entries.count < maxSteps else {
                    state.failure = "The plan had more than \(maxSteps) steps."
                    state.displaySteps.removeAll(keepingCapacity: false)
                    return (false, state.changed())
                }
                switch result {
                case .success(let step):
                    let entry = Entry(id: state.nextStepID, step: step.clean, redactedSayText: step.redactedSayText)
                    state.entries.append(entry)
                    state.nextStepID += 1
                    if state.live {
                        state.displaySteps.append(entry.displayStep)
                    }
                case .failure(let error):
                    state.failure = "The plan had a step that couldn't be used (\(error))."
                    state.displaySteps.removeAll(keepingCapacity: false)
                    return (false, state.changed())
                }
                let first = state.firstStepAt == nil
                if first { state.firstStepAt = now }
                if state.live {
                    emit(.plan(state.planSoFar))
                    if first { emit(.timing(state.timing)) }
                }
                return (true, state.changed())
            case .replace(let index, let result):
                guard state.entries.contains(index: index) else {
                    state.failure = "The plan tried to change a step that doesn't exist."
                    state.displaySteps.removeAll(keepingCapacity: false)
                    return (false, state.changed())
                }
                switch result {
                case .success(let step):
                    state.replacedIDs.insert(state.entries[index].id)
                    let entry = Entry(id: state.nextStepID, step: step.clean, redactedSayText: step.redactedSayText)
                    state.entries[index] = entry
                    state.nextStepID += 1
                    if state.live {
                        state.displaySteps[index] = entry.displayStep
                    }
                case .failure(let error):
                    state.failure = "The plan had a step that couldn't be used (\(error))."
                    state.displaySteps.removeAll(keepingCapacity: false)
                    return (false, state.changed())
                }
                if state.live { emit(.plan(state.planSoFar)) }
                return (true, state.changed())
            case .drop(let index):
                guard state.entries.contains(index: index) else {
                    state.failure = "The plan tried to drop a step that doesn't exist."
                    state.displaySteps.removeAll(keepingCapacity: false)
                    return (false, state.changed())
                }
                let dropped = state.entries.remove(at: index)
                state.droppedIDs.insert(dropped.id)
                if state.live {
                    state.displaySteps.remove(at: index)
                    emit(.plan(state.planSoFar))
                }
                return (true, state.changed())
            case .end(let reply, let redactedReply, let more):
                state.trailer = Trailer(reply: reply, redactedReply: redactedReply, more: more)
                state.endedAt = now
                if state.live {
                    emit(.plan(state.planSoFar))
                    emit(.timing(state.timing))
                }
                return (false, state.changed())
            }
        }
        waiters.wakeAll()
        return keepGoing
    }

    private func streamEnded(error: (any Error)?) {
        let waiters = state.withLock { state -> WokenWaiters in
            guard !state.finished else { return .none }
            if let error {
                let detail = (error as? SuperdiveError)?.description ?? "\(error)"
                state.failure = "The Brain stopped mid-plan (\(detail))."
                state.fatalFailure = (error as? SuperdiveError)?.isNonRetryableBrainError == true
            } else {
                state.failure = "The plan was cut off before it finished."
            }
            state.displaySteps.removeAll(keepingCapacity: false)
            return state.changed()
        }
        waiters.wakeAll()
    }

    private func wakeWaiter(id: Int) {
        if let waiter = state.withLock({ $0.removeWaiter(id: id) }) {
            waiter.timer?.cancel()
            waiter.continuation.resume()
        }
    }

    /// Returns once the state changes after `version`, or at `deadline`. Whichever comes second is cancelled, so
    /// neither a waiter nor a sleep outlives the call.
    private func waitForChange(since version: Int, until deadline: ContinuousClock.Instant?) async {
        let id = nextWaiterID.wrappingAdd(1, ordering: .relaxed).newValue
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let registered = state.withLock { state -> Bool in
                    if state.version != version || Task.isCancelled { return false }
                    if let deadline, deadline <= .now { return false }
                    state.addWaiter(Waiter(id: id, continuation: continuation, timer: nil))
                    return true
                }
                if !registered {
                    continuation.resume()
                    return
                }
                if let deadline {
                    let timer = Task { [weak self] in
                        do {
                            try await Task.sleep(until: deadline, clock: .continuous)
                        } catch {
                            return
                        }
                        self?.wakeWaiter(id: id)
                    }
                    let attached = state.withLock { $0.attachTimer(timer, toWaiterID: id) }
                    if !attached {
                        timer.cancel()
                    }
                }
            }
        } onCancel: {
            self.wakeWaiter(id: id)
        }
    }

    // MARK: - Validation

    @inline(__always)
    private static func redactedSayText(for step: Step) -> String? {
        guard step.kind == .say, let text = step.text else { return nil }
        let redacted = SensitiveDataScanner.redact(in: text)
        return redacted == text ? nil : redacted
    }

    /// Trims and checks one streamed step the same way whole plans are validated. Contingencies that don't validate
    /// are dropped (at most 2, each with 1–3 steps); they never nest.
    static func validated(_ step: Step) throws -> Step {
        var clean = try Plan(steps: [step]).validated(maxSteps: 1).steps[0]
        guard !step.unless.isEmpty else {
            clean.unless = []
            return clean
        }
        var cleanedUnless: [Contingency] = []
        let limit = min(step.unless.count, 2)
        cleanedUnless.reserveCapacity(limit)
        for index in 0..<limit {
            let contingency = step.unless[index]
            let when = contingency.when.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !when.isEmpty, (1...3).contains(contingency.steps.count),
                  var steps = try? Plan(steps: contingency.steps).validated(maxSteps: 3).steps else { continue }
            for stepIndex in steps.indices where !steps[stepIndex].unless.isEmpty {
                steps[stepIndex].unless = []
            }
            cleanedUnless.append(Contingency(when: when, steps: steps))
        }
        clean.unless = cleanedUnless
        return clean
    }
}
