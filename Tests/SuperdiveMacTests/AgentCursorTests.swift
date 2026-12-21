import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import enum SuperdiveCore.AgentGesture
import struct SuperdiveCore.AppInfo
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.RectRegion
import struct SuperdiveCore.TargetWindow
import enum SuperdiveCore.Venue
import enum SuperdiveMac.VisibleArea
import struct SuperdiveMac.WindowRecord

/// Deterministic tick driver for `OverlayModel`'s 10 Hz visible-region refresh loop.
@MainActor
private final class ManualRefreshClock {
    private(set) var requestedIntervals: [Duration] = []
    private var waiter: CheckedContinuation<Bool, Never>?
    private var stopped = false

    func wait(interval: Duration) async -> Bool {
        requestedIntervals.append(interval)
        if stopped { return false }
        return await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }

    /// Waits until the refresh loop parks on `wait`, delivers one tick, and waits until the refresh finishes
    /// and the loop parks on the next `wait` (safe even on a heavily starved CI runner).
    func tick() async -> Bool {
        guard await Starved.eventually({ self.waiter != nil || self.stopped }) else { return false }
        guard let current = waiter else { return false }
        waiter = nil
        let before = requestedIntervals.count
        current.resume(returning: true)
        return await Starved.eventually { self.requestedIntervals.count > before || self.stopped }
    }

    func stop() {
        stopped = true
        let current = waiter
        waiter = nil
        current?.resume(returning: false)
    }
}

/// Mutable visibility state confined to `@MainActor` for deterministic overlay tests.
@MainActor
private final class FakeVisibility {
    var occluders: [CGRect] = []
    var seenExcluded: Set<UInt32> = []
}

