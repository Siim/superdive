import Foundation
import Synchronization

/// Compatibility fingerprint for reusing a warm `BrainSession` across consecutive `.done` tasks.
/// A parked session is only adopted when the next task's key matches it exactly.
public struct WarmBrainSessionKey: Sendable, Equatable {
    public var brain: BrainSessionFingerprint
    /// Task-level effort override (e.g. `"think hard"` -> `settings.deepEffort`), nil for the Brain's default.
    public var taskEffort: String?
    /// Normalized custom instructions active when the session was used.
    public var instructions: String?

    public init(brain: BrainSessionFingerprint, taskEffort: String? = nil, instructions: String? = nil) {
        self.brain = brain
        self.taskEffort = taskEffort
        self.instructions = instructions
    }
}

/// Bounded (1-slot) carry-over pool that keeps a cleanly finished `.done` `BrainSession` warm for `ttl` (120 s by
/// default) so a quick follow-up task reuses the live conversation instead of cold-starting a new process or thread.
///
/// Safety and lifecycle invariants:
/// - Holds at most one idle session at any time; storing a new one immediately closes any previous parked session.
/// - Proactively closes an idle session when its `ttl` elapses via a background timer AND checks the injectable `now`
///   clock on `take`, `prune` and `hasSession` so tests can verify expiry deterministically without sleeping.
/// - Incompatible keys, expired entries, or sessions reporting `isOpen == false` are closed and discarded immediately.
/// - Releasing the pool cancels its timer and closes any remaining parked session.
public final class WarmBrainSessionPool: Sendable {
    /// Default idle time-to-live for a carried warm Brain session.
    public static let defaultTTL: Duration = .seconds(120)

    private struct Entry: Sendable {
        let token: UInt64
        let session: any BrainSession
        let key: WarmBrainSessionKey
        let parkedAt: ContinuousClock.Instant
        let supportsPerTurnEffort: Bool
    }

    private enum SlotLookup: Sendable {
        case empty
        case expired(any BrainSession, Task<Void, Never>?)
        case active(Entry)
    }

    private struct State: Sendable {
        var slot: Entry?
        var nextToken: UInt64 = 0
        var expiryTask: Task<Void, Never>?
    }

    public let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex(State())

    public init(ttl: Duration = WarmBrainSessionPool.defaultTTL,
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.ttl = ttl
        self.now = now
    }

    deinit {
        let evicted = state.withLock { state -> (session: (any BrainSession)?, task: Task<Void, Never>?) in
            let task = state.expiryTask
            state.expiryTask = nil
            let session = state.slot?.session
            state.slot = nil
            return (session, task)
        }
        evicted.task?.cancel()
        if let session = evicted.session {
            Task { await session.close() }
        }
    }

    /// Whether an unexpired, open warm session is currently held. Prunes and closes an expired or closed session first.
    public var hasSession: Bool {
        get async {
            await liveEntry() != nil
        }
    }

    /// Whether an unexpired, open warm session matching `key` is currently held, without taking or evicting it.
    public func matches(_ key: WarmBrainSessionKey) async -> Bool {
        guard let entry = await liveEntry() else { return false }
        return Self.keysMatch(entry, with: key)
    }

    /// The parked session's `taskEffort` if an unexpired, open session matching `brain` and `instructions` is held,
    /// without taking or evicting it. Sessions with `supportsPerTurnEffort == true` always report `nil`.
    public func matchingEffort(brain: BrainSessionFingerprint, instructions: String?) async -> String?? {
        guard let entry = await liveEntry(),
              entry.key.brain == brain,
              entry.key.instructions == instructions else { return nil }
        return .some(entry.supportsPerTurnEffort ? nil : entry.key.taskEffort)
    }

    /// The parked session's effective `taskEffort` and per-turn effort capability if an unexpired, open session matching
    /// `brain` and `instructions` is held, without taking or evicting it.
    public func matchingSession(brain: BrainSessionFingerprint,
                                instructions: String?) async -> (taskEffort: String?, supportsPerTurnEffort: Bool)? {
        guard let entry = await liveEntry(),
              entry.key.brain == brain,
              entry.key.instructions == instructions else { return nil }
        return (entry.supportsPerTurnEffort ? nil : entry.key.taskEffort, entry.supportsPerTurnEffort)
    }

