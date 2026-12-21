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
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private var telemetryWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextTelemetryWaiter = 0
    private var reader: Task<Void, Never>?
    /// Turns whose message was written and whose result hasn't arrived, oldest first. Stream events belong to the
    /// head. A turn that already ended (end line, failure, superseded, dropped) stays queued to absorb the rest of
    /// its output and its result.
    private var queue = TurnQueue()
    private var closed = false
    /// Set once stdout ends: why the process is gone.
    private var failure: SuperdiveError?
    private var sentTask: String?
    private var sentHistoryCount = 0
    private var sentHeard: String?
    private var sentRouteContext: RouteContext?
    private var sentInstalledApps: [String] = []
    /// `stderrCount` after the most recent successful turn, so earlier warnings never misclassify a later error or exit.
    private var stderrMark = 0
    /// New turns and dropped streams in the order they happened, handled one at a time (each command's writes
    /// finish before the next command starts), so stdin gets messages and interrupts in that order.
    private nonisolated let commands: AsyncStream<Command>
    private nonisolated let commandSink: AsyncStream<Command>.Continuation
    private nonisolated let pumpStarted = Mutex(false)

    private static let streamEventNeedle: [UInt8] = Array("\"stream_event\"".utf8)
    private static let resultNeedle: [UInt8] = Array("\"result\"".utf8)
    private static let textDeltaNeedle: [UInt8] = Array("\"text_delta\"".utf8)
    private static let messageStartNeedle: [UInt8] = Array("\"message_start\"".utf8)
    private static let messageDeltaNeedle: [UInt8] = Array("\"message_delta\"".utf8)
    private static let contentBlockStopNeedle: [UInt8] = Array("\"content_block_stop\"".utf8)
    private static let messageStopNeedle: [UInt8] = Array("\"message_stop\"".utf8)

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
    private static let effortRanks: [String: Int] = Dictionary(
        uniqueKeysWithValues: effortLevels.enumerated().map { ($0.element, $0.offset) }
    )
    static let missingEndLine = SuperdiveError.invalidOutput("Claude Code's answer ended without its end line.")

    private struct TurnQueue {
        private var storage: [Turn?] = []
        private var head = 0

        var isEmpty: Bool { head >= storage.count }
        var count: Int { storage.count - head }
        var first: Turn? { head < storage.count ? storage[head] : nil }

        mutating func append(_ turn: Turn) {
            storage.append(turn)
        }

        mutating func popFirst() -> Turn? {
            guard head < storage.count else { return nil }
            let turn = storage[head]
            storage[head] = nil
            head += 1
            if head == storage.count {
                head = 0
                if storage.capacity > 4 {
                    storage.removeAll(keepingCapacity: false)
                } else {
                    storage.removeAll(keepingCapacity: true)
                }
            } else if head >= 8 && head * 2 >= storage.count {
                storage.removeFirst(head)
                head = 0
            }
            return turn
        }

        mutating func removeAll() {
            head = 0
            storage.removeAll(keepingCapacity: false)
        }

        func forEach(_ body: (Turn) -> Void) {
            var index = head
            while index < storage.count {
                if let turn = storage[index] { body(turn) }
                index += 1
            }
        }

        func first(where predicate: (Turn) -> Bool) -> Turn? {
            var index = head
            while index < storage.count {
                if let turn = storage[index], predicate(turn) { return turn }
                index += 1
            }
            return nil
        }

        func contains(where predicate: (Turn) -> Bool) -> Bool {
            first(where: predicate) != nil
        }
    }

    final class Turn {
        let id: Int
        let handle: TurnHandle
        var continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation?
        var assembler = StreamingLineBuffer()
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        self.encoder = encoder
        (commands, commandSink) = AsyncStream.makeStream(of: Command.self)
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    /// Ends the process when the session is released without `close()`, e.g. while a dropped turn is still being
    /// absorbed: nothing that absorbs output holds the session.
    isolated deinit {
        commandSink.finish()
        telemetrySink.finish()
        for waiter in telemetryWaiters.values { waiter.resume() }
        telemetryWaiters.removeAll(keepingCapacity: false)
        queue.forEach { turn in
            turn.stopTimers()
            turn.assembler.reset()
            turn.continuation?.finish(throwing: CancellationError())
        }
        queue.removeAll()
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
        guard !telemetryWaiters.isEmpty else { return }
        let waiters = Array(telemetryWaiters.values)
        telemetryWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    /// Ends the process and removes its working folder. Open turns end with `CancellationError`; dropped turns
    /// still being absorbed are let go.
    public func close() async {
        guard !closed else { return }
        closed = true
        queue.forEach { turn in
            turn.stopTimers()
            finish(turn, throwing: CancellationError())
        }
        queue.removeAll()
        sentTask = nil
        sentHeard = nil
        sentRouteContext = nil
        sentInstalledApps.removeAll(keepingCapacity: false)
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
        // Supersede and interrupt older turns BEFORE encoding the new turn's screenshot and prompt, so Claude Code
        // begins cancelling immediately while we prepare the next payload.
        if !queue.isEmpty {
            var interrupts: [Data] = []
            queue.forEach { older in
                finish(older, throwing: CancellationError())
                if let interrupt = interruption(for: older) { interrupts.append(interrupt) }
            }
            if !interrupts.isEmpty {
                startReading()
                for interrupt in interrupts { try? await process.write(interrupt) }
                if pending.handle.dropped { return }
                if closed { return continuation.finish(throwing: CancellationError()) }
                if let failure { return continuation.finish(throwing: failure) }
            }
        }
        noteEffort(pending.request.effort)
        let message: (data: Data, imageSize: CGSize?)
        do { message = try self.message(for: pending.request) } catch { return continuation.finish(throwing: error) }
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
        // A failed write means the process is gone; the reader reports why once stdout ends.
        try? await process.write(message.data)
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
        Data("{\"type\":\"control_request\",\"request_id\":\"\(requestID)\",\"request\":{\"subtype\":\"interrupt\"}}\n".utf8)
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
        let includeInstalledApps = request.isFollowUpTask
            && !request.installedApps.isEmpty
            && request.installedApps != sentInstalledApps
        var image: (data: Data, format: ImageFormat, size: CGSize)?
        if let frame = request.observation?.frame {
            image = BrainImage.fitted(frame, maxSide: (first || request.sharpLook) ? 1024 : replanImageMaxSide)
        }
        let prompt = first
            ? BrainPrompt.user(for: request, screenshotAttached: image != nil, format: .lines, imageSize: image?.size)
            : BrainPrompt.followUp(for: request, newHistory: newHistory, heard: heardChanged ? heard : nil,
                                   taskChanged: taskChanged, screenshotAttached: image != nil, imageSize: image?.size,
                                   routeContext: routeChanged ? request.routeContext : nil,
                                   includeInstalledApps: includeInstalledApps)
        let data = try encodeMessage(prompt: prompt, attaching: image.map { ($0.data, $0.format) })
        sentTask = request.task
        sentHistoryCount = history.count
        if heardChanged { sentHeard = heard }
        if first || routeChanged { sentRouteContext = request.routeContext }
        if first || includeInstalledApps { sentInstalledApps = request.installedApps }
        return (data, image?.size)
    }

    /// Encodes one stream-json user message using the session's reused `JSONEncoder`, streaming base64 image bytes
    /// directly into a single pre-sized buffer without an intermediate base64 `String` or JSON-escaping scan.
    private func encodeMessage(prompt: String, attaching image: (data: Data, format: ImageFormat)?) throws -> Data {
        do {
            guard let image else {
                var data = try encoder.encode(ClaudeStreamMessage(message: .init(content: [.text(prompt)])))
                data.append(0x0A)
                return data
            }
            let encodedPrompt = try encoder.encode(prompt)
            let encodedMime = try encoder.encode(image.format.mimeType)
            let base64 = image.data.base64EncodedData()
            var data = Data()
            data.reserveCapacity(128 + encodedPrompt.count + encodedMime.count + base64.count)
            data.append(contentsOf: #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"#.utf8)
            data.append(encodedPrompt)
            data.append(contentsOf: #"},{"type":"image","source":{"type":"base64","media_type":"#.utf8)
            data.append(encodedMime)
            data.append(contentsOf: #","data":""#.utf8)
            data.append(base64)
            data.append(contentsOf: "\"}}]}}\n".utf8)
            return data
        } catch {
            throw SuperdiveError.brain("Couldn't encode the Claude Code request.")
        }
    }

    private func noteEffort(_ requested: String?) {
        let ranks = Self.effortRanks
        guard let requested, let asked = ranks[requested], let current = ranks[effort],
              asked > current else { return }
        if let noted = ignoredEffort.flatMap({ ranks[$0] }), noted >= asked { return }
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
    /// interrupted turn, which still ends with its own `result`. `control_response` lines need no handling.
    private func receive(_ line: String) {
        guard let turn = queue.first else { return }
        BrainStreamIO.withUTF8Bytes(line) { bytes in
            let hasStreamEvent = BrainStreamIO.utf8Contains(bytes, Self.streamEventNeedle)
            let hasResult = BrainStreamIO.utf8Contains(bytes, Self.resultNeedle)
            guard hasStreamEvent || hasResult else { return }

            if hasStreamEvent {
                let wantsContent = turn.continuation != nil
                let isRelevantStreamEvent =
                    (wantsContent && (BrainStreamIO.utf8Contains(bytes, Self.textDeltaNeedle)
                                      || BrainStreamIO.utf8Contains(bytes, Self.contentBlockStopNeedle)
                                      || BrainStreamIO.utf8Contains(bytes, Self.messageStopNeedle)))
                    || BrainStreamIO.utf8Contains(bytes, Self.messageStartNeedle)
                    || BrainStreamIO.utf8Contains(bytes, Self.messageDeltaNeedle)
                if isRelevantStreamEvent {
                    if let envelope = BrainStreamIO.decodeAllowingLoneSurrogates(
                        ClaudeStreamEnvelope.self, from: bytes, using: decoder
                    ) {
                        if envelope.type == "stream_event" {
                            streamEvent(envelope.event, in: turn)
                            return
                        }
                        if envelope.type != "result" { return }
                    }
                } else if !hasResult {
                    return
                }
            }

            guard hasResult, let object = BrainStreamIO.jsonObjectAllowingLoneSurrogates(from: bytes) else { return }
            switch object["type"] as? String {
            case "stream_event": streamEvent(object["event"] as? [String: Any])
            case "result": result(object)
            default: break
            }
        }
    }

    private func streamEvent(_ event: ClaudeStreamEnvelope.Event?, in turn: Turn) {
        guard let event else { return }
        switch event.type {
        case "message_start":
            if let merged = Self.mergeUsage(recordedTurnUsages[turn.id + 1], with: event.message?.usage) {
                recordedTurnUsages[turn.id + 1] = merged
            }
        case "message_delta":
            if let merged = Self.mergeUsage(recordedTurnUsages[turn.id + 1], with: event.usage) {
                recordedTurnUsages[turn.id + 1] = merged
            }
        case "content_block_delta":
            guard turn.continuation != nil, event.delta?.type == "text_delta",
                  let text = event.delta?.text else { return }
            turn.sawText = true
            appendText(text, to: turn)
        case "content_block_stop", "message_stop":
            guard turn.continuation != nil else { return }
            flushAssembler(of: turn)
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
            guard turn.continuation != nil, let delta = event["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta", let text = delta["text"] as? String else { return }
            turn.sawText = true
            appendText(text, to: turn)
        case "content_block_stop", "message_stop":
            guard turn.continuation != nil else { return }
            flushAssembler(of: turn)
        default: break
        }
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
                                              kind: .claudeCode, imageSize: turn.imageSize, decoder: decoder) {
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

    private func decodePlan(from object: [String: Any], imageSize: CGSize?) throws -> Plan {
        let data: Data
        do { data = try JSONSerialization.data(withJSONObject: object) } catch {
            throw SuperdiveError.invalidOutput("\(HarnessKind.claudeCode.label) returned a plan that isn't JSON.")
        }
        var decoded: Plan
        do { decoded = try decoder.decode(Plan.self, from: data) } catch {
            throw SuperdiveError.invalidOutput("\(HarnessKind.claudeCode.label) returned a plan Superdive can't read.")
        }
        return try StreamedPlanLine.validatePlan(&decoded, maxSteps: maxSteps, imageSize: imageSize)
    }

    /// Detaches the turn before yielding `.end`, so a consumer that stops right at `.end` doesn't interrupt a turn
    /// that already answered.
    private func end(_ turn: Turn, reply: String?, more: Bool) {
        turn.timer?.cancel()
        turn.timer = nil
        turn.assembler.reset()
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        continuation.onTermination = nil
        continuation.yield(.end(reply: reply, more: more))
        continuation.finish()
    }

    private func recentStderr() -> Data {
        let kept = process.stderr()
        let fresh = max(0, min(kept.count, process.stderrCount - stderrMark))
        guard fresh > 0 else { return Data() }
        return fresh == kept.count ? kept : Data(kept.suffix(fresh))
    }

    private func result(_ object: [String: Any]) {
        guard let turn = queue.popFirst() else { return }
        turn.interruptTimer?.cancel()
        turn.interruptTimer = nil
        if turn.interrupted { interruptedResults.append(object["subtype"] as? String ?? "") }
        let isError = (object["is_error"] as? Bool ?? false) || ((object["subtype"] as? String ?? "success") != "success")
        if !isError { stderrMark = process.stderrCount }
        if let usage = ClaudeCodeBrain.usage(in: object) {
            if !isError || usage.inputTokens > 0 || usage.outputTokens > 0 {
                lastUsage = usage
                telemetrySink.yield(.usage(usage, duration: ClaudeCodeBrain.duration(in: object)))
            }
            if !turn.interrupted {
                recordedTurnUsages[turn.id + 1] = usage
            }
        }
        if queue.isEmpty { wakeTelemetryWaiters() }
        guard turn.continuation != nil else {
            turn.assembler.reset()
            return // already ended, failed, superseded or dropped
        }
        if isError, let error = ClaudeCodeBrain.resultError(object, stderr: recentStderr(), model: model) {
            return finish(turn, throwing: error)
        }
        flushAssembler(of: turn)
        if turn.continuation != nil, !turn.sawText {
            // No partial messages arrived: read the final answer instead.
            let text = object["result"] as? String
            let whole = object["structured_output"] as? [String: Any]
                ?? text.flatMap(HarnessJSON.extractObject).flatMap { $0["steps"] is [Any] ? $0 : nil }
            if let whole {
                do {
                    deliver(try decodePlan(from: whole, imageSize: turn.imageSize), to: turn)
                } catch {
                    finish(turn, throwing: error)
                }
            } else if let text {
                var fallback = StreamingLineBuffer()
                fallback.append(text) { slice in
                    self.handle(slice, in: turn)
                    return turn.continuation != nil
                }
                if turn.continuation != nil {
                    fallback.flush { slice in self.handle(slice, in: turn) }
                }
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
        queue.forEach { turn in
            turn.stopTimers()
            finish(turn, throwing: error)
        }
        queue.removeAll()
        sentTask = nil
        sentHeard = nil
        sentRouteContext = nil
        sentInstalledApps.removeAll(keepingCapacity: false)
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
        queue.forEach { finish($0, throwing: SuperdiveError.timeout(HarnessKind.claudeCode.label)) }
        await close()
    }

    private func finish(_ turn: Turn, throwing error: (any Error)?) {
        turn.timer?.cancel()
        turn.timer = nil
        turn.assembler.reset()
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
        return mergeUsageCounts(existing, rawInput: rawInput, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output)
    }

    private static func mergeUsage(_ existing: BrainUsage?, with usage: ClaudeStreamEnvelope.Usage?) -> BrainUsage? {
        guard let usage else { return existing }
        return mergeUsageCounts(existing, rawInput: usage.inputTokens, cacheRead: usage.cacheReadInputTokens,
                                cacheWrite: usage.cacheCreationInputTokens, output: usage.outputTokens)
    }

    private static func mergeUsageCounts(
        _ existing: BrainUsage?,
        rawInput: Int?,
        cacheRead: Int?,
        cacheWrite: Int?,
        output: Int?
    ) -> BrainUsage? {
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

private struct ClaudeStreamEnvelope: Decodable {
    let type: String?
    let event: Event?

    struct Event: Decodable {
        let type: String?
        let delta: Delta?
        let message: Message?
        let usage: Usage?

        private enum CodingKeys: String, CodingKey { case type, delta, message, usage }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            switch type {
            case "content_block_delta":
                delta = try? c.decodeIfPresent(Delta.self, forKey: .delta)
                message = nil
                usage = nil
            case "message_start":
                delta = nil
                message = try? c.decodeIfPresent(Message.self, forKey: .message)
                usage = nil
            case "message_delta":
                delta = nil
                message = nil
                usage = try? c.decodeIfPresent(Usage.self, forKey: .usage)
            default:
                delta = nil
                message = nil
                usage = nil
            }
        }
    }

    struct Delta: Decodable {
        let type: String?
        let text: String?

        private enum CodingKeys: String, CodingKey { case type, text }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            text = type == "text_delta" ? (try? c.decodeIfPresent(String.self, forKey: .text)) : nil
        }
    }

    struct Message: Decodable {
        let usage: Usage?

        private enum CodingKeys: String, CodingKey { case usage }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            usage = try? c.decodeIfPresent(Usage.self, forKey: .usage)
        }
    }

    struct Usage: Decodable {
        let inputTokens: Int?
        let cacheReadInputTokens: Int?
        let cacheCreationInputTokens: Int?
        let outputTokens: Int?

        private enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens"
            case cacheCreationInputTokens = "cache_creation_input_tokens"
            case outputTokens = "output_tokens"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            inputTokens = Self.decodeInt(c, forKey: .inputTokens)
            cacheReadInputTokens = Self.decodeInt(c, forKey: .cacheReadInputTokens)
            cacheCreationInputTokens = Self.decodeInt(c, forKey: .cacheCreationInputTokens)
            outputTokens = Self.decodeInt(c, forKey: .outputTokens)
        }

        private static func decodeInt(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Int? {
            guard c.contains(key) else { return nil }
            if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return value }
            if let value = try? c.decodeIfPresent(Double.self, forKey: key), value.isFinite {
                return Int(exactly: value.rounded(.towardZero))
            }
            return nil
        }
    }

    private enum CodingKeys: String, CodingKey { case type, event }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try? c.decodeIfPresent(String.self, forKey: .type)
        event = type == "stream_event" ? (try? c.decodeIfPresent(Event.self, forKey: .event)) : nil
    }
}

/// Shared zero-copy UTF-8 inspection, lone-surrogate sanitization, and JSON string escaping helpers for streaming
/// subprocess sessions (`ClaudeSession`, `CodexSession`, `CodexAppServer`).
enum BrainStreamIO {
    static let unicodeEscapeNeedle: [UInt8] = Array("\\u".utf8)
    private static let uppercaseHex: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let surrogateSentinelPrefix: [UInt8] = Array("\\uFDD0".utf8)

    @inline(__always)
    static func withUTF8Bytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        if let result = try string.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        var copy = string
        return try copy.withUTF8(body)
    }

    @inline(__always)
    static func withNoCopyData<R>(_ bytes: UnsafeBufferPointer<UInt8>, _ body: (Data) throws -> R) rethrows -> R {
        guard let base = bytes.baseAddress, !bytes.isEmpty else {
            return try body(Data())
        }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: bytes.count, deallocator: .none)
        return try body(data)
    }

    @inline(__always)
    static func utf8Contains(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        let n = needle.count
        let h = haystack.count
        guard n > 0, h >= n else { return false }
        let first = needle[0]
        let last = needle[n - 1]
        let limit = h - n
        var i = 0
        while i <= limit {
            if haystack[i] == first && haystack[i + n - 1] == last {
                var match = true
                var j = 1
                while j < n - 1 {
                    if haystack[i + j] != needle[j] {
                        match = false
                        break
                    }
                    j += 1
                }
                if match { return true }
            }
            i += 1
        }
        return false
    }

    /// Rewrites lone `\uD800`–`\uDFFF` surrogate escapes directly in UTF-8 bytes into `\uFDD0XXXX` without any
    /// intermediate `String` round-trip. Returns `nil` when no lone surrogate escape is present.
    static func sanitizingLoneSurrogates(_ bytes: UnsafeBufferPointer<UInt8>) -> Data? {
        guard utf8Contains(bytes, unicodeEscapeNeedle) else { return nil }
        @inline(__always)
        func hexNibble(_ byte: UInt8) -> UInt32? {
            switch byte {
            case 0x30...0x39: UInt32(byte - 0x30)
            case 0x41...0x46: UInt32(byte - 0x41 + 10)
            case 0x61...0x66: UInt32(byte - 0x61 + 10)
            default: nil
            }
        }
        @inline(__always)
        func hex4(at start: Int) -> UInt32? {
            guard start + 3 < bytes.count,
                  let a = hexNibble(bytes[start]),
                  let b = hexNibble(bytes[start + 1]),
                  let c = hexNibble(bytes[start + 2]),
                  let d = hexNibble(bytes[start + 3]) else { return nil }
            return (a << 12) | (b << 8) | (c << 4) | d
        }
        var output = Data()
        let count = bytes.count
        var replaced = false
        var chunkStart = 0
        var index = 0
        while index < count {
            guard bytes[index] == 0x5C, index + 1 < count else {
                index += 1
                continue
            }
            guard bytes[index + 1] == 0x75, let value = hex4(at: index + 2) else {
                index += 2
                continue
            }
            if (0xD800...0xDBFF).contains(value), index + 11 < count,
               bytes[index + 6] == 0x5C, bytes[index + 7] == 0x75,
               let low = hex4(at: index + 8), (0xDC00...0xDFFF).contains(low) {
                index += 12
            } else if (0xD800...0xDFFF).contains(value) {
                if !replaced {
                    output.reserveCapacity(count + 16)
                    replaced = true
                }
                if index > chunkStart, let base = bytes.baseAddress {
                    output.append(base.advanced(by: chunkStart), count: index - chunkStart)
                }
                output.append(contentsOf: surrogateSentinelPrefix)
                output.append(uppercaseHex[Int((value >> 12) & 0xF)])
                output.append(uppercaseHex[Int((value >> 8) & 0xF)])
                output.append(uppercaseHex[Int((value >> 4) & 0xF)])
                output.append(uppercaseHex[Int(value & 0xF)])
                index += 6
                chunkStart = index
            } else {
                index += 6
            }
        }
        guard replaced else { return nil }
        if count > chunkStart, let base = bytes.baseAddress {
            output.append(base.advanced(by: chunkStart), count: count - chunkStart)
        }
        return output
    }

    static func decodeAllowingLoneSurrogates<T: Decodable>(
        _ type: T.Type,
        from bytes: UnsafeBufferPointer<UInt8>,
        using decoder: JSONDecoder
    ) -> T? {
        if let sanitized = sanitizingLoneSurrogates(bytes) {
            return try? decoder.decode(type, from: sanitized)
        }
        return withNoCopyData(bytes, { try? decoder.decode(type, from: $0) })
    }

    static func jsonObjectAllowingLoneSurrogates(from bytes: UnsafeBufferPointer<UInt8>) -> [String: Any]? {
        if let value = withNoCopyData(bytes, { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }),
           let object = value as? [String: Any] {
            return object
        }
        guard let sanitized = sanitizingLoneSurrogates(bytes),
              let value = try? JSONSerialization.jsonObject(with: sanitized, options: [.fragmentsAllowed]) else { return nil }
        return value as? [String: Any]
    }

    /// Appends the JSON-escaped UTF-8 contents of `string` (without surrounding quotes, leaving `/` unescaped).
    static func appendJSONEscapedContents(of string: String, to data: inout Data) {
        withUTF8Bytes(string) { bytes in
            let count = bytes.count
            var chunkStart = 0
            var i = 0
            while i < count {
                let b = bytes[i]
                if b >= 0x20 && b != 0x22 && b != 0x5C {
                    i += 1
                    continue
                }
                if i > chunkStart, let base = bytes.baseAddress {
                    data.append(base.advanced(by: chunkStart), count: i - chunkStart)
                }
                switch b {
                case 0x22: data.append(contentsOf: [0x5C, 0x22]) // \"
                case 0x5C: data.append(contentsOf: [0x5C, 0x5C]) // \\
                case 0x08: data.append(contentsOf: [0x5C, 0x62]) // \b
                case 0x09: data.append(contentsOf: [0x5C, 0x74]) // \t
                case 0x0A: data.append(contentsOf: [0x5C, 0x6E]) // \n
                case 0x0C: data.append(contentsOf: [0x5C, 0x66]) // \f
                case 0x0D: data.append(contentsOf: [0x5C, 0x72]) // \r
                default:
                    data.append(contentsOf: [
                        0x5C, 0x75, 0x30, 0x30,
                        uppercaseHex[Int(b >> 4)],
                        uppercaseHex[Int(b & 0x0F)],
                    ])
                }
                i += 1
                chunkStart = i
            }
            if count > chunkStart, let base = bytes.baseAddress {
                data.append(base.advanced(by: chunkStart), count: count - chunkStart)
            }
        }
    }
}

/// Cursor-based O(N) UTF-8 line buffer for streaming plan deltas with amortized compaction and capacity shrinking.
struct StreamingLineBuffer {
    private static let maxRetainedCapacity = 4096
    private static let compactThreshold = 4096

    private var buffer: [UInt8] = []
    private var readCursor = 0
    private var scanCursor = 0
    /// Whether the currently accumulating line has seen `0xEF` (the UTF-8 lead byte of `HarnessJSON.surrogateSentinel`).
    private var currentLineSawEF = false

    /// Appends a streamed text delta and invokes `onLine` for each candidate JSON line (trimmed UTF-8 slice).
    /// Returning `false` from `onLine` stops processing remaining lines in this chunk and releases the buffer.
    mutating func append(_ text: String, onLine: (UnsafeBufferPointer<UInt8>) -> Bool) {
        guard !text.isEmpty else { return }
        buffer.append(contentsOf: text.utf8)

        var stopped = false
        while scanCursor < buffer.count {
            let byte = buffer[scanCursor]
            if byte == 0x0A || byte == 0x0D {
                let lineStart = readCursor
                let lineEnd = scanCursor
                let sawEF = currentLineSawEF
                currentLineSawEF = false

                var nextCursor = scanCursor + 1
                if byte == 0x0D && nextCursor < buffer.count && buffer[nextCursor] == 0x0A {
                    nextCursor += 1
                }
                readCursor = nextCursor
                scanCursor = nextCursor

                if !emitLine(from: lineStart, to: lineEnd, sawEF: sawEF, onLine: onLine) {
                    stopped = true
                    break
                }
            } else {
                if byte == 0xEF { currentLineSawEF = true }
                scanCursor += 1
            }
        }

        if stopped {
            reset()
        } else {
            compactIfNeeded()
        }
    }

    /// Emits any remaining incomplete line and releases all buffered storage.
    mutating func flush(onLine: (UnsafeBufferPointer<UInt8>) -> Void) {
        guard readCursor < buffer.count else {
            reset()
            return
        }
        let lineStart = readCursor
        let lineEnd = buffer.count
        let sawEF = currentLineSawEF
        _ = emitLine(from: lineStart, to: lineEnd, sawEF: sawEF) { bytes in
            onLine(bytes)
            return true
        }
        reset()
    }

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        readCursor = 0
        scanCursor = 0
        currentLineSawEF = false
    }

    private func emitLine(
        from rawStart: Int,
        to rawEnd: Int,
        sawEF: Bool,
        onLine: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        var start = rawStart
        var end = rawEnd
        while start < end && Self.isASCIIWhitespace(buffer[start]) { start += 1 }
        while end > start && Self.isASCIIWhitespace(buffer[end - 1]) { end -= 1 }
        guard start < end else { return true }

        let first = buffer[start]
        if first < 0x80 && first != 0x7B {
            return true
        }

        if !sawEF && first == 0x7B && buffer[end - 1] < 0x80 {
            return buffer.withUnsafeBufferPointer { full in
                let slice = UnsafeBufferPointer(rebasing: full[start..<end])
                return onLine(slice)
            }
        }

        var line = String(decoding: buffer[start..<end], as: UTF8.self)
        if sawEF {
            line = PlanLineAssembler.repairingSurrogates(line)
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") else { return true }
        return BrainStreamIO.withUTF8Bytes(trimmed, onLine)
    }

    private mutating func compactIfNeeded() {
        if readCursor == buffer.count {
            readCursor = 0
            scanCursor = 0
            if buffer.capacity > Self.maxRetainedCapacity {
                buffer.removeAll(keepingCapacity: false)
            } else {
                buffer.removeAll(keepingCapacity: true)
            }
        } else if readCursor >= Self.compactThreshold && readCursor * 2 >= buffer.count {
            buffer.removeSubrange(0..<readCursor)
            scanCursor -= readCursor
            readCursor = 0
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0B || byte == 0x0C || byte == 0x0A || byte == 0x0D
    }
}

/// Single-pass plan-line decoder using a reused `JSONDecoder`, avoiding `JSONSerialization` bridging and re-serialization.
enum StreamedPlanLine {
    private enum Decoded {
        case end(reply: String?, more: Bool)
        case malformedEnd
        case plan(Plan)
        case malformedPlan
        case step(Step)
        case invalidStep
    }

    private struct Envelope: Decodable {
        let decoded: Decoded

        private enum Keys: String, CodingKey {
            case end, reply, more, kind, steps, keys, key, path, points
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            if let isEnd = try? container.decodeIfPresent(Bool.self, forKey: .end), isEnd {
                let more: Bool
                let reply: String?
                do {
                    more = try container.decodeIfPresent(Bool.self, forKey: .more) ?? false
                    reply = try container.decodeIfPresent(String.self, forKey: .reply)
                } catch {
                    decoded = .malformedEnd
                    return
                }
                let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
                decoded = .end(reply: trimmed?.isEmpty == false ? trimmed : nil, more: more)
                return
            }
            if !container.contains(.kind), (try? container.nestedUnkeyedContainer(forKey: .steps)) != nil {
                do {
                    decoded = .plan(try Plan(from: decoder))
                } catch {
                    decoded = .malformedPlan
                }
                return
            }
            do {
                var step = try Step(from: decoder)
                if !container.contains(.keys), let key = try container.decodeIfPresent(String.self, forKey: .key) {
                    step.keys = key
                }
                if !container.contains(.path),
                   let points = (try? container.decodeIfPresent([[Double]].self, forKey: .points)) ?? nil {
                    step.path = points
                }
                decoded = .step(step)
            } catch {
                decoded = .invalidStep
            }
        }
    }

    static func parse(
        utf8Bytes bytes: UnsafeBufferPointer<UInt8>,
        index: Int,
        maxSteps: Int,
        kind: HarnessKind,
        imageSize: CGSize?,
        decoder: JSONDecoder
    ) throws -> PlanLine {
        let envelope: Envelope
        do {
            envelope = try BrainStreamIO.withNoCopyData(bytes) { data in
                try decoder.decode(Envelope.self, from: data)
            }
        } catch {
            throw SuperdiveError.invalidOutput("\(kind.label) wrote a line that isn't a step.")
        }
        switch envelope.decoded {
        case .end(let reply, let more):
            return .end(reply: reply, more: more)
        case .malformedEnd:
            throw SuperdiveError.invalidOutput("\(kind.label) wrote an end line Superdive can't read.")
        case .plan(var decoded):
            return .plan(try validatePlan(&decoded, maxSteps: maxSteps, imageSize: imageSize))
        case .malformedPlan:
            throw SuperdiveError.invalidOutput("\(kind.label) returned a plan Superdive can't read.")
        case .step(var step):
            guard index < maxSteps else {
                throw SuperdiveError.invalidOutput(PlanDecoding.describe(.tooManySteps(index + 1)))
            }
            do { step = try step.inFractions(of: imageSize) } catch let error as PlanError {
                throw SuperdiveError.invalidOutput(PlanDecoding.describe(error.atStep(index)))
            }
            return .step(try StepValidation.validated(step, index: index))
        case .invalidStep:
            guard index < maxSteps else {
                throw SuperdiveError.invalidOutput(PlanDecoding.describe(.tooManySteps(index + 1)))
            }
            throw SuperdiveError.invalidOutput("step \(index + 1) of the plan isn't a step Superdive can read")
        }
    }

    static func validatePlan(_ decoded: inout Plan, maxSteps: Int, imageSize: CGSize?) throws -> Plan {
        let validated: Plan
        do {
            for (index, step) in decoded.steps.enumerated() {
                do { decoded.steps[index] = try step.inFractions(of: imageSize) } catch let error as PlanError {
                    throw error.atStep(index)
                }
            }
            validated = try decoded.validated(maxSteps: maxSteps)
        } catch let error as PlanError {
            throw SuperdiveError.invalidOutput(PlanDecoding.describe(error))
        }
        return try StepValidation.validated(validated)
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
