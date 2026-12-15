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
/// `SkycloneError`. After a bad line or a missing end line the process is still usable for the next turn; a
/// timeout closes the session. Cancelling a turn's consumer (dropping its stream) closes the session. A turn's
/// stream keeps the session alive until it finishes, and turns are written in the order `turn(_:)` was called.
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
    /// The highest effort a turn asked for above `effort`, which this session did not apply.
    public private(set) var ignoredEffort: String?

    private let process: any RunningProcess
    private let workspace: HarnessWorkspace
    private let timeout: Duration
    private let maxSteps: Int
    private let replanImageMaxSide: Int
    private var reader: Task<Void, Never>?
    /// Turns whose message was written and whose result hasn't arrived, oldest first. Stream events belong to the
    /// head. A turn that already ended (end line, failure, superseded) stays queued to absorb the rest of its output.
    private var queue: [Turn] = []
    private var closed = false
    /// Set once stdout ends: why the process is gone.
    private var failure: SkycloneError?
    private var sentTask: String?
    private var sentHistoryCount = 0
    private var sentHeard: String?
    /// Requests in call order, drained one at a time so messages reach stdin in that order.
    private nonisolated let requests: AsyncStream<PendingTurn>
    private nonisolated let requestSink: AsyncStream<PendingTurn>.Continuation
    private nonisolated let pumpStarted = Mutex(false)

    struct PendingTurn: Sendable {
        let request: BrainRequest
        let continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation
    }

    static let effortLevels = ["low", "medium", "high", "xhigh", "max"]
    static let missingEndLine = SkycloneError.invalidOutput("Claude Code's answer ended without its end line.")

    final class Turn {
        let id: Int
        var continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation?
        var assembler = PlanLineAssembler()
        var steps = 0
        var sawText = false
        var timer: Task<Void, Never>?

        init(id: Int, continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation) {
            self.id = id
            self.continuation = continuation
        }
    }

    init(process: any RunningProcess, workspace: HarnessWorkspace, model: String, effort: String, usedWarmSpare: Bool,
         timeout: Duration, maxSteps: Int, replanImageMaxSide: Int = BrainImage.replanMaxSide) {
        self.process = process
        self.workspace = workspace
        self.model = model
        self.effort = effort
        self.usedWarmSpare = usedWarmSpare
        self.timeout = timeout
        self.maxSteps = maxSteps
        self.replanImageMaxSide = replanImageMaxSide
        (requests, requestSink) = AsyncStream.makeStream(of: PendingTurn.self)
    }

    isolated deinit {
        requestSink.finish()
        for turn in queue {
            turn.timer?.cancel()
            turn.continuation?.finish(throwing: CancellationError())
        }
        reader?.cancel()
        process.terminate()
        workspace.remove()
    }

    /// Whether the session can take another turn.
    public var isOpen: Bool { !closed && failure == nil }

    /// Starts a turn. Turns are meant to run one after another; a turn started while another is still streaming
    /// supersedes it (the older stream ends with `CancellationError`).
    public nonisolated func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: PlanEvent.self, throwing: (any Error).self)
        // Holds the session strongly until the turn finishes, which releases this handler.
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            Task { await self.close() }
        }
        startPump()
        requestSink.yield(PendingTurn(request: request, continuation: continuation))
        return stream
    }

    private nonisolated func startPump() {
        guard pumpStarted.withLock({ started in
            defer { started = true }
            return !started
        }) else { return }
        let requests = requests
        Task { [weak self] in
            for await pending in requests {
                guard let self else {
                    pending.continuation.finish(throwing: CancellationError())
                    continue
                }
                await self.begin(pending.request, pending.continuation)
            }
        }
    }

    /// Ends the process and removes its working folder. Open turns end with `CancellationError`.
    public func close() async {
        guard !closed else { return }
        closed = true
        for turn in queue { finish(turn, throwing: CancellationError()) }
        queue = []
        reader?.cancel()
        process.closeStdin()
        process.terminate()
        workspace.remove()
    }

    // MARK: Writing

    private func begin(_ request: BrainRequest, _ continuation: AsyncThrowingStream<PlanEvent, any Error>.Continuation) async {
        if closed { return continuation.finish(throwing: CancellationError()) }
        if let failure { return continuation.finish(throwing: failure) }
        noteEffort(request.effort)
        let message: Data
        do { message = try self.message(for: request) } catch { return continuation.finish(throwing: error) }
        for older in queue { finish(older, throwing: CancellationError()) }
        let turn = Turn(id: turnsSent, continuation: continuation)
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
        try? await process.write(message)
    }

    /// The first message carries the whole request; later ones only what changed since the last message.
    private func message(for request: BrainRequest) throws -> Data {
        let first = turnsSent == 0
        let history = request.history
        let newHistory = history.count >= sentHistoryCount ? Array(history.dropFirst(sentHistoryCount)) : history
        let heard = request.heard?.trimmingCharacters(in: .whitespacesAndNewlines)
        let heardChanged = heard?.isEmpty == false && heard != sentHeard
        let taskChanged = sentTask != nil && sentTask != request.task
        var image: (data: Data, format: ImageFormat)?
        if let frame = request.observation?.frame {
            image = first ? (frame.image, frame.format) : BrainImage.fitted(frame, maxSide: replanImageMaxSide)
        }
        let prompt = first
            ? BrainPrompt.user(for: request, screenshotAttached: image != nil, format: .lines)
            : BrainPrompt.followUp(for: request, newHistory: newHistory, heard: heardChanged ? heard : nil,
                                   taskChanged: taskChanged, screenshotAttached: image != nil)
        let data = try ClaudeCodeBrain.message(prompt: prompt, attaching: image)
        sentTask = request.task
        sentHistoryCount = history.count
        if heardChanged { sentHeard = heard }
        return data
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

    private func receive(_ line: String) {
        guard line.contains("\"stream_event\"") || line.contains("\"result\""),
              let object = HarnessJSON.objectAllowingLoneSurrogates(line) else { return }
        switch object["type"] as? String {
        case "stream_event": streamEvent(object["event"] as? [String: Any])
        case "result": result(object)
        default: break
        }
    }

    private func streamEvent(_ event: [String: Any]?) {
        guard let turn = queue.first, let event else { return }
        switch event["type"] as? String {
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
            switch try PlanLine.parse(line, index: turn.steps, maxSteps: maxSteps) {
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
            return finish(turn, throwing: SkycloneError.invalidOutput("Claude Code mixed two plan formats."))
        }
        for step in plan.steps { continuation.yield(.step(step)) }
        end(turn, reply: plan.reply, more: plan.more)
    }

    /// Detaches the turn before yielding `.end`, so a consumer that stops right at `.end` can't close the session.
    private func end(_ turn: Turn, reply: String?, more: Bool) {
        turn.timer?.cancel()
        turn.timer = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        continuation.onTermination = nil
        continuation.yield(.end(reply: reply, more: more))
        continuation.finish()
    }

    private func result(_ object: [String: Any]) {
        guard !queue.isEmpty else { return }
        let turn = queue.removeFirst()
        guard turn.continuation != nil else { return } // already ended, failed or superseded
        if let error = ClaudeCodeBrain.resultError(object, stderr: process.stderr(), model: model) {
            return finish(turn, throwing: error)
        }
        if let line = turn.assembler.flush() { handle(line, in: turn) }
        if turn.continuation != nil, !turn.sawText {
            // No partial messages arrived: read the final answer instead.
            let text = object["result"] as? String
            let whole = object["structured_output"] as? [String: Any]
                ?? text.flatMap(HarnessJSON.extractObject).flatMap { $0["steps"] is [Any] ? $0 : nil }
            if let whole {
                do { deliver(try PlanDecoding.plan(from: whole, kind: .claudeCode, maxSteps: maxSteps), to: turn) } catch {
                    finish(turn, throwing: error)
                }
            } else if let text {
                for line in text.split(whereSeparator: PlanLineAssembler.isLineBreak) { handle(String(line), in: turn) }
            }
        }
        guard turn.continuation != nil else { return }
        finish(turn, throwing: object["stop_reason"] as? String == "refusal"
            ? SkycloneError.refused("Claude declined this task.") : Self.missingEndLine)
    }

    private func stdoutEnded() {
        guard !closed else { return }
        let stderr = String(decoding: process.stderr(), as: UTF8.self)
        let error = HarnessErrors.classify(stderr, kind: .claudeCode, model: model, markers: .claude)
        failure = error
        for turn in queue { finish(turn, throwing: error) }
        queue = []
    }

    private func timedOut(_ id: Int) async {
        guard let turn = queue.first(where: { $0.id == id }), turn.continuation != nil else { return }
        finish(turn, throwing: SkycloneError.timeout(HarnessKind.claudeCode.label))
        await close()
    }

    private func finish(_ turn: Turn, throwing error: (any Error)?) {
        turn.timer?.cancel()
        turn.timer = nil
        guard let continuation = turn.continuation else { return }
        turn.continuation = nil
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }
}

/// The session `open()` returns when the process can't start: every turn fails with the same error.
struct FailedBrainSession: BrainSession {
    let error: SkycloneError

    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    func close() async {}
}
