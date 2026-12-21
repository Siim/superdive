import Foundation
import Synchronization

/// One ephemeral Codex thread for one task, on the shared `codex app-server` (`CodexBrain.open()`).
///
/// The thread carries the Brain's streaming system prompt as its base instructions. Every turn is a `turn/start` on
/// the same thread, so Codex keeps the earlier turns and the prompt cache stays warm. The first turn carries the whole
/// request; later ones only what changed: the re-plan reason (or "Continue"), the new screen, the history lines added
/// since (`BrainRequest.history` is the full history every turn), and the heard transcript when it changed. The
/// screenshot goes inline as a `data:` URL, a JPEG at most 768 px on its long side: nothing touches disk. Text deltas
/// are assembled into lines, and each step is validated and yielded as soon as its line is complete. The end line
/// yields `.end`; `turn/completed` without it, a bad line, a failed turn or a timeout fails the turn with a
/// `SuperdiveError`. A turn's stream keeps the session alive until it finishes, and turns start in the order
/// `turn(_:)` was called.
///
/// Stopping a turn early keeps the session open. When a turn's consumer drops its stream before the end line, the
/// turn is interrupted (`turn/interrupt`) and its remaining notifications are absorbed until its `turn/completed`.
/// A `turn/start` while the thread still runs a turn would steer that turn instead of starting a new one (observed
/// on 0.164.0: the response carries the running turn's id), so a newer turn first waits for the older one's
/// `turn/completed`: an older turn that didn't answer is interrupted, and one that answered gets `settleTimeout` to
/// finish on its own before it is interrupted too. Each turn gets at most one interrupt, always before the next
/// `turn/start`. An interrupted turn must complete within `interruptTimeout`, or the session closes and the server,
/// which is stuck, is let go. A dropped turn that wasn't started yet is never started. `close()` interrupts a running
/// turn and unsubscribes from the thread without waiting on the server's pipe; Codex then unloads the thread once it is
/// idle (it can't archive or delete an ephemeral thread). A session released without `close()` does the same.
///
/// Effort is fixed for the session. A turn that asks for more is noted in `ignoredEffort` and still runs at the
/// starting effort: raised effort forces long thinking on re-plans.
public actor CodexSession: BrainSession {
    public nonisolated let model: String
    public nonisolated let effort: String
    public nonisolated let speedTier: BrainSpeedTier
    public nonisolated let threadID: String
    /// The instruction files Codex loaded into the thread besides its base instructions, as `thread/start` reported
    /// them: the user's global `AGENTS.md` when they have one. No override keeps it out; the base instructions tell the
    /// model to ignore it (`CodexProtocol.baseInstructions`). For diagnostics.
    public nonisolated let instructionSources: [String]
    /// `turn/start` requests sent so far.
    public private(set) var turnsSent = 0
    /// Interrupts sent so far: turns dropped, superseded or closed before their `turn/completed`.
    public private(set) var interruptsSent = 0
    /// The highest effort a turn asked for above `effort`, which this session did not apply.
    public private(set) var ignoredEffort: String?
    /// Token usage of the latest model request on this thread. An interrupted turn's report is skipped: Codex sends one
    /// with the previous request's numbers when a turn is interrupted.
    public private(set) var lastUsage: CodexUsage?
    /// Most recent sanitized rate-limit status received while this session was active.
    public private(set) var lastRateLimit: RateLimitStatus?
    /// Asynchronous usage and rate-limit updates reported by Codex. Finishes on `close()` or server end.
    public nonisolated let telemetry: AsyncStream<BrainTelemetry>
    /// The final status of each interrupted turn, oldest first: "interrupted", or "completed" when the interrupt came
    /// too late. For diagnostics and tests.
    private(set) var interruptedStatuses: [String] = []
    /// The turn of each usage report, oldest first, interrupted turns' skipped. Codex reports once per model request,
    /// so a turn listed twice made a second request (it called a tool). For diagnostics and tests.
    private(set) var usageReports: [String] = []
    /// Whether this session was handed out from `CodexBrain`'s warm spare thread.
    public private(set) var usedWarmSpare = false
    /// Maps Codex turn ids to 1-based turn numbers in this session.
    private var turnIDToNumber: [String: Int] = [:]
    /// Token usage recorded per 1-based turn number.
    private var recordedTurnUsages: [Int: BrainUsage] = [:]

    private let server: CodexAppServer
    private let events: AsyncStream<CodexEvent>
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private let timeout: Duration
    /// How long an interrupted turn may take to complete before the server counts as stuck.
    nonisolated let interruptTimeout: Duration
    private let settleTimeout: Duration
    private let maxSteps: Int
    private let imageMaxSide: Int
    private let decoder = JSONDecoder()
    /// Default effort for turns on this session; initialized from `effort` and updatable before Turn 1 when a warm spare
    /// is adopted for a different effort.
    private var defaultEffort: String
    private var reader: Task<Void, Never>?
    /// The turn the thread runs: `turn/start` sent and `turn/completed` not seen. It stays here after it ended for
    /// its consumer (end line, failure, superseded, dropped) to absorb the rest of its notifications.
    private var current: Turn?
    /// Notifications that came before the current turn's `turn/start` answer said its id.
    private var early: [CodexEvent] = []
    private var closed = false
    /// Set when the server process ended under the session, or an interrupted turn never completed.
    private var failure: SuperdiveError?
    /// The server process ended, and the thread with it.
    private var serverGone = false
    private var sentTask: String?
    private var sentHistoryCount = 0
    private var sentHeard: String?
    private var sentRouteContext: RouteContext?
    private var sentInstalledApps: [String] = []
    private var turnNumbers = 0
    /// Codex's ids of the turns that were sent an interrupt.
    private var interruptedTurns: Set<String> = []
    /// `begin` and `drainTelemetry` waiting for the current turn to complete.
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var waiterTokens = 0
    /// New turns and dropped streams in the order they happened, handled one at a time.
    private nonisolated let commands: AsyncStream<Command>
    private nonisolated let commandSink: AsyncStream<Command>.Continuation
    private nonisolated let pumpStarted = Mutex(false)

    static let label = HarnessKind.codex.label
    static let missingEndLine = SuperdiveError.invalidOutput("Codex's answer ended without its end line.")
    static let effortLevels = BrainEffort.allCases.map(\.rawValue)
    private static let effortRanks: [String: Int] = Dictionary(
        uniqueKeysWithValues: effortLevels.enumerated().map { ($0.element, $0.offset) }
    )

    enum Command: Sendable {
        case begin(PendingTurn)
        case abandon(TurnHandle)
    }

    struct PendingTurn: Sendable {
        let request: BrainRequest
        let continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation
        let handle: TurnHandle
    }

    /// Identifies one `turn(_:)` call to its stream's termination handler.
    final class TurnHandle: Sendable {
        private let flag = Atomic(false)

        var dropped: Bool { flag.load(ordering: .acquiring) }
        func drop() { flag.store(true, ordering: .releasing) }
    }

    final class Turn {
        let number: Int
        let handle: TurnHandle
        /// Codex's turn id, once `turn/start` answered.
        var id: String?
        var continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation?
        var assembler = StreamingLineBuffer()
        var item: String?
        var steps = 0
        var sawText = false
        /// The pixel size of the screenshot it attached, nil when none: `at` and `path` are in its pixels.
        let imageSize: CGSize?
        /// Whether the end line was read.
        var ended = false
        var completed = false
        /// Whether its interrupt was sent. One per turn.
        var interrupted = false
        /// The last error Codex retried after, which explains a turn that then times out.
        var retryError: CodexTurnError?
        /// The turn's deadline while its consumer reads it.
        var timer: Task<Void, Never>?
        /// Once interrupted, the deadline for its `turn/completed`.
        var interruptTimer: Task<Void, Never>?

        init(number: Int, handle: TurnHandle, continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation,
             imageSize: CGSize?) {
            self.number = number
            self.handle = handle
            self.continuation = continuation
            self.imageSize = imageSize
        }

        func stopTimers() {
            timer?.cancel()
            timer = nil
            interruptTimer?.cancel()
            interruptTimer = nil
        }
    }

    /// What a turn counts as sent once Codex accepted it.
    struct Outgoing {
        let effort: String
        let task: String
        let historyCount: Int
        let heard: String?
        let routeContext: RouteContext?
        let installedApps: [String]?
        /// The pixel size of the screenshot it attaches, nil when none: `at` and `path` are in its pixels.
        let imageSize: CGSize?
    }

    init(server: CodexAppServer, threadID: String, events: AsyncStream<CodexEvent>, instructionSources: [String],
         model: String, effort: String, speedTier: BrainSpeedTier = .standard, timeout: Duration,
         interruptTimeout: Duration, settleTimeout: Duration, maxSteps: Int, imageMaxSide: Int) {
        self.server = server
        self.threadID = threadID
        self.events = events
        self.instructionSources = instructionSources
        self.model = model
        self.effort = effort
        self.defaultEffort = effort
        self.speedTier = speedTier
        self.timeout = timeout
        self.interruptTimeout = interruptTimeout
        self.settleTimeout = settleTimeout
        self.maxSteps = maxSteps
        self.imageMaxSide = imageMaxSide
        (commands, commandSink) = AsyncStream.makeStream(of: Command.self)
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    /// Starts the server if needed and a thread on it. `interruptTimeout` defaults to the smaller of `timeout` and 15 s:
    /// Codex completes an interrupted turn within milliseconds.
    static func open(on server: CodexAppServer, model: String, effort: String, speedTier: BrainSpeedTier = .standard,
                     timeout: Duration, interruptTimeout: Duration? = nil, settleTimeout: Duration = .seconds(2),
                     maxSteps: Int, imageMaxSide: Int = BrainImage.replanMaxSide) async throws -> CodexSession {
        let (thread, events, sources) = try await server.startThread(model: model,
                                                                     serviceTier: speedTier.codexServiceTier)
        let session = CodexSession(server: server, threadID: thread, events: events, instructionSources: sources,
                                   model: model, effort: effort, speedTier: speedTier, timeout: timeout,
                                   interruptTimeout: interruptTimeout ?? min(timeout, .seconds(15)),
                                   settleTimeout: settleTimeout, maxSteps: maxSteps, imageMaxSide: imageMaxSide)
        await session.startReading()
        return session
    }

    /// Lets the thread go when the session is released without `close()`: nothing that absorbs a turn holds it.
    isolated deinit {
        commandSink.finish()
        telemetrySink.finish()
        for waiter in waiters.values { waiter.resume() }
        waiters.removeAll(keepingCapacity: false)
        early.removeAll(keepingCapacity: false)
        reader?.cancel()
        let turn = current
        if let turn {
            turn.stopTimers()
            turn.assembler.reset()
            turn.continuation?.finish(throwing: CancellationError())
        }
        guard !closed, !serverGone else { return }
        let server = server, thread = threadID
        let interrupting = turn.flatMap { $0.completed || $0.interrupted ? nil : $0.id }
        Task { await server.release(thread: thread, interrupting: interrupting) }
    }

    /// Whether the session can take another turn.
    public var isOpen: Bool {
        get async {
            guard !closed && failure == nil && !serverGone else { return false }
            return await server.isRunning
        }
    }

    public nonisolated var diagnosticSessionKind: DiagnosticBrainSessionKind { .codexAppServer }
    public nonisolated var supportsPerTurnEffort: Bool { true }
    public var turnsSentCount: Int { turnsSent }
    public var diagnosticWarmSpare: Bool? { usedWarmSpare }
    public var turnUsages: [Int: BrainUsage] { recordedTurnUsages }
    var currentDefaultEffort: String { defaultEffort }

    func markUsedWarmSpare() { usedWarmSpare = true }

    /// Updates the session's default effort while no turn has been sent yet (used when adopting a warm spare).
    func setDefaultEffort(_ value: String) {
        guard turnsSent == 0 else { return }
        defaultEffort = value
    }

    /// Whether the thread is running a turn, including a dropped one being absorbed.
    var isTurnRunning: Bool { current != nil }

    /// Whether a new turn waits for the previous one's `turn/completed`.
    var isWaitingForCompletion: Bool { !waiters.isEmpty }

    /// Waits briefly after a completed turn for trailing `thread/tokenUsage/updated` / `account/rateLimits/updated`
    /// notifications before closing.
    public func drainTelemetry(within timeout: Duration) async {
        guard !closed, failure == nil, timeout > .zero, let turn = current, !turn.completed else { return }
        _ = await completion(of: turn, within: timeout)
    }

    /// Starts a turn. Turns are meant to run one after another; a turn started while another is still streaming
    /// supersedes it (the older stream ends with `CancellationError` and the older turn is interrupted). Dropping
    /// the stream before its end interrupts the turn and leaves the session open for the next one.
    public nonisolated func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: PlanEvent.self, throwing: (any Error).self)
        let handle = TurnHandle()
        // Holds the session strongly until the turn finishes, which releases this handler.
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            handle.drop()
            self.commandSink.yield(.abandon(handle))
        }
        startPump()
        commandSink.yield(.begin(PendingTurn(request: request, continuation: continuation, handle: handle)))
        return stream
    }

    private nonisolated func startPump() {
        guard pumpStarted.withLock({ started in
            defer { started = true }
            return !started
        }) else { return }
        let commands = commands
        Task { [weak self] in
            for await command in commands {
                guard let self else {
                    if case .begin(let pending) = command { pending.continuation.finish(throwing: CancellationError()) }
                    continue
                }
                switch command {
                case .begin(let pending): await self.begin(pending)
                case .abandon(let handle): await self.abandon(handle)
                }
            }
        }
    }

    /// Interrupts the running turn, unsubscribes from the thread and ends the session. Open turns end with
    /// `CancellationError`.
    public func close() async {
        guard !closed else { return }
        closed = true
        let turn = current
        current = nil
        early.removeAll(keepingCapacity: false)
        var interrupting: String?
        if let turn {
            turn.stopTimers()
            finish(turn, throwing: failure ?? CancellationError())
            if let id = turn.id, !turn.completed, !turn.interrupted {
                noteInterrupt(turn, id: id)
                interrupting = id
            }
        }
        turnIDToNumber.removeAll(keepingCapacity: false)
        interruptedTurns.removeAll(keepingCapacity: false)
        sentTask = nil
        sentHeard = nil
        sentRouteContext = nil
        sentInstalledApps.removeAll(keepingCapacity: false)
        wake()
        telemetrySink.finish()
        reader?.cancel()
        guard !serverGone else { return }
        await server.release(thread: threadID, interrupting: interrupting)
    }

    // MARK: Starting turns

    private func begin(_ pending: PendingTurn) async {
        // Dropped before it started: nothing to send, and its `.abandon` finds nothing to interrupt.
        if pending.handle.dropped { return }
        let continuation = pending.continuation
        if let refusal = refusal() { return continuation.finish(throwing: refusal) }
        var turnParams: Data?
        let outgoing: Outgoing
        if let older = current {
            finish(older, throwing: CancellationError())
            if !older.ended { await interrupt(older) }
            if let refusal = refusal() { return continuation.finish(throwing: refusal) }
            if pending.handle.dropped { return }
            // Fit the screenshot and build the turn payload while waiting for the older turn's completion.
            let built = self.outgoing(for: pending.request)
            turnParams = built.params
            outgoing = built.meta
            await settle(older)
            if let refusal = refusal() { return continuation.finish(throwing: refusal) }
            if pending.handle.dropped { return }
        } else {
            let built = self.outgoing(for: pending.request)
            turnParams = built.params
            outgoing = built.meta
        }
        noteEffort(pending.request.effort, applied: outgoing.effort)
        turnNumbers += 1
        let turn = Turn(number: turnNumbers, handle: pending.handle, continuation: continuation,
                        imageSize: outgoing.imageSize)
        current = turn
        early.removeAll(keepingCapacity: false)
        let number = turn.number, timeout = timeout
        turn.timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.timedOut(number)
        }
        turnsSent += 1
        let paramsToSend = turnParams ?? Data()
        turnParams = nil
        do {
            let result = try await server.call("turn/start", params: paramsToSend, timeout: timeout)
            guard current === turn else {
                // Closed or timed out while Codex started it: stop it rather than let it run to its end.
                if closed, !serverGone, !turn.interrupted,
                   let id = CodexProtocol.turnID(inTurnStart: result, using: decoder) {
                    noteInterrupt(turn, id: id)
                    await server.send("turn/interrupt", params: CodexProtocol.interrupt(thread: threadID, turn: id))
                }
                return
            }
            guard let id = CodexProtocol.turnID(inTurnStart: result, using: decoder) else {
                throw SuperdiveError.invalidOutput("Codex started a turn without an id.")
            }
            turn.id = id
            turnIDToNumber[id] = turn.number
            commit(outgoing)
            if !early.isEmpty {
                let held = early
                early.removeAll(keepingCapacity: false)
                for event in held { receive(event) }
            }
        } catch {
            guard current === turn else { return }
            current = nil
            early.removeAll(keepingCapacity: false)
            finish(turn, throwing: Self.map(error, model: model))
        }
    }

    /// Waits until Codex finished `older`: a `turn/start` before that would steer it. A turn that didn't answer is
    /// interrupted now; one that answered gets `settleTimeout` to complete on its own. The interrupt's deadline ends
    /// the wait when it never completes.
    private func settle(_ older: Turn) async {
        if !older.ended {
            await interrupt(older)
        } else if !(await completion(of: older, within: settleTimeout)) {
            await interrupt(older)
        }
        while !older.completed, refusal() == nil { await completion(of: older, within: nil) }
    }

    /// Waits for `turn/completed` of `turn`, up to `limit`. Also returns when the session closes or fails.
    @discardableResult
    private func completion(of turn: Turn, within limit: Duration?) async -> Bool {
        guard !turn.completed, refusal() == nil else { return turn.completed }
        waiterTokens += 1
        let token = waiterTokens
        var timer: Task<Void, Never>?
        if let limit {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: limit) } catch { return }
                await self?.wake(token)
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if turn.completed || refusal() != nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[token] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.wake(token) }
        }
        timer?.cancel()
        return turn.completed
    }

    private func wake(_ token: Int? = nil) {
        if let token {
            waiters.removeValue(forKey: token)?.resume()
            return
        }
        guard !waiters.isEmpty else { return }
        let pending = Array(waiters.values)
        waiters.removeAll(keepingCapacity: false)
        for continuation in pending { continuation.resume() }
    }

    /// A turn's consumer dropped its stream before the end. A turn that isn't current either never started (`begin`
    /// skipped it) or already completed: nothing to do. The current one stops streaming and, unless it answered, is
    /// interrupted; it stays current to absorb the rest of its notifications.
    private func abandon(_ handle: TurnHandle) async {
        guard let turn = current, turn.handle === handle else { return }
        finish(turn, throwing: CancellationError())
        guard !turn.ended else { return }
        await interrupt(turn)
    }

    /// Sends the turn's one interrupt and starts the deadline for its `turn/completed`.
    private func interrupt(_ turn: Turn) async {
        guard !turn.interrupted, !turn.completed, let id = turn.id else { return }
        noteInterrupt(turn, id: id)
        let number = turn.number, deadline = interruptTimeout
        turn.interruptTimer = Task { [weak self] in
            do { try await Task.sleep(for: deadline) } catch { return }
            await self?.interruptTimedOut(number)
        }
        await server.send("turn/interrupt", params: CodexProtocol.interrupt(thread: threadID, turn: id))
    }

    private func noteInterrupt(_ turn: Turn, id: String) {
        turn.interrupted = true
        interruptsSent += 1
        interruptedTurns.insert(id)
    }

    /// The first turn carries the whole request; later ones only what changed since the last turn Codex accepted.
    private func outgoing(for request: BrainRequest) -> (params: Data, meta: Outgoing) {
        let first = sentTask == nil
        let history = request.history
        let newHistory = (request.isFollowUpTask || history.count < sentHistoryCount)
            ? history : Array(history.dropFirst(sentHistoryCount))
        let heard = request.heard?.trimmingCharacters(in: .whitespacesAndNewlines)
        let heardChanged = heard?.isEmpty == false && heard != sentHeard
        let routeChanged = request.routeContext != nil && request.routeContext != sentRouteContext
        let taskChanged = request.isFollowUpTask || (sentTask != nil && sentTask != request.task)
        let includeInstalledApps = request.isFollowUpTask
            && !request.installedApps.isEmpty
            && request.installedApps != sentInstalledApps
        let image = request.observation.map { BrainImage.fitted($0.frame, maxSide: imageMaxSide) }
        let prompt = first
            ? BrainPrompt.user(for: request, screenshotAttached: image != nil, format: .lines, imageSize: image?.size)
            : BrainPrompt.followUp(for: request, newHistory: newHistory, heard: heardChanged ? heard : nil,
                                   taskChanged: taskChanged, screenshotAttached: image != nil, imageSize: image?.size,
                                   routeContext: routeChanged ? request.routeContext : nil,
                                   includeInstalledApps: includeInstalledApps)
        let turnEffort: String
        if first || turnsSent == 0 || request.isFollowUpTask {
            turnEffort = request.effort.flatMap(BrainEffort.init(rawValue:))?.rawValue ?? defaultEffort
        } else {
            turnEffort = defaultEffort
        }
        let params = CodexProtocol.turnStart(thread: threadID, text: prompt,
                                             image: image.map { ($0.data, $0.format) },
                                             effort: turnEffort, serviceTier: speedTier.codexServiceTier)
        let meta = Outgoing(effort: turnEffort, task: request.task, historyCount: history.count,
                            heard: heardChanged ? heard : nil,
                            routeContext: (first || routeChanged) ? request.routeContext : nil,
                            installedApps: (first || includeInstalledApps) ? request.installedApps : nil,
                            imageSize: image?.size)
        return (params, meta)
    }

    private func commit(_ outgoing: Outgoing) {
        sentTask = outgoing.task
        sentHistoryCount = outgoing.historyCount
        if let heard = outgoing.heard { sentHeard = heard }
        if let routeContext = outgoing.routeContext { sentRouteContext = routeContext }
        if let installedApps = outgoing.installedApps { sentInstalledApps = installedApps }
    }

    private func noteEffort(_ requested: String?, applied: String) {
        let ranks = Self.effortRanks
        guard let requested, let asked = ranks[requested], let current = ranks[applied],
              asked > current else { return }
        if let noted = ignoredEffort.flatMap({ ranks[$0] }), noted >= asked { return }
        ignoredEffort = requested
    }

    private func refusal() -> (any Error)? {
        if let failure { return failure }
        return closed ? CancellationError() : nil
    }

    // MARK: Reading

    func startReading() {
        guard reader == nil else { return }
        let events = events
        reader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.receive(event)
            }
        }
    }

    private func receive(_ event: CodexEvent) {
        if closed {
            if case .serverEnded = event { serverGone = true }
            return
        }
        switch event {
        case .delta(let id, let item, let text):
            guard let turn = route(event, turn: id) else { return }
            delta(text, item: item, in: turn)
        case .error(let id, let error, let willRetry):
            guard let turn = route(event, turn: id) else { return }
            if willRetry { turn.retryError = error } else { finish(turn, throwing: Self.classify(error, model: model)) }
        case .completed(let id, let status, let error, let text):
            guard let turn = route(event, turn: id) else { return }
            complete(turn, status: status, error: error, text: text)
        case .usage(let id, let usage):
            guard !interruptedTurns.contains(id) else { return }
            lastUsage = usage
            usageReports.append(id)
            let brainUsage = BrainUsage(inputTokens: usage.inputTokens,
                                        outputTokens: usage.outputTokens,
                                        cachedInputTokens: usage.cachedInputTokens)
            telemetrySink.yield(.usage(brainUsage, duration: nil))
            if let number = turnIDToNumber[id] ?? current?.number {
                recordedTurnUsages[number] = brainUsage
            }
        case .rateLimit(let status):
            // Ignore server-wide rate-limit broadcasts while sitting idle as a warm spare.
            guard turnsSent > 0 else { return }
            lastRateLimit = status
            telemetrySink.yield(.rateLimit(status))
        case .serverEnded(let end):
            serverEnded(end)
        }
    }

    /// The current turn when the event is its, else nil. Events for a turn whose id isn't known yet are held.
    private func route(_ event: CodexEvent, turn id: String) -> Turn? {
        guard let turn = current else { return nil }
        guard let known = turn.id else {
            early.append(event)
            return nil
        }
        return known == id ? turn : nil
    }

    private func delta(_ text: String, item: String, in turn: Turn) {
        guard turn.continuation != nil else { return }
        // A new agent message starts a new line.
        if let previous = turn.item, previous != item {
            flushAssembler(of: turn)
            guard turn.continuation != nil else { return }
        }
        turn.item = item
        turn.sawText = true
        appendText(text, to: turn)
    }

    private func appendText(_ text: String, to turn: Turn) {
        var assembler = turn.assembler
        turn.assembler = StreamingLineBuffer()
        assembler.append(text) { slice in
            self.handle(slice, in: turn)
            return turn.continuation != nil
        }
        if turn.continuation != nil {
            turn.assembler = assembler
        }
    }

    private func flushAssembler(of turn: Turn) {
        var assembler = turn.assembler
        turn.assembler = StreamingLineBuffer()
        assembler.flush { slice in
            self.handle(slice, in: turn)
        }
    }

    private func handle(_ utf8Line: UnsafeBufferPointer<UInt8>, in turn: Turn) {
        guard let continuation = turn.continuation else { return }
        do {
            switch try StreamedPlanLine.parse(utf8Bytes: utf8Line, index: turn.steps, maxSteps: maxSteps,
                                              kind: .codex, imageSize: turn.imageSize, decoder: decoder) {
            case .skip: break
            case .step(let step):
                turn.steps += 1
                continuation.yield(.step(step))
            case .end(let reply, let more):
                end(turn, reply: reply, more: more)
            case .plan(let plan):
                guard turn.steps == 0 else {
                    return finish(turn, throwing: SuperdiveError.invalidOutput("Codex mixed two plan formats."))
                }
                for step in plan.steps { continuation.yield(.step(step)) }
                end(turn, reply: plan.reply, more: plan.more)
            }
        } catch {
            finish(turn, throwing: error)
        }
    }

    /// Detaches the turn before yielding `.end`, so a consumer that stops right at `.end` doesn't interrupt a turn
    /// that already answered.
    private func end(_ turn: Turn, reply: String?, more: Bool) {
        turn.ended = true
        turn.timer?.cancel()
        turn.timer = nil
        turn.assembler.reset()
        turn.item = nil
        turn.retryError = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        continuation.onTermination = nil
        continuation.yield(.end(reply: reply, more: more))
        continuation.finish()
    }

    private func complete(_ turn: Turn, status: String, error: CodexTurnError?, text: String?) {
        turn.completed = true
        turn.interruptTimer?.cancel()
        turn.interruptTimer = nil
        if current === turn { current = nil }
        if turn.interrupted { interruptedStatuses.append(status) }
        wake()
        guard turn.continuation != nil else {
            turn.assembler.reset()
            turn.item = nil
            turn.retryError = nil
            return // already ended, failed, superseded or dropped
        }
        if status == "failed" {
            return finish(turn, throwing: Self.classify(error ?? CodexTurnError(message: ""), model: model))
        }
        flushAssembler(of: turn)
        if turn.continuation != nil, !turn.sawText, let text {
            // No deltas arrived: read the final answer instead.
            var fallback = StreamingLineBuffer()
            fallback.append(text) { slice in
                self.handle(slice, in: turn)
                return turn.continuation != nil
            }
            if turn.continuation != nil {
                fallback.flush { slice in self.handle(slice, in: turn) }
            }
        }
        guard turn.continuation != nil else { return }
        finish(turn, throwing: Self.missingEndLine)
    }

    private func serverEnded(_ end: CodexAppServer.End) {
        serverGone = true
        switch end {
        case .shutdown: closed = true
        case .died(let stderr):
            failure = failure ?? HarnessErrors.classify(stderr, kind: .codex, model: model, markers: .codex)
        case .unresponsive: failure = failure ?? .timeout(Self.label)
        }
        if let turn = current {
            turn.stopTimers()
            finish(turn, throwing: refusal() ?? CancellationError())
        }
        current = nil
        early.removeAll(keepingCapacity: false)
        turnIDToNumber.removeAll(keepingCapacity: false)
        interruptedTurns.removeAll(keepingCapacity: false)
        sentTask = nil
        sentHeard = nil
        sentRouteContext = nil
        sentInstalledApps.removeAll(keepingCapacity: false)
        wake()
        telemetrySink.finish()
    }

    private func timedOut(_ number: Int) async {
        guard let turn = current, turn.number == number, turn.continuation != nil else { return }
        finish(turn, throwing: Self.timeoutError(turn.retryError, model: model))
        await close()
    }

    /// An interrupted turn never completed: the thread may still be running it, and a `turn/start` would steer it.
    /// Codex completes an interrupted turn within milliseconds, so the server is stuck: it goes too.
    private func interruptTimedOut(_ number: Int) async {
        guard let turn = current, turn.number == number, !turn.completed else { return }
        failure = failure ?? .timeout(Self.label)
        await server.unresponsive(thread: threadID)
        await close()
    }

    private func finish(_ turn: Turn, throwing error: (any Error)?) {
        turn.timer?.cancel()
        turn.timer = nil
        turn.assembler.reset()
        turn.item = nil
        turn.retryError = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    // MARK: Errors

    /// A failed turn's error: `codexErrorInfo` gives the status when it has one, and the message (which often embeds
    /// the API error as JSON), `codexErrorInfo` name, and details give the rest.
    static func classify(_ error: CodexTurnError, model: String) -> SuperdiveError {
        var status = error.httpStatus
        switch error.info {
        case "usageLimitExceeded", "rateLimitExceeded": status = 429
        case "unauthorized": status = 401
        case "serverOverloaded": status = 529
        default: break
        }
        let extra = [error.details, error.info].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        return CodexBrain.classify(error.message, details: extra.isEmpty ? nil : extra, status: status, model: model)
    }

    /// A timeout still reports the cause when Codex was retrying because it is signed out, offline, out of quota, or
    /// rejected the model.
    static func timeoutError(_ retry: CodexTurnError?, model: String) -> SuperdiveError {
        guard let retry else { return .timeout(label) }
        let error = classify(retry, model: model)
        if case .harnessSignedOut = error { return error }
        if case .brain(let message) = error,
           message.contains("network") || message.contains("usage limit") || message.contains("can't use the model") {
            return error
        }
        return .timeout(label)
    }

    /// Server and transport failures as user-facing errors.
    static func map(_ error: any Error, model: String) -> any Error {
        switch error {
        case CodexRPCError.ended(let stderr): HarnessErrors.classify(stderr, kind: .codex, model: model, markers: .codex)
        case CodexRPCError.response(_, let message): CodexBrain.classify(message, model: model)
        case CodexRPCError.timedOut: SuperdiveError.timeout(label)
        case CodexRPCError.unavailable: SuperdiveError.brain("Codex isn't running.")
        default: HarnessErrors.map(error, kind: .codex)
        }
    }
}
