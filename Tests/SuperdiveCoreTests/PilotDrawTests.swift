import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct PilotDrawTests {
    @Test func drawCircleOnGroundedTargetEmitsDrawingWithoutClicking() async {
        let save = button(1, "Save", CGRect(x: 460, y: 280, width: 80, height: 32))
        let step = Step(kind: .draw, target: "the Save button", shape: .circle, label: "Click here", stepNumber: 1, timeout: 12)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.3) : .done(obs)
        }, plans: [Plan(reply: "Circled Save.", steps: [step])])
        rig.ax.elements.set([save])

        let outcome = await rig.run("circle the Save button")
        #expect(outcome == .done("Circled Save."))
        #expect(rig.hands.actions.get().isEmpty, "draw steps must never post actions to Hands")

        let drawings = rig.events.get().compactMap { if case .drawing(let d) = $0 { d } else { nil } }
        #expect(drawings.count == 1)
        #expect(drawings[0] == OverlayDrawing(
            shape: .circle,
            geometry: .rect(save.frame),
            label: "Click here",
            stepNumber: 1,
            timeout: .seconds(12)
        ))
    }

    @Test func drawArrowBetweenTwoGroundedTargets() async {
        let fileMenu = UIElement(id: 1, role: "AXMenuBarItem", label: "File", frame: CGRect(x: 60, y: 0, width: 40, height: 24))
        let saveButton = button(2, "Save", CGRect(x: 460, y: 280, width: 80, height: 32))
        let arrow = Step(kind: .draw, target: "the File menu in the menu bar", shape: .arrow,
                         toTarget: "the Save button", label: "Start here")
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.target?.contains("File") == true {
                return .found(obs, x: 0.08, y: 0.012)
            }
            if ask.target?.contains("Save") == true {
                return .found(obs, x: 0.5, y: 0.296)
            }
            return .done(obs)
        }, plans: [Plan(reply: "Drew an arrow from File to Save.", steps: [arrow])])
        rig.ax.elements.set([saveButton])
        rig.ax.find([fileMenu])

        let outcome = await rig.run("draw an arrow from the File menu to the Save button and label it start here")
        #expect(outcome == .done("Drew an arrow from File to Save."))
        #expect(rig.hands.actions.get().isEmpty)

        let drawings = rig.events.get().compactMap { if case .drawing(let d) = $0 { d } else { nil } }
        #expect(drawings == [OverlayDrawing(
            shape: .arrow,
            geometry: .arrow(from: fileMenu.frame, to: saveButton.frame),
            label: "Start here"
        )])
    }

    @Test func drawShapesAnchoredToScreenshotCoordinatesSkipJevAndNeverClick() async {
        let steps = [
            Step(kind: .draw, at: [0.125, 0.25, 0.375, 0.5], shape: .box, label: "Toolbar"),
            Step(kind: .draw, at: [0.25, 0.25], shape: .arrow, toAt: [0.75, 0.75], label: "Drag here"),
            Step(kind: .draw, path: [[0.125, 0.125], [0.25, 0.375], [0.5, 0.25]], shape: .path),
            Step(kind: .draw, at: [0.5, 0.5], shape: .text, label: "Check this setting"),
        ]
        let rig = PilotRig(plans: [Plan(reply: "Annotated the screen.", steps: steps)])

        let outcome = await rig.run("annotate the screen with a box, arrow, path and note")
        #expect(outcome == .done("Annotated the screen."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.reflexes.asks.get().isEmpty, "coordinate-anchored drawings need no Jev grounding")

        let drawings = rig.events.get().compactMap { if case .drawing(let d) = $0 { d } else { nil } }
        #expect(drawings.count == 4)
        #expect(drawings[0] == OverlayDrawing(
            shape: .box,
            geometry: .rect(CGRect(x: 125, y: 250, width: 250, height: 250)),
            label: "Toolbar"
        ))
        #expect(drawings[1] == OverlayDrawing(
            shape: .arrow,
            geometry: .arrow(from: CGRect(x: 238, y: 238, width: 24, height: 24),
                             to: CGRect(x: 738, y: 738, width: 24, height: 24)),
            label: "Drag here"
        ))
        #expect(drawings[2] == OverlayDrawing(
            shape: .path,
            geometry: .path([CGPoint(x: 125, y: 125), CGPoint(x: 250, y: 375), CGPoint(x: 500, y: 250)])
        ))
        #expect(drawings[3] == OverlayDrawing(
            shape: .text,
            geometry: .text(anchor: CGRect(x: 488, y: 488, width: 24, height: 24)),
            label: "Check this setting"
        ))
    }

    @Test func drawMissingTargetNeverScrollsOrClicks() async {
        let missing = Step(kind: .draw, target: "the nonexistent button", shape: .circle)
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.1) },
                           plans: [Plan(steps: [missing]), Plan(steps: [missing]), Plan(reply: "Couldn't see it.", steps: [])])
        _ = await rig.run("circle the nonexistent button")
        #expect(rig.hands.actions.get().isEmpty, "missing draw targets must never trigger scroll actions")
    }

    @Test func multiStepTeachLessonEmitsNumberedCirclesInTurnAndWaitsForUser() async {
        let steps = [
            Step(kind: .draw, target: "the File menu", doneWhen: "the File menu is open",
                 shape: .circle, label: "Open File", stepNumber: 1),
            Step(kind: .draw, target: "the Export item", doneWhen: "the Export sheet is open",
                 shape: .circle, label: "Choose Export", stepNumber: 2),
            Step(kind: .draw, target: "the Save button", doneWhen: "the file is saved",
                 shape: .circle, label: "Click Save", stepNumber: 3),
        ]
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                if ask.target?.contains("File") == true { return .found(obs, x: 0.1, y: 0.02) }
                if ask.target?.contains("Export") == true { return .found(obs, x: 0.12, y: 0.2) }
                return .found(obs, x: 0.6, y: 0.7)
            }
            return .done(obs, 0.95)
        }, plans: [Plan(reply: "All 3 steps complete!", steps: steps)])

        let outcome = await rig.run("teach me how to export in 3 steps")
        #expect(outcome == .done("All 3 steps complete!"))
        #expect(rig.hands.actions.get().isEmpty)

        let drawings = rig.events.get().compactMap { if case .drawing(let d) = $0 { d } else { nil } }
        #expect(drawings.map(\.stepNumber) == [1, 2, 3])
        #expect(drawings.map(\.shape) == [.circle, .circle, .circle])
        #expect(drawings.map(\.label) == ["Open File", "Choose Export", "Click Save"])
    }

    @Test func grammarClearTheDrawingsFastPathsAndEmitsClearDrawingsWithoutClicking() async {
        let rig = PilotRig()
        let outcome = await rig.run("clear the drawings")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().isEmpty, "Grammar fast path skips the Brain")
        #expect(rig.reflexes.asks.get().isEmpty)
        #expect(rig.events.get().contains(.clearDrawings))
    }

    @Test func clearDrawingsStepFromBrainClearsAndPreservesReply() async {
        let rig = PilotRig(plans: [Plan(reply: "Cleared the overlay.", steps: [Step(kind: .clearDrawings)])])
        let outcome = await rig.run("clean up everything you drew on screen")
        #expect(outcome == .done("Cleared the overlay."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.events.get().contains(.clearDrawings))
    }

    @Test func coordinateDrawWithoutScreenshotReplansWithoutActing() async {
        let step = Step(kind: .draw, at: [0.5, 0.5], shape: .circle)
        let rig = PilotRig(plans: [Plan(steps: [step]), Plan(reply: "No screen capture.", steps: [])])
        rig.eyes.failure.set(.permission("Screen Recording"))
        let outcome = await rig.run("draw a circle in the middle")
        #expect(outcome == .done("No screen capture."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "The drawing wasn't planned on a screenshot.")
    }
}
