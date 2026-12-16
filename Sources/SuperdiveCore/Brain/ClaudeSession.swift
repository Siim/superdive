import Foundation
import Synchronization

/// One Claude Code process for one task (`ClaudeCodeBrain.open()`).
///
/// Every turn is a new stream-json user message on the same stdin, so the process keeps the system prompt and the
/// earlier turns (and the prompt cache stays warm). The first message carries the full request; later ones carry
/// only what changed: the re-plan reason (or "Continue"), the new screen, the history lines added since, and the
/// heard transcript when it changed. Text deltas (`--include-partial-messages`) are assembled into lines, and each
/// step is validated and yielded as soon as its line is complete. The end line yields `.end` and finishes the turn.
///
/// A bad line, an error result, a result without the end line, a timeout or a dead process fails the turn with a
/// `SuperdiveError`. After a bad line or a missing end line the process is still usable for the next turn; a
/// timeout closes the session. A turn's stream keeps the session alive until it finishes, and turns are written in
/// the order `turn(_:)` was called.
///
/// Stopping a turn early keeps the session open. When a turn's consumer drops its stream before the end line, or a
/// newer turn starts while it still streams, the turn is interrupted with one stream-json `interrupt` control
/// request, always written before any later turn's message: Claude Code acts on a control request as soon as it
/// reads it while messages queue, so an interrupt written after the next message could stop that one instead.
/// Claude Code stops generating and still ends the turn with one `result` (an interrupted one, or the full answer
/// when the interrupt came too late or was refused). The turn keeps its place in the queue to absorb the rest of its
/// output and that result, so each result still answers the oldest unanswered message and the next turn reads only
/// its own output. That result is due within the turn timeout of the interrupt: if it doesn't come, every later turn
/// would read the wrong output, so the turn being read fails with a timeout and the session closes. A dropped turn
/// whose message wasn't written yet is never written. `close()` ends the process whatever is still being absorbed,
/// and a session released without `close()` ends it too.
///
/// Effort is fixed when the process starts. A turn that asks for more is noted in `ignoredEffort` and still runs on
/// this process at the starting effort: restarting would drop the context and the warm cache, and raised effort
/// forces long thinking on re-plans.
public actor ClaudeSession: BrainSession {
    public nonisolated let model: String
    public nonisolated let effort: String
    /// Whether the process was the Brain's warm spare.
    public nonisolated let usedWarmSpare: Bool
    /// Messages written so far.
    public private(set) var turnsSent = 0
    /// Interrupts written so far: turns dropped or superseded before their result arrived.
    public private(set) var interruptsSent = 0
    /// The highest effort a turn asked for above `effort`, which this session did not apply.
    public private(set) var ignoredEffort: String?
    /// The `subtype` of each result an interrupted turn absorbed, oldest first: `error_during_execution` when the
    /// interrupt stopped it mid-answer, `success` when it came too late. For diagnostics and tests.
    private(set) var interruptedResults: [String] = []
    /// Token usage of the latest turn whose `result` event reported it.
    public private(set) var lastUsage: BrainUsage?
    /// Asynchronous usage updates reported by Claude Code (`result` events). Finishes on `close()` or process end.
    public nonisolated let telemetry: AsyncStream<BrainTelemetry>
    /// Token usage per 1-based turn index, merged from stream events and finalized from `result`.
    private var recordedTurnUsages: [Int: BrainUsage] = [:]

    private let process: any RunningProcess
    private let workspace: HarnessWorkspace
    private let timeout: Duration
    /// How long an interrupted turn's result may take, from its interrupt.
    private let interruptTimeout: Duration
    private let maxSteps: Int
    private let replanImageMaxSide: Int
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private var telemetryWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextTelemetryWaiter = 0
    private var reader: Task<Void, Never>?
    /// Turns whose message was written and whose result hasn't arrived, oldest first. Stream events belong to the
    /// head. A turn that already ended (end line, failure, superseded, dropped) stays queued to absorb the rest of
    /// its output and its result.
    private var queue: [Turn] = []
    private var closed = false
    /// Set once stdout ends: why the process is gone.
    private var failure: SuperdiveError?
    private var sentTask: String?
    private var sentHistoryCount = 0
    private var sentHeard: String?
    private var sentRouteContext: RouteContext?
    /// `stderrCount` after the most recent successful turn, so earlier warnings never misclassify a later error or exit.
    private var stderrMark = 0
    /// New turns and dropped streams in the order they happened, handled one at a time (each command's writes
    /// finish before the next command starts), so stdin gets messages and interrupts in that order.
    private nonisolated let commands: AsyncStream<Command>
    private nonisolated let commandSink: AsyncStream<Command>.Continuation
    private nonisolated let pumpStarted = Mutex(false)

    enum Command: Sendable {
        /// A `turn(_:)` call: write its message.
        case begin(PendingTurn)
        /// A turn's consumer dropped its stream before the end.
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

        /// Set by the termination handler on whatever thread dropped the stream, so a turn still waiting to be
        /// written is skipped even when its `.abandon` command comes after its `.begin`.
        var dropped: Bool { flag.load(ordering: .acquiring) }
        func drop() { flag.store(true, ordering: .releasing) }
    }

    static let effortLevels = BrainEffort.allCases.map(\.rawValue)
    static let missingEndLine = SuperdiveError.invalidOutput("Claude Code's answer ended without its end line.")

    final class Turn {
        let id: Int
        let handle: TurnHandle
        var continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation?
        var assembler = PlanLineAssembler()
        var steps = 0
        var sawText = false
        /// The pixel size of the screenshot its message attached, nil when none: `at` and `path` are in its pixels.
        let imageSize: CGSize?
        /// The turn's deadline while its consumer reads it.
        var timer: Task<Void, Never>?
        /// Whether its interrupt was written. One per turn, whether it was dropped, superseded or both.
        var interrupted = false
        /// Once interrupted, the deadline for its result.
        var interruptTimer: Task<Void, Never>?

        init(id: Int, handle: TurnHandle, continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation,
             imageSize: CGSize?) {
            self.id = id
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

    /// `interruptTimeout` defaults to `timeout`: an interrupt that came too late to stop anything still leaves a
    /// whole answer to wait for.
    init(process: any RunningProcess, workspace: HarnessWorkspace, model: String, effort: String, usedWarmSpare: Bool,
         timeout: Duration, interruptTimeout: Duration? = nil, maxSteps: Int,
         replanImageMaxSide: Int = BrainImage.replanMaxSide) {
        self.process = process
        self.workspace = workspace
        self.model = model
        self.effort = effort
        self.usedWarmSpare = usedWarmSpare
        self.timeout = timeout
        self.interruptTimeout = interruptTimeout ?? timeout
        self.maxSteps = maxSteps
        self.replanImageMaxSide = replanImageMaxSide
        (commands, commandSink) = AsyncStream.makeStream(of: Command.self)
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    /// Ends the process when the session is released without `close()`, e.g. while a dropped turn is still being
    /// absorbed: nothing that absorbs output holds the session.
    isolated deinit {
        commandSink.finish()
        telemetrySink.finish()
        for waiter in telemetryWaiters.values { waiter.resume() }
        telemetryWaiters.removeAll()
        for turn in queue {
            turn.stopTimers()
            turn.continuation?.finish(throwing: CancellationError())
        }
        reader?.cancel()
        process.terminate()
        workspace.remove()
    }

    /// Whether the session can take another turn.
    public var isOpen: Bool { !closed && failure == nil && process.isRunning }

    public nonisolated var diagnosticSessionKind: DiagnosticBrainSessionKind { .claudeStream }
    public var turnsSentCount: Int { turnsSent }
    public var diagnosticWarmSpare: Bool? { usedWarmSpare }
    public var turnUsages: [Int: BrainUsage] { recordedTurnUsages }

    /// Turns whose message was written and whose result hasn't been read, including dropped ones being absorbed.
    var unansweredTurns: Int { queue.count }

    /// Whether the Claude Code process is still running.
    nonisolated var isProcessRunning: Bool { process.isRunning }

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

    /// Waits briefly after a completed turn for trailing `result` usage metadata before closing.
    public func drainTelemetry(within timeout: Duration) async {
        guard !closed, failure == nil, !queue.isEmpty, timeout > .zero else { return }
        nextTelemetryWaiter += 1
        let token = nextTelemetryWaiter
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.wakeTelemetryWaiter(token)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if closed || failure != nil || queue.isEmpty || Task.isCancelled {
                    continuation.resume()
                } else {
                    telemetryWaiters[token] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.wakeTelemetryWaiter(token) }
        }
        timer.cancel()
    }

    private func wakeTelemetryWaiter(_ token: Int) {
        telemetryWaiters.removeValue(forKey: token)?.resume()
    }

    private func wakeTelemetryWaiters() {
        let waiters = Array(telemetryWaiters.values)
        telemetryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Ends the process and removes its working folder. Open turns end with `CancellationError`; dropped turns
    /// still being absorbed are let go.
    public func close() async {
        guard !closed else { return }
        closed = true
        for turn in queue {
            turn.stopTimers()
            finish(turn, throwing: CancellationError())
        }
        queue = []
        wakeTelemetryWaiters()
        telemetrySink.finish()
        reader?.cancel()
        process.closeStdin()
        process.terminate()
        workspace.remove()
    }

    // MARK: Writing

    private func begin(_ pending: PendingTurn) async {
        // Dropped before its message was written: nothing to write, and its `.abandon` finds nothing to interrupt.
        if pending.handle.dropped { return }
        let continuation = pending.continuation
        if closed { return continuation.finish(throwing: CancellationError()) }
        if let failure { return continuation.finish(throwing: failure) }
        noteEffort(pending.request.effort)
        let message: (data: Data, imageSize: CGSize?)
        do { message = try self.message(for: pending.request) } catch { return continuation.finish(throwing: error) }
        // Older turns still waiting for their result are superseded and interrupted before this message goes out.
        var writes: [Data] = []
        for older in queue {
            finish(older, throwing: CancellationError())
            if let interrupt = interruption(for: older) { writes.append(interrupt) }
        }
        let turn = Turn(id: turnsSent, handle: pending.handle, continuation: continuation, imageSize: message.imageSize)
        turnsSent += 1
        queue.append(turn)
        let id = turn.id
        let timeout = timeout
        turn.timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.timedOut(id)
        }
        startReading()
        writes.append(message.data)
        // A failed write means the process is gone; the reader reports why once stdout ends.
        for data in writes { try? await process.write(data) }
    }

    /// A turn's consumer dropped its stream before the end. A turn that isn't queued either was never written
    /// (`begin` skipped it) or already had its result read: nothing to do. A queued one stops streaming and is
    /// interrupted, and stays queued to absorb the rest of its output and its result.
    private func abandon(_ handle: TurnHandle) async {
        guard let turn = queue.first(where: { $0.handle === handle }) else { return }
        finish(turn, throwing: CancellationError()) // the stream is already gone: this detaches it and stops its timer
        guard let interrupt = interruption(for: turn) else { return } // superseded first: `begin` interrupted it
        try? await process.write(interrupt)
    }

    /// The interrupt to write for `turn`, or nil when it already has one. Starts the deadline for its result.
    private func interruption(for turn: Turn) -> Data? {
        guard !turn.interrupted else { return nil }
        turn.interrupted = true
        interruptsSent += 1
        let id = turn.id
        let deadline = interruptTimeout
        turn.interruptTimer = Task { [weak self] in
            do { try await Task.sleep(for: deadline) } catch { return }
            await self?.interruptTimedOut(id)
        }
        return Self.interrupt(requestID: "superdive_interrupt_\(turn.id)")
    }

    /// A stream-json `interrupt` control request. Claude Code answers with a `control_response`. Ends in LF.
    static func interrupt(requestID: String) -> Data {
        Data((#"{"type":"control_request","request_id":"\#(requestID)","request":{"subtype":"interrupt"}}"# + "\n").utf8)
    }

    /// The first message carries the whole request; later ones only what changed since the last message. Also returns
    /// the pixel size of the screenshot it attaches, nil when none.
    private func message(for request: BrainRequest) throws -> (data: Data, imageSize: CGSize?) {
        let first = turnsSent == 0
        let history = request.history
        let newHistory = (request.isFollowUpTask || history.count < sentHistoryCount)
            ? history : Array(history.dropFirst(sentHistoryCount))
        let heard = request.heard?.trimmingCharacters(in: .whitespacesAndNewlines)
        let heardChanged = heard?.isEmpty == false && heard != sentHeard
        let routeChanged = request.routeContext != nil && request.routeContext != sentRouteContext
        let taskChanged = request.isFollowUpTask || (sentTask != nil && sentTask != request.task)
        var image: (data: Data, format: ImageFormat, size: CGSize)?
        if let frame = request.observation?.frame {
            image = BrainImage.fitted(frame, maxSide: (first || request.sharpLook) ? 1024 : replanImageMaxSide)
        }
        let prompt = first
            ? BrainPrompt.user(for: request, screenshotAttached: image != nil, format: .lines, imageSize: image?.size)
            : BrainPrompt.followUp(for: request, newHistory: newHistory, heard: heardChanged ? heard : nil,
                                   taskChanged: taskChanged, screenshotAttached: image != nil, imageSize: image?.size,
                                   routeContext: routeChanged ? request.routeContext : nil)
        let data = try ClaudeCodeBrain.message(prompt: prompt, attaching: image.map { ($0.data, $0.format) })
        sentTask = request.task
        sentHistoryCount = history.count
        if heardChanged { sentHeard = heard }
        if first || routeChanged { sentRouteContext = request.routeContext }
        return (data, image?.size)
    }

    private func noteEffort(_ requested: String?) {
        let levels = Self.effortLevels
        guard let requested, let asked = levels.firstIndex(of: requested), let current = levels.firstIndex(of: effort),
              asked > current else { return }
        if let noted = ignoredEffort.flatMap(levels.firstIndex(of:)), noted >= asked { return }
        ignoredEffort = requested
    }

    // MARK: Reading

    private func startReading() {
        guard reader == nil else { return }
        let lines = process.lines
        reader = Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                await self.receive(line)
            }
            await self?.stdoutEnded()
        }
    }

    /// Only stream events and results drive turns. `assistant` lines repeat what the stream events said, and after
    /// an interrupt the partial `assistant` message and Claude Code's interruption note (a `user` line) belong to the
    /// interrupted turn, which still ends with its own `result`.
    private func receive(_ line: String) {
        guard line.contains("\"stream_event\"") || line.contains("\"result\"") || line.contains("\"control_response\""),
              let object = HarnessJSON.objectAllowingLoneSurrogates(line) else { return }
        switch object["type"] as? String {
        case "stream_event": streamEvent(object["event"] as? [String: Any])
        case "result": result(object)
        // An interrupt's answer. Success stops the turn; an error means it finishes on its own. Either way it still
        // ends with one result, which its turn absorbs, so there's nothing to do here.
        case "control_response": break
        default: break
        }
    }

    private func streamEvent(_ event: [String: Any]?) {
        guard let turn = queue.first, let event else { return }
        switch event["type"] as? String {
        case "message_start":
            if let usageObject = (event["message"] as? [String: Any])?["usage"] as? [String: Any],
               let merged = Self.mergeUsage(recordedTurnUsages[turn.id + 1], with: usageObject) {
                recordedTurnUsages[turn.id + 1] = merged
            }
        case "message_delta":
            if let usageObject = event["usage"] as? [String: Any],
               let merged = Self.mergeUsage(recordedTurnUsages[turn.id + 1], with: usageObject) {
                recordedTurnUsages[turn.id + 1] = merged
            }
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return }
            turn.sawText = true
            for line in turn.assembler.append(text) { handle(line, in: turn) }
        case "content_block_stop", "message_stop":
            if let line = turn.assembler.flush() { handle(line, in: turn) }
        default: break
        }
    }

    private func handle(_ line: String, in turn: Turn) {
        guard let continuation = turn.continuation else { return }
        do {
            switch try PlanLine.parse(line, index: turn.steps, maxSteps: maxSteps, imageSize: turn.imageSize) {
            case .skip: break
            case .step(let step):
                turn.steps += 1
                continuation.yield(.step(step))
            case .end(let reply, let more):
                end(turn, reply: reply, more: more)
            case .plan(let plan):
                deliver(plan, to: turn)
            }
        } catch {
            finish(turn, throwing: error)
        }
    }

    /// A whole plan object (the fallback format): only as the turn's first and only answer.
    private func deliver(_ plan: Plan, to turn: Turn) {
        guard let continuation = turn.continuation else { return }
        guard turn.steps == 0 else {
            return finish(turn, throwing: SuperdiveError.invalidOutput("Claude Code mixed two plan formats."))
        }
        for step in plan.steps { continuation.yield(.step(step)) }
        end(turn, reply: plan.reply, more: plan.more)
    }

    /// Detaches the turn before yielding `.end`, so a consumer that stops right at `.end` doesn't interrupt a turn
    /// that already answered.
    private func end(_ turn: Turn, reply: String?, more: Bool) {
        turn.timer?.cancel()
        turn.timer = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        continuation.onTermination = nil
        continuation.yield(.end(reply: reply, more: more))
        continuation.finish()
    }

    private func recentStderr() -> Data {
        let kept = process.stderr()
        let fresh = max(0, min(kept.count, process.stderrCount - stderrMark))
        return Data(kept.suffix(fresh))
    }

    private func result(_ object: [String: Any]) {
        guard !queue.isEmpty else { return }
        let turn = queue.removeFirst()
        turn.interruptTimer?.cancel()
        turn.interruptTimer = nil
        if turn.interrupted { interruptedResults.append(object["subtype"] as? String ?? "") }
        let isError = (object["is_error"] as? Bool ?? false) || ((object["subtype"] as? String ?? "success") != "success")
        let turnStderr = recentStderr()
        if !isError { stderrMark = process.stderrCount }
        if let usage = ClaudeCodeBrain.usage(in: object) {
            if !isError || usage.inputTokens > 0 || usage.outputTokens > 0 {
                lastUsage = usage
                telemetrySink.yield(.usage(usage, duration: ClaudeCodeBrain.duration(in: object)))
            }
        }
        if !turn.interrupted, let usage = Self.parseUsage(object["usage"] as? [String: Any]) {
            recordedTurnUsages[turn.id + 1] = usage
        }
        if queue.isEmpty { wakeTelemetryWaiters() }
        guard turn.continuation != nil else { return } // already ended, failed, superseded or dropped
        if let error = ClaudeCodeBrain.resultError(object, stderr: turnStderr, model: model) {
            return finish(turn, throwing: error)
        }
        if let line = turn.assembler.flush() { handle(line, in: turn) }
        if turn.continuation != nil, !turn.sawText {
            // No partial messages arrived: read the final answer instead.
            let text = object["result"] as? String
            let whole = object["structured_output"] as? [String: Any]
                ?? text.flatMap(HarnessJSON.extractObject).flatMap { $0["steps"] is [Any] ? $0 : nil }
            if let whole {
                do {
                    deliver(try PlanDecoding.plan(from: whole, kind: .claudeCode, maxSteps: maxSteps,
                                                  imageSize: turn.imageSize), to: turn)
                } catch {
                    finish(turn, throwing: error)
                }
            } else if let text {
                for line in text.split(whereSeparator: PlanLineAssembler.isLineBreak) { handle(String(line), in: turn) }
            }
        }
        guard turn.continuation != nil else { return }
        finish(turn, throwing: object["stop_reason"] as? String == "refusal"
            ? SuperdiveError.refused("Claude declined this task.") : Self.missingEndLine)
    }

    private func stdoutEnded() {
        guard !closed else { return }
        let stderr = String(decoding: recentStderr(), as: UTF8.self)
        let error = HarnessErrors.classify(stderr, kind: .claudeCode, model: model, markers: .claude)
        failure = error
        for turn in queue {
            turn.stopTimers()
            finish(turn, throwing: error)
        }
        queue = []
        wakeTelemetryWaiters()
        telemetrySink.finish()
    }

    private func timedOut(_ id: Int) async {
        guard let turn = queue.first(where: { $0.id == id }), turn.continuation != nil else { return }
        finish(turn, throwing: SuperdiveError.timeout(HarnessKind.claudeCode.label))
        await close()
    }

    /// An interrupted turn's result didn't come in time. Results answer messages in order, so every later turn would
    /// read the wrong output: the turns still being read fail with a timeout and the session closes.
    private func interruptTimedOut(_ id: Int) async {
        guard queue.contains(where: { $0.id == id }) else { return }
        for turn in queue { finish(turn, throwing: SuperdiveError.timeout(HarnessKind.claudeCode.label)) }
        await close()
    }

    private func finish(_ turn: Turn, throwing error: (any Error)?) {
        turn.timer?.cancel()
        turn.timer = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    /// Parses a complete Claude `usage` dictionary (`input_tokens`, `cache_read_input_tokens`,
    /// `cache_creation_input_tokens`, `output_tokens`).
    static func parseUsage(_ object: [String: Any]?) -> BrainUsage? {
        mergeUsage(nil, with: object)
    }

    /// Merges a Claude stream or result `usage` object into an earlier partial reading (`message_start` carries
    /// input/cache counts; `message_delta` carries updated `output_tokens`).
    static func mergeUsage(_ existing: BrainUsage?, with object: [String: Any]?) -> BrainUsage? {
        guard let object else { return existing }
        let rawInput = HarnessJSON.int(object["input_tokens"])
        let cacheRead = HarnessJSON.int(object["cache_read_input_tokens"])
        let cacheWrite = HarnessJSON.int(object["cache_creation_input_tokens"])
        let output = HarnessJSON.int(object["output_tokens"])
        guard rawInput != nil || cacheRead != nil || cacheWrite != nil || output != nil else { return existing }

        let hasInputFields = rawInput != nil || cacheRead != nil || cacheWrite != nil
        let cachedInput = hasInputFields ? (cacheRead ?? 0) : (existing?.cachedInput ?? 0)
        let cacheWriteInput = hasInputFields ? (cacheWrite ?? 0) : (existing?.cacheWriteInput ?? 0)
        let totalInput = hasInputFields ? ((rawInput ?? 0) + cachedInput + cacheWriteInput) : (existing?.input ?? 0)
        return BrainUsage(
            input: totalInput,
            cachedInput: cachedInput,
            cacheWriteInput: cacheWriteInput,
            output: output ?? existing?.output ?? 0
        )
    }
}

/// The session `open()` returns when the process can't start: every turn fails with the same error.
struct FailedBrainSession: BrainSession {
    let error: SuperdiveError

    var diagnosticSessionKind: DiagnosticBrainSessionKind { .failed }
    var isOpen: Bool { get async { false } }
    var supportsWarmCarryOver: Bool { false }

    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    func close() async {}
}
