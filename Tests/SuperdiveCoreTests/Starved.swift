import Foundation
import Synchronization

/// Room for a starved test runner, for tests that race or measure the wall clock. SuperdiveMacTests shares this file.
///
/// Every test starts at once, in one process: any `await` can wait long for a thread, and one on the main actor for all
/// the others queued there. On PR #40's first run, on a 3-core runner, work that takes 100 ms finished almost a second
/// late (timed inside the test), and Pilots with a 150-200 ms time limit ran out of it before their first step; on a Mac
/// that builds three other things (`scripts/with-load.sh` reproduces it), a wait on the main actor took over 10 s.
/// Starvation makes things late by some amount rather than stretching every duration, so tests add to their numbers
/// instead of scaling them. Best is no clock at all: a gate, a clock of the test's own, or `eventually`. Where the clock is
/// the point:
/// - Nothing may hold a thread while it waits (a semaphore, `Thread.sleep`): all tasks share one per core, and one test that
///   held one stopped the others for 10 s on a 3-core runner. `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` leaves them a single
///   thread, so such a test hangs on any Mac.
/// - Waiting for something to happen polls for up to `patience`, so a slow runner only makes the wait longer, and
///   only a broken test waits the whole time.
/// - An upper bound on how long something took is `hang`, and the wrong ending it guards against takes `never` (a fake that
///   doesn't answer, a limit that must not be waited out). It costs nothing when all is well.
/// - A budget the right behavior has to finish inside while the test waits it out (a process timeout its output must beat, a
///   spare's lifetime) is at least `lag`. Only these take real time on a quiet Mac, and they take it side by side.
enum Starved {
    /// How late a starved runner may be. Some 2,000 tests start at once: on a Mac that builds other things meanwhile, tests
    /// that wait 3 s themselves took 15 s.
    static let lag: Duration = .seconds(10)
    /// How long to wait for something that should happen, or for a hang to show itself as one.
    static let patience: Duration = .seconds(60)
    /// Between a right ending within a few seconds, however late, and a wrong one that takes `never`.
    static let hang: Duration = .seconds(45)
    /// How long the wrong ending takes, in a test that tells it from the right one by the clock.
    static let never: Duration = .seconds(90)

    /// The processor time `work` takes on this thread, the least of `rounds`. Waiting for its turn doesn't count, so a limit
    /// on what something costs holds on a busy Mac as on a quiet one.
    static func cost(rounds: Int = 5, of work: () -> Void) -> Duration {
        (0..<rounds).map { _ in
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            work()
            return .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start))
        }.min() ?? .zero
    }

    /// Waits that ran out so far. After a few, something is broken rather than slow, and the rest get a shorter time: a
    /// broken build shows within minutes, not after a minute for each of its waits.
    private static let ranOut = Atomic(0)

    /// Polls `condition` until it holds or `limit` passes, and says whether it held.
    static func eventually(within limit: Duration = patience, isolation: isolated (any Actor)? = #isolation,
                           _ condition: () async -> Bool) async -> Bool {
        let limit = ranOut.load(ordering: .relaxed) < 10 ? limit : min(limit, .seconds(10))
        let deadline = ContinuousClock.now + limit
        while true {
            // Read before the look: the last one is never older than the deadline.
            let isLast = ContinuousClock.now >= deadline
            if await condition() { return true }
            if isLast {
                ranOut.add(1, ordering: .relaxed)
                return false
            }
            do { try await Task.sleep(for: .milliseconds(2)) } catch { return await condition() }
        }
    }
}
