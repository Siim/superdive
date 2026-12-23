import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// macOS's question, on screen once the Apple menu's command (or the key) has been used. It goes ahead by itself after a
/// minute, so what stays open here restarts the Mac.
private final class FakeSessionDialog: SessionDialog, @unchecked Sendable {
    let open = Locked<SessionEnd?>(nil)
    let answers = Locked<[Bool]>([])
    let looks = Locked(0)
    /// Runs while it looks.
    let onLook = Locked<@Sendable () async -> Void>({})

    func asks() async -> SessionEnd? {
        looks.mutate { $0 += 1 }
        await onLook.get()()
        return open.get()
    }

    /// Runs before each try to answer, with its number.
    let onAnswer = Locked<@Sendable (Int) async -> Void>({ _ in })
    private let tries = Locked(0)

    /// The question comes up for the first look after `gate` opens that isn't the one made at once with the no.
    func opensLate(_ end: SessionEnd, after gate: Gate) {
        onAnswer.set { [open] number in
            guard number == 2 else { return }
            await gate.wait()
            open.set(end)
        }
    }

    func answer(_ yes: Bool) async -> Bool {
        await onAnswer.get()(tries.mutate { $0 += 1; return $0 })
        guard open.get() != nil else { return false }
        answers.mutate { $0.append(yes) }
        open.set(nil)
        return true
    }
}

private struct EndRig {
    let ax = FakeAccessibility()
    let eyes = FakeEyes()
    let hands = RecordingHands()
    let guardian = FakeGuard()
    let dialog = FakeSessionDialog()
    let brain: ScriptedBrain
    let pilot: Pilot
    let events = Locked<[PilotEvent]>([])

    /// `asks`: macOS's question comes up once something is pressed.
    init(_ steps: [Step], label: String? = nil, owner: String? = "com.apple.finder", asks: SessionEnd? = nil, further: [Plan] = [], configure: (inout PilotSettings) -> Void = { _ in }) {
        brain = ScriptedBrain([Plan(reply: "Restarting.", steps: steps)] + further)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: readyReflexes(), brain: brain, hands: hands, guardian: guardian, apps: FakeApps(), sessionDialog: dialog),
                      settings: settings)
        if let label {
            ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: label, frame: CGRect(x: 450, y: 480, width: 100, height: 40), actions: ["AXPress"], ownerBundleID: owner)])
        }
        hands.onPerform.set { [dialog] action in
            // Only the first: a press on the dialog's own button is no new question.
            if let asks, dialog.looks.get() == 0 { dialog.open.set(asks) }
        }
        let events = self.events
        let stream = pilot.events
        Task { for await event in stream { events.mutate { $0.append(event) } } }
    }

    func run(_ request: String, origin: RequestOrigin = .typed) async -> Outcome { await pilot.run(request, origin: origin) }
}

private func click(_ target: String) -> Step { Step(kind: .click, target: target, risky: true) }

/// One restart, one card: the user's yes answers macOS's own question too, and their no takes it off the screen.
@Suite struct SessionDialogTests {
    @Test(arguments: [("restart my Mac", "Restart…", SessionEnd.restart), ("shut down the Mac", "Shut Down…", .shutDown), ("log me out", "Log Out Jane Appleseed…", .logOut)])
    func oneCardForOneRestart(request: String, label: String, end: SessionEnd) async {
        // Planned with the dialog's button, or with Return for it, or without either.
        for more in [[], [click("the \(end.button) button in the dialog")], [Step(kind: .key, keys: "return")]] {
            let rig = EndRig([click("\(label) in the Apple menu")] + more, label: label, asks: end)
            guard case .done = await rig.run(request) else { Issue.record("not done with \(more.count) more"); return }
            #expect(rig.guardian.modes.get() == [.explicit])
            #expect(rig.guardian.steps.get().first?.sessionEnd == end)
            #expect(rig.dialog.answers.get() == [true])
            #expect(rig.hands.actions.get().count == 1)
        }
    }