    /// Parks `session` under `key` for up to `ttl`. Any previously parked session is closed immediately.
    /// If `ttl <= .zero`, `!session.supportsWarmCarryOver`, or `await !session.isOpen`, closes `session` (and any
    /// previous slot) instead of parking it.
    public func store(_ session: any BrainSession, key: WarmBrainSessionKey) async {
        guard ttl > .zero, session.supportsWarmCarryOver, await session.isOpen else {
            let evicted = evict()
            await session.close()
            if let evicted { await evicted.close() }
            return
        }
        let perTurn = session.supportsPerTurnEffort
        var storedKey = key
        if perTurn {
            storedKey.taskEffort = nil
        }
        let parkedAt = now()
        let (token, replacedSession, replacedTask) = state.withLock { state -> (UInt64, (any BrainSession)?, Task<Void, Never>?) in
            let previousSession = state.slot?.session
            let previousTask = state.expiryTask
            state.expiryTask = nil
            state.nextToken &+= 1
            let token = state.nextToken
            state.slot = Entry(token: token, session: session, key: storedKey,
                               parkedAt: parkedAt, supportsPerTurnEffort: perTurn)
            return (token, previousSession, previousTask)
        }
        replacedTask?.cancel()
        let ttl = self.ttl
        let expiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: ttl, clock: .continuous)
            } catch {
                return
            }
            await self?.expireIfDue(token: token)
        }
        let attached = state.withLock { state -> Bool in
            guard state.slot?.token == token else { return false }
            state.expiryTask = expiryTask
            return true
        }
        if !attached {
            expiryTask.cancel()
        }
        if let replacedSession {
            await replacedSession.close()
        }
    }

    /// Takes the parked session if it is unexpired, matches `key`, and is still open.
    /// An expired, incompatible, or dead parked session is closed and discarded immediately, returning nil.
    public func take(matching key: WarmBrainSessionKey) async -> (any BrainSession)? {
        let taken = state.withLock { state -> (entry: Entry, expired: Bool, task: Task<Void, Never>?)? in
            guard let entry = state.slot else { return nil }
            state.slot = nil
            let task = state.expiryTask
            state.expiryTask = nil
            return (entry, isExpired(entry, at: now()), task)
        }
        guard let taken else { return nil }
        taken.task?.cancel()
        guard !taken.expired, Self.keysMatch(taken.entry, with: key), await taken.entry.session.isOpen else {
            await taken.entry.session.close()
            return nil
        }
        return taken.entry.session
    }

    /// Closes and discards the parked session if its idle TTL has elapsed or it is no longer open.
    public func prune() async {
        _ = await liveEntry()
    }

    /// Immediately closes and discards any parked warm session.
    public func clear() async {
        if let evicted = evict() {
            await evicted.close()
        }
    }

    /// Synchronously removes and returns any parked session (cancelling its expiry timer) so a synchronous caller
    /// (such as `Pilot.stop()`) can immediately clear the slot and close the session asynchronously.
    public func evict() -> (any BrainSession)? {
        let evicted = state.withLock { state -> (session: (any BrainSession)?, task: Task<Void, Never>?) in
            let task = state.expiryTask
            state.expiryTask = nil
            let session = state.slot?.session
            state.slot = nil
            return (session, task)
        }
        evicted.task?.cancel()
        return evicted.session
    }

    /// Single-lock O(1) slot inspection: returns the parked entry if unexpired and still open;
    /// immediately evicts, cancels timer, and closes any expired or dead session.
    private func liveEntry() async -> Entry? {
        let lookup = state.withLock { state -> SlotLookup in
            guard let entry = state.slot else { return .empty }
            if isExpired(entry, at: now()) {
                state.slot = nil
                let task = state.expiryTask
                state.expiryTask = nil
                return .expired(entry.session, task)
            }
            return .active(entry)
        }
        switch lookup {
        case .empty:
            return nil
        case .expired(let session, let task):
            task?.cancel()
            await session.close()
            return nil
        case .active(let entry):
            if await entry.session.isOpen {
                return entry
            }
            await evictIfSameToken(entry.token)
            return nil
        }
    }

    private func evictIfSameToken(_ token: UInt64) async {
        let evicted = state.withLock { state -> (session: any BrainSession, task: Task<Void, Never>?)? in
            guard let current = state.slot, current.token == token else { return nil }
            state.slot = nil
            let task = state.expiryTask
            state.expiryTask = nil
            return (current.session, task)
        }
        if let evicted {
            evicted.task?.cancel()
            await evicted.session.close()
        }
    }

    private func expireIfDue(token: UInt64) async {
        let expired = state.withLock { state -> (any BrainSession)? in
            guard let entry = state.slot, entry.token == token else { return nil }
            guard isExpired(entry, at: now()) else {
                state.expiryTask = nil
                return nil
            }
            state.slot = nil
            state.expiryTask = nil
            return entry.session
        }
        if let expired { await expired.close() }
    }

    @inline(__always)
    private func isExpired(_ entry: Entry, at current: ContinuousClock.Instant) -> Bool {
        entry.parkedAt.duration(to: current) >= ttl
    }

    @inline(__always)
    private static func keysMatch(_ entry: Entry, with key: WarmBrainSessionKey) -> Bool {
        if !entry.supportsPerTurnEffort, entry.key.taskEffort != key.taskEffort {
            return false
        }
        return entry.key.brain == key.brain && entry.key.instructions == key.instructions
    }
}
