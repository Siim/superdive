import Foundation
import Synchronization
import Testing
import SuperdiveCore
import SuperdiveMac
@testable import superdive_cli

// The CLI's terminal pieces (`superdive run` and `listen`), and the app's `--trace` lines next to them.

/// Polls `condition` for up to two seconds.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

@Suite struct CLITerminalTests {
    /// Text to type shows as its length only, as `EventTrace` shows a typing step: in the app's `--trace` line, whose
    /// request may hold it, and in the CLI's plan and step lines.
    @MainActor
    @Test func traceAndCLILinesShowTextToTypeAsItsLengthOnly() {
        let session = HUDTestSession()
        session.request = "type my secret note in Notes"
        let sensors = EventTrace.sensors(hud: HUDModel(session: session, settings: SettingsStore()), session: session)
        #expect(sensors.contains(" | request <28 characters> | "))
        #expect(!sensors.contains("secret"))

        let step = Step(kind: .type, target: "the search field", text: "my secret note")
        #expect(EventText.line(.step(index: 1, step)) == "step 2: Type \"<14 characters>\" into the search field")
        #expect(EventText.line(.plan(Plan(steps: [Step(kind: .openApp, app: "Notes"), step])))
                == "plan: 1. Open Notes  2. Type \"<14 characters>\" into the search field")
    }

    /// While the terminal asks, typing the answer is no takeover but Esc×2 still stops the task; a task stopped meanwhile
    /// (Esc×2 or Ctrl-C) ends the question at once, declined even where silence would allow.
    @Test func aQuestionKeepsEscTwiceArmedAndEndsWhenItsTaskStops() async throws {
        let monitor = TakeoverMonitor()
        let guardian = TerminalGuard(lines: TerminalLines(), monitor: monitor)
        let asking = Task { await guardian.confirm(Step(kind: .click, target: "Delete"), mode: .countdown(.seconds(3))) }
        #expect(await eventually { monitor.passive }, "only Esc×2 counts while the answer is typed")
        asking.cancel()
        let ended = Mutex(false)
        Task {
            _ = await asking.value
            ended.withLock { $0 = true }
        }
        try #require(await eventually { ended.withLock { $0 } }, "the question waited for a line")
        #expect(await asking.value == false)
        #expect(!monitor.passive)
    }
}
