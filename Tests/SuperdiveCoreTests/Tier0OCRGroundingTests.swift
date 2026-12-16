import CoreGraphics
import Foundation
@testable import SuperdiveCore
import Testing

private final class FakeScreenOCR: ScreenOCR, @unchecked Sendable {
    let lines = Locked<[ScreenTextLine]>([])
    let calls = Locked(0)

    init(_ initial: [ScreenTextLine] = []) {
        self.lines.set(initial)
    }

    func recognizeText(in frame: Frame) async -> [ScreenTextLine] {
        calls.mutate { $0 += 1 }
        return lines.get()
    }
}

@Suite("Tier 0 OCR Grounding in Pilot")
struct Tier0OCRGroundingTests {
    private func makePilot(
        ocr: (any ScreenOCR)?,
        plans: [Plan],
        configure: (inout PilotSettings) -> Void = { _ in }
    ) -> (pilot: Pilot, reflexes: ScriptedReflexes, hands: RecordingHands, ax: FakeAccessibility, guardian: FakeGuard, eyes: FakeEyes) {
        let eyes = FakeEyes()
        let ax = FakeAccessibility()
        let reflexes = ScriptedReflexes()
        let brain = ScriptedBrain(plans)
        let hands = RecordingHands()
        let guardian = FakeGuard()
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(40)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        let pilot = Pilot(
            ports: PilotPorts(
                eyes: eyes,
                accessibility: ax,
                reflexes: reflexes,
                brain: brain,
                hands: hands,
                guardian: guardian,
                apps: FakeApps(),
                ocr: ocr
            ),
            settings: settings
        )
        return (pilot, reflexes, hands, ax, guardian, eyes)
    }

    @Test func unambiguousOCRClickSkipsVisualReflexVerdict() async {
        let composeFrame = CGRect(x: 80, y: 120, width: 96, height: 32)
        let ocr = FakeScreenOCR([
            ScreenTextLine(text: "Compose", frame: composeFrame, confidence: 0.96),
            ScreenTextLine(text: "Inbox", frame: CGRect(x: 80, y: 180, width: 70, height: 24), confidence: 0.95),
        ])
        let plan = Plan(steps: [
            Step(kind: .click, target: "the Compose button", doneWhen: nil),
        ])
        let env = makePilot(ocr: ocr, plans: [plan])

        let outcome = await env.pilot.run("start a new email draft", origin: .typed)

        #expect(outcome == .done(nil))
        #expect(ocr.calls.get() == 1)
        #expect(env.reflexes.asks.get().isEmpty)
        let clickedPoint: CGPoint? = env.hands.actions.get().compactMap {
            if case .click(let point, _, _) = $0 { return point }
            return nil
        }.first
        #expect(clickedPoint == composeFrame.center)
    }

    @Test func ambiguousOCRFallsBackToVisualReflexes() async {
        let ocr = FakeScreenOCR([
            ScreenTextLine(text: "Archive", frame: CGRect(x: 100, y: 120, width: 80, height: 28), confidence: 0.95),
            ScreenTextLine(text: "Archive", frame: CGRect(x: 900, y: 620, width: 80, height: 28), confidence: 0.95),
        ])
        let plan = Plan(steps: [
            Step(kind: .click, target: "the Archive button", doneWhen: nil),
        ])
        let env = makePilot(ocr: ocr, plans: [plan])
        env.reflexes.verdictHandler.set { _, obs, _ in
            Verdict.found(obs, x: 0.1, y: 0.15)
        }

        let outcome = await env.pilot.run("archive this message thread", origin: .typed)

        #expect(outcome == .done(nil))
        #expect(ocr.calls.get() == 1)
        #expect(env.reflexes.asks.get().count >= 1)
    }

    @Test func disabledVisionOCRGoesStraightToReflexes() async {
        let ocr = FakeScreenOCR([
            ScreenTextLine(text: "Compose", frame: CGRect(x: 80, y: 120, width: 96, height: 32), confidence: 0.96),
        ])
        let plan = Plan(steps: [
            Step(kind: .click, target: "the Compose button", doneWhen: nil),
        ])
        let env = makePilot(ocr: ocr, plans: [plan]) { settings in
            settings.visionOCREnabled = false
        }
        env.reflexes.verdictHandler.set { _, obs, _ in
            Verdict.found(obs, x: 0.1, y: 0.15)
        }

        let outcome = await env.pilot.run("start a new email draft", origin: .typed)

        #expect(outcome == .done(nil))
        #expect(ocr.calls.get() == 0)
        #expect(env.reflexes.asks.get().count >= 1)
    }

    @Test func ocrClickOverSensitiveWindowStillRequiresExplicitConfirmation() async {
        let buttonFrame = CGRect(x: 200, y: 200, width: 90, height: 28)
        let ocr = FakeScreenOCR([
            ScreenTextLine(text: "Profiles", frame: buttonFrame, confidence: 0.97),
        ])
        let plan = Plan(steps: [
            Step(kind: .click, target: "the Profiles button", doneWhen: nil),
        ])
        let env = makePilot(ocr: ocr, plans: [plan])
        env.ax.windowOwnerAnswer.set { _ in "com.apple.Terminal" }
        env.guardian.answer.set(false)

        let outcome = await env.pilot.run("inspect terminal profiles panel", origin: .typed)

        #expect(env.guardian.modes.get() == [ConfirmMode.explicit])
        #expect(env.hands.actions.get().isEmpty)
        if case .stopped = outcome {
            // Expected decline.
        } else {
            Issue.record("Expected declined outcome, got \(outcome)")
        }
    }
}
