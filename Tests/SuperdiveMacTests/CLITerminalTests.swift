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
        var typed: Set<String> = []
        #expect(EventText.line(.step(index: 1, step), typed: &typed) == "step 2: Type \"<14 characters>\" into the search field")
        #expect(EventText.line(.plan(Plan(steps: [Step(kind: .openApp, app: "Notes"), step])), typed: &typed)
                == "plan: 1. Open Notes  2. Type \"<14 characters>\" into the search field")
    }

    /// A done condition may quote the text typed: the failure reason and notes that carry it show that text as its length
    /// only, in the app's `--trace` line and the CLI's, once a plan typing it went by (its contingencies' typing too).
    @Test func failureReasonsAndNotesShowTypedTextAsItsLengthOnly() {
        let pin = Contingency(when: "a PIN prompt is open", steps: [Step(kind: .type, text: "4921")])
        let plan = Plan(steps: [Step(kind: .type, target: "the field", text: "Secret\n", doneWhen: "the field contains secret",
                                     unless: [pin])])
        let failed = PilotEvent.outcome(.failed(
            "Couldn't finish: Typed into the field, but \"the field contains secret\" didn't show (outcome unknown)."))
        let note = PilotEvent.note("The screen shows it now: the PIN field shows 4921")
        var traced: Set<String> = [], printed: Set<String> = []
        let trace = [PilotEvent.plan(plan), failed, note].map { EventTrace.line($0, typed: &traced) }
        let cli = [PilotEvent.plan(plan), failed, note].compactMap { EventText.line($0, typed: &printed) }
        #expect(trace[1] == "outcome FAILED: Couldn't finish: Typed into the field, but \"the field contains <7 characters>\" "
                + "didn't show (outcome unknown).")
        #expect(cli[1] == "FAILED: Couldn't finish: Typed into the field, but \"the field contains <7 characters>\" "
                + "didn't show (outcome unknown).")
        #expect(trace[2] == "note: The screen shows it now: the PIN field shows <4 characters>")
        #expect(cli[2] == "  (The screen shows it now: the PIN field shows <4 characters>)")
    }

    /// However a line quotes the text typed (without its closing period, one clause of it, its lines run together), and
    /// whichever line it is (a failure, a note, the reply, the label of a target found), it shows as its length only.
    @Test func typedTextShowsAsItsLengthOnlyHoweverALineQuotesIt() {
        let plan = Plan(steps: [
            Step(kind: .type, target: "the message field", text: "Meet me at Kalamaja 12.\n"),
            Step(kind: .type, text: "Hi Anna, my PIN is 4921"),
            Step(kind: .type, text: "line one\nsecret two"),
        ])
        let events: [PilotEvent] = [
            .plan(plan),
            .outcome(.failed("Couldn't finish: Did \"Click Send\", but \"the chat shows Meet me at Kalamaja 12\" didn't happen.")),
            .note("The screen shows it now: the message ending in \"my PIN is 4921\" was sent"),
            .note("The screen shows it now: the note reads line one secret two"),
            .reply("Told Anna: meet me at Kalamaja 12."),
            .outcome(.done("Sent \"my PIN is 4921\".")),
            .target(CGRect(x: 10, y: 20, width: 300, height: 40), label: "Hi Anna"),
        ]
        var traced: Set<String> = [], printed: Set<String> = []
        let lines = events.map { EventTrace.line($0, typed: &traced) } + events.compactMap { EventText.line($0, typed: &printed) }
        for secret in ["Kalamaja", "4921", "line one", "secret two", "Hi Anna"] {
            #expect(!lines.contains { $0.localizedCaseInsensitiveContains(secret) }, "\(secret) in \(lines)")
        }
        #expect(lines.contains("note: The screen shows it now: the note reads <19 characters> <19 characters>"), "\(lines)")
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
