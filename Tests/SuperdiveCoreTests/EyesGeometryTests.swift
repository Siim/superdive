import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct EyesGeometryTests {
    @Test(arguments: [
        // (physicalWidth, physicalHeight, expectedWidth, expectedHeight)
        (3024, 1964, 1568, 1018), // MacBook Pro 14" Retina 2x
        (5120, 2880, 1568, 882),  // 5K Studio Display 16:9
        (1920, 1080, 1568, 882),  // 1080p 1x
        (1280, 800, 1280, 800),   // Small 1x display: no upscaling
        (1080, 1920, 882, 1568),  // Portrait 9:16
        (5120, 1440, 1568, 442),  // Ultrawide 32:9 (exact 441.0 -> nearest even 442)
        (200, 200, 280, 280),     // Tiny display clamped up to 280 min
    ])
    func computesEvenCaptureSizesWithinLimits(
        srcW: Int,
        srcH: Int,
        expW: Int,
        expH: Int
    ) {
        let size = EyesGeometry.captureSize(displayPixelSize: CGSize(width: srcW, height: srcH))
        #expect(size.width == expW)
        #expect(size.height == expH)
        #expect(size.width % 2 == 0)
        #expect(size.height % 2 == 0)
        #expect(size.width >= EyesLimits.minImageSide && size.width <= EyesLimits.maxImageSide)
        #expect(size.height >= EyesLimits.minImageSide && size.height <= EyesLimits.maxImageSide)
    }

    @Test func computesGlanceAndLookEncodeSizesAndRespects280Minimum() {
        let settings = ServiceSettings()

        // MBP 14" capture buffer (1568x1018)
        let mbp = CGSize(width: 1568, height: 1018)
        let glance = EyesGeometry.encodeSize(sourcePixelSize: mbp, detail: .glance, settings: settings)
        let look = EyesGeometry.encodeSize(sourcePixelSize: mbp, detail: .look, settings: settings)
        #expect(glance == PixelSize(width: 768, height: 498))
        #expect(look == PixelSize(width: 1024, height: 664))

        // 16:9 capture buffer (1568x882)
        let hd = CGSize(width: 1568, height: 882)
        #expect(EyesGeometry.encodeSize(sourcePixelSize: hd, detail: .glance, settings: settings) == PixelSize(width: 768, height: 432))
        #expect(EyesGeometry.encodeSize(sourcePixelSize: hd, detail: .look, settings: settings) == PixelSize(width: 1024, height: 576))

        // Ultrawide 32:9 (1568x440): at 768 long side, proportional height would be 216 < 280,
        // so encodeSize must bump proportionally to keep height >= 280 and width <= 1568.
        let ultrawide = CGSize(width: 1568, height: 440)
        let uwGlance = EyesGeometry.encodeSize(sourcePixelSize: ultrawide, detail: .glance, settings: settings)
        #expect(uwGlance.height == 280)
        #expect(uwGlance.width >= 996 && uwGlance.width <= 1000)
        #expect(uwGlance.width % 2 == 0 && uwGlance.height % 2 == 0)

        let uwLook = EyesGeometry.encodeSize(sourcePixelSize: ultrawide, detail: .look, settings: settings)
        #expect(uwLook.width == 1024)
        #expect(uwLook.height == 288)

        // Portrait 9:16
        let portrait = CGSize(width: 882, height: 1568)
        #expect(EyesGeometry.encodeSize(sourcePixelSize: portrait, detail: .look, settings: settings) == PixelSize(width: 576, height: 1024))
    }

    // Points go through the rectangles' mapping, the one the app uses.
    private static func pixel(_ point: CGPoint, displayFrame: CGRect, pixelSize: CGSize) -> CGPoint {
        EyesGeometry.rectToPixels(CGRect(origin: point, size: .zero), displayFrame: displayFrame, pixelSize: pixelSize).origin
    }

    private static func point(_ pixel: CGPoint, displayFrame: CGRect, pixelSize: CGSize) -> CGPoint {
        EyesGeometry.pixelsToRect(CGRect(origin: pixel, size: .zero), displayFrame: displayFrame, pixelSize: pixelSize).origin
    }

    @Test func mapsPointsAndPixelsLinearlyOnRetinaAndNonRetinaAndSecondaryDisplays() {
        // Retina 2x main display (1512x982 pts -> 1568x1018 capture buffer -> 1024x664 look frame)
        let retinaFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let lookPixels = CGSize(width: 1024, height: 664)
        let retinaPt = CGPoint(x: 756, y: 491) // exact centre
        let retinaPx = Self.pixel(retinaPt, displayFrame: retinaFrame, pixelSize: lookPixels)
        #expect(abs(retinaPx.x - 512.0) < 0.001)
        #expect(abs(retinaPx.y - 332.0) < 0.001)
        let roundTripRetina = Self.point(retinaPx, displayFrame: retinaFrame, pixelSize: lookPixels)
        #expect(abs(roundTripRetina.x - retinaPt.x) < 0.001)
        #expect(abs(roundTripRetina.y - retinaPt.y) < 0.001)

        // Non-Retina 1x display (1920x1080 pts -> 1568x882 capture buffer)
        let nonRetinaFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let nonRetinaBuf = CGSize(width: 1568, height: 882)
        let pt1x = CGPoint(x: 480, y: 270) // quarter point
        let px1x = Self.pixel(pt1x, displayFrame: nonRetinaFrame, pixelSize: nonRetinaBuf)
        #expect(abs(px1x.x - 392.0) < 0.001)
        #expect(abs(px1x.y - 220.5) < 0.001)
        let rt1x = Self.point(px1x, displayFrame: nonRetinaFrame, pixelSize: nonRetinaBuf)
        #expect(abs(rt1x.x - pt1x.x) < 0.001)
        #expect(abs(rt1x.y - pt1x.y) < 0.001)

        // Secondary display positioned to the LEFT and slightly ABOVE main display (negative global origin, y down)
        let secondaryFrame = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
        let secPt = CGPoint(x: -1920, y: -120) // top-left of secondary display
        let secPx = Self.pixel(secPt, displayFrame: secondaryFrame, pixelSize: nonRetinaBuf)
        #expect(abs(secPx.x - 0.0) < 0.001)
        #expect(abs(secPx.y - 0.0) < 0.001)

        let secBottomRight = CGPoint(x: 0, y: 960)
        let secBRPx = Self.pixel(secBottomRight, displayFrame: secondaryFrame, pixelSize: nonRetinaBuf)
        #expect(abs(secBRPx.x - 1568.0) < 0.001)
        #expect(abs(secBRPx.y - 882.0) < 0.001)

        let secRect = CGRect(x: -960, y: 150, width: 480, height: 270)
        let secPxRect = EyesGeometry.rectToPixels(secRect, displayFrame: secondaryFrame, pixelSize: nonRetinaBuf)
        let secRtRect = EyesGeometry.pixelsToRect(secPxRect, displayFrame: secondaryFrame, pixelSize: nonRetinaBuf)
        #expect(abs(secRtRect.minX - secRect.minX) < 0.001)
        #expect(abs(secRtRect.minY - secRect.minY) < 0.001)
        #expect(abs(secRtRect.width - secRect.width) < 0.001)
        #expect(abs(secRtRect.height - secRect.height) < 0.001)
    }

    @Test func cropPlanExpandsSmallRegionAroundCentreTo280PxMinimum() {
        let displayFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let bufferSize = CGSize(width: 1568, height: 1018)

        // Small 40x30 pt button near centre of screen
        let smallButton = CGRect(x: 736, y: 476, width: 40, height: 30)
        let plan = EyesGeometry.planCrop(region: smallButton, displayFrame: displayFrame, bufferSize: bufferSize)

        #expect(Int(plan.sourcePixelRect.width) == 280)
        #expect(Int(plan.sourcePixelRect.height) == 280)
        #expect(Int(plan.sourcePixelRect.minX) % 2 == 0)
        #expect(Int(plan.sourcePixelRect.minY) % 2 == 0)
        #expect(plan.encodedPixelSize == PixelSize(width: 280, height: 280))

        // Covered display frame must contain the entire requested button and stay centered near it.
        #expect(plan.coveredDisplayFrame.contains(smallButton))
        #expect(abs(plan.coveredDisplayFrame.midX - smallButton.midX) < 2.0)
        #expect(abs(plan.coveredDisplayFrame.midY - smallButton.midY) < 2.0)

        // Linear mapping consistency: centre of crop image maps to coveredDisplayFrame centre.
        let cropCenterPt = Self.point(
            CGPoint(x: Double(plan.encodedPixelSize.width) / 2.0, y: Double(plan.encodedPixelSize.height) / 2.0),
            displayFrame: plan.coveredDisplayFrame,
            pixelSize: plan.encodedPixelSize.cgSize
        )
        let fullBufferCenterPt = Self.point(
            CGPoint(x: plan.sourcePixelRect.midX, y: plan.sourcePixelRect.midY),
            displayFrame: displayFrame,
            pixelSize: bufferSize
        )
        #expect(abs(cropCenterPt.x - fullBufferCenterPt.x) < 0.001)
        #expect(abs(cropCenterPt.y - fullBufferCenterPt.y) < 0.001)
    }

    @Test func cropPlanClampsAtAllFourEdgesAndCornersWhileKeeping280PxMinimum() {
        let displayFrame = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let bufferSize = CGSize(width: 1568, height: 882)
        let bufferBounds = CGRect(origin: .zero, size: bufferSize)

        let cornerRegions: [CGRect] = [
            CGRect(x: -1920, y: 0, width: 20, height: 20),      // top-left corner
            CGRect(x: -20, y: 0, width: 20, height: 20),        // top-right corner
            CGRect(x: -1920, y: 1060, width: 20, height: 20),   // bottom-left corner
            CGRect(x: -20, y: 1060, width: 20, height: 20),     // bottom-right corner
            CGRect(x: -1950, y: 400, width: 60, height: 40),    // straddling left edge
            CGRect(x: -30, y: 400, width: 80, height: 40),      // straddling right edge
            CGRect(x: -2500, y: -300, width: 50, height: 50),   // completely off-screen
            CGRect(x: -1000, y: 500, width: 0, height: 0),      // degenerate zero-size point
        ]

        for region in cornerRegions {
            let plan = EyesGeometry.planCrop(region: region, displayFrame: displayFrame, bufferSize: bufferSize)
            #expect(bufferBounds.contains(plan.sourcePixelRect), "sourcePixelRect \(plan.sourcePixelRect) out of bounds")
            #expect(Int(plan.sourcePixelRect.minX) % 2 == 0)
            #expect(Int(plan.sourcePixelRect.minY) % 2 == 0)
            #expect(Int(plan.sourcePixelRect.width) % 2 == 0)
            #expect(Int(plan.sourcePixelRect.height) % 2 == 0)
            #expect(plan.encodedPixelSize.width >= EyesLimits.minImageSide)
            #expect(plan.encodedPixelSize.height >= EyesLimits.minImageSide)
            #expect(plan.encodedPixelSize.width <= EyesLimits.maxImageSide)
            #expect(plan.encodedPixelSize.height <= EyesLimits.maxImageSide)
            // Covered display frame must lie inside displayFrame (within floating-point epsilon).
            #expect(plan.coveredDisplayFrame.minX >= displayFrame.minX - 0.001)
            #expect(plan.coveredDisplayFrame.minY >= displayFrame.minY - 0.001)
            #expect(plan.coveredDisplayFrame.maxX <= displayFrame.maxX + 0.001)
            #expect(plan.coveredDisplayFrame.maxY <= displayFrame.maxY + 0.001)
        }
    }

    @Test func cropPlanDownscalesOversizedSyntheticBufferToMax1568() {
        let displayFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let hugeBuffer = CGSize(width: 3024, height: 1964)
        let plan = EyesGeometry.planCrop(region: displayFrame, displayFrame: displayFrame, bufferSize: hugeBuffer)

        #expect(plan.sourcePixelRect == CGRect(x: 0, y: 0, width: 3024, height: 1964))
        #expect(plan.encodedPixelSize.width == 1568)
        #expect(plan.encodedPixelSize.height == 1018)
        #expect(plan.coveredDisplayFrame == displayFrame)
    }

    @Test func selectsDisplayHoldingFrontmostWindowAndExcludesOwnPID() {
        let main = DisplayDescriptor(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true)
        let external = DisplayDescriptor(id: 2, frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440), isMain: false)
        let displays = [main, external]

        let windows: [WindowDescriptor] = [
            // Overlay window belonging to Superdive itself (ownPID = 100) on external display
            WindowDescriptor(ownerPID: 100, layer: 0, frame: CGRect(x: 1600, y: 100, width: 800, height: 600)),
            // Status/floating layer window of app 200 on main display (non-zero layer, skipped)
            WindowDescriptor(ownerPID: 200, layer: 25, frame: CGRect(x: 100, y: 0, width: 200, height: 24)),
            // Real document window of app 200 on external display
            WindowDescriptor(ownerPID: 200, layer: 0, frame: CGRect(x: 1700, y: 200, width: 1200, height: 900)),
            // Straddling window of app 300: mostly on main display (600x500 on main vs 200x500 on external)
            WindowDescriptor(ownerPID: 300, layer: 0, frame: CGRect(x: 912, y: 100, width: 800, height: 500)),
        ]

        // App 200 is frontmost -> picks external display
        let forApp200 = EyesGeometry.selectDisplay(frontmostPID: 200, ownPID: 100, windows: windows, displays: displays)
        #expect(forApp200?.id == 2)

        // App 300 straddles displays, larger overlap on main -> picks main display
        let forApp300 = EyesGeometry.selectDisplay(frontmostPID: 300, ownPID: 100, windows: windows, displays: displays)
        #expect(forApp300?.id == 1)

        // Own app frontmost -> falls back to main display
        let forOwn = EyesGeometry.selectDisplay(frontmostPID: 100, ownPID: 100, windows: windows, displays: displays)
        #expect(forOwn?.id == 1)

        // App with no normal window -> falls back to main display
        let forHidden = EyesGeometry.selectDisplay(frontmostPID: 999, ownPID: 100, windows: windows, displays: displays)
        #expect(forHidden?.id == 1)
    }

    @Test func ordersDisplaysPrimaryFirstThenLeftToRightThenTopToBottom() {
        let rightBottom = DisplayDescriptor(id: 50, frame: CGRect(x: 1512, y: 1080, width: 1920, height: 1080), isMain: false)
        let rightTop = DisplayDescriptor(id: 40, frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440), isMain: false, scaleFactor: 2.0, name: "Studio Display")
        let left = DisplayDescriptor(id: 20, frame: CGRect(x: -1920, y: -120, width: 1920, height: 1080), isMain: false, scaleFactor: 1.0, name: "Left 1080p")
        let above = DisplayDescriptor(id: 30, frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080), isMain: false, scaleFactor: 1.0)
        let primary = DisplayDescriptor(id: 10, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true, scaleFactor: 2.0, name: "Built-in Retina Display")

        let ordered = EyesGeometry.orderedDisplays([rightBottom, rightTop, left, above, primary])
        #expect(ordered.map(\.id) == [10, 20, 30, 40, 50])

        let layout = EyesGeometry.displayLayout(
            displays: [rightTop, left, primary],
            capturedID: left.id,
            frontWindowDisplayID: rightTop.id
        )
        #expect(layout.map(\.index) == [1, 2, 3])
        #expect(layout.map(\.id) == [10, 20, 40])
        #expect(layout[0].isPrimary && !layout[0].isCaptured && !layout[0].hasFrontWindow)
        #expect(!layout[1].isPrimary && layout[1].isCaptured && !layout[1].hasFrontWindow)
        #expect(!layout[2].isPrimary && !layout[2].isCaptured && layout[2].hasFrontWindow)
        #expect(layout[1].scaleFactor == 1.0 && layout[2].scaleFactor == 2.0)

        // Resolve by 1-based index, raw display ID fallback, and reject non-positive/unknown targets.
        #expect(EyesGeometry.resolveDisplay(target: 1, in: [rightTop, left, primary])?.id == 10)
        #expect(EyesGeometry.resolveDisplay(target: 2, in: [rightTop, left, primary])?.id == 20)
        #expect(EyesGeometry.resolveDisplay(target: 3, in: [rightTop, left, primary])?.id == 40)
        #expect(EyesGeometry.resolveDisplay(target: 40, in: [rightTop, left, primary])?.id == 40)
        #expect(EyesGeometry.resolveDisplay(target: 0, in: [rightTop, left, primary]) == nil)
        #expect(EyesGeometry.resolveDisplay(target: -2, in: [rightTop, left, primary]) == nil)
        #expect(EyesGeometry.resolveDisplay(target: 99, in: [rightTop, left, primary]) == nil)

        // Observation.capturedDisplay resolves via isCaptured, then frame.displayID, then frame.displayFrame.
        let frameLeft = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
                              pixelSize: CGSize(width: 1024, height: 576), displayFrame: left.frame, displayID: left.id)
        #expect(Observation(frame: frameLeft, displays: layout).capturedDisplay?.id == left.id)
        let unflagged = layout.map { d -> DisplayInfo in var c = d; c.isCaptured = false; return c }
        #expect(Observation(frame: frameLeft, displays: unflagged).capturedDisplay?.id == left.id)
        let frameNoID = Frame(sequence: 2, capturedAt: .now, image: Data(), format: .jpeg,
                              pixelSize: CGSize(width: 1024, height: 576), displayFrame: rightTop.frame, displayID: nil)
        #expect(Observation(frame: frameNoID, displays: unflagged).capturedDisplay?.id == rightTop.id)
    }

    @Test func resolvesTargetDisplayAndHandlesRotatedScalesAndNegativeCoordinateGrounding() {
        let primary = DisplayDescriptor(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true, scaleFactor: 2.0)
        let left = DisplayDescriptor(id: 2, frame: CGRect(x: -2560, y: -180, width: 2560, height: 1440), isMain: false, scaleFactor: 1.0)
        let portrait = DisplayDescriptor(id: 3, frame: CGRect(x: 1512, y: -200, width: 1080, height: 1920), isMain: false, scaleFactor: 2.0)
        let displays = [primary, left, portrait]

        let windows = [
            // Superdive's own windows on every display must be ignored.
            WindowDescriptor(ownerPID: 500, layer: 0, frame: CGRect(x: -2400, y: -100, width: 400, height: 300)),
            WindowDescriptor(ownerPID: 500, layer: 0, frame: CGRect(x: 1600, y: 0, width: 400, height: 300)),
            // Frontmost app 700 has its document window on the left negative-origin display.
            WindowDescriptor(ownerPID: 700, layer: 0, frame: CGRect(x: -2200, y: 100, width: 1200, height: 800)),
        ]

        // Auto mode follows frontmost window (left display).
        #expect(EyesGeometry.resolveTargetDisplay(target: nil, frontmostPID: 700, ownPID: 500, windows: windows, displays: displays)?.id == 2)
        // Explicit target overrides frontmost window (index 3 is portrait right display).
        #expect(EyesGeometry.resolveTargetDisplay(target: 3, frontmostPID: 700, ownPID: 500, windows: windows, displays: displays)?.id == 3)
        // Unknown target falls back cleanly to frontmost window display.
        #expect(EyesGeometry.resolveTargetDisplay(target: 99, frontmostPID: 700, ownPID: 500, windows: windows, displays: displays)?.id == 2)
        // Superdive frontmost returns nil for frontWindowDisplay and main display for selectDisplay.
        #expect(EyesGeometry.frontWindowDisplay(frontmostPID: 500, ownPID: 500, windows: windows, displays: displays) == nil)
        #expect(EyesGeometry.resolveTargetDisplay(target: nil, frontmostPID: 500, ownPID: 500, windows: windows, displays: displays)?.id == 1)

        // Rotated portrait display: unrotated 4K landscape mode pixels align to portrait bounds.
        let oriented = EyesGeometry.orientedPixelSize(modePixelSize: CGSize(width: 3840, height: 2160), displayBounds: portrait.frame)
        #expect(oriented == CGSize(width: 2160, height: 3840))
        let portraitCapture = EyesGeometry.captureSize(displayPixelSize: oriented)
        #expect(portraitCapture == PixelSize(width: 882, height: 1568))
        #expect(EyesGeometry.backingScaleFactor(modePixelWidth: 3024, modePointWidth: 1512, displayBounds: primary.frame) == 2.0)
        #expect(EyesGeometry.backingScaleFactor(modePixelWidth: 2560, modePointWidth: 2560, displayBounds: left.frame) == 1.0)
        #expect(EyesGeometry.backingScaleFactor(modePixelWidth: 0, modePointWidth: 0, displayBounds: left.frame) == 1.0)

        // Grounding on negative-origin secondary display maps boxes, points, menu bar and refine regions accurately.
        let leftFrame = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
                              pixelSize: CGSize(width: 1024, height: 576), displayFrame: left.frame, displayID: left.id)
        let box = JevBox(top: 0.25, bottom: 0.5, left: 0.5, right: 0.75)
        #expect(Grounding.rect(of: box, in: leftFrame) == CGRect(x: -1280, y: 180, width: 640, height: 360))
        #expect(Grounding.point(fraction: [0.0, 0.0], in: leftFrame) == CGPoint(x: -2560, y: -180))
        #expect(Grounding.point(fraction: [1.0, 1.0], in: leftFrame) == CGPoint(x: -1, y: 1259))
        #expect(Grounding.inMenuBar(CGRect(x: -2000, y: -175, width: 40, height: 22), display: left.frame))
        #expect(!Grounding.inMenuBar(CGRect(x: -2000, y: -100, width: 40, height: 22), display: left.frame))
        let refined = Grounding.refineRegion(around: CGRect(x: -2555, y: -175, width: 20, height: 20), display: left.frame)
        #expect(left.frame.contains(refined))
        #expect(Grounding.region(of: CGRect(x: -2400, y: -150, width: 40, height: 20), in: left.frame) == "top left")

        // The display that holds most of a rectangle, across positive and negative origins.
        #expect(EyesGeometry.displayHolding(rect: CGRect(x: -100, y: 100, width: 500, height: 300), in: displays)?.id == 1)
        #expect(EyesGeometry.displayHolding(rect: CGRect(x: -400, y: 100, width: 500, height: 300), in: displays)?.id == left.id)
        #expect(EyesGeometry.displayHolding(rect: CGRect(x: 9999, y: 9999, width: 10, height: 10), in: displays) == nil)
    }
}

@Suite struct WindowCaptureSizeTests {
    @Test(arguments: [
        // (points w, h, scale, cap, expected w, h)
        (230.0, 498.0, 2.0, 3136, 460, 996),      // Calculator at 2×: native pixels
        (231.0, 497.0, 2.0, 3136, 462, 994),      // stays even
        (1728.0, 1117.0, 2.0, 3136, 3136, 2028),  // a full-screen window, capped on the long side
        (400.0, 300.0, 1.0, 3136, 400, 300),      // 1× display
        (0.0, 0.0, 2.0, 3136, 2, 2),              // degenerate
        (101.0, 51.0, 0.0, 3136, 102, 52),        // unknown scale counts as 1
    ])
    func windowCaptureSizes(width: Double, height: Double, scale: Double, cap: Int, expectedWidth: Int, expectedHeight: Int) {
        let size = EyesGeometry.windowCaptureSize(pointSize: CGSize(width: width, height: height), scale: scale, maxLongSide: cap)
        #expect(size == PixelSize(width: expectedWidth, height: expectedHeight))
        #expect(size.width % 2 == 0 && size.height % 2 == 0)
        #expect(max(size.width, size.height) <= cap)
    }
}
