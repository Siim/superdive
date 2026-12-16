import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct PilotSpeculationTests {
    private static let partial = "select all of it and then send it"
    private static let send = Step(kind: .click, target: "the Send button", risky: true)

    /// Speculates on `partial` and waits until its turn has fully streamed into the buffer.
    private func speculate(_ rig: PilotRig, _ brain: StreamingBrain, _ partial: String = partial) async {
        await rig.pilot.prepare(partial)
        await brain.sessions.get().last?.turnFinished.wait()
        try? await Task.sleep(for: .milliseconds(10))
    }

    @Test func prepareNeverActsAsksOrEmits() async {
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .step(Self.send), .end(reply: "Sent.")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        #expect(await rig.pilot.isSpeculating)
        #expect(brain.requests.get().count == 1)
        #expect(brain.requests.get().first?.observation != nil)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.events.get().isEmpty)
        #expect(rig.reflexes.asks.get().isEmpty)
    }

    @Test func aMatchingRunAdoptsTheBufferedTurn() async {
        var send = Self.send
        send.doneWhen = "the message shows as sent"
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .step(send), .end(reply: "Sent.")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        let outcome = await rig.run("Select all of it and then send it.")
        #expect(outcome == .done("Sent."))
        // The buffered reply isn't shown when the turn is adopted: once, after the send step was seen to work.
        let events = rig.events.get()
        #expect(events.filter { if case .reply = $0 { true } else { false } } == [.reply("Sent.")])
        let shown = events.firstIndex(of: .reply("Sent.")), sent = events.firstIndex(of: .stepFinished(index: 1))
        #expect(shown != nil && sent != nil && shown! > sent!)
        #expect(brain.requests.get().count == 1)
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        #expect(rig.hands.actions.get().count == 2)
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.plans.last?.steps.count == 2)
        #expect(await !rig.pilot.isSpeculating)
    }

    @Test func aDifferentCommitDiscardsTheSpeculation() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .step(Self.send), .end()],
            [.step(keyStep("cmd+z")), .end()],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        _ = await rig.run("select all of it and then delete it")
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().first?.isClosed == true)
        #expect(brain.requests.get().count == 2)
        #expect(rig.hands.actions.get() == [pressed("cmd+z")])
        #expect(rig.guardian.modes.get().isEmpty)
    }

    @Test func aChangedFrontmostAppDiscardsTheSpeculation() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .step(Self.send), .end()],
            [.step(keyStep("cmd+z")), .end()],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        rig.ax.front.set(AppInfo(name: "Other", bundleID: "com.example.other", pid: 99))
        _ = await rig.run(Self.partial)
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().first?.isClosed == true)
        #expect(rig.hands.actions.get() == [pressed("cmd+z")])
    }

    @Test func anAdoptedTurnTypesOnlyWhereTheFocusWasWhenItWasPlanned() async {
        // Planned while the user spoke, with the message field in Anna's conversation focused. The app then moved the
        // focus to its search field, in the same window: neither the note nor a paste goes there, and the step re-plans.
        let message = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 400, y: 480, width: 200, height: 40))
        let search = UIElement(id: 2, role: "AXSearchField", label: "Search", frame: CGRect(x: 100, y: 40, width: 300, height: 24))
        for step in [Step(kind: .type, text: "running late, sorry"), keyStep("cmd+v")] {
            let brain = StreamingBrain([[.step(step), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            rig.ax.windowTitle.set("Anna Kask")
            rig.ax.focused.set(message)
            await speculate(rig, brain, "tell Anna I'm running late")
            rig.ax.focused.set(search)
            _ = await rig.run("tell Anna I'm running late")
            #expect(rig.hands.actions.get().isEmpty, "\(step.kind)")
            #expect(brain.requests.get().last?.replanReason == Pilot.driftedReason, "\(step.kind)")
        }
    }

    @Test func aNewPartialReplacesTheOldSpeculation() async {
        let brain = StreamingBrain([[.end()], [.end()]])
        let rig = PilotRig(brain: brain)
        await speculate(rig, brain)
        await speculate(rig, brain, Self.partial + " now")
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().first?.isClosed == true)
        #expect(brain.sessions.get().last?.isClosed == false)
        // The same text again keeps the running speculation.
        await rig.pilot.prepare(Self.partial + " now.")
        #expect(brain.opened == 2)
        await rig.pilot.stop()
        #expect(await !rig.pilot.isSpeculating)
    }

    /// The turn planned while the user spoke points at its target on the look it was planned on: adopted, that look
    /// maps the spot.
    @Test func anAdoptedSpeculationKeepsItsLookForBrainSpots() async {
        let pen = Step(kind: .click, target: "the Pen tool", at: [0.30, 0.10])
        let brain = StreamingBrain([[.step(pen), .end()]])
        // Jev can't box the tool; only the Brain's spot finds it.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .done(obs)
        }, brain: brain)
        rig.ax.elements.set([button(1, "Pen", CGRect(x: 290, y: 90, width: 20, height: 20))])
        let partial = "pick the pen tool and then draw"
        await speculate(rig, brain, partial)
        #expect(await rig.run(partial) == .done(nil))
        #expect(brain.requests.get().count == 1)
        #expect(rig.events.get().contains(.note("Planned while you spoke")))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 300, y: 100), button: .left, count: 1)])
        #expect(rig.events.get().contains(.note("Found Pen where the Brain pointed")))
    }

    @Test func shortPartialsAndGrammarCommandsAreNotSpeculated() async {
        let brain = StreamingBrain([])
        let rig = PilotRig(brain: brain)
        await rig.pilot.prepare("open Notes")
        await rig.pilot.prepare("click the Compose button")
        #expect(brain.opened == 0)
        #expect(await !rig.pilot.isSpeculating)
    }
}
