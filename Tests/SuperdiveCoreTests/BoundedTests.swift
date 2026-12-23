import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct BoundedTests {
    @Test func aQuickBodyGivesItsValue() async {
        let value = await Bounded.value(within: .seconds(2)) { 42 }
        #expect(value == 42)
        #expect(await Bounded.finished(within: .seconds(2)) {})
    }

    @Test func aBodyThatNeverReturnsIsLeftBehindAtTheLimit() async {
        // A call that ignores cancellation (a stream read, an OS call) never holds the caller past the limit.
        let started = ContinuousClock.now
        let value: Int? = await Bounded.value(within: .milliseconds(100)) {
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return 1
        }
        #expect(value == nil)
        // The body never returns, so coming back at all is the proof. The bound only leaves room for a busy Mac.
        #expect(started.duration(to: .now) < Starved.hang)
    }

    @Test func aSlowBodyIsCancelledAtTheLimit() async {
        let cancelled = Locked(false)
        let finished = await Bounded.finished(within: .milliseconds(50)) {
            do { try await Task.sleep(for: Starved.never) } catch { cancelled.set(true) }
        }
        #expect(!finished)
        _ = await Starved.eventually { cancelled.get() }
        #expect(cancelled.get())
    }
}
