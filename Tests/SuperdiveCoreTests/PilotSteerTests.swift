import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Polls `condition` until it holds, or `Starved.patience` has passed.
private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async -> Bool {
    await Starved.eventually(condition)
}

@Suite struct PilotSteerTests {
    private let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 77)
    private let editor = UIElement(id: 10, role: "AXTextArea", label: "Note Body",
                                   frame: CGRect(x: 100, y: 100, width: 400, height: 300),
                                   ownerBundleID: "com.apple.Notes")

    private func pausedEvents(in events: [PilotEvent]) -> [PilotEvent] {
        events.filter { if case .state(.paused) = $0 { true } else { false } }
    }

    private func notes(in events: [PilotEvent]) -> [String] {
        events.compactMap { if case .note(let text) = $0 { text } else { nil } }
    }

    @Test func steersAtNextStepBoundaryWithoutPausingAndKeepsSessionOpen() async {
        let step0Ran = Gate()
        let allowStep0Finish = Gate()
        let brain = StreamingBrain([
            [
                .step(Step(kind: .openApp, app: "Notes")),
                .step(Step(kind: .type, text: "stale text that must never fire")),
                .end(),
            ],
            [
                .step(Step(kind: .type, text: "goodbye world")),
                .end(reply: "Typed goodbye world."),
            ],
        ])
        let rig = PilotRig(brain: brain)
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)
        // Pause during settle after step 0 so we steer cleanly while step 0 is in flight.
        rig.eyes.onSettle.set { [step0Ran, allowStep0Finish] in
            if !step0Ran.isOpen {
                step0Ran.open()
                await allowStep0Finish.wait()
            }
        }

        let runTask = Task { await rig.run("Open Notes and write hello") }
        await step0Ran.wait()
        let correction = "actually write secret-code-9991"
        #expect(await rig.pilot.steer(correction))
        allowStep0Finish.open()

        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(pausedEvents(in: rig.events.get()).isEmpty, "steering must never enter .paused")
        #expect(brain.opened == 1, "the open Brain session stays alive across live steering")
        #expect(rig.hands.actions.get() == [.openApp("Notes"), .type("goodbye world", into: nil)],
                "step 0 finishes and stale step 1 never fires")

        let requests = brain.requests.get()
        #expect(requests.count == 2)
        let second = requests[1]
        #expect(second.task.contains("Task: Open Notes and write hello"))
        #expect(second.task.contains("Already done (don't do these again unless a correction asks): Open Notes"))
        #expect(second.task.contains("Correction (follow this where it differs from the task): \(correction)"))
        #expect(second.replanReason == Pilot.steeredReason)
        #expect(second.history.map(\.text).contains("Done: Open Notes"))
        #expect(second.history.map(\.text).contains("User correction: \(correction)"))

        let emittedNotes = notes(in: rig.events.get())
        #expect(emittedNotes.contains(TypedTexts.correctionNote(correction)))
        #expect(emittedNotes.contains("Re-planning: \(Pilot.steeredReason)"))
        #expect(emittedNotes.contains("Plan updated"))
        #expect(emittedNotes.allSatisfy { !$0.contains("secret-code-9991") && !$0.contains(correction) },
                "raw correction words never leak into Pilot .note events")

        let recaps = await rig.pilot.recentTasks()
        #expect(recaps.last?.request == "Open Notes and write hello (then: \(correction))")
    }

    @Test func steeringOnLastStepPreventsPrematureDoneAndReplans() async {
        let step0Ran = Gate()
        let allowStep0Finish = Gate()
        let brain = ScriptedBrain([
            Plan(steps: [Step(kind: .key, keys: "cmd+n")]),
        ])
        let rig = PilotRig(brain: brain)
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)
        rig.eyes.onSettle.set { [step0Ran, allowStep0Finish] in
            if !step0Ran.isOpen {
                step0Ran.open()
                await allowStep0Finish.wait()
            }
        }

        // Single-step Grammar fast path ("open Notes"): steering during it prevents early completion.
        let runTask = Task { await rig.run("open Notes") }
        await step0Ran.wait()
        #expect(await rig.pilot.steer("and start a new note"))
        allowStep0Finish.open()

        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(pausedEvents(in: rig.events.get()).isEmpty)
        #expect(rig.hands.actions.get() == [.openApp("Notes"), .keys(KeyChord(modifiers: [.command], key: "n"))])
        let request = brain.requests.get().first
        #expect(request?.task.contains("Task: open Notes") == true)
        #expect(request?.task.contains("Already done (don't do these again unless a correction asks): Open Notes") == true)
        #expect(request?.task.contains("Correction (follow this where it differs from the task): and start a new note") == true)
    }

    @Test func steeringWhileWaitingForStreamingTurnWakesImmediatelyWithoutClosingSession() async {
        let waitingForBrain = Gate()
        let stallForever = Gate()
        let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 88)
        let brain = StreamingBrain([
            [.mark(waitingForBrain), .hold(stallForever), .step(Step(kind: .type, text: "never")), .end()],
            [.step(Step(kind: .openApp, app: "Safari")), .end()],
        ])
        let rig = PilotRig(brain: brain)
        rig.ax.front.set(safari)
        rig.eyes.app.set(safari)

        let runTask = Task { await rig.run("Draft a long email") }
        await waitingForBrain.wait()
        #expect(await rig.pilot.steer("open Safari instead"))

        let outcome = await runTask.value
        stallForever.open()
        #expect(outcome == .done(nil))
        #expect(pausedEvents(in: rig.events.get()).isEmpty)
        #expect(brain.opened == 1, "cancelling a live turn for a steer keeps the warm Brain session open")
        #expect(rig.hands.actions.get() == [.openApp("Safari")])
        #expect(brain.requests.get().count == 2)
        #expect(brain.requests.get()[1].task.contains("open Safari instead"))
    }

    @Test func multipleQueuedSteersApplyTogetherWithoutSpendingMaxReplans() async {
        let step0Ran = Gate()
        let allowStep0Finish = Gate()
        let rig = PilotRig(plans: [
            Plan(steps: [Step(kind: .openApp, app: "Notes"), Step(kind: .type, text: "old")]),
            Plan(steps: [Step(kind: .type, text: "final")]),
        ]) { settings in
            // Steering must never consume the failure replan budget.
            settings.maxReplans = 0
        }
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)
        rig.eyes.onSettle.set { [step0Ran, allowStep0Finish] in
            if !step0Ran.isOpen {
                step0Ran.open()
                await allowStep0Finish.wait()
            }
        }

        let runTask = Task { await rig.run("Open Notes and write a memo") }
        await step0Ran.wait()
        #expect(await rig.pilot.steer("keep it brief"))
        #expect(await rig.pilot.steer("sign it Siim"))
        allowStep0Finish.open()

        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(pausedEvents(in: rig.events.get()).isEmpty)
        let secondTask = rig.brain.requests.get()[1].task
        let firstRange = secondTask.range(of: "keep it brief")
        let secondRange = secondTask.range(of: "sign it Siim")
        #expect(firstRange != nil && secondRange != nil && firstRange!.lowerBound < secondRange!.lowerBound)
        #expect(rig.hands.actions.get() == [.openApp("Notes"), .type("final", into: nil)])
    }

    @Test func postSteerRiskyStepAlwaysRequiresExplicitApproval() async {
        let step0Ran = Gate()
        let allowStep0Finish = Gate()
        let sendButton = button(1, "Send", CGRect(x: 450, y: 450, width: 100, height: 40))
        let reflexes = ScriptedReflexes { _, obs, _ in Verdict.found(obs, x: 0.5, y: 0.47, risk: 0.9) }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Step(kind: .openApp, app: "Notes"), Step(kind: .type, text: "stale")]),
            Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)]),
        ]) { settings in
            settings.approval = .countdown(seconds: 8)
        }
        rig.ax.front.set(notes)
        rig.ax.elements.set([sendButton])
        rig.eyes.app.set(notes)
        rig.eyes.onSettle.set { [step0Ran, allowStep0Finish] in
            if !step0Ran.isOpen {
                step0Ran.open()
                await allowStep0Finish.wait()
            }
        }

        let runTask = Task { await rig.run("Open Notes and draft message") }
        await step0Ran.wait()
        #expect(await rig.pilot.steer("click Send instead"))
        allowStep0Finish.open()

        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit],
                "once the user steered the run, nothing goes ahead by itself")
        #expect(pausedEvents(in: rig.events.get()).isEmpty)
    }

    @Test func steerReturnsFalseWhenIdleBlankPausedOrConfirming() async {
        let rig = PilotRig(plans: [Plan(steps: [Step(kind: .openApp, app: "Notes")])])
        #expect(await rig.pilot.steer("change it") == false, "idle")

        let paused = PilotRig(plans: [Plan(steps: [Step(kind: .openApp, app: "Notes")])])
        paused.ax.front.set(notes)
        paused.eyes.app.set(notes)
        let enteredStep = Gate()
        let releaseSettle = Gate()
        paused.eyes.onSettle.set { [enteredStep, releaseSettle] in
            enteredStep.open()
            await releaseSettle.wait()
        }
        let pausedTask = Task { await paused.run("Open Notes") }
        await enteredStep.wait()
        #expect(await paused.pilot.steer("   \n  ") == false, "blank steer rejected")
        await paused.pilot.pause()
        #expect(await paused.pilot.steer("something") == false, "paused task rejects live steer")
        releaseSettle.open()
        await paused.pilot.stop()
        _ = await pausedTask.value

        // Confirming rejects live steer so the caller falls back to replacing the review cleanly.
        let confirmEntered = Gate()
        let releaseConfirm = Gate()
        final class BlockingGuard: ActionGuard, @unchecked Sendable {
            let entered: Gate
            let release: Gate
            init(entered: Gate, release: Gate) { self.entered = entered; self.release = release }
            func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
                entered.open()
                await release.wait()
                return false
            }
        }
        let blocking = BlockingGuard(entered: confirmEntered, release: releaseConfirm)
        let ports = PilotPorts(eyes: FakeEyes(), accessibility: FakeAccessibility(), reflexes: ScriptedReflexes(),
                               brain: ScriptedBrain([Plan(steps: [Step(kind: .key, keys: "cmd+backspace", risky: true)])]),
                               hands: RecordingHands(), guardian: blocking, apps: FakeApps())
        let confirmingPilot = Pilot(ports: ports)
        let confirmTask = Task { await confirmingPilot.run("Delete it") }
        await confirmEntered.wait()
        #expect(await confirmingPilot.steer("never mind") == false, "review card open rejects live steer")
        releaseConfirm.open()
        _ = await confirmTask.value
    }

    @Test func keepFocusAutomaticHoldsTypeAndKeyWhileNonTypingStepsContinue() async {
        let composeButton = button(1, "Compose", CGRect(x: 450, y: 450, width: 100, height: 40))
        let reflexes = ScriptedReflexes { _, obs, _ in Verdict.found(obs, x: 0.5, y: 0.47) }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [
                Step(kind: .scroll, direction: .down),
                Step(kind: .click, target: "the Compose button"),
                Step(kind: .type, text: "hello after focus"),
                Step(kind: .key, keys: "cmd+s"),
            ]),
        ]) { settings in
            settings.keepFocus = .automatic
        }
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.ax.elements.set([composeButton])
        rig.eyes.app.set(notes)

        await rig.pilot.setHUDFocused(true)
        let runTask = Task { await rig.run("Scroll down in the note, click Compose, type hello and save") }

        // Both steps that leave the keyboard where it is (`scroll`, and a `click` in the app in front) must run while HUD holds focus.
        let nonTypingRan = await waitUntil { rig.hands.actions.get().count >= 2 }
        #expect(nonTypingRan)
        // Give the Pilot plenty of time to reach step 2 (`type`); it must hold without firing or pausing.
        try? await Task.sleep(for: .milliseconds(80))
        #expect(rig.hands.actions.get().count == 2,
                "type and key steps must wait while HUD holds focus under KeepFocusMode.automatic")
        #expect(pausedEvents(in: rig.events.get()).isEmpty, "holding keyboard steps never pauses the task")

        // Yielding HUD focus without steering lets the held `type` and `key` steps flush cleanly.
        await rig.pilot.setHUDFocused(false)
        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(pausedEvents(in: rig.events.get()).isEmpty)
        let actions = rig.hands.actions.get()
        #expect(actions.count == 4)
        #expect(actions[2] == .type("hello after focus", into: nil))
        #expect(actions[3] == .keys(KeyChord(modifiers: [.command], key: "s")))
    }

    @Test func steeringWhileKeyboardStepIsHeldDropsStaleTypingAndReplansCleanly() async {
        let rig = PilotRig(plans: [
            Plan(steps: [
                Step(kind: .scroll, direction: .down),
                Step(kind: .type, text: "stale text"),
            ]),
            Plan(steps: [
                Step(kind: .type, text: "corrected text"),
            ]),
        ]) { settings in
            settings.keepFocus = .automatic
        }
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)

        await rig.pilot.setHUDFocused(true)
        let runTask = Task { await rig.run("Scroll down and type a draft") }

        // Step 0 (`scroll`) runs while HUD has focus; step 1 (`type "stale text"`) holds.
        let opened = await waitUntil { rig.hands.actions.get().count == 1 }
        #expect(opened)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(rig.hands.actions.get().count == 1, "stale type step is held")

        // Steer BEFORE releasing HUD focus (matching HUDModel.submitDraft order).
        #expect(await rig.pilot.steer("type corrected text instead"))
        // Wait briefly to confirm the new type step also waits until HUD actually yields focus.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.hands.actions.get().count == 1,
                "new plan's type step waits until HUD yields focus back to target app")

        await rig.pilot.setHUDFocused(false)
        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(pausedEvents(in: rig.events.get()).isEmpty)
        #expect(Array(rig.hands.actions.get().dropFirst()) == [.type("corrected text", into: nil)],
                "zero keystroke crossover and stale typing never fires")
    }

    /// The target is found and nothing holds the step any more: a correction that comes now is still in time, wherever before
    /// the action it lands. On a busy Mac that is long enough for a person, and what they took back happened all the same.
    @Test(arguments: [Step(kind: .click, target: "the New button"), Step(kind: .openApp, app: "Safari"),
                      Step(kind: .scroll, direction: .up)])
    func aCorrectionRightBeforeTheActionIsInTime(step: Step) async {
        var landed = 0
        for look in 1...40 {
            let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [step]), Plan(steps: [Step(kind: .scroll, direction: .down)])])
            rig.ax.elements.set([button(1, "New", CGRect(x: 450, y: 450, width: 100, height: 100))])
            let looks = Locked(0), inTime = Locked(false)
            rig.ax.onFrontmost.set {
                // The Pilot asks what is in front all along the way: at its `look`th question since the plan, the user speaks up.
                guard rig.brain.requests.get().count == 1, rig.hands.actions.get().isEmpty,
                      looks.mutate({ $0 += 1; return $0 }) == look else { return }
                inTime.set(await rig.pilot.steer("no, just scroll down", origin: .typed))
            }
            _ = await rig.run("compare it with the page", origin: .typed)
            guard inTime.get() else { break }
            landed += 1
            let actions = rig.hands.actions.get()
            #expect(actions.count == 1 && actions.allSatisfy { if case .scroll(.down, _, _) = $0 { true } else { false } },
                    "corrected at look \(look): \(actions)")
        }
        #expect(landed > 0)
    }

    @Test func keepFocusOffDoesNotHoldKeyboardSteps() async {
        let rig = PilotRig(plans: [
            Plan(steps: [Step(kind: .type, text: "fires right away")]),
        ]) { settings in
            settings.keepFocus = .off
        }
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)

        await rig.pilot.setHUDFocused(true)
        let outcome = await rig.run("Add a note entry")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.type("fires right away", into: nil)])
    }

    @Test func stopCancelsHeldKeyboardStepImmediately() async {
        let rig = PilotRig(plans: [
            Plan(steps: [Step(kind: .type, text: "never")]),
        ]) { settings in
            settings.keepFocus = .automatic
        }
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)

        await rig.pilot.setHUDFocused(true)
        let runTask = Task { await rig.run("Add a line to the document") }
        let reachedStep = await waitUntil {
            rig.events.get().contains { if case .step(0, _) = $0 { true } else { false } }
        }
        #expect(reachedStep)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(rig.hands.actions.get().isEmpty)

        await rig.pilot.stop()
        let outcome = await runTask.value
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func hudFocusHoldTimeDoesNotCountAgainstTimeLimit() async {
        let limit = Starved.never
        let rig = PilotRig(plans: [
            Plan(steps: [Step(kind: .type, text: "still in time")]),
        ]) { settings in
            settings.keepFocus = .automatic
            settings.timeLimit = limit
        }
        rig.ax.front.set(notes)
        rig.ax.focused.set(editor)
        rig.eyes.app.set(notes)

        await rig.pilot.setHUDFocused(true)
        let runTask = Task { await rig.run("Compose a quick line") }
        #expect(await Starved.eventually { await rig.pilot.waitingForHUDFocus })
        // Longer than `timeLimit`, while the HUD holds the focus.
        rig.advance(by: limit + .milliseconds(250))
        await rig.pilot.setHUDFocused(false)
        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.type("still in time", into: nil)])
    }

    @Test func steeringInSensitiveAppKeepsRecapBareAndStillAsksExplicitly() async throws {
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 99)
        let step0Ran = Gate()
        let allowStep0Finish = Gate()
        let rig = PilotRig(plans: [
            Plan(steps: [Step(kind: .openApp, app: "Terminal"), Step(kind: .type, text: "echo old")]),
            Plan(steps: [Step(kind: .type, text: "echo new")]),
        ]) { settings in
            settings.approval = .countdown(seconds: 8)
        }
        rig.ax.front.set(terminal)
        rig.eyes.app.set(terminal)
        rig.eyes.onSettle.set { [step0Ran, allowStep0Finish] in
            if !step0Ran.isOpen {
                step0Ran.open()
                await allowStep0Finish.wait()
            }
        }

        let runTask = Task { await rig.run("Open Terminal and echo old") }
        await step0Ran.wait()
        #expect(await rig.pilot.steer("echo new instead"))
        allowStep0Finish.open()

        let outcome = await runTask.value
        #expect(outcome == .done(nil))
        #expect(rig.guardian.modes.get().allSatisfy { $0 == .explicit })
        let recent = await rig.pilot.recentTasks()
        let recap = try #require(recent.last)
        #expect(recap.app == nil)
        #expect(recap.steps.isEmpty)
        #expect(recap.reply == nil)
    }
}
