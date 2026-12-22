import Foundation
import Synchronization
import Testing
import SuperdiveCore
import SuperdiveMac
@testable import superdive_cli

// The CLI's terminal pieces (`superdive run` and `listen`), and the app's `--trace` lines next to them.

/// Polls `condition` until it holds, or `Starved.patience` has passed.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    await Starved.eventually(condition)
}

@Suite struct CLITerminalTests {
    /// "superdive bench --help" started the bench, which looks at the screen and clicks.
    @Test func askingForHelpStartsNothing() {
        for command in ["point", "run", "listen", "bench", "bgcheck", "mcp"] {
            #expect(CLI.asksForHelp(command, ["--help"]) && CLI.asksForHelp(command, ["--samples", "2", "-h"]))
            #expect(!CLI.asksForHelp(command, []) && !CLI.asksForHelp(command, ["open the help menu", "--samples", "2"]))
        }
        #expect(!CLI.asksForHelp("eval", ["--help"]), "it lists its own options")
    }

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
        var typed = TypedTexts()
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
        var traced = TypedTexts(), printed = TypedTexts()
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
        var traced = TypedTexts(), printed = TypedTexts()
        let lines = events.map { EventTrace.line($0, typed: &traced) } + events.compactMap { EventText.line($0, typed: &printed) }
        for secret in ["Kalamaja", "4921", "line one", "secret two", "Hi Anna"] {
            #expect(!lines.contains { $0.localizedCaseInsensitiveContains(secret) }, "\(secret) in \(lines)")
        }
        #expect(lines.contains("note: The screen shows it now: the note reads <19 characters> <19 characters>"), "\(lines)")
    }

    /// A step may quote the text typed too (a wait's condition, a click's target, a said line), and so may a point's
    /// label: the plan, step and review lines and the annotation show it as its length only.
    @Test func stepsAndLabelsThatQuoteTheTextTypedShowItAsItsLengthOnly() {
        let wait = Step(kind: .wait, doneWhen: "the PIN field shows 4921")
        let click = Step(kind: .click, target: "the row reading 4921", risky: true)
        let events: [PilotEvent] = [
            .plan(Plan(steps: [Step(kind: .type, text: "4921"), wait, click, Step(kind: .say, text: "Your PIN 4921 is in")])),
            .step(index: 1, wait),
            .confirm(click),
            .annotation(CGRect(x: 10, y: 20, width: 300, height: 40), label: "Your PIN 4921 is in"),
            .drawing(OverlayDrawing(shape: .text, geometry: .text(anchor: CGRect(x: 10, y: 20, width: 24, height: 24)),
                                    label: "Your PIN 4921 is in")),
        ]
        var traced = TypedTexts(), printed = TypedTexts()
        let lines = events.map { EventTrace.line($0, typed: &traced) } + events.compactMap { EventText.line($0, typed: &printed) }
        #expect(!lines.contains { $0.contains("4921") }, "\(lines)")
        #expect(!lines.contains { $0.contains("Your PIN") && $0.contains("drawing") }, "\(lines)")
        #expect(lines.filter { $0 == "step 2: Wait until the PIN field shows <4 characters>" }.count == 2, "\(lines)")
    }

    /// The texts typed are the task's own: they last through its re-plans and a correction's run, and a later task's
    /// words show as they are, though an earlier task typed them (its PIN is a later order's number).
    @Test func aNewTaskStartsWithNoTypedText() {
        let events: [PilotEvent] = [
            .state(.routing), .plan(Plan(steps: [Step(kind: .type, text: "4921")])), .state(.acting),
            // A correction: the replaced run's outcome never reaches the log, and the corrected run plans again.
            .note("Correction: <9 characters>"), .state(.planning), .state(.routing), .state(.planning),
            .outcome(.failed("Couldn't finish: Waited too long for the PIN field shows 4921")), .state(.failed),
            // The next task.
            .state(.routing), .state(.planning), .outcome(.done("Order 4921 has shipped.")), .state(.done),
        ]
        var traced = TypedTexts(), printed = TypedTexts()
        let trace = events.map { EventTrace.line($0, typed: &traced) }
        let cli = events.compactMap { EventText.line($0, typed: &printed) }
        #expect(trace.contains("outcome FAILED: Couldn't finish: Waited too long for the PIN field shows <4 characters>"))
        #expect(cli.contains("FAILED: Couldn't finish: Waited too long for the PIN field shows <4 characters>"))
        #expect(trace.contains("outcome DONE: Order 4921 has shipped."), "\(trace)")
        #expect(cli.contains("DONE: Order 4921 has shipped."), "\(cli)")
    }

    /// A correction goes on with the task it corrects, however the events before it went: in the app, a task that starts
    /// paused never shows its `.routing` (`TaskWatch` holds it back), and the corrected run's comes after the last task's
    /// outcome. The text the task typed stays hidden.
    @Test func aCorrectionsRunIsNeverANewTask() {
        let wait = Step(kind: .wait, doneWhen: "the address field shows Kalamaja 12")
        let events: [PilotEvent] = [
            .state(.routing), .plan(Plan(steps: [Step(kind: .type, text: "4921")])), .outcome(.done(nil)), .state(.done),
            // The next task, paused as it starts: no `.routing`.
            .state(.paused), .plan(Plan(steps: [Step(kind: .type, text: "Kalamaja 12")])),
            // Corrected while paused.
            .note(TypedTexts.correctionNote("the other address")), .state(.planning), .state(.routing),
            .plan(Plan(steps: [wait])), .step(index: 0, wait),
            .outcome(.failed("Couldn't finish: the address field shows Kalamaja 12 didn't show")), .state(.failed),
        ]
        var traced = TypedTexts(), printed = TypedTexts()
        let lines = events.map { EventTrace.line($0, typed: &traced) } + events.compactMap { EventText.line($0, typed: &printed) }
        #expect(!lines.contains { $0.contains("Kalamaja") }, "\(lines)")
    }

    /// A task that starts paused shows no `.routing` (`TaskWatch` holds it back): its first plan starts it, so the text
    /// the last task typed (a PIN) doesn't hide its words (an order number).
    @Test func aTaskThatStartsPausedStartsWithNoTypedText() {
        let say = Step(kind: .say, text: "Order 4921 has shipped.")
        let events: [PilotEvent] = [
            .state(.routing), .plan(Plan(steps: [Step(kind: .type, text: "4921")])), .outcome(.done(nil)),
            .state(.done),
            // The next task, paused as it starts: no `.routing`.
            .state(.paused), .plan(Plan(reply: "Order 4921 has shipped.", steps: [say])), .step(index: 0, say),
            .reply("Order 4921 has shipped."), .outcome(.done("Order 4921 has shipped.")), .state(.done),
        ]
        var traced = TypedTexts(), printed = TypedTexts()
        let trace = events.map { EventTrace.line($0, typed: &traced) }
        let cli = events.compactMap { EventText.line($0, typed: &printed) }
        #expect(trace.contains("outcome DONE: Order 4921 has shipped."), "\(trace)")
        #expect(cli.contains("DONE: Order 4921 has shipped."), "\(cli)")
    }

    /// The question names the step as it is on a terminal, where the user reading it decides. Stdout sent to a file or
    /// a pipe gets only the kind of step and each of its texts as its length, in either question, even one asked before
    /// the printer has followed the plan that types "4921" (none is followed here).
    @Test func aQuestionShowsTheTextTypedOnlyOnATerminal() {
        let type = Step(kind: .type, target: "the PIN field", text: "4921", risky: true)
        let click = Step(kind: .click, target: "the row reading 4921", risky: true)
        let terminal = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: true)
        let redirected = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: false)
        func questions(_ guardian: TerminalGuard) -> [String] {
            [type, click].flatMap { step in
                [ConfirmMode.explicit, .countdown(.seconds(3))].map { guardian.question(step, mode: $0) }
            }
        }
        #expect(questions(terminal).allSatisfy { $0.contains("4921") }, "\(questions(terminal))")
        #expect(!questions(redirected).contains { $0.contains("4921") }, "\(questions(redirected))")
        #expect(questions(redirected) == [
            "\n  ⚠︎ Needs you: Type \"<4 characters>\" into <13 characters>\n    Allow? [y/N] ",
            "\n  ⚠︎ Going ahead in 3 s: Type \"<4 characters>\" into <13 characters>\n    Allow? [Y/n] ",
            "\n  ⚠︎ Needs you: Click <20 characters>\n    Allow? [y/N] ",
            "\n  ⚠︎ Going ahead in 3 s: Click <20 characters>\n    Allow? [Y/n] ",
        ])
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

    /// `--background` is a boolean switch (default off) that works before, after or between other flags and never eats
    /// the request text.
    @Test func cliParsesBackgroundFlagWithoutEatingRequest() {
        let off = Options(["in Calculator compute 12 times 7"])
        #expect(!off.background)
        #expect(off.text == "in Calculator compute 12 times 7")

        let leading = Options(["--background", "in Calculator compute 12 times 7"])
        #expect(leading.background)
        #expect(leading.text == "in Calculator compute 12 times 7")

        let trailing = Options(["in Calculator compute 12 times 7", "--background"])
        #expect(trailing.background)
        #expect(trailing.text == "in Calculator compute 12 times 7")

        let mixed = Options(["--brain", "codex", "--background", "--effort", "low", "in Calculator compute 12 times 7"])
        #expect(mixed.background)
        #expect(mixed.flags["brain"] == "codex")
        #expect(mixed.flags["effort"] == "low")
        #expect(mixed.text == "in Calculator compute 12 times 7")

        let explicitFalse = Options(["--background=false", "in Calculator compute 12 times 7"])
        #expect(!explicitFalse.background)
        #expect(explicitFalse.text == "in Calculator compute 12 times 7")

        let explicitTrue = Options(["--background=true", "in Calculator compute 12 times 7"])
        #expect(explicitTrue.background)
        #expect(explicitTrue.text == "in Calculator compute 12 times 7")
    }

    /// `TerminalGuard.allowForeground` formats a clear `[y/N]` question, redacts on non-interactive output, and defaults
    /// to declined when cancelled (never silently bringing an app forward).
    @Test func terminalGuardAllowForegroundAsksExplicitlyAndDefaultsToNoOnCancel() async throws {
        let terminal = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: true)
        let redirected = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: false)
        #expect(terminal.foregroundQuestion(app: "Calculator", reason: "dragging only works in front")
                == "\n  ⚠︎ This step needs Calculator in front: dragging only works in front.\n    Bring forward? [y/N] ")
        #expect(!redirected.foregroundQuestion(app: "Calculator", reason: "dragging only works in front").contains("Calculator"))

        let monitor = TakeoverMonitor()
        let guardian = TerminalGuard(lines: TerminalLines(), monitor: monitor)
        let asking = Task {
            await guardian.allowForeground(Step(kind: .rightClick, target: "the display"),
                                           app: "Calculator", reason: "a right-click opens a menu")
        }
        #expect(await eventually { monitor.passive })
        asking.cancel()
        #expect(await asking.value == false)
        #expect(!monitor.passive)
    }

    /// A hidden app is asked about like that too, and its name stays out of redirected output.
    @Test func terminalGuardAsksBeforeATaskSeesAHiddenApp() async throws {
        let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
        let terminal = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: true)
        let redirected = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: false)
        #expect(terminal.hiddenQuestion(HiddenAppInTheWay(app: signal, wanted: true))
                == "\n  ⚠︎ Signal is hidden from Superdive.\n    Allow it for this task? [y/N] ")
        #expect(terminal.hiddenQuestion(HiddenAppInTheWay(app: signal))
                == "\n  ⚠︎ Signal is in the way, and it is hidden from Superdive.\n    Allow it for this task? [y/N] ")
        #expect(!redirected.hiddenQuestion(HiddenAppInTheWay(app: signal)).contains("Signal"))

        let monitor = TakeoverMonitor()
        let guardian = TerminalGuard(lines: TerminalLines(), monitor: monitor)
        let asking = Task { await guardian.allowHidden(Step(kind: .openApp, app: "Signal"), HiddenAppInTheWay(app: signal)) }
        #expect(await eventually { monitor.passive })
        asking.cancel()
        #expect(await asking.value == false)
        #expect(!monitor.passive)
    }

    @Test func traceCLIAndTerminalGuardNeverLeakRawSensitiveData() {
        let rawCard = "4111 1111 1111 1111"
        let rawKey = ["sk-", "ant-", "api03-1234567890abcdef1234567890"].joined()
        let finding = SensitiveDataScanner.Finding(category: .cardNumber, maskedSnippet: "•••• 1111",
                                                   redactionTag: "[redacted card ••••1111]")
        let confirmStep = Step(kind: .type, target: "the message body",
                               text: "card [redacted card ••••1111]", sensitiveFindings: [finding])
        let events: [PilotEvent] = [
            .plan(Plan(steps: [Step(kind: .say, text: "Found key \(rawKey)")])),
            .confirm(confirmStep),
            .reply("Card \(rawCard) and key \(rawKey)"),
            .note("Saw \(rawKey) on screen"),
            .outcome(.done("Card \(rawCard)")),
            .outcome(.failed("Failed near \(rawKey)")),
        ]
        var traced = TypedTexts(), printed = TypedTexts()
        let lines = events.map { EventTrace.line($0, typed: &traced) } + events.compactMap { EventText.line($0, typed: &printed) }
        for line in lines {
            #expect(!line.contains(rawCard), "raw card leaked: \(line)")
            #expect(!line.contains(rawKey), "raw key leaked: \(line)")
        }
        #expect(lines.contains { $0.contains("[Sensitive: Card number (•••• 1111)]") }, "\(lines)")
        #expect(lines.contains("reply: Card [redacted card ••••1111] and key [redacted API key]"))
        #expect(lines.contains("» Card [redacted card ••••1111] and key [redacted API key]"))

        let terminal = TerminalGuard(lines: TerminalLines(), monitor: TakeoverMonitor(), interactive: true)
        let question = terminal.question(Step(kind: .type, text: "card \(rawCard)", sensitiveFindings: [finding]),
                                         mode: .explicit)
        #expect(!question.contains(rawCard), "\(question)")
        #expect(question.contains("Card number (•••• 1111)"), "\(question)")
    }

    @Test func brainTimingLinesMarkWarmAndColdSessions() {
        var typed = TypedTexts()
        let warm = EventText.line(.timing(Timing(.brain, firstStep: .milliseconds(410), turn: .milliseconds(890),
                                                 carriedSession: true)), typed: &typed)
        let cold = EventText.line(.timing(Timing(.brain, firstStep: .milliseconds(2_300), turn: .milliseconds(3_100),
                                                 carriedSession: false)), typed: &typed)
        #expect(warm == "  brain (warm): first step 410 ms · end 890 ms")
        #expect(cold == "  brain (cold): first step 2300 ms · end 3100 ms")
    }
}
