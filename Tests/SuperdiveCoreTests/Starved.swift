import Foundation

/// Room for a starved test runner, for tests that race or measure the wall clock. SuperdiveMacTests shares this file.
///
/// CI runs every test at once, in one process, on a 3-core runner, so any `await` can wait a long time for a thread.
/// On PR #40's first run, work that takes 100 ms finished almost a second late (timed inside the test), and Pilots
/// with a 150-200 ms time limit ran out of it before their first step. `taskpolicy -b swift test` (efficiency cores
/// only) reproduces this locally. Starvation makes things late by a fixed amount rather than stretching every
/// duration, so tests add `lag` to their numbers instead of scaling them:
/// - A budget the right behavior has to finish inside (a time limit the first step must beat, a process timeout its
///   output must beat) is at least `lag`. Only these cost time locally.
/// - An upper bound on how long something took is the right ending plus `lag`. The wrong ending the bound guards
///   against must lie beyond it, so the bound still separates the two, and a watchdog or rescue lies further out.
/// - Waiting for something to happen polls for up to `patience`, so a slow runner only makes the wait longer, and
///   only a broken test waits the whole time.
enum Starved {
    private static let isCI = ProcessInfo.processInfo.environment["CI"] != nil
    /// How late a starved runner may be: 3 s locally, on a Mac that builds something else meanwhile, and 4 s on 3-core
    /// GitHub Actions runners. Some 2,000 tests start at once.
    static let lag: Duration = isCI ? .seconds(4) : .seconds(3)
    /// How long to wait for something that should happen, or for a hang to show itself as one.
    static let patience: Duration = isCI ? .seconds(15) : .seconds(10)

    /// Polls `condition` until it holds or `limit` passes, and says whether it held.
    static func eventually(within limit: Duration = patience, isolation: isolated (any Actor)? = #isolation,
                           _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(2)) } catch { return condition() }
        }
        return true
    }
}
