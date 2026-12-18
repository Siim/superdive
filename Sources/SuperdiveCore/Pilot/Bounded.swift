import Foundation
import Synchronization

/// Waits on work that should be quick but has no bound of its own, at most so long: the Pilot never sits on it.
enum Bounded {
    /// `body`'s result, or nil when `limit` passed first. `body` runs in a task of its own, cancelled when the limit
    /// passes and left to finish on its own, so the caller never waits on a call that doesn't return (cancellation
    /// isn't always heeded: a stream read, an OS call).
    static func value<T: Sendable>(within limit: Duration, _ body: @escaping @Sendable () async -> T) async -> T? {
        let work = Task { await body() }
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            Task {
                let value = await work.value
                if once.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(for: limit)
                if once.claim() {
                    work.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Whether `body` finished within `limit` (`value(within:_:)`).
    static func finished(within limit: Duration, _ body: @escaping @Sendable () async -> Void) async -> Bool {
        await value(within: limit) { await body(); return true } ?? false
    }

    /// Resumes a continuation once, whichever side gets there first.
    private final class Once: Sendable {
        private let claimed = Mutex(false)

        func claim() -> Bool {
            claimed.withLock { claimed in
                if claimed { return false }
                claimed = true
                return true
            }
        }
    }
}
