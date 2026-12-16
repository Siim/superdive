import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// The Brain hears where the user is (the front window, the keyboard focus) and what the last tasks did, so a follow-up
/// ("make it shorter", "write a prompt here") needs no re-explaining. Live: in T3 Code the user had to say where they
/// were every time, and each request started from nothing.
@Suite struct PilotRecentTasksTests {
    static let find: @Sendable (ReflexAsk, Observation, Int) async -> Verdict = { ask, obs, _ in
        ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
    }
    static let finds = ScriptedReflexes(find)
    static let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
    static let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 9)
    static let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 11)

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

    /// The steps that worked are the ones that acted: a say step's words may be a claim the screen never confirmed.
    @Test func theNextTaskHearsWhatTheLastOneDid() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Drafted it.", steps: [
                Step(kind: .click, target: "the New Message button", doneWhen: "a new message window is open"),
                Step(kind: .say, text: "The email to Anna is sent."),
            ]),
            Plan(reply: "Nothing to do.", steps: []),
        ])
        rig.ax.windowTitle.set("Budget review")
        _ = await rig.run("write an email to Anna about moving the budget review")
        _ = await rig.run("make it shorter")
        let requests = rig.brain.requests.get()
        #expect(requests.first?.recent.isEmpty == true)
        #expect(requests.last?.recent.count == 1)
        let recap = requests.last?.recent.first
        #expect(recap?.request == "write an email to Anna about moving the budget review")
        #expect(recap?.outcome == "done")
        #expect(recap?.reply == "The email to Anna is sent.", "the reply the user was shown")
        #expect(recap?.steps == ["Click the New Message button"])
        #expect(recap?.window == "Budget review")
        #expect(recap.map { $0.secondsAgo < 5 } == true)
    }

    /// A task the user stopped keeps no steps, even ones that worked before the OK was declined.
    @Test func aStoppedTaskKeepsNoSteps() async {
        let declined = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [
                Step(kind: .click, target: "the Draft button", doneWhen: "a draft is open"),
                Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true),
            ]),
            Plan(reply: "ok", steps: []),
        ])
        declined.guardian.answer.set(false)
        _ = await declined.run("send the draft to the team")
        #expect(declined.hands.actions.get().count == 1)
        _ = await declined.run("what did I just ask")
        let stopped = declined.brain.requests.get().last?.recent.first
        #expect(stopped?.outcome == "stopped by the user")
        #expect(stopped?.steps == [])
        #expect(stopped?.reply == nil)
    }

    /// A task in a sensitive app (Terminal) keeps only what was asked and a bare outcome: its app, window, reply,
    /// steps and failure reason may all quote what was typed there.
    @Test func aSensitiveTaskKeepsOnlyWhatWasAskedAndABareOutcome() async {
        let rig = PilotRig(reflexes: ScriptedReflexes(Self.find), plans: [
            Plan(reply: "Listed it.", steps: [Step(kind: .type, text: "ls ~/secrets\n")]),
            Plan(steps: [Step(kind: .click, target: "the Run hunter2 button", doneWhen: "hunter2 ran")]),
            Plan(reply: "ok", steps: []),
            Plan(reply: "ok", steps: []),
        ]) { $0.maxReplans = 0 }
        rig.eyes.app.set(Self.terminal)
        rig.ax.front.set(Self.terminal)
        rig.ax.windowTitle.set("~/secrets — zsh")
        _ = await rig.run("list my secrets folder in the terminal")
        // Its doneWhen never shows: the reason quotes the step ("Did \"Click the Run hunter2 button\", but …").
        rig.reflexes.verdictHandler.set { _, obs, _ in .found(obs, x: 0.5, y: 0.5) }
        guard case .failed(let reason) = await rig.run("run hunter2 in the terminal") else {
            Issue.record("the second run should fail")
            return
        }
        #expect(reason.contains("hunter2"))
        rig.reflexes.verdictHandler.set(Self.find)
        _ = await rig.run("and the next one")
        let recent = rig.brain.requests.get().last?.recent.map { recap in
            var bare = recap
            bare.secondsAgo = 0
            return bare
        }
        let expected = [
            TaskRecap(request: "list my secrets folder in the terminal", outcome: "done"),
            TaskRecap(request: "run hunter2 in the terminal", outcome: "failed"),
        ]
        #expect(recent == expected)
    }

    /// A task that was in a sensitive app at any look is kept bare, wherever it ended and though nothing there asked
    /// for an OK.
    @Test func aTaskThatWasInASensitiveAppIsKeptBareWhereverItEnded() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Looked it up: it was hunter2.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        rig.ax.front.set(Self.terminal)
        rig.eyes.app.set(Self.safari)
        _ = await rig.run("look up what my last command was in the browser")
        _ = await rig.run("and the next one")
        let recap = rig.brain.requests.get().last?.recent.first
        #expect(recap?.request == "look up what my last command was in the browser")
        #expect(recap?.reply == nil)
        #expect(recap?.app == nil)
    }

    /// A correction is one task with the run it replaced, in the user's words (never the done steps its request lists,
    /// which may quote what was typed), and as sensitive as either run. The replaced run is gone as the correction
    /// starts: its Brain doesn't hear of it as another task, and a lock meanwhile can't undo the sensitivity.
    @Test func aCorrectionIsOneTaskInTheUsersWordsAsSensitiveAsTheRunItReplaced() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true)]),
            Plan(reply: "Sent it to Mark.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        rig.eyes.app.set(Self.terminal)
        rig.ax.front.set(Self.terminal)
        rig.guardian.answer.set(false)
        _ = await rig.pilot.run("send it", task: 1)
        rig.eyes.app.set(Self.notes)
        rig.ax.front.set(Self.notes)
        rig.guardian.answer.set(true)
        let correction = "Task: send it\nAlready done (don't do these again unless a correction asks): Type \"hunter2\"\n"
            + "Correction (follow this where it differs from the task): send it to Mark"
        _ = await rig.pilot.run(correction, asked: "send it (then: send it to Mark)", task: 1)
        _ = await rig.run("what next")
        let requests = rig.brain.requests.get()
        #expect(requests.count == 3)
        #expect(requests.dropFirst().first?.recent.isEmpty == true)
        let recent = requests.last?.recent
        #expect(recent?.count == 1)
        #expect(recent?.first?.request == "send it (then: send it to Mark)")
        #expect(recent?.first?.outcome == "done")
        #expect(recent?.first?.reply == nil)
        #expect(recent?.first?.app == nil)

        // One task stopped, another corrected before it ever ran: two tasks.
        let separate = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)]),
            Plan(reply: "ok", steps: []), Plan(reply: "ok", steps: []),
        ])
        separate.guardian.answer.set(false)
        _ = await separate.pilot.run("send it", task: 1)
        separate.guardian.answer.set(true)
        _ = await separate.pilot.run("open my notes, the work ones", asked: "open my notes (then: the work ones)", task: 2)
        _ = await separate.run("what next")
        #expect(separate.brain.requests.get().last?.recent.map(\.request) == [
            "send it", "open my notes (then: the work ones)",
        ])
    }

    @Test func onlyTheLastThreeInTenMinutesAreKeptAndALockForgetsThem() async {
        let rig = PilotRig(reflexes: Self.finds, plans: (0..<8).map { Plan(reply: "ok \($0)", steps: []) })
        for index in 1...4 { _ = await rig.run("question number \(index) for the brain") }
        _ = await rig.run("question number five for the brain")
        #expect(rig.brain.requests.get().last?.recent.map(\.request) == [
            "question number 2 for the brain", "question number 3 for the brain", "question number 4 for the brain",
        ])
        // A lock forgets them all, at once.
        #expect(await rig.pilot.recentTasks().count == 3)
        await rig.pilot.forgetRecentTasks()
        #expect(await rig.pilot.recentTasks().isEmpty)
        _ = await rig.run("question number six for the brain")
        #expect(rig.brain.requests.get().last?.recent.isEmpty == true)
        // Ten minutes on, none are left.
        _ = await rig.run("question number seven for the brain")
        #expect(await rig.pilot.recentTasks().count == 2)
        #expect(await rig.pilot.recentTasks(now: .now + Pilot.recentWindow + .seconds(1)).isEmpty)
    }

    /// A turn planned ahead while the user spoke heard of the earlier tasks: a lock drops it too.
    @Test func aLockDropsATurnPlannedAheadThatHeardOfThem() async {
        let brain = StreamingBrain([[.end(reply: "ok")], [.end(reply: "ok")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        _ = await rig.run("write a haiku about the sea")
        await rig.pilot.prepare("and another about the hills")
        await brain.sessions.get().last?.turnFinished.wait()
        #expect(await rig.pilot.isSpeculating)
        #expect(brain.requests.get().last?.recent.count == 1)
        await rig.pilot.forgetRecentTasks()
        #expect(await !rig.pilot.isSpeculating)
    }
}
