import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// The Brain hears where the user is (the front window, the keyboard focus) and what the last tasks did, so a follow-up
/// ("make it shorter", "write a prompt here") needs no re-explaining. Live: in T3 Code the user had to say where they
/// were every time, and each request started from nothing.
@Suite struct PilotRecentTasksTests {
    static let finds = ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) }

    @Test func theBrainHearsTheFrontWindowAndTheKeyboardFocus() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "Nothing to do.", steps: [])])
        let promptBox = UIElement(id: 1, role: "AXTextArea", label: "Ask anything",
                                  frame: CGRect(x: 500, y: 800, width: 600, height: 40), ownerBundleID: "com.t3.code")
        rig.ax.windowTitle.set("Swift Mac App with Scribe v3 Pipeline")
        rig.ax.focused.set(promptBox)
        _ = await rig.run("write a prompt asking for a status update")
        let observation = rig.brain.requests.get().first?.observation
        #expect(observation?.window == "Swift Mac App with Scribe v3 Pipeline")
        #expect(observation?.focus?.label == "Ask anything")
    }

    @Test func theNextTaskHearsWhatTheLastOneDid() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Drafted it.", steps: [
                Step(kind: .click, target: "the New Message button", doneWhen: "a new message window is open"),
            ]),
            Plan(reply: "Nothing to do.", steps: []),
        ])
        rig.ax.windowTitle.set("Budget review")
        _ = await rig.run("write an email to Anna about moving the budget review")
        _ = await rig.run("make it shorter")
        let requests = rig.brain.requests.get()
        #expect(requests.first?.recent.isEmpty == true)
        let recap = requests.last?.recent.first
        #expect(requests.last?.recent.count == 1)
        #expect(recap?.request == "write an email to Anna about moving the budget review")
        #expect(recap?.outcome == "done")
        #expect(recap?.reply == "Drafted it.")
        #expect(recap?.steps == ["Click the New Message button"])
        #expect(recap?.window == "Budget review")
        #expect(recap.map { $0.secondsAgo < 5 } == true)
    }

    /// A task the user stopped (an OK declined) keeps no steps; one in a sensitive app (Terminal) keeps only what was
    /// asked and how it ended.
    @Test func aStoppedOrSensitiveTaskKeepsOnlyWhatWasAskedAndHowItEnded() async {
        let send = Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true)
        let declined = PilotRig(reflexes: Self.finds, plans: [Plan(steps: [send]), Plan(reply: "ok", steps: [])])
        declined.guardian.answer.set(false)
        _ = await declined.run("send the draft to the team")
        _ = await declined.run("what did I just ask")
        let stopped = declined.brain.requests.get().last?.recent.first
        #expect(stopped?.outcome == "stopped by the user")
        #expect(stopped?.steps == [])

        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Listed it.", steps: [Step(kind: .type, text: "ls ~/secrets\n")]),
            Plan(reply: "ok", steps: []),
        ])
        rig.eyes.app.set(terminal)
        rig.ax.front.set(terminal)
        _ = await rig.run("list my secrets folder in the terminal")
        _ = await rig.run("and the next one")
        let sensitive = rig.brain.requests.get().last?.recent.first
        #expect(sensitive?.request == "list my secrets folder in the terminal")
        #expect(sensitive?.steps == [])
        #expect(sensitive?.reply == nil)
    }

    @Test func onlyTheLastThreeInTenMinutesAreKeptAndALockForgetsThem() async {
        let rig = PilotRig(reflexes: Self.finds, plans: (0..<6).map { Plan(reply: "ok \($0)", steps: []) })
        for index in 1...4 { _ = await rig.run("question number \(index) for the brain") }
        _ = await rig.run("question number five for the brain")
        let recent = rig.brain.requests.get().last?.recent.map(\.request)
        #expect(recent == ["question number 2 for the brain", "question number 3 for the brain",
                           "question number 4 for the brain"])
        // Ten minutes on, none are left.
        #expect(await rig.pilot.recentTasks(now: .now + Pilot.recentWindow + .seconds(1)).isEmpty)

        await rig.pilot.forgetRecentTasks()
        _ = await rig.run("question number six for the brain")
        #expect(rig.brain.requests.get().last?.recent.isEmpty == true)
    }
}
