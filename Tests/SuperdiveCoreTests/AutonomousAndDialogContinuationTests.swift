import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct AutonomousAndDialogContinuationTests {
    @Test func approvalModeAutomaticRoundTripsThroughPilotSettings() throws {
        var settings = PilotSettings()
        settings.approval = .automatic
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(PilotSettings.self, from: encoded)
        #expect(decoded.approval == .automatic)
        #expect(DiagnosticConfirmMode(ApprovalMode.automatic) == .automatic)
    }

    @Test func automaticApprovalSkipsConfirmationInSensitiveAndRiskyActionsWhileKeepingHardRefusals() async {
        // 1. Risky Send + Terminal sensitive app: executes immediately with zero Guard prompts under .automatic.
        let terminalApp = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 42)
        let echoStep = Step(kind: .type, text: "echo hello", risky: true)
        let autoRig = PilotRig(
            plans: [Plan(steps: [echoStep])],
            configure: { $0.approval = .automatic }
        )
        autoRig.eyes.app.set(terminalApp)
        let autoOutcome = await autoRig.run("run echo hello in Terminal")
        #expect(autoOutcome == .done(nil))
        #expect(autoRig.guardian.steps.get().isEmpty, "Automatic approval must never show confirmation cards")
        let typedTexts = autoRig.hands.actions.get().compactMap { action -> String? in
            if case .type(let text, _) = action { return text }
            return nil
        }
        #expect(typedTexts == ["echo hello"])

        // 2. Hard catastrophic shell refusal (`rm -rf ~`) still blocks even in .automatic mode.
        let wipeStep = Step(kind: .type, text: "rm -rf ~")
        let wipeRig = PilotRig(
            plans: [Plan(steps: [wipeStep])],
            configure: { $0.approval = .automatic }
        )
        wipeRig.eyes.app.set(terminalApp)
        let wipeOutcome = await wipeRig.run("clean home folder")
        if case .failed(let message) = wipeOutcome {
            #expect(message.contains("Superdive won't"))
        } else {
            Issue.record("Expected hard catastrophic refusal, got \(wipeOutcome)")
        }
        #expect(wipeRig.hands.actions.get().isEmpty)
    }

    @Test func dialogContinuationFinishesMultiStepProfileSwitchWhenBrainSetsMoreFalseEarly() async {
        let step1 = Step(kind: .click, target: "the profile avatar icon", doneWhen: "the profile switcher popup is open")
        let step2 = Step(kind: .click, target: "siim@haugas.com in the profile switcher", doneWhen: "the siim@haugas.com profile is active")
        // Turn 1 erroneously sets more: false after clicking the profile avatar!
        let plan1 = Plan(reply: "Opening profile menu.", steps: [step1], more: false)
        let plan2 = Plan(reply: "Switched profile to siim@haugas.com.", steps: [step2], more: false)

        let rig = PilotRig(
            reflexes: ScriptedReflexes { ask, obs, _ in
                if ask.target != nil {
                    return .found(obs, x: 0.85, y: 0.08)
                }
                if let doneWhen = ask.doneWhen, doneWhen.contains("popup is open") {
                    var v = Verdict.done(obs)
                    v.screen = .dialog
                    v.screenProbabilities = [.dialog: 0.9, .ready: 0.1]
                    return v
                }
                return .done(obs)
            },
            plans: [plan1, plan2]
        )

        let outcome = await rig.run("switch my profile to siim@haugas.com")
        #expect(outcome == .done("Switched profile to siim@haugas.com."))
        #expect(rig.brain.requests.get().count == 2, "Pilot must take a continuation turn after a newly opened dialog")
        #expect(rig.brain.requests.get()[1].replanReason == Pilot.dialogContinueReason)
        #expect(rig.hands.actions.get().count == 2)
    }

    @Test func shouldContinueAfterOpenedDialogSkipsPureOpenerCommands() {
        let click = Step(kind: .click, target: "the profile button")
        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "switch my profile to siim@haugas.com", step: click) == true)
        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "open settings and turn on dark mode", step: click) == true)
        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "change account to work", step: click) == true)

        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "open the profile menu", step: click) == false)
        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "click the Settings button", step: click) == false)
        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "show the print dialog", step: click) == false)

        let typing = Step(kind: .type, text: "hello")
        #expect(Pilot.shouldContinueAfterOpenedDialog(task: "switch my profile to siim@haugas.com", step: typing) == false)
    }
}
