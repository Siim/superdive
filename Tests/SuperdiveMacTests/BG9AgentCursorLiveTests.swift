import AppKit
import ApplicationServices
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
import enum SuperdiveMac.CheckEnvironment
import struct SuperdiveMac.LiveBackgroundAppLauncher
import struct SuperdiveMac.LiveWindowServer
import enum SuperdiveMac.MainRunLoop
import class SuperdiveMac.TargetFinder
import enum SuperdiveMac.VisibleArea
import struct SuperdiveMac.WindowRecord

/// Solid non-activating covering window used to occlude part or all of a live background target
/// without stealing focus or clamping coordinates to menu-bar or display insets.
private final class CoveringWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Live BG9 verification for the clipped background agent cursor (Issue #38).
/// Run with: `SUPERDIVE_LIVE=1 swift test --filter BG9AgentCursorLiveTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct BG9AgentCursorLiveTests {

    // MARK: - Helpers

    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000.0 + Double(duration.components.attoseconds) / 1e15
    }

    private static func fmt(_ value: Double, decimals: Int = 1) -> String {
        String(format: "%.\(decimals)f", value)
    }

    @MainActor
    private static func liveWindow(for id: UInt32) -> NSWindow? {
        let number = Int(id)
        return NSApplication.shared.window(withWindowNumber: number)
            ?? NSApplication.shared.windows.first(where: { $0.windowNumber == number })
    }

    @MainActor
    private static func waitUntil(
        timeout: Duration,
        poll: Duration = .milliseconds(2),
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        if predicate() { return true }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: poll)
            if predicate() { return true }
        }
        return predicate()
    }

    @MainActor
    private static func waitForOverlayPanels(
        in controller: OverlayController,
        expectedCount: Int,
        timeout: Duration = .milliseconds(600)
    ) async -> [NSWindow] {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            MainRunLoop.pump(0.005)
            let ids = controller.panelWindowIDs
            let resolved = ids.compactMap { liveWindow(for: $0) }
            if !ids.isEmpty && resolved.count == ids.count && resolved.count >= expectedCount
                && resolved.allSatisfy(\.isVisible) {
                return resolved
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return controller.panelWindowIDs.compactMap { liveWindow(for: $0) }
    }

    /// Renders a SwiftUI view off-screen at 1x scale (1 point = 1 pixel) into a freshly cleared `NSBitmapImageRep`.
    @MainActor
    private static func render<V: View>(_ view: V) throws -> NSBitmapImageRep {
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
    private static func alpha(_ rep: NSBitmapImageRep, x: Int, y: Int) -> UInt8 {
        UInt8(((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255).rounded())
    }

    /// Count of pixels with alpha > `threshold` inside integer rect `rect`.
    private static func opaquePixels(in rep: NSBitmapImageRep, rect: CGRect, threshold: UInt8 = 0) -> Int {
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

    // MARK: - Live BG9 Tests

    @MainActor
    @Test func bg9_liveCalculatorHalfCoveredCursorClippedAndFollowsDraggedWindowWithin100ms() async throws {
        guard CheckEnvironment.screenBlocker() == nil, AXIsProcessTrusted() else {
            print("[BG9] skipped: screen blocker active or Accessibility not trusted")
            return
        }
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        guard let primaryScreen = NSScreen.screens.first else {
            print("[BG9] skipped: no active NSScreen")
            return
        }
        let primaryHeight = primaryScreen.frame.height
        let expectedPanels = NSScreen.screens.count

        // 1. Launch Calculator in background (or reuse running Calculator if not the user's active app).
        let bundleID = "com.apple.calculator"
        let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let running: NSRunningApplication
        let launchedByTest: Bool
        if let existing = alreadyRunning {
            running = existing
            launchedByTest = false
        } else {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                print("[BG9] skipped: Calculator app not found")
                return
            }
            let launched = try await LiveBackgroundAppLauncher().launch(at: url, opening: [])
            guard let app = NSRunningApplication(processIdentifier: launched.pid) else {
                Issue.record("Failed to resolve NSRunningApplication for launched Calculator pid \(launched.pid)")
                return
            }
            running = app
            launchedByTest = true
        }
        defer {
            if launchedByTest && !running.isActive {
                _ = running.terminate()
            }
        }

        let finder = TargetFinder()
        let appInfo = AppInfo(name: "Calculator", bundleID: bundleID, pid: running.processIdentifier)
        var foundTarget: TargetWindow?
        for _ in 0..<60 where foundTarget == nil {
            foundTarget = await finder.target(in: appInfo)
            if foundTarget == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        guard let target = foundTarget else {
            if launchedByTest {
                Issue.record("Launched Calculator produced no usable TargetWindow within 6 s")
            } else {
                print("[BG9] skipped: running Calculator has no usable on-screen window")
            }
            return
        }
        // Never interfere if the user is actively using Calculator.
        guard !(await finder.userPIDs().contains(target.app.pid)) else {
            print("[BG9] skipped: user is currently in Calculator")
            return
        }

        // 2. Read Calculator's live global CG frame from LiveWindowServer.
        let server = LiveWindowServer()
        var calcRecord: WindowRecord?
        for _ in 0..<30 {
            if let record = server.window(target.windowID), record.isOnScreen,
               record.bounds.width >= 100, record.bounds.height >= 100 {
                calcRecord = record
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let record = try #require(calcRecord, "LiveWindowServer did not report an on-screen Calculator window")
        let calcFrame = record.bounds.standardized
        let onScreenPieces = RectRegion.visible(window: calcFrame, occluders: [], screens: server.screens())
        let fullBounds = RectRegion.bounds(onScreenPieces) ?? calcFrame
        let visibleCalcRect = onScreenPieces.max(by: { $0.width * $0.height < $1.width * $1.height }) ?? calcFrame
        try #require(visibleCalcRect.width >= 100 && visibleCalcRect.height >= 100,
                     "Calculator on-screen rect \(visibleCalcRect) is too small for half-covered drag verification")

        // Snapshot pre-existing third-party desktop windows overlapping Calculator (e.g. a maximized terminal/IDE
        // running `swift test`) so the test works cleanly on both clear and busy desktops while NEVER excluding
        // our own process's windows (the overlay panels remain guarded solely by `OverlayController.panelWindowIDs`,
        // and our covering `NSWindow` is always a real live occluder).
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let desktopOccluders = Set(
            server.windows(above: target.windowID)
                .filter { $0.pid != ownPID && $0.bounds.intersects(fullBounds) }
                .map(\.id)
        )

        // 3. Start OverlayModel + OverlayController in background agent-cursor mode with live 10 Hz refresh.
        let model = OverlayModel(
            refreshInterval: OverlayModel.defaultRefreshInterval,
            readVisibleRegion: { targetWindow, excluded in
                VisibleArea.region(
                    of: targetWindow.windowID,
                    reads: server,
                    excluded: excluded.union(desktopOccluders)
                )
            }
        )
        #expect(model.refreshInterval == .milliseconds(100), "Expected 10 Hz (100 ms) live refresh interval")

        var controller: OverlayController? = OverlayController(model: model, capturable: false)
        defer {
            model.clearAll()
            if let activeController = controller {
                for id in activeController.panelWindowIDs {
                    Self.liveWindow(for: id)?.orderOut(nil)
                }
            }
            controller = nil
            MainRunLoop.pump(0.01)
        }

        let splitX = visibleCalcRect.midX.rounded()
        let leftHalfMid = CGPoint(x: visibleCalcRect.minX + (splitX - visibleCalcRect.minX) * 0.5,
                                  y: visibleCalcRect.midY)
        let leftUpper = CGPoint(x: visibleCalcRect.minX + (splitX - visibleCalcRect.minX) * 0.35,
                                y: visibleCalcRect.minY + visibleCalcRect.height * 0.30)
        let leftLower = CGPoint(x: visibleCalcRect.minX + (splitX - visibleCalcRect.minX) * 0.65,
                                y: visibleCalcRect.minY + visibleCalcRect.height * 0.70)
        let rightHalfMid = CGPoint(x: splitX + (visibleCalcRect.maxX - splitX) * 0.5,
                                   y: visibleCalcRect.midY)
        let rightUpper = CGPoint(x: splitX + (visibleCalcRect.maxX - splitX) * 0.35,
                                 y: visibleCalcRect.minY + visibleCalcRect.height * 0.30)
        let rightLower = CGPoint(x: splitX + (visibleCalcRect.maxX - splitX) * 0.65,
                                 y: visibleCalcRect.minY + visibleCalcRect.height * 0.70)

        model.apply(.venue(.background(target)))
        model.apply(.agentCursor(leftHalfMid, .press))

        let activeController = try #require(controller)
        let overlayPanels = await Self.waitForOverlayPanels(in: activeController, expectedCount: expectedPanels)
        #expect(!overlayPanels.isEmpty, "OverlayController must create live overlay panels")
        #expect(overlayPanels.count == expectedPanels,
                "Expected \(expectedPanels) overlay panels (one per display), got \(overlayPanels.count)")
        for panel in overlayPanels {
            #expect(panel.sharingType == .none,
                    "Overlay panel \(panel.windowNumber) must have sharingType == .none")
            #expect(panel.ignoresMouseEvents,
                    "Overlay panel \(panel.windowNumber) must stay click-through")
        }

        // Verify the live overlay panels do not self-occlude Calculator before the covering window appears.
        model.refreshVisibleRegion()
        #expect(model.showsAgentCursor, "Agent cursor should be visible on uncovered Calculator")
        #expect(RectRegion.contains(model.visibleRegion, leftHalfMid),
                "Uncovered Calculator left half must be visible through excluded overlay panels")
        #expect(RectRegion.contains(model.visibleRegion, rightHalfMid),
                "Uncovered Calculator right half must be visible through excluded overlay panels")

        // 4. Create a real solid covering NSWindow ordered front over the RIGHT half of Calculator's frame.
        let coverWidth = ceil(fullBounds.width) + 20
        let coverHeight = ceil(fullBounds.height) + 20
        let coverGlobalY = fullBounds.minY - 10
        let initialCoverGlobal = CGRect(x: splitX, y: coverGlobalY, width: coverWidth, height: coverHeight)
        let initialCoverAppKit = ScreenGeometry.appKitRect(fromGlobal: initialCoverGlobal, primaryHeight: primaryHeight)

        let coveringWindow = CoveringWindow(
            contentRect: initialCoverAppKit,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        coveringWindow.isReleasedWhenClosed = false
        coveringWindow.isOpaque = true
        coveringWindow.alphaValue = 1.0
        coveringWindow.backgroundColor = .windowBackgroundColor
        coveringWindow.hasShadow = false
        coveringWindow.level = .floating
        coveringWindow.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        defer {
            coveringWindow.orderOut(nil)
            coveringWindow.close()
        }

        coveringWindow.orderFrontRegardless()
        coveringWindow.display()

        try #require(coveringWindow.windowNumber > 0, "Covering NSWindow must have a valid CGWindowID")
        let coverWindowID = UInt32(coveringWindow.windowNumber)
        let coverListed = await Self.waitUntil(timeout: .milliseconds(500), poll: .milliseconds(5)) {
            MainRunLoop.pump(0.002)
            return server.windows(above: target.windowID).contains(where: { $0.id == coverWindowID })
        }
        #expect(coverListed, "Covering NSWindow must appear above Calculator in LiveWindowServer")

        // Wait for OverlayModel's 10 Hz loop to reflect the half-covered state organically.
        let halfCoveredObserved = await Self.waitUntil(timeout: .milliseconds(600)) {
            guard let bounds = RectRegion.bounds(model.visibleRegion) else { return false }
            return abs(bounds.maxX - splitX) <= 2.0
        }
        #expect(halfCoveredObserved,
                "OverlayModel 10 Hz refresh did not clip to left half (maxX ~ \(splitX)); region=\(model.visibleRegion)")
        #expect(model.showsAgentCursor, "Half-covered Calculator must still show the clipped agent cursor")
        #expect(model.clipRegion == model.visibleRegion)

        // Left half points MUST be inside visible rects; right half points MUST be excluded.
        #expect(RectRegion.contains(model.visibleRegion, leftHalfMid), "Left-half center must be visible")
        #expect(RectRegion.contains(model.visibleRegion, leftUpper), "Left-half upper point must be visible")
        #expect(RectRegion.contains(model.visibleRegion, leftLower), "Left-half lower point must be visible")
        #expect(!RectRegion.contains(model.visibleRegion, rightHalfMid), "Covered right-half center must be excluded")
        #expect(!RectRegion.contains(model.visibleRegion, rightUpper), "Covered right-half upper point must be excluded")
        #expect(!RectRegion.contains(model.visibleRegion, rightLower), "Covered right-half lower point must be excluded")

        // 5. Drag covering NSWindow left in 3 smooth steps and measure clip-follow latency from setFrameOrigin.
        let halfWidth = splitX - visibleCalcRect.minX
        let stepShift = min(40.0, floor((halfWidth - 16.0) / 3.0))
        try #require(stepShift >= 10.0,
                     "Calculator half-width \(halfWidth) is too narrow for 3 smooth drag steps")

        var currentLeftX = splitX
        var stepLatenciesMs: [Double] = []
        stepLatenciesMs.reserveCapacity(3)

        for stepIndex in 1...3 {
            // Pace drag steps like a real drag gesture (~45 ms after the previous poll observation)
            // rather than phase-locking every move 1 ms after a 10 Hz tick.
            try await Task.sleep(for: .milliseconds(45))

            let previousLeftX = currentLeftX
            let nextLeftX = (previousLeftX - stepShift).rounded()
            let nextCoverGlobal = CGRect(x: nextLeftX, y: coverGlobalY, width: coverWidth, height: coverHeight)
            let nextCoverOrigin = ScreenGeometry.appKitRect(
                fromGlobal: nextCoverGlobal,
                primaryHeight: primaryHeight
            ).origin

            let moveStart = ContinuousClock.now
            coveringWindow.setFrameOrigin(nextCoverOrigin)
            coveringWindow.displayIfNeeded()
            MainRunLoop.pump(0.001)

            let updated = await Self.waitUntil(timeout: .milliseconds(500)) {
                guard let bounds = RectRegion.bounds(model.visibleRegion) else { return false }
                return abs(bounds.maxX - nextLeftX) <= 2.0
            }
            let latencyMs = Self.ms(moveStart.duration(to: .now))
            stepLatenciesMs.append(latencyMs)

            #expect(updated, "Drag step \(stepIndex) to x=\(nextLeftX) did not update visibleRegion in time")
            #expect(latencyMs < 150.0,
                    "Drag step \(stepIndex) clip-follow latency \(Self.fmt(latencyMs)) ms exceeded 150 ms")

            let newlyCoveredPoint = CGPoint(x: nextLeftX + (previousLeftX - nextLeftX) * 0.5, y: visibleCalcRect.midY)
            let stillVisiblePoint = CGPoint(x: visibleCalcRect.minX + (nextLeftX - visibleCalcRect.minX) * 0.5,
                                            y: visibleCalcRect.midY)
            #expect(!RectRegion.contains(model.visibleRegion, newlyCoveredPoint),
                    "Drag step \(stepIndex): newly covered point \(newlyCoveredPoint) must be excluded")
            #expect(RectRegion.contains(model.visibleRegion, stillVisiblePoint),
                    "Drag step \(stepIndex): remaining left strip point \(stillVisiblePoint) must stay visible")
            #expect(model.showsAgentCursor, "Drag step \(stepIndex): cursor should remain visible while partially uncovered")

            currentLeftX = nextLeftX
        }

        let sortedLatencies = stepLatenciesMs.sorted()
        let p50Ms = sortedLatencies[sortedLatencies.count / 2]
        #expect(p50Ms <= 100.0,
                "Clip-follow p50 latency \(Self.fmt(p50Ms)) ms exceeded 100 ms (samples: \(stepLatenciesMs.map { Self.fmt($0) }))")

        // 6. Full coverage: span all of Calculator and verify visible region empties and cursor hides.
        try await Task.sleep(for: .milliseconds(45))
        let fullCoverGlobal = CGRect(x: fullBounds.minX - 10, y: coverGlobalY,
                                     width: coverWidth, height: coverHeight)
        let fullCoverOrigin = ScreenGeometry.appKitRect(
            fromGlobal: fullCoverGlobal,
            primaryHeight: primaryHeight
        ).origin

        let fullStart = ContinuousClock.now
        coveringWindow.setFrameOrigin(fullCoverOrigin)
        coveringWindow.displayIfNeeded()
        MainRunLoop.pump(0.001)

        let fullyHidden = await Self.waitUntil(timeout: .milliseconds(500)) {
            model.visibleRegion.isEmpty && !model.showsAgentCursor
        }
        let fullCoverMs = Self.ms(fullStart.duration(to: .now))

        #expect(fullyHidden, "Full coverage must empty visibleRegion and hide the agent cursor")
        #expect(model.visibleRegion.isEmpty)
        #expect(model.clipRegion == [])
        #expect(!model.showsAgentCursor)
        #expect(fullCoverMs < 150.0,
                "Full-coverage hide latency \(Self.fmt(fullCoverMs)) ms exceeded 150 ms")

        let formattedSteps = stepLatenciesMs.map { Self.fmt($0) }.joined(separator: ", ")
        print("[BG9] Calculator wid=\(target.windowID) "
              + "frame=(\(Int(visibleCalcRect.minX)),\(Int(visibleCalcRect.minY)) "
              + "\(Int(visibleCalcRect.width))x\(Int(visibleCalcRect.height))) "
              + "panels=\(overlayPanels.count) sharingType=none stepShift=\(Int(stepShift))pt "
              + "dragLatencies=[\(formattedSteps)]ms p50=\(Self.fmt(p50Ms))ms "
              + "fullCover=\(Self.fmt(fullCoverMs))ms desktopOccluders=\(desktopOccluders.count)")
    }

    @MainActor
    @Test func bg9_reduceMotionAndIncreaseContrastLiveVariants() async throws {
        guard CheckEnvironment.screenBlocker() == nil else {
            print("[BG9] skipped: screen blocker active")
            return
        }
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        guard let primaryScreen = NSScreen.screens.first else {
            print("[BG9] skipped: no active NSScreen")
            return
        }
        let primaryHeight = primaryScreen.frame.height
        let allGlobals = NSScreen.screens.map {
            ScreenGeometry.globalRect(fromAppKit: $0.frame, primaryHeight: primaryHeight)
        }
        let primaryGlobal = allGlobals[0]
        let expectedPanels = allGlobals.count

        // Policy invariants for Reduce Motion and Increase Contrast.
        let normalMotion = AgentCursorMotion.forAccessibility(reduceMotion: false)
        let reducedMotion = AgentCursorMotion.forAccessibility(reduceMotion: true)
        #expect(normalMotion.glides && normalMotion.pulses)
        #expect(normalMotion.glideDuration == AgentCursorMetrics.glideDuration)
        #expect(normalMotion.pulseDuration == AgentCursorMetrics.pressPulseDuration)
        #expect(!reducedMotion.glides && !reducedMotion.pulses)
        #expect(reducedMotion.glideDuration == 0 && reducedMotion.pulseDuration == 0)
        #expect(reducedMotion.fadeDuration == AgentCursorMetrics.fadeDuration && reducedMotion.fadeDuration > 0)

        let standardStyle = AgentCursorStyle.forContrast(increased: false)
        let highContrastStyle = AgentCursorStyle.forContrast(increased: true)
        #expect(highContrastStyle.outerStrokeWidth > standardStyle.outerStrokeWidth)
        #expect(highContrastStyle.contrastBorderWidth > 0 && standardStyle.contrastBorderWidth == 0)
        #expect(highContrastStyle.ringStrokeWidth > standardStyle.ringStrokeWidth)
        #expect(highContrastStyle.shadowRadius == 0 && standardStyle.shadowRadius > 0)

        // Mount a live OverlayController + OverlayModel on the active display(s).
        let clipRect = CGRect(
            x: primaryGlobal.minX + max(40, (primaryGlobal.width - 200) * 0.5).rounded(),
            y: primaryGlobal.minY + max(60, (primaryGlobal.height - 200) * 0.5).rounded(),
            width: 200,
            height: 200
        )
        let target = TargetWindow(
            app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator",
                         pid: ProcessInfo.processInfo.processIdentifier),
            windowID: 99_001
        )
        let model = OverlayModel(
            readVisibleRegion: { _, _ in [clipRect] },
            waitTick: { _ in false }
        )
        var controller: OverlayController? = OverlayController(model: model, capturable: false)
        defer {
            model.clearAll()
            if let activeController = controller {
                for id in activeController.panelWindowIDs {
                    Self.liveWindow(for: id)?.orderOut(nil)
                }
            }
            controller = nil
            MainRunLoop.pump(0.01)
        }

        let centerPoint = CGPoint(x: clipRect.minX + 100, y: clipRect.minY + 100)
        model.apply(.venue(.background(target)))
        model.apply(.agentCursor(centerPoint, .press))

        let activeController = try #require(controller)
        let overlayPanels = await Self.waitForOverlayPanels(in: activeController, expectedCount: expectedPanels)
        #expect(!overlayPanels.isEmpty, "OverlayController must create live overlay panels")
        for panel in overlayPanels {
            #expect(panel.sharingType == .none,
                    "Live overlay panel \(panel.windowNumber) must have sharingType == .none")
            #expect(panel.ignoresMouseEvents)
            #expect(panel.level == .screenSaver)
        }

        let primaryPanel = try #require(
            overlayPanels.first(where: { $0.frame == primaryScreen.frame }) ?? overlayPanels.first
        )
        let host = try #require(primaryPanel.contentView as? NSHostingView<OverlayView>,
                                "Live overlay panel contentView must host OverlayView")

        // 1. Reduce Motion on the live overlay panel: no glide/pulse, crisp static press ring at radius 11.
        host.rootView = OverlayView(
            model: model,
            screen: primaryGlobal,
            screens: allGlobals,
            reduceMotionOverride: true,
            increasedContrastOverride: false
        )
        primaryPanel.displayIfNeeded()
        MainRunLoop.pump(0.02)

        let reduceMotionRep = try Self.render(
            OverlayView(
                model: model,
                screen: clipRect,
                screens: [clipRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
        )
        let staticRingPixels = Self.opaquePixels(in: reduceMotionRep, rect: CGRect(x: 85, y: 92, width: 8, height: 16))
        #expect(staticRingPixels > 5,
                "Reduce Motion press must render a crisp static ring around tip (got \(staticRingPixels) px)")

        // Move cursor under Reduce Motion on the live panel and ensure panel stays live & capture-excluded.
        model.apply(.agentCursor(CGPoint(x: clipRect.minX + 120, y: clipRect.minY + 110), .press))
        primaryPanel.displayIfNeeded()
        MainRunLoop.pump(0.02)
        #expect(model.showsAgentCursor)
        #expect(primaryPanel.isVisible)
        #expect(primaryPanel.sharingType == .none)

        // 2. Increase Contrast on the live overlay panel: stronger dark/white outline, no blur shadow.
        model.apply(.agentCursor(centerPoint, .move))
        host.rootView = OverlayView(
            model: model,
            screen: primaryGlobal,
            screens: allGlobals,
            reduceMotionOverride: true,
            increasedContrastOverride: true
        )
        primaryPanel.displayIfNeeded()
        MainRunLoop.pump(0.02)

        let standardRep = try Self.render(
            OverlayView(
                model: model,
                screen: clipRect,
                screens: [clipRect],
                reduceMotionOverride: true,
                increasedContrastOverride: false
            )
        )
        let contrastRep = try Self.render(
            OverlayView(
                model: model,
                screen: clipRect,
                screens: [clipRect],
                reduceMotionOverride: true,
                increasedContrastOverride: true
            )
        )
        let probeBox = CGRect(x: 90, y: 90, width: 36, height: 42)
        let standardSolid = Self.opaquePixels(in: standardRep, rect: probeBox, threshold: 240)
        let contrastSolid = Self.opaquePixels(in: contrastRep, rect: probeBox, threshold: 240)
        #expect(contrastSolid > standardSolid,
                "Increase Contrast must widen opaque border pixels (\(contrastSolid) vs \(standardSolid))")

        // Exercise typing and menu gestures under Increase Contrast on the live panel.
        for gesture: AgentGesture in [.type, .menu] {
            model.apply(.agentCursor(centerPoint, gesture))
            primaryPanel.displayIfNeeded()
            MainRunLoop.pump(0.01)
            #expect(model.agentCursor?.gesture == gesture)
            #expect(primaryPanel.sharingType == .none)
        }

        print("[BG9] accessibility live variants passed: "
              + "reduceMotion(glides=\(reducedMotion.glides), pulses=\(reducedMotion.pulses), staticRingPx=\(staticRingPixels)) "
              + "increaseContrast(solidPx=\(contrastSolid) vs standard=\(standardSolid)) "
              + "panels=\(overlayPanels.count) sharingType=none")
    }
}
