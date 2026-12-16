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
        let evicted = state.withLock { state -> (any BrainSession)? in
            state.expiryTask?.cancel()
            state.expiryTask = nil
            let session = state.slot?.session
            state.slot = nil
            return session
        }
        if let evicted {
            Task { await evicted.close() }
        }
    }

    /// Whether an unexpired warm session is currently held. Prunes and closes an expired session first.
    public var hasSession: Bool {
        get async {
            await prune()
            return state.withLock { $0.slot != nil }
        }
    }

    /// Whether an unexpired warm session matching `key` is currently held, without taking or evicting it.
    public func matches(_ key: WarmBrainSessionKey) async -> Bool {
        await prune()
        return state.withLock { state in
            guard let slot = state.slot else { return false }
            return Self.keysMatch(slot, with: key)
        }
    }

    /// The parked session's `taskEffort` if an unexpired session matching `brain` and `instructions` is held,
    /// without taking or evicting it. Sessions with `supportsPerTurnEffort == true` always report `nil`.
    public func matchingEffort(brain: BrainSessionFingerprint, instructions: String?) async -> String?? {
        await prune()
        return state.withLock { state in
            guard let slot = state.slot,
                  slot.key.brain == brain,
                  slot.key.instructions == instructions else { return nil }
            return .some(slot.session.supportsPerTurnEffort ? nil : slot.key.taskEffort)
        }
    }

    /// The parked session's effective `taskEffort` and per-turn effort capability if an unexpired session matching
    /// `brain` and `instructions` is held, without taking or evicting it.
    public func matchingSession(brain: BrainSessionFingerprint,
                                instructions: String?) async -> (taskEffort: String?, supportsPerTurnEffort: Bool)? {
        await prune()
        return state.withLock { state in
            guard let slot = state.slot,
                  slot.key.brain == brain,
                  slot.key.instructions == instructions else { return nil }
            let perTurn = slot.session.supportsPerTurnEffort
            return (perTurn ? nil : slot.key.taskEffort, perTurn)
        }
    }

    /// Parks `session` under `key` for up to `ttl`. Any previously parked session is closed immediately.
    /// If `ttl <= .zero`, `!session.supportsWarmCarryOver`, or `await !session.isOpen`, closes `session` (and any
    /// previous slot) instead of parking it.
    public func store(_ session: any BrainSession, key: WarmBrainSessionKey) async {
        guard ttl > .zero, session.supportsWarmCarryOver, await session.isOpen else {
            await session.close()
            await clear()
            return
        }
        var storedKey = key
        if session.supportsPerTurnEffort {
            storedKey.taskEffort = nil
        }
        let parkedAt = now()
        let ttl = self.ttl
        let replaced = state.withLock { state -> (any BrainSession)? in
            let previous = state.slot?.session
            state.expiryTask?.cancel()
            state.nextToken &+= 1
            let token = state.nextToken
            state.slot = Entry(token: token, session: session, key: storedKey, parkedAt: parkedAt)
            state.expiryTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: ttl, clock: .continuous)
                } catch {
                    return
                }
                await self?.expireIfDue(token: token)
            }
            return previous
        }
        if let replaced { await replaced.close() }
    }

    /// Takes the parked session if it is unexpired, matches `key`, and is still open.
    /// An expired, incompatible, or dead parked session is closed and discarded immediately, returning nil.
    public func take(matching key: WarmBrainSessionKey) async -> (any BrainSession)? {
        let taken = state.withLock { state -> (entry: Entry, usable: Bool)? in
            guard let entry = state.slot else { return nil }
            state.slot = nil
            state.expiryTask?.cancel()
            state.expiryTask = nil
            let usable = !isExpired(entry, at: now()) && Self.keysMatch(entry, with: key)
            return (entry, usable)
        }
        guard let taken else { return nil }
        guard taken.usable, await taken.entry.session.isOpen else {
            await taken.entry.session.close()
            return nil
        }
        return taken.entry.session
    }

    /// Closes and discards the parked session if its idle TTL has elapsed.
    public func prune() async {
        let expired = state.withLock { state -> (any BrainSession)? in
            guard let entry = state.slot, isExpired(entry, at: now()) else { return nil }
            state.slot = nil
            state.expiryTask?.cancel()
            state.expiryTask = nil
            return entry.session
        }
        if let expired { await expired.close() }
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
        state.withLock { state -> (any BrainSession)? in
            state.expiryTask?.cancel()
            state.expiryTask = nil
            let session = state.slot?.session
            state.slot = nil
            return session
        }
    }

    private func expireIfDue(token: UInt64) async {
        let expired = state.withLock { state -> (any BrainSession)? in
            guard let entry = state.slot, entry.token == token, isExpired(entry, at: now()) else { return nil }
            state.slot = nil
            state.expiryTask = nil
            return entry.session
        }
        if let expired { await expired.close() }
    }

    private func isExpired(_ entry: Entry, at current: ContinuousClock.Instant) -> Bool {
        entry.parkedAt.duration(to: current) >= ttl
    }

    private static func keysMatch(_ entry: Entry, with key: WarmBrainSessionKey) -> Bool {
        guard entry.key.brain == key.brain, entry.key.instructions == key.instructions else { return false }
        if entry.session.supportsPerTurnEffort { return true }
        return entry.key.taskEffort == key.taskEffort
    }
}
