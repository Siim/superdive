import Foundation
@testable import SkycloneCore

/// A one-shot latch the test opens. Waiters resume when it opens, or when their task is cancelled.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpenValue = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var isOpen: Bool { lock.withLock { isOpenValue } }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpenValue = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if isOpenValue || Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }
}

/// What one scripted turn does, in order.
enum Beat: Sendable {
    case step(Step)
    case end(reply: String? = nil, more: Bool = false)
    /// Holds the stream until the test opens the gate.
    case hold(Gate)
    /// Sleeps: a Brain that is slow but still writing.
    case pause(Duration)
    /// Opens a gate the test waits on ("the turn got here").
    case mark(Gate)
    /// The stream throws (a bad line or a dead process).
    case fail(String)
}

struct BrainBroke: Error, CustomStringConvertible {
    var description: String
}

/// A streaming Brain whose turns are scripted beats, gated by the test instead of by sleeps.
/// Every `open()` makes a new session; all turns of all sessions share one script queue.
final class StreamingBrain: Brain, @unchecked Sendable {
    let turnScripts: Locked<[[Beat]]>
    let requests = Locked<[BrainRequest]>([])
    let sessions = Locked<[GatedSession]>([])

    init(_ turns: [[Beat]]) { turnScripts = Locked(turns) }

    func plan(_ request: BrainRequest) async throws -> Plan {
        throw BrainBroke(description: "StreamingBrain only streams")
    }

    func open() async -> any BrainSession {
        let session = GatedSession(brain: self, number: sessions.get().count + 1)
        sessions.mutate { $0.append(session) }
        return session
    }

    var opened: Int { sessions.get().count }
    var closed: Int { sessions.get().filter(\.isClosed).count }

    fileprivate func nextScript(_ request: BrainRequest) -> [Beat] {
        requests.mutate { $0.append(request) }
        return turnScripts.mutate { list in list.isEmpty ? [.end(reply: "Nothing left to do.")] : list.removeFirst() }
    }
}

final class GatedSession: BrainSession, @unchecked Sendable {
    let number: Int
    private unowned let brain: StreamingBrain
    let requests = Locked<[BrainRequest]>([])
    let closedFlag = Locked(false)
    /// Turns whose consumer stopped listening before the turn sent `.end` (or finished without one). A consumer that
    /// drops the stream right after `.end` cancels nothing, whether or not the script has reached `finish()` yet.
    let cancelledTurns = Locked(0)
    /// True once a turn has yielded its `.end`.
    let endsYielded = Locked(0)
    /// Opens whenever a turn's stream finishes for any reason.
    let turnFinished = Gate()

    init(brain: StreamingBrain, number: Int) {
        self.brain = brain
        self.number = number
    }

    var isClosed: Bool { closedFlag.get() }

    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        requests.mutate { $0.append(request) }
        let beats = brain.nextScript(request)
        let finished = turnFinished
        let ends = endsYielded
        let cancelled = cancelledTurns
        // Set before `.end` is yielded: the consumer may drop the stream as soon as it reads it.
        let ended = Locked(false)
        return AsyncThrowingStream { continuation in
            let task = Task {
                for beat in beats {
                    if Task.isCancelled { break }
                    switch beat {
                    case .step(let step): continuation.yield(.step(step))
                    case .end(let reply, let more):
                        ends.mutate { $0 += 1 }
                        ended.set(true)
                        continuation.yield(.end(reply: reply, more: more))
                    case .hold(let gate): await gate.wait()
                    case .pause(let duration): try? await Task.sleep(for: duration)
                    case .mark(let gate): gate.open()
                    case .fail(let message):
                        continuation.finish(throwing: BrainBroke(description: message))
                        finished.open()
                        return
                    }
                }
                continuation.finish()
                finished.open()
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason, !ended.get() { cancelled.mutate { $0 += 1 } }
                task.cancel()
                finished.open()
            }
        }
    }

    func close() async { closedFlag.set(true) }
}
