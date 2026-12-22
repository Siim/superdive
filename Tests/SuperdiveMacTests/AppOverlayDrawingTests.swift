import AppKit
import CoreGraphics
import Foundation
import SwiftUI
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
        let bounds = DrawingLayout.visualBounds(of: circle, display: Self.display)
        let appleDismiss = DrawingLayout.dismissButtonRect(forBounds: bounds, display: Self.display)
        #expect(Self.display.contains(appleDismiss))
        #expect(appleDismiss.width == DrawingLayout.dismissButtonSize)
        #expect(appleDismiss.height == DrawingLayout.dismissButtonSize)

        // Badge at upper-right does not collide with upper-left X button.
        let badge = DrawingLayout.badgeCenter(forBounds: bounds, display: Self.display)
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

        let dismiss = OverlayPanelPolicy(capturable: false, isDismissButton: true)
        #expect(dismiss.excludedFromCapture, "hover X panel must also stay excluded from capture")
        #expect(!dismiss.ignoresMouseEvents, "only the small hover X panel takes mouse clicks")

        let capturableCanvas = OverlayPanelPolicy(capturable: true, isDismissButton: false)
        #expect(!capturableCanvas.excludedFromCapture)
        #expect(capturableCanvas.ignoresMouseEvents)
    }

    /// A click on the `X` never makes Superdive active, and a look at the control under the pointer finds the app's.
    @Test func overlayPanelsNeverTakeFocusOrShowInAccessibility() throws {
        let panel = try #require(AppSource("Sources/Superdive/Overlay/OverlayController.swift").body(of: "private final class OverlayPanel: NSPanel"))
        #expect(panel.contains("override var canBecomeKey: Bool { false }") && panel.contains("override var canBecomeMain: Bool { false }"))
        #expect(panel.contains("override func isAccessibilityElement() -> Bool { false }"))
        #expect(panel.contains("override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }"))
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

    // MARK: - Target Click Confirmation, Corner Brackets, Smooth Path, and Rendering

    @MainActor
    @Test func targetClickConfirmationSetsConfirmedAndClearsAfterConfirmFade() async throws {
        let model = OverlayModel()
        let rect = CGRect(x: 120, y: 80, width: 96, height: 34)

        model.apply(.target(rect, label: "Send"))
        let initial = try #require(model.target)
        #expect(initial.shown)
        #expect(!initial.confirmed)
        #expect(initial.rect == rect)

        // Finishing the step marks the target confirmed and starts its 240 ms confirmation ripple fade.
        model.apply(.stepFinished(index: 0))
        let confirming = try #require(model.target)
        #expect(confirming.id == initial.id)
        #expect(confirming.confirmed)
        #expect(!confirming.shown)

        // Subsequent fadeTarget() calls (e.g. next step transition) do not prematurely clear the ripple.
        model.apply(.step(index: 1, Step(kind: .say, text: "Done")))
        #expect(model.target?.id == initial.id)
        #expect(model.target?.confirmed == true)

        let cleared = await Starved.eventually { model.target == nil }
        #expect(cleared, "confirmed target should clear after OverlayModel.confirmFade")
        #expect(model.isEmpty)

        // Withdrawing confirmation fades the target without setting confirmed.
        model.apply(.target(rect, label: "Delete"))
        model.apply(.confirmWithdrawn)
        let withdrawn = try #require(model.target)
        #expect(!withdrawn.shown)
        #expect(!withdrawn.confirmed)

        // A new target arriving during a fade replaces it cleanly with a fresh unconfirmed target.
        let nextRect = CGRect(x: 260, y: 140, width: 80, height: 28)
        model.apply(.target(nextRect, label: "Cancel"))
        let replacement = try #require(model.target)
        #expect(replacement.id != withdrawn.id)
        #expect(replacement.shown)
        #expect(!replacement.confirmed)
        #expect(replacement.rect == nextRect)
    }

    @MainActor
    @Test func cornerBracketsShapeProducesValidFourCornerPathAndClampsSmallRects() {
        #expect(abs(CornerBracketsShape.defaultArmLength(for: CGSize(width: 120, height: 44)) - 10.56) < 0.01)
        #expect(CornerBracketsShape.defaultArmLength(for: CGSize(width: 240, height: 180)) == 12)
        #expect(CornerBracketsShape.defaultArmLength(for: CGSize(width: 12, height: 12)) == 6)

        let standardRect = CGRect(x: 0, y: 0, width: 100, height: 48)
        let standardPath = CornerBracketsShape(cornerRadius: 10).path(in: standardRect)
        #expect(!standardPath.isEmpty)
        let bounds = standardPath.boundingRect
        #expect(abs(bounds.minX - standardRect.minX) < 0.01)
        #expect(abs(bounds.minY - standardRect.minY) < 0.01)
        #expect(abs(bounds.maxX - standardRect.maxX) < 0.01)
        #expect(abs(bounds.maxY - standardRect.maxY) < 0.01)

        let tinyRect = CGRect(x: 0, y: 0, width: 8, height: 8)
        let tinyPath = CornerBracketsShape(cornerRadius: 4).path(in: tinyRect)
        #expect(!tinyPath.isEmpty)
        #expect(tinyRect.insetBy(dx: -0.05, dy: -0.05).contains(tinyPath.boundingRect))

        #expect(CornerBracketsShape(cornerRadius: 8).path(in: .zero).isEmpty)
    }

    @Test func smoothPathThroughPointsHandlesShortListsAndPreservesEndpoints() {
        #expect(OverlayTheme.smoothPath(through: []).isEmpty)
        #expect(OverlayTheme.smoothPath(through: [CGPoint(x: 10, y: 20)]).isEmpty)

        let segment = OverlayTheme.smoothPath(through: [CGPoint(x: 10, y: 20), CGPoint(x: 90, y: 60)])
        #expect(segment.boundingRect == CGRect(x: 10, y: 20, width: 80, height: 40))

        let points = [
            CGPoint(x: 10, y: 10),
            CGPoint(x: 50, y: 10),
            CGPoint(x: 50, y: 60),
            CGPoint(x: 90, y: 60),
        ]
        let smoothed = OverlayTheme.smoothPath(through: points)
        #expect(!smoothed.isEmpty)
        let bounds = smoothed.boundingRect
        #expect(abs(bounds.minX - 10) < 0.01)
        #expect(abs(bounds.maxX - 90) < 0.01)
        #expect(abs(bounds.minY - 10) < 0.01)
        #expect(abs(bounds.maxY - 60) < 0.01)
    }

    @MainActor
    @Test func overlayViewRendersTargetDrawingsAndAnnotationCleanly() throws {
        let screen = CGRect(x: 0, y: 0, width: 320, height: 240)

        // 1. TargetOutline: centered symmetrically at U6 4 pt clearance, and Increase Contrast widens solid border.
        let targetModel = OverlayModel()
        let targetRect = CGRect(x: 110, y: 90, width: 100, height: 48)
        targetModel.apply(.target(targetRect, label: "Submit"))

        let normalTargetRep = try render(OverlayView(
            model: targetModel,
            screen: screen,
            screens: [screen],
            reduceMotionOverride: true,
            increasedContrastOverride: false
        ))
        let contrastTargetRep = try render(OverlayView(
            model: targetModel,
            screen: screen,
            screens: [screen],
            reduceMotionOverride: true,
            increasedContrastOverride: true
        ))

        let frame = targetRect.insetBy(dx: -4, dy: -4)
        #expect(opaquePixels(in: normalTargetRep, rect: CGRect(x: frame.minX - 2, y: frame.minY - 2, width: frame.width + 4, height: 6)) > 20)
        #expect(opaquePixels(in: normalTargetRep, rect: CGRect(x: frame.minX - 2, y: frame.maxY - 4, width: frame.width + 4, height: 6)) > 20)
        #expect(opaquePixels(in: normalTargetRep, rect: CGRect(x: frame.minX - 2, y: frame.minY - 2, width: 6, height: frame.height + 4)) > 20)
        #expect(opaquePixels(in: normalTargetRep, rect: CGRect(x: frame.maxX - 4, y: frame.minY - 2, width: 6, height: frame.height + 4)) > 20)
        #expect(opaquePixels(in: normalTargetRep, rect: CGRect(x: 0, y: 0, width: 40, height: 40)) == 0)

        let perimeterZone = frame.insetBy(dx: -8, dy: -8)
        let normalSolid = opaquePixels(in: normalTargetRep, rect: perimeterZone, threshold: 230)
        let contrastSolid = opaquePixels(in: contrastTargetRep, rect: perimeterZone, threshold: 230)
        #expect(contrastSolid > normalSolid, "Increase Contrast should produce denser solid reticle strokes (\(contrastSolid) vs \(normalSolid))")

        // 2. Persistent drawings (.box, .circle with badge, .arrow, .path, .text) render cleanly in their expected regions.
        let drawingModel = OverlayModel()
        drawingModel.apply(.drawing(OverlayDrawing(shape: .box, geometry: .rect(CGRect(x: 24, y: 24, width: 64, height: 32)))))
        drawingModel.apply(.drawing(OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 184, y: 24, width: 48, height: 30)), stepNumber: 1)))
        drawingModel.apply(.drawing(OverlayDrawing(
            shape: .arrow,
            geometry: .arrow(from: CGRect(x: 24, y: 130, width: 32, height: 24),
                             to: CGRect(x: 164, y: 130, width: 36, height: 24))
        )))
        drawingModel.apply(.drawing(OverlayDrawing(
            shape: .path,
            geometry: .path([CGPoint(x: 230, y: 120), CGPoint(x: 262, y: 152), CGPoint(x: 296, y: 128)])
        )))
        drawingModel.apply(.drawing(OverlayDrawing(
            shape: .text,
            geometry: .text(anchor: CGRect(x: 152, y: 196, width: 16, height: 16)),
            label: "Check"
        )))

        let drawingsRep = try render(OverlayView(
            model: drawingModel,
            screen: screen,
            screens: [screen],
            reduceMotionOverride: true,
            increasedContrastOverride: false
        ))
        #expect(opaquePixels(in: drawingsRep, rect: CGRect(x: 12, y: 12, width: 88, height: 56)) > 60)
        #expect(opaquePixels(in: drawingsRep, rect: CGRect(x: 170, y: 10, width: 84, height: 58)) > 60)
        #expect(opaquePixels(in: drawingsRep, rect: CGRect(x: 84, y: 132, width: 36, height: 20)) > 20, "arrow shaft should render")
        #expect(opaquePixels(in: drawingsRep, rect: CGRect(x: 146, y: 130, width: 22, height: 24)) > 20, "arrow head should render")
        #expect(opaquePixels(in: drawingsRep, rect: CGRect(x: 224, y: 114, width: 78, height: 46)) > 30, "smooth path should render")
        #expect(opaquePixels(in: drawingsRep, rect: CGRect(x: 60, y: 174, width: 200, height: 56)) > 60, "text callout pill should render")

        // 3. PointAnnotation renders both its ring and its unified DrawingLabelPill.
        let annotationModel = OverlayModel()
        let annotationRect = CGRect(x: 136, y: 66, width: 48, height: 34)
        annotationModel.apply(.annotation(annotationRect, label: "Click here"))
        let annotationRep = try render(OverlayView(
            model: annotationModel,
            screen: screen,
            screens: [screen],
            reduceMotionOverride: true,
            increasedContrastOverride: false
        ))
        let ring = AnnotationLayout.ring(around: annotationRect, display: screen)
        #expect(opaquePixels(in: annotationRep, rect: ring.insetBy(dx: -4, dy: -4)) > 60)
        #expect(opaquePixels(in: annotationRep, rect: CGRect(x: 60, y: ring.maxY + 4, width: 200, height: 48)) > 60)
    }

    @MainActor
    private func render<V: View>(_ view: V) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        var cgImage: CGImage?
        renderer.render { size, draw in
            let width = max(1, Int(size.width.rounded(.up)))
            let height = max(1, Int(size.height.rounded(.up)))
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            context.clear(CGRect(origin: .zero, size: CGSize(width: width, height: height)))
            draw(context)
            cgImage = context.makeImage()
        }
        return NSBitmapImageRep(cgImage: try #require(cgImage, "ImageRenderer produced no image"))
    }

    private func opaquePixels(in rep: NSBitmapImageRep, rect: CGRect, threshold: UInt8 = 0) -> Int {
        let minX = max(0, Int(rect.minX.rounded(.down)))
        let maxX = min(rep.pixelsWide, Int(rect.maxX.rounded(.up)))
        let minY = max(0, Int(rect.minY.rounded(.down)))
        let maxY = min(rep.pixelsHigh, Int(rect.maxY.rounded(.up)))
        guard minX < maxX, minY < maxY else { return 0 }
        var count = 0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let alpha = UInt8(((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255).rounded())
                if alpha > threshold { count += 1 }
            }
        }
        return count
    }
}