@MainActor
@Suite struct AgentCursorOverlayTests {
    private let screen = CGRect(x: 0, y: 0, width: 200, height: 200)
    private let window = CGRect(x: 20, y: 20, width: 160, height: 160)
    private let calculator = TargetWindow(
        app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 4242),
        windowID: 77
    )

    /// Renders a SwiftUI view off-screen at 1x scale (1 point = 1 pixel) into a freshly cleared `NSBitmapImageRep`.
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

    /// Alpha byte (0...255) at top-left-origin pixel `(x, y)`.
    private func alpha(_ rep: NSBitmapImageRep, x: Int, y: Int) -> UInt8 {
        UInt8(((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255).rounded())
    }

    /// Count of pixels with alpha > `threshold` inside integer rect `region`.
    private func opaquePixels(in rep: NSBitmapImageRep, rect: CGRect, threshold: UInt8 = 0) -> Int {
        let minX = max(0, Int(rect.minX.rounded(.down)))
        let maxX = min(rep.pixelsWide, Int(rect.maxX.rounded(.up)))
        let minY = max(0, Int(rect.minY.rounded(.down)))
        let maxY = min(rep.pixelsHigh, Int(rect.maxY.rounded(.up)))
        guard minX < maxX, minY < maxY else { return 0 }
        var count = 0
        for y in minY..<maxY {
            for x in minX..<maxX where alpha(rep, x: x, y: y) > threshold {
                count += 1
            }
        }
        return count
    }

    // MARK: - BrandMark agent cursor path

    @Test func agentCursorPathHasTipAtActionPointAndExpectedHeight() {
        let tip = CGPoint(x: 50, y: 60)
        let path = BrandMark.agentCursorPath(tip: tip, height: AgentCursorMetrics.height, seam: AgentCursorMetrics.seam)
        let bounds = path.bounds
        #expect(!bounds.isEmpty)
        // Tip corner sits at `tip` (within its small fillet radius < 1.5 pt).
        #expect(abs(bounds.minX - tip.x) <= 1.5)
        #expect(abs(bounds.minY - tip.y) <= 1.5)
        // Height is approximately 24 pt (corner fillets round it slightly).
        #expect(bounds.height >= 20 && bounds.height <= 25)
    }

    // MARK: - OverlayModel clipping & 10 Hz refresh

    @Test func clippingReflectsFullHalfCoveredHiddenAndMovesAt10Hz() async {
        let clock = ManualRefreshClock()
        defer { clock.stop() }
        let visibility = FakeVisibility()
        let screen = self.screen
        let window = self.window

        let model = OverlayModel(
            readVisibleRegion: { _, excluded in
                visibility.seenExcluded = excluded
                return RectRegion.visible(window: window, occluders: visibility.occluders, screens: [screen])
            },
            waitTick: { interval in await clock.wait(interval: interval) }
        )
        model.excludedWindowIDs = { [901, 902] }

        // Default refresh rate is 10 Hz (every 100 ms).
        #expect(model.refreshInterval == .milliseconds(100))

        // Foreground starts unclipped with no cursor.
        #expect(model.clipRegion == nil)
        #expect(!model.showsAgentCursor)

        // Enter background mode with full window visible.
        model.apply(.venue(.background(calculator)))
        model.apply(.agentCursor(CGPoint(x: 100, y: 100), .press))
        #expect(visibility.seenExcluded == [901, 902])
        #expect(model.clipRegion == [window])
        #expect(model.showsAgentCursor)
        #expect(model.agentCursor?.gesture == .press)

        // Cover right half of the window and advance one 10 Hz tick.
        visibility.occluders = [CGRect(x: 100, y: 0, width: 100, height: 200)]
        #expect(await clock.tick())
        #expect(clock.requestedIntervals.first == .milliseconds(100))
        #expect(model.clipRegion == [CGRect(x: 20, y: 20, width: 80, height: 160)])
        #expect(model.showsAgentCursor)

        // Cover the entire window and advance one 10 Hz tick -> cursor is hidden (clipRegion empty).
        visibility.occluders = [CGRect(x: 0, y: 0, width: 200, height: 200)]
        #expect(await clock.tick())
        #expect(model.clipRegion == [])
        #expect(!model.showsAgentCursor)

        // Drag covering window away -> next 10 Hz tick reveals cursor again.
        visibility.occluders = [CGRect(x: 140, y: 0, width: 60, height: 200)]
        #expect(await clock.tick())
        #expect(model.clipRegion == [CGRect(x: 20, y: 20, width: 120, height: 160)])
        #expect(model.showsAgentCursor)

        // Switching back to foreground clears the cursor, clip region, and stops the 10 Hz loop.
        model.apply(.venue(.foreground))
        #expect(model.clipRegion == nil)
        #expect(model.agentCursor == nil)
        #expect(!model.showsAgentCursor)
    }

    @Test func backgroundTargetDoesNotMoveHUDAndStepFinishedStopsTypingBadge() {
        let model = OverlayModel(
            readVisibleRegion: { _, _ in [self.window] },
            waitTick: { _ in false }
        )
        var hudAvoidCalls = 0
        model.onTarget = { _ in hudAvoidCalls += 1 }

        // Background target keeps HUD in place (HUD counts as an occluder).
        model.apply(.venue(.background(calculator)))
        model.apply(.target(CGRect(x: 50, y: 50, width: 40, height: 24), label: "7"))
        #expect(hudAvoidCalls == 0)

        // Typing gesture settles back to `.move` on `.stepFinished`, ready to glide to the next point.
        model.apply(.agentCursor(CGPoint(x: 60, y: 60), .type))
        #expect(model.agentCursor?.gesture == .type)
        model.apply(.stepFinished(index: 0))
        #expect(model.agentCursor?.gesture == .move)
        #expect(model.agentCursor?.shown == true)

        // Switching to foreground restores HUD avoidance for foreground targets.
        model.apply(.venue(.foreground))
        model.apply(.target(CGRect(x: 50, y: 50, width: 40, height: 24), label: "Send"))
        #expect(hudAvoidCalls == 1)
    }

    // MARK: - Snapshot / pixel-level clipping verification

    @Test func renderedAgentCursorIsStrictlyClippedToVisibleRegion() throws {
        let visibility = FakeVisibility()
        let screen = self.screen
        let window = self.window
        let model = OverlayModel(
            readVisibleRegion: { _, _ in
                RectRegion.visible(window: window, occluders: visibility.occluders, screens: [screen])
            },
            waitTick: { _ in false }
        )
        model.apply(.venue(.background(calculator)))
        // Place the tip at x=98 so the 16 pt wide pointer straddles x=100 (left side in [20, 100), right wing in [100, 180)).
        model.apply(.agentCursor(CGPoint(x: 98, y: 80), .move))

        // 1. Fully visible: cursor pixels appear on BOTH sides of x=100.
        let fullRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let fullLeft = opaquePixels(in: fullRep, rect: CGRect(x: 20, y: 20, width: 80, height: 160))
        let fullRight = opaquePixels(in: fullRep, rect: CGRect(x: 100, y: 20, width: 80, height: 160))
        #expect(fullLeft > 20, "expected drawn pointer pixels on the left of x=100")
        #expect(fullRight > 50, "expected drawn pointer wing/tail pixels on the right of x=100 when uncovered")

        // 2. Half covered: cover everything x >= 100.
        // Pixels inside visible left half MUST be drawn; EVERY pixel in covered right half MUST be completely transparent!
        visibility.occluders = [CGRect(x: 100, y: 0, width: 100, height: 200)]
        model.refreshVisibleRegion()
        let halfRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let halfVisible = opaquePixels(in: halfRep, rect: CGRect(x: 20, y: 20, width: 80, height: 160))
        let halfCovered = opaquePixels(in: halfRep, rect: CGRect(x: 100, y: 0, width: 100, height: 200))
        let outsideWindow = opaquePixels(in: halfRep, rect: CGRect(x: 0, y: 0, width: 20, height: 200))
        #expect(halfVisible > 20, "visible half must draw the agent cursor")
        #expect(halfCovered == 0, "covered half must have zero non-transparent pixels, got \(halfCovered)")
        #expect(outsideWindow == 0, "region outside target window must have zero non-transparent pixels")

        // 3. Completely covered: entire display MUST be 100% transparent!
        visibility.occluders = [CGRect(x: 0, y: 0, width: 200, height: 200)]
        model.refreshVisibleRegion()
        let hiddenRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        #expect(opaquePixels(in: hiddenRep, rect: screen) == 0, "fully covered target must draw nothing")

        // 4. Covering window moves to cover the LEFT half instead (x < 105): right half is now drawn, left half is transparent!
        visibility.occluders = [CGRect(x: 0, y: 0, width: 105, height: 200)]
        model.refreshVisibleRegion()
        let movedRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let movedCoveredLeft = opaquePixels(in: movedRep, rect: CGRect(x: 0, y: 0, width: 105, height: 200))
        let movedVisibleRight = opaquePixels(in: movedRep, rect: CGRect(x: 105, y: 20, width: 75, height: 160))
        #expect(movedCoveredLeft == 0, "newly covered left half must be completely transparent")
        #expect(movedVisibleRight > 20, "newly uncovered right half must draw the pointer wing")
    }

    @Test func hudWindowOccludesOverlayWhileExcludedOverlayPanelsDoNot() throws {
        // Integration with SuperdiveMac's VisibleArea: HUD window (ownPID, not excluded) cuts a hole;
        // overlay panel (ownPID, excluded) does NOT cut a hole.
        let ownPID: Int32 = 999
        let targetRecord = WindowRecord(id: 77, pid: 4242, layer: 0, bounds: window)
        let overlayPanel = WindowRecord(id: 901, pid: ownPID, layer: 1000, bounds: screen)
        let hudPanel = WindowRecord(id: 902, pid: ownPID, layer: 3, bounds: CGRect(x: 80, y: 20, width: 100, height: 44))

        let visible = VisibleArea.region(
            of: targetRecord,
            above: [overlayPanel, hudPanel],
            screens: [screen],
            ownPID: ownPID,
            excluded: [overlayPanel.id]
        )
        #expect(!visible.isEmpty)
        #expect(!RectRegion.contains(visible, CGPoint(x: 120, y: 40)), "HUD must occlude the background window")
        #expect(RectRegion.contains(visible, CGPoint(x: 50, y: 50)), "excluded overlay panel must not occlude")

        let model = OverlayModel(readVisibleRegion: { _, _ in visible }, waitTick: { _ in false })
        model.apply(.venue(.background(calculator)))
        // Cursor sits right across the HUD's bottom edge (y = 64).
        model.apply(.agentCursor(CGPoint(x: 100, y: 56), .press))

        let rep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let pixelsUnderHUD = opaquePixels(in: rep, rect: hudPanel.bounds)
        let pixelsBelowHUD = opaquePixels(in: rep, rect: CGRect(x: 80, y: 64, width: 100, height: 116))
        #expect(pixelsUnderHUD == 0, "agent cursor must never paint over the HUD")
        #expect(pixelsBelowHUD > 20, "agent cursor below the HUD must still draw")
    }

    @Test func secondaryDisplayClipsOnlyTheRegionOnThatDisplay() {
        let secondary = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        let globalVisible = [
            CGRect(x: 100, y: 100, width: 200, height: 100),   // on primary only
            CGRect(x: 1628, y: 100, width: 200, height: 100),  // spans primary + secondary
        ]
        let local = VisibleRegionShape.localRects(from: globalVisible, inScreen: secondary)
        #expect(local == [CGRect(x: 0, y: 100, width: 100, height: 100)])
    }

    // MARK: - Accessibility: Reduce Motion, Increase Contrast, gestures, sharingType

    @Test func reduceMotionDisablesGlideAndPulseAndRendersStaticPressRing() throws {
        let normal = AgentCursorMotion.forAccessibility(reduceMotion: false)
        let reduced = AgentCursorMotion.forAccessibility(reduceMotion: true)
        #expect(normal.glides && normal.pulses)
        #expect(normal.glideDuration == AgentCursorMetrics.glideDuration)
        #expect(normal.pulseDuration == AgentCursorMetrics.pressPulseDuration)
        #expect(!reduced.glides && !reduced.pulses)
        #expect(reduced.glideDuration == 0 && reduced.pulseDuration == 0)
        #expect(reduced.fadeDuration > 0, "Reduce Motion fades instead of gliding")

        let model = OverlayModel(readVisibleRegion: { _, _ in [self.window] }, waitTick: { _ in false })
        model.apply(.venue(.background(calculator)))
        model.apply(.agentCursor(CGPoint(x: 100, y: 100), .press))

        let view = OverlayView(model: model, screen: screen, screens: [screen], reduceMotionOverride: true)
        let rep = try render(view)
        // Static ring of radius 11 centered at (100, 100) puts opaque pixels above/left of the tip (x ~ 89, y ~ 100).
        let ringLeftOfTip = opaquePixels(in: rep, rect: CGRect(x: 85, y: 92, width: 8, height: 16))
        #expect(ringLeftOfTip > 5, "Reduce Motion press renders a crisp static ring around the tip")
    }

    @Test func increaseContrastStrengthensOutlineAndRemovesShadowBlur() throws {
        let standard = AgentCursorStyle.forContrast(increased: false)
        let high = AgentCursorStyle.forContrast(increased: true)
        #expect(high.outerStrokeWidth > standard.outerStrokeWidth)
        #expect(high.contrastBorderWidth > 0 && standard.contrastBorderWidth == 0)
        #expect(high.ringStrokeWidth > standard.ringStrokeWidth)
        #expect(high.shadowRadius == 0 && standard.shadowRadius > 0)

        let model = OverlayModel(readVisibleRegion: { _, _ in [self.window] }, waitTick: { _ in false })
        model.apply(.venue(.background(calculator)))
        model.apply(.agentCursor(CGPoint(x: 100, y: 100), .move))

        let normalRep = try render(OverlayView(model: model, screen: screen, screens: [screen],
                                               increasedContrastOverride: false))
        let contrastRep = try render(OverlayView(model: model, screen: screen, screens: [screen],
                                                 increasedContrastOverride: true))

        // Stronger outline/border produces more fully-opaque (alpha >= 240) pixels around the pointer mark.
        let box = CGRect(x: 90, y: 90, width: 36, height: 42)
        let normalSolid = opaquePixels(in: normalRep, rect: box, threshold: 240)
        let contrastSolid = opaquePixels(in: contrastRep, rect: box, threshold: 240)
        #expect(contrastSolid > normalSolid, "Increase Contrast should widen opaque border pixels (\(contrastSolid) vs \(normalSolid))")
    }

    @Test func typingAndMenuGesturesRenderBadgesBesideThePointer() throws {
        let model = OverlayModel(readVisibleRegion: { _, _ in [self.window] }, waitTick: { _ in false })
        model.apply(.venue(.background(calculator)))

        model.apply(.agentCursor(CGPoint(x: 80, y: 80), .move))
        let moveRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let badgeZone = CGRect(x: 94, y: 94, width: 16, height: 18)
        let moveBadge = opaquePixels(in: moveRep, rect: badgeZone, threshold: 200)

        model.apply(.agentCursor(CGPoint(x: 80, y: 80), .type))
        let typeRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let typeBadge = opaquePixels(in: typeRep, rect: badgeZone, threshold: 200)

        model.apply(.agentCursor(CGPoint(x: 80, y: 80), .menu))
        let menuRep = try render(OverlayView(model: model, screen: screen, screens: [screen]))
        let menuBadge = opaquePixels(in: menuRep, rect: badgeZone, threshold: 200)

        #expect(typeBadge > moveBadge + 50, "typing gesture should draw the caret badge")
        #expect(menuBadge > moveBadge + 50, "menu gesture should draw the menu badge")
    }

    @Test func backgroundCursorFillIsSkyBlueAndDistinctFromWhiteStroke() throws {
        let standard = AgentCursorStyle.forContrast(increased: false)
        let fill = try #require(NSColor(standard.fillColor).usingColorSpace(.sRGB))
        #expect(fill.alphaComponent > 0.95)
        #expect(fill.blueComponent > 0.85 && fill.redComponent < 0.35,
                "standard background cursor fill must be luminous sky blue, not white-on-white")
        #expect(fill.blueComponent - fill.redComponent > 0.5)

        let model = OverlayModel(readVisibleRegion: { _, _ in [self.window] }, waitTick: { _ in false })
        model.apply(.venue(.background(calculator)))
        model.apply(.agentCursor(CGPoint(x: 100, y: 100), .move))
        let rep = try render(OverlayView(model: model, screen: screen, screens: [screen],
                                         increasedContrastOverride: false))

        var skyBlueFillPixels = 0
        for y in 100..<124 {
            for x in 100..<120 {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent > 0.9 && color.blueComponent > 0.75 && color.blueComponent - color.redComponent > 0.35 {
                    skyBlueFillPixels += 1
                }
            }
        }
        #expect(skyBlueFillPixels > 40,
                "rendered background Facet arrow interior must be unmistakably sky blue on light surfaces, got \(skyBlueFillPixels)")
    }

    @Test func backgroundCursorMovementGlowHugsSilhouetteAndRespectsAccessibilityAndClipping() throws {
        let tip = CGPoint(x: AgentCursorMetrics.canvasPadding, y: AgentCursorMetrics.canvasPadding)
        let canvas = AgentCursorMetrics.canvasSize

        func blueHaloPixels(in rep: NSBitmapImageRep) -> Int {
            var count = 0
            for y in 24..<46 {
                for x in 12..<19 {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.alphaComponent > 0.03 && c.blueComponent > c.redComponent + 0.1 {
                        count += 1
                    }
                }
            }
            return count
        }

        let restRep = try render(
            AgentCursorView(point: tip, gesture: .move, actionID: 1, shown: true,
                            reduceMotionOverride: false, increasedContrastOverride: false, moveGlowOverride: 0)
                .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        )
        let glowRep = try render(
            AgentCursorView(point: tip, gesture: .move, actionID: 1, shown: true,
                            reduceMotionOverride: false, increasedContrastOverride: false, moveGlowOverride: 1)
                .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        )
        let contrastGlowRep = try render(
            AgentCursorView(point: tip, gesture: .move, actionID: 1, shown: true,
                            reduceMotionOverride: false, increasedContrastOverride: true, moveGlowOverride: 1)
                .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        )
        let reducedGlowRep = try render(
            AgentCursorView(point: tip, gesture: .move, actionID: 1, shown: true,
                            reduceMotionOverride: true, increasedContrastOverride: false, moveGlowOverride: 1)
                .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        )

        #expect(blueHaloPixels(in: restRep) == 0, "at rest no movement glow halo surrounds the arrow")
        #expect(blueHaloPixels(in: glowRep) > 20, "moving cursor emits silhouette-hugging sky-cyan glow")
        #expect(blueHaloPixels(in: contrastGlowRep) == 0, "Increase Contrast zeroes out blurred movement glow")
        #expect(blueHaloPixels(in: reducedGlowRep) == 0, "Reduce Motion suppresses dynamic movement glow")

        // Glow remains strictly clipped to VisibleRegionShape with zero leakage into occluded regions.
        let clippedRep = try render(
            AgentCursorView(point: tip, gesture: .move, actionID: 1, shown: true,
                            reduceMotionOverride: false, increasedContrastOverride: false, moveGlowOverride: 1)
                .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
                .clipShape(VisibleRegionShape(rects: [CGRect(x: 0, y: 0, width: 32, height: canvas.height)]))
        )
        let leaked = opaquePixels(in: clippedRep, rect: CGRect(x: 32, y: 0, width: canvas.width - 32, height: canvas.height))
        #expect(leaked == 0, "movement glow must never bleed outside VisibleRegionShape, got \(leaked)")
    }

    @Test func overlayPanelsStayExcludedFromScreenCapture() throws {
        #expect(OverlayController.panelSharingType(capturable: false) == .none)
        #expect(OverlayController.panelSharingType(capturable: true) == .readOnly)
        let source = try AppSource("Sources/Superdive/Overlay/OverlayController.swift")
        let rebuild = try #require(source.body(of: "private func rebuild()"))
        #expect(rebuild.contains("panel.sharingType = Self.panelSharingType(capturable: capturable)"))
    }
}
