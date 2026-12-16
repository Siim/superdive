import CoreGraphics
import Foundation
import Testing
import enum SuperdiveCore.DrawingGeometry
import enum SuperdiveCore.DrawingShape
import struct SuperdiveCore.OverlayDrawing
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Step
import struct SuperdiveCore.TypedTexts

@Suite struct AppOverlayDrawingTests {
    static let display = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @MainActor
    @Test func managesMultiplePersistentDrawingsAndIndividualDismissal() {
        let model = OverlayModel()
        var avoided: [CGRect] = []
        model.onTarget = { avoided.append($0) }

        let circle = OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 100, y: 100, width: 60, height: 30)),
                                    label: "Step 1", stepNumber: 1)
        let arrow = OverlayDrawing(shape: .arrow,
                                   geometry: .arrow(from: CGRect(x: 60, y: 0, width: 40, height: 24),
                                                    to: CGRect(x: 460, y: 280, width: 80, height: 32)),
                                   label: "Start here")
        let note = OverlayDrawing(shape: .text, geometry: .text(anchor: CGRect(x: 700, y: 400, width: 24, height: 24)),
                                  label: "Remember to save")

        model.apply(.drawing(circle))
        model.apply(.drawing(arrow))
        model.apply(.drawing(note))

        #expect(!model.isEmpty)
        #expect(model.drawings.count == 3)
        #expect(model.drawings.map(\.drawing) == [circle, arrow, note])
        #expect(avoided.count == 3)

        // New steps, task completion, and transient clear() preserve persistent drawings.
        model.apply(.step(index: 0, Step(kind: .say, text: "hi")))
        model.apply(.state(.done))
        model.clear()
        #expect(model.drawings.count == 3)

        // Hover X removes ONLY that one drawing.
        let arrowID = model.drawings[1].id
        model.setHovered(drawingID: arrowID)
        #expect(model.hoveredDrawingID == arrowID)
        model.dismissDrawing(id: arrowID)
        #expect(model.hoveredDrawingID == nil)
        #expect(model.drawings.map(\.drawing) == [circle, note])

        // `clear_drawings` command clears all remaining drawings.
        model.apply(.clearDrawings)
        #expect(model.drawings.isEmpty)
        #expect(model.isEmpty)
    }

    @MainActor
    @Test func teachRingAnnotationRemainsVisibleDuringWaitingState() {
        let model = OverlayModel()
        let ringRect = CGRect(x: 200, y: 150, width: 100, height: 80)
        model.apply(.annotation(ringRect, label: "Your turn — click Dark"))
        #expect(model.annotation?.shown == true)

        // Pilot emits `.state(.waiting)` immediately after `.annotation` while waiting for the user to act.
        model.apply(.state(.waiting))
        #expect(model.annotation?.shown == true)
        #expect(model.annotation?.rect == ringRect)
        #expect(model.annotation?.label == "Your turn — click Dark")

        // Moving to the next step or failing fades the teach ring.
        model.apply(.state(.failed))
        #expect(model.annotation?.shown == false)
    }

    @MainActor
    @Test func sessionEndClearsAllPersistentDrawings() {
        let session = HUDTestSession()
        let hud = HUDModel(session: session, settings: SettingsStore())
        let overlay = OverlayModel()
        hud.onReset = { overlay.clear() }
        hud.onSessionEnd = { overlay.clearAll() }

        hud.openSession()
        overlay.apply(.drawing(OverlayDrawing(shape: .box, geometry: .rect(CGRect(x: 200, y: 200, width: 100, height: 40)))))
        #expect(overlay.drawings.count == 1)

        // Dismissing HUD does not erase persistent drawings.
        hud.dismiss()
        #expect(overlay.drawings.count == 1)

        // Closing the session clears everything.
        hud.closeSession()
        #expect(overlay.drawings.isEmpty)
        #expect(overlay.isEmpty)
    }

    @MainActor
    @Test func perDrawingTimeoutExpiresOnlyThatDrawing() async {
        let model = OverlayModel()
        let transient = OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 100, y: 100, width: 40, height: 40)),
                                       label: "Temporary", timeout: .milliseconds(40))
        let persistent = OverlayDrawing(shape: .text, geometry: .text(anchor: CGRect(x: 300, y: 300, width: 24, height: 24)),
                                        label: "Stays put")
        model.apply(.drawing(transient))
        model.apply(.drawing(persistent))
        #expect(model.drawings.count == 2)

        for _ in 0..<40 where model.drawings.count > 1 {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(model.drawings.count == 1)
        #expect(model.drawings[0].drawing == persistent)
    }

    @MainActor
    @Test func numberedTeachCirclesOrderAndHUDTeachState() {
        let session = HUDTestSession()
        let hud = HUDModel(session: session, settings: SettingsStore())
        let overlay = OverlayModel()
        var watch = TaskWatch()

        let lesson = Plan(steps: [
            Step(kind: .draw, target: "the File menu", doneWhen: "File menu open", shape: .circle, label: "Open File", stepNumber: 1),
            Step(kind: .draw, target: "Export", doneWhen: "Export sheet open", shape: .circle, label: "Click Export", stepNumber: 2),
            Step(kind: .draw, target: "Save", doneWhen: "Saved", shape: .circle, label: "Click Save", stepNumber: 3),
        ])
        let events: [PilotEvent] = [
            .state(.acting),
            .plan(lesson),
            .step(index: 0, lesson.steps[0]),
            .drawing(OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 60, y: 4, width: 40, height: 22)),
                                    label: "Open File", stepNumber: 1)),
        ]
        for event in events {
            _ = watch.passes(event)
            hud.apply(event)
            overlay.apply(event)
        }
        #expect(watch.teaching, "a draw teach step lets the user act without triggering takeover")
        #expect(hud.teachLabel == "Open File")
        #expect(hud.hasAnnotation)

        // Moving to step 2 keeps pointer free while locating, then displays numbered circle #2.
        let step2 = PilotEvent.step(index: 1, lesson.steps[1])
        _ = watch.passes(step2)
        hud.apply(step2)
        overlay.apply(step2)
        #expect(watch.pointerFree)
        #expect(overlay.drawings.count == 1)

        let draw2 = PilotEvent.drawing(OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 80, y: 120, width: 120, height: 24)),
                                                      label: "Click Export", stepNumber: 2))
        let draw3 = PilotEvent.drawing(OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 500, y: 400, width: 80, height: 30)),
                                                      label: "Click Save", stepNumber: 3))
        overlay.apply(draw2)
        overlay.apply(draw3)
        #expect(overlay.drawings.map(\.drawing.stepNumber) == [1, 2, 3])
    }

    @Test func hoverHitTestingAndUpperLeftDismissButtonClamping() {
        let screens = [Self.display]
        let circle = OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 10, y: 0, width: 30, height: 24)),
                                    label: "Apple menu", stepNumber: 1)
        let arrow = OverlayDrawing(shape: .arrow,
                                   geometry: .arrow(from: CGRect(x: 200, y: 200, width: 40, height: 24),
                                                    to: CGRect(x: 600, y: 500, width: 80, height: 30)),
                                   label: "Start here")
        let items: [(id: Int, drawing: OverlayDrawing)] = [(1, circle), (2, arrow)]

        // Upper-left X on a menu-bar drawing stays clamped inside the display.
        let appleDismiss = DrawingLayout.dismissButtonRect(for: circle, display: Self.display)
        #expect(Self.display.contains(appleDismiss))
        #expect(appleDismiss.width == DrawingLayout.dismissButtonSize)
        #expect(appleDismiss.height == DrawingLayout.dismissButtonSize)

        // Badge at upper-right does not collide with upper-left X button.
        let badge = DrawingLayout.badgeCenter(for: circle, display: Self.display)
        #expect(!appleDismiss.contains(badge))

        // Hovering near the arrow's shaft hits the arrow; hovering in empty screen space away from both hits nothing.
        let (start, end) = DrawingLayout.arrowEndpoints(from: CGRect(x: 200, y: 200, width: 40, height: 24),
                                                        to: CGRect(x: 600, y: 500, width: 80, height: 30))
        let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let hit = DrawingLayout.hoveredDrawing(at: midpoint, items: items, currentHoveredID: nil, screens: screens)
        #expect(hit?.id == 2)
        #expect(Self.display.contains(hit!.dismissRect))

        let empty = DrawingLayout.hoveredDrawing(at: CGPoint(x: 1200, y: 800), items: items, currentHoveredID: nil, screens: screens)
        #expect(empty == nil)

        // Hovering in empty space inside an unhovered diagonal arrow's bounding box does not accidentally trigger it.
        let offDiagonal = CGPoint(x: 600, y: 220)
        #expect(DrawingLayout.hoveredDrawing(at: offDiagonal, items: items, currentHoveredID: nil, screens: screens) == nil)
        // Once hovered, moving toward its upper-left X keeps hover sticky so the user can click X.
        #expect(DrawingLayout.hoveredDrawing(at: hit!.dismissRect.center, items: items, currentHoveredID: 2, screens: screens)?.id == 2)

        // Measured floating text card size positions the upper-left X right at the rendered card's corner.
        let note = OverlayDrawing(shape: .text, geometry: .text(anchor: CGRect(x: 700, y: 450, width: 24, height: 24)),
                                  label: "Multi-line callout note for the user")
        let measured = CGSize(width: 280, height: 64)
        let card = DrawingLayout.textCalloutRect(anchor: CGRect(x: 700, y: 450, width: 24, height: 24),
                                                 size: measured, display: Self.display)
        let hoveredNote = DrawingLayout.hoveredDrawing(at: CGPoint(x: card.midX, y: card.midY),
                                                       items: [(3, note)], currentHoveredID: nil,
                                                       screens: screens, measuredSizes: [3: measured])
        #expect(hoveredNote?.id == 3)
        #expect(hoveredNote?.dismissRect.minX == card.minX - 6)
        #expect(hoveredNote?.dismissRect.minY == card.minY - 6)
    }

    @Test func captureExclusionAndClickThroughPolicyInvariants() {
        let canvas = OverlayPanelPolicy(capturable: false, isDismissButton: false)
        #expect(canvas.excludedFromCapture, "overlay canvas must stay excluded from capture (sharingType = .none)")
        #expect(canvas.ignoresMouseEvents, "overlay canvas must remain click-through")
        #expect(!canvas.canBecomeKey && !canvas.canBecomeMain)
        #expect(!canvas.exposedToAccessibility)

        let dismiss = OverlayPanelPolicy(capturable: false, isDismissButton: true)
        #expect(dismiss.excludedFromCapture, "hover X panel must also stay excluded from capture")
        #expect(!dismiss.ignoresMouseEvents, "only the small hover X panel takes mouse clicks")
        #expect(!dismiss.canBecomeKey && !dismiss.canBecomeMain)
        #expect(!dismiss.exposedToAccessibility)

        let capturableCanvas = OverlayPanelPolicy(capturable: true, isDismissButton: false)
        #expect(!capturableCanvas.excludedFromCapture)
        #expect(capturableCanvas.ignoresMouseEvents)
    }

    @Test func eventTraceRedactsDrawingLabelsAndText() {
        var typed = TypedTexts()
        let drawing = OverlayDrawing(shape: .text, geometry: .text(anchor: CGRect(x: 100, y: 200, width: 24, height: 24)),
                                     label: "Your secret PIN is 4921", stepNumber: 2)
        let line = EventTrace.line(.drawing(drawing), typed: &typed)
        #expect(!line.contains("secret") && !line.contains("4921"))
        #expect(line == "drawing text #2 \"<23 characters>\" (100, 200, 24x24)")

        let step = Step(kind: .draw, target: "the Save button", shape: .arrow, toTarget: "the Export button",
                        label: "Start here secret", stepNumber: 1)
        let stepLine = EventTrace.line(.step(index: 0, step), typed: &typed)
        #expect(!stepLine.contains("Start here") && !stepLine.contains("secret"))
        #expect(stepLine.contains("<17 characters>"))

        #expect(EventTrace.line(.clearDrawings, typed: &typed) == "clear drawings")
    }
}