    @Test func byKeyToo() async {
        let rig = EndRig([Step(kind: .key, keys: "cmd+shift+q")], asks: .logOut)
        guard case .done = await rig.run("log me out") else { Issue.record("not done"); return }
        #expect(rig.guardian.modes.get() == [.explicit] && rig.guardian.steps.get().first?.sessionEnd == .logOut)
        #expect(rig.dialog.answers.get() == [true])
    }

    /// ⇧⌥⌘Q and an installer's own Restart button ask nothing more.
    @Test func withoutAQuestionNothingIsAnswered() async {
        let rig = EndRig([Step(kind: .key, keys: "cmd+shift+option+q")])
        _ = await rig.run("log me out at once")
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.dialog.answers.get().isEmpty)
        #expect(rig.hands.actions.get().count == 1)
    }

    /// The question is about something else than what the user said yes to: it isn't answered for them.
    @Test func anotherQuestionIsNotAnswered() async {
        let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…", asks: .shutDown) { $0.maxReplans = 0 }
        _ = await rig.run("restart my Mac")
        #expect(!rig.dialog.answers.get().contains(true))
    }

    @Test func aNoOnTheCardPressesNothing() async {
        let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…", asks: .restart)
        rig.guardian.answer.set(false)
        #expect(await rig.run("restart my Mac") == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get().isEmpty && rig.dialog.answers.get().isEmpty && rig.dialog.looks.get() == 0)
    }

    /// The button in macOS's question, with nothing said yes to before: it asks like any other, and a no cancels the question,
    /// which would go ahead by itself.
    @Test(arguments: [true, false]) func theQuestionsOwnButtonAsksWithoutACardBeforeIt(approves: Bool) async {
        for step in [click("the Restart button"), Step(kind: .key, keys: "return")] {
            let rig = EndRig([step], label: "Restart", owner: SessionEnd.asker)
            rig.ax.front.set(AppInfo(name: "loginwindow", bundleID: SessionEnd.asker, pid: 3))
            rig.eyes.app.set(rig.ax.front.get())
            rig.dialog.open.set(.restart)
            rig.guardian.answer.set(approves)
            _ = await rig.run("restart my Mac")
            #expect(rig.guardian.modes.get() == [.explicit], "\(step.kind)")
            #expect(rig.guardian.steps.get().first?.sessionEnd == .restart)
            #expect(rig.hands.actions.get().count == (approves ? 1 : 0))
            #expect(rig.dialog.answers.get() == (approves ? [] : [false]))
        }
    }

    /// Second thoughts while macOS's question is still on its way: stopped or corrected, it is cancelled.
    @Test func stoppingOrCorrectingCancelsTheQuestion() async {
        for corrects in [true, false] {
            let rig = EndRig([click("Restart… in the Apple menu"), Step(kind: .wait, text: "the Mac restarts")], label: "Restart…",
                             further: [Plan(reply: "OK.", steps: [])]) { $0.verifyTimeout = Starved.patience }
            let task = Task { await rig.run("restart my Mac") }
            #expect(await Starved.eventually { rig.dialog.looks.get() >= 2 })
            if corrects {
                #expect(await rig.pilot.steer("no, don't", origin: .typed))
                // It comes up just then.
                rig.dialog.open.set(.shutDown)
            } else {
                rig.dialog.open.set(.shutDown)
                await rig.pilot.stop()
            }
            _ = await task.value
            #expect(rig.dialog.answers.get() == [false], "corrects: \(corrects)")
        }
    }

    /// The no comes first and the question a moment later, when the task is over: it is still taken off the screen, as it would
    /// go ahead by itself.
    @Test func aQuestionThatComesUpAfterTheNoIsCancelledToo() async {
        for corrects in [true, false] {
            let rig = EndRig([click("Restart… in the Apple menu"), Step(kind: .wait, text: "the Mac restarts")], label: "Restart…",
                             further: [Plan(reply: "OK.", steps: [])]) { $0.verifyTimeout = Starved.patience }
            let over = Gate()
            rig.dialog.opensLate(.restart, after: over)
            let task = Task { await rig.run("restart my Mac") }
            #expect(await Starved.eventually { rig.dialog.looks.get() >= 1 })
            if corrects { #expect(await rig.pilot.steer("no, don't", origin: .typed)) } else { await rig.pilot.stop() }
            _ = await task.value
            #expect(rig.dialog.answers.get().isEmpty)
            over.open()
            #expect(await Starved.eventually { rig.dialog.answers.get() == [false] }, "corrects: \(corrects)")
        }
    }

    /// Stop cuts the press itself off, with the menu's command already on its way.
    @Test func aStopDuringThePressCancelsItToo() async {
        let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…")
        rig.hands.cuts.set([ActionInterrupted(partial: true)])
        rig.hands.onPerform.set { [pilot = rig.pilot] _ in Task { await pilot.stop() } }
        let over = Gate()
        rig.dialog.opensLate(.restart, after: over)
        _ = await rig.run("restart my Mac")
        #expect(rig.hands.actions.get().count == 1)
        over.open()
        #expect(await Starved.eventually { rig.dialog.answers.get() == [false] })
    }

    /// Stop, a takeover or a correction just as the question is found: it isn't answered with yes any more.
    @Test func aNoWhileItLooksIsInTime() async {
        for how in ["stop", "pause", "steer"] {
            let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…", asks: .restart, further: [Plan(reply: "OK.", steps: [])]) { $0.verifyTimeout = Starved.patience }
            rig.dialog.onLook.set { [pilot = rig.pilot] in
                switch how {
                case "stop": await pilot.stop()
                case "pause": await pilot.pause()
                default: _ = await pilot.steer("no, don't", origin: .typed)
                }
            }
            let task = Task { await rig.run("restart my Mac") }
            #expect(await Starved.eventually { rig.dialog.looks.get() >= 1 })
            if how == "pause" {
                try? await Task.sleep(for: .milliseconds(150))
                #expect(rig.dialog.answers.get().isEmpty)
                await rig.pilot.stop()
            }
            _ = await task.value
            #expect(await Starved.eventually { !rig.dialog.answers.get().isEmpty })
            #expect(rig.dialog.answers.get() == [false], "\(how)")
        }
    }

    /// Asked for again right after a Stop, the new question is one the user wants.
    @Test func aNewRestartIsNotCancelledForTheLastNo() async {
        let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…", further: [Plan(steps: [click("Restart… in the Apple menu")])]) { $0.verifyTimeout = Starved.patience }
        let first = Task { await rig.run("restart my Mac") }
        #expect(await Starved.eventually { rig.dialog.looks.get() >= 1 })
        await rig.pilot.stop()
        _ = await first.value
        let looks = rig.dialog.looks.get()
        let second = Task { await rig.run("restart my Mac now") }
        #expect(await Starved.eventually { rig.dialog.looks.get() > looks })
        rig.dialog.open.set(.restart)
        _ = await second.value
        #expect(rig.dialog.answers.get() == [true])
    }

    /// The user types to Superdive while the question is on its way: that may be "no, wait", so it isn't answered before they
    /// are done.
    @Test func typingToSuperdiveHoldsTheAnswer() async {
        for corrects in [true, false] {
            let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…", further: [Plan(reply: "OK.", steps: [])]) { $0.verifyTimeout = Starved.patience }
            let task = Task { await rig.run("restart my Mac") }
            #expect(await Starved.eventually { rig.dialog.looks.get() >= 1 })
            await rig.pilot.setHUDFocused(true)
            try? await Task.sleep(for: .milliseconds(150))
            rig.dialog.open.set(.restart)
            try? await Task.sleep(for: .milliseconds(150))
            #expect(rig.dialog.answers.get().isEmpty)
            if corrects { #expect(await rig.pilot.steer("no, wait", origin: .typed)) }
            await rig.pilot.setHUDFocused(false)
            _ = await task.value
            #expect(rig.dialog.answers.get() == [!corrects])
        }
    }

    /// While the user has the controls Superdive answers nothing for them.
    @Test func aTakeoverLeavesTheQuestionToTheUser() async {
        let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…") { $0.verifyTimeout = Starved.patience }
        let task = Task { await rig.run("restart my Mac") }
        #expect(await Starved.eventually { rig.dialog.looks.get() >= 1 })
        await rig.pilot.pause()
        try? await Task.sleep(for: .milliseconds(150))
        rig.dialog.open.set(.restart)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(rig.dialog.answers.get().isEmpty)
        await rig.pilot.resume()
        _ = await task.value
        #expect(rig.dialog.answers.get() == [true])
    }

    @Test func anotherTaskNeedsItsOwnYes() async {
        let rig = EndRig([click("Restart… in the Apple menu")], label: "Restart…", further: [Plan(steps: [click("the Restart button")])])
        _ = await rig.run("restart my Mac")
        rig.ax.elements.set([UIElement(id: 1, role: "AXButton", label: "Restart", frame: CGRect(x: 450, y: 480, width: 100, height: 40), actions: ["AXPress"], ownerBundleID: SessionEnd.asker)])
        _ = await rig.run("click the blue one")
        #expect(rig.guardian.modes.get() == [.explicit, .explicit])
    }

    @Test(arguments: [
        ("Restart", nil, SessionEnd.restart), ("Restart…", "Restart… in the Apple menu", .restart), ("Shut Down…", nil, .shutDown), ("Log Out Jane Appleseed…", nil, .logOut), ("Restart Now", nil, .restart),
        ("Install and Restart", nil, .restart), ("Restart Your Computer", nil, .restart), ("Reboot", nil, .restart), (nil, "Apple > Restart…", .restart), (nil, "the Shut Down button in the dialog", .shutDown),
        ("Neustart…", "Restart… in the Apple menu", .restart), ("Update and Restart", "the Install button", .restart),
        // However the button puts it, and however the plan describes it.
        ("Quit & Restart", nil, .restart), ("Save and Restart", nil, .restart), ("Restart Anyway", nil, .restart), ("Restart Without Saving", nil, .restart), ("Continue Without Restart", nil, nil),
        ("Restart in 59 seconds", nil, .restart), ("Download and Restart", nil, .restart), ("Restart to install macOS 26.3", nil, .restart), ("Restart Tonight", nil, nil), ("Restart Game", nil, nil),
        (nil, "the blue Restart button", .restart), (nil, "the Update and Restart button in Software Update", .restart), (nil, "the default Restart button", .restart),
        ("Taaskäivita", nil, .restart), ("Installi ja taaskäivita", nil, .restart), ("Taaskäivita hiljem", nil, nil), ("Taaskäivita mäng", nil, nil),
        ("Restart Later", "the Restart button", nil), ("Don't Restart", nil, nil), ("Restart Kernel", "Kernel > Restart Kernel", nil), ("Continue", "the Continue button to restart", nil),
        ("Scroll Down", nil, nil), ("Log In", nil, nil), ("Shut Down Virtual Machine", nil, nil), ("Zoom Out", nil, nil), ("Delete", "the Delete button", nil), (nil, nil, nil), ("Restarted 5 minutes ago", nil, nil),
    ] as [(String?, String?, SessionEnd?)])
    func whatEndsTheSession(label: String?, target: String?, end: SessionEnd?) {
        #expect(SessionEnd.of(label: label, target: target) == end)
        // The Apple menu is on no page, whatever is behind it.
        let isInAppleMenu = target?.contains("Apple") == true
        #expect(SessionEnd.of(label: label, target: target, onPage: true) == (isInAppleMenu ? end : nil))
    }

    @Test func theKeysThatLogOut() {
        #expect(SessionEnd.of(KeyChord(parsing: "cmd+shift+q")!) == .logOut)
        #expect(SessionEnd.of(KeyChord(parsing: "cmd+shift+option+q")!) == .logOut)
        for keys in ["cmd+q", "ctrl+cmd+q", "return", "cmd+shift+w"] { #expect(SessionEnd.of(KeyChord(parsing: keys)!) == nil, "\(keys)") }
    }

    /// The card's extra is the Pilot's: no plan can set it, and none is saved with it.
    @Test func thePlanCannotSayIt() throws {
        var step = click("the Restart button")
        step.sessionEnd = .restart
        let coded = try JSONEncoder().encode(step)
        #expect(!String(decoding: coded, as: UTF8.self).contains("restart\""))
        #expect(try JSONDecoder().decode(Step.self, from: coded).sessionEnd == nil)
    }
}
