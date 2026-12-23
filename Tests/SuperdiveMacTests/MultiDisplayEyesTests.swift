import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// Deterministic tests for `ScreenCaptureEyes` multi-display layout, per-step target display switching,
/// negative-origin & mixed-scale coordinate mapping, Superdive own-window exclusion across displays,
/// and cross-display crop & change-history invalidation.
@Suite struct MultiDisplayEyesTests {
    private struct FakeStreamHandle: DisplayStreamHandle {}

    private struct SwitchRecord: Equatable, Sendable {
        var displayID: CGDirectDisplayID
        var ownPID: Int32
    }

    private final class FakeDisplaySystem: DisplaySystem, @unchecked Sendable {
        struct State: Sendable {
            var displays: [DisplayDescriptor]
            var names: [CGDirectDisplayID: String]
            var frontApp: AppInfo?
            var windows: [WindowDescriptor]
            var permission = true
            var startRecords: [SwitchRecord] = []
            var switchRecords: [SwitchRecord] = []
        }

        let ownPID: Int32
        let hidden = HiddenApps()
        let state: Mutex<State>
        /// Bound after `ScreenCaptureEyes` is constructed so `streamDidActivate` pushes real 420f buffers into its store.
        let storeRef = Mutex<FrameStore?>(nil)
        /// Distinct luma fill per display ID so tests can verify the encoded JPEG actually came from that display!
        let lumaByDisplay: [CGDirectDisplayID: UInt8]

        init(
            ownPID: Int32 = 900,
            displays: [DisplayDescriptor],
            names: [CGDirectDisplayID: String],
            frontApp: AppInfo?,
            windows: [WindowDescriptor],
            lumaByDisplay: [CGDirectDisplayID: UInt8]
        ) {
            self.ownPID = ownPID
            self.state = Mutex(State(displays: displays, names: names, frontApp: frontApp, windows: windows))
            self.lumaByDisplay = lumaByDisplay
        }

        func mutate(_ body: (inout State) -> Void) {
            state.withLock { body(&$0) }
        }

        func activeDisplays() -> [DisplayDescriptor] {
            state.withLock { $0.displays }
        }

        func frontmostApp() -> AppInfo? {
            state.withLock { $0.frontApp }
        }

        func onScreenWindows() -> [WindowDescriptor] {
            state.withLock { $0.windows }
        }

        func displayNames() async -> [CGDirectDisplayID: String] {
            state.withLock { $0.names }
        }

        func checkPermission() -> Bool {
            state.withLock { $0.permission }
        }

        func startStream(
            targetDisplayID: CGDirectDisplayID,
            ownPID: Int32,
            settings: ServiceSettings,
            outputBridge: StreamOutputBridge,
            captureQueue: DispatchQueue,
            beforeStart: @Sendable (CGDirectDisplayID, CGRect, PixelSize) -> Void
        ) async throws -> StartedDisplayStream {
            let display = resolveOrPrimary(targetDisplayID)
            let captureSize = captureSize(for: display)
            state.withLock { $0.startRecords.append(SwitchRecord(displayID: display.id, ownPID: ownPID)) }
            beforeStart(display.id, display.frame, captureSize)
            return StartedDisplayStream(
                handle: FakeStreamHandle(),
                displayID: display.id,
                displayFrame: display.frame,
                captureSize: captureSize
            )
        }

        func switchStream(
            _ handle: any DisplayStreamHandle,
            targetDisplayID: CGDirectDisplayID,
            ownPID: Int32,
            settings: ServiceSettings,
            currentCaptureSize: PixelSize?,
            beforeUpdate: @Sendable () -> Void
        ) async throws -> SwitchedDisplayStream {
            let display = resolveOrPrimary(targetDisplayID)
            let captureSize = captureSize(for: display)
            beforeUpdate()
            state.withLock { $0.switchRecords.append(SwitchRecord(displayID: display.id, ownPID: ownPID)) }
            return SwitchedDisplayStream(
                displayID: display.id,
                displayFrame: display.frame,
                captureSize: captureSize
            )
        }

        func streamDidActivate(
            _ handle: any DisplayStreamHandle,
            displayID: CGDirectDisplayID,
            displayFrame: CGRect,
            captureSize: PixelSize
        ) {
            guard let store = storeRef.withLock({ $0 }) else { return }
            let fill = lumaByDisplay[displayID] ?? 128
            guard let buffer = try? Self.makeUniform420fBuffer(width: captureSize.width, height: captureSize.height, luma: fill) else {
                return
            }
            store.ingestFrame(
                pixelBuffer: buffer,
                bufferSize: captureSize,
                displayID: displayID,
                displayFrame: displayFrame,
                changedCells: CellChangeMask(),
                dirtyRects: [],
                hasDirtyRects: false,
                capturedAt: .now
            )
        }

        func stopStream(_ handle: any DisplayStreamHandle, outputBridge: StreamOutputBridge) async {}

        private func resolveOrPrimary(_ targetID: CGDirectDisplayID) -> DisplayDescriptor {
            let displays = state.withLock { $0.displays }
            return displays.first(where: { $0.id == targetID })
                ?? displays.first(where: \.isMain)
                ?? displays[0]
        }

        private func captureSize(for display: DisplayDescriptor) -> PixelSize {
            let physical = CGSize(
                width: display.frame.width * display.scaleFactor,
                height: display.frame.height * display.scaleFactor
            )
            return EyesGeometry.captureSize(displayPixelSize: physical, maxLongSide: EyesLimits.maxImageSide)
        }

        static func makeUniform420fBuffer(width: Int, height: Int, luma: UInt8) throws -> SendablePixelBuffer {
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ]
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                attrs as CFDictionary, &pb
            )
            try #require(status == kCVReturnSuccess)
            let buffer = try #require(pb)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)

            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for y in 0..<height {
                memset(yBase.advanced(by: y * yStride), Int32(luma), width)
            }
            let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            for y in 0..<(height / 2) {
                memset(uvBase.advanced(by: y * uvStride), 128, width)
            }
            return SendablePixelBuffer(buffer: buffer)
        }
    }

    private static let primary = DisplayDescriptor(
        id: 100, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true, scaleFactor: 2.0
    )
    private static let leftNegative = DisplayDescriptor(
        id: 200, frame: CGRect(x: -1920, y: -120, width: 1920, height: 1080), isMain: false, scaleFactor: 1.0
    )
    private static let rightStudio = DisplayDescriptor(
        id: 300, frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440), isMain: false, scaleFactor: 2.0
    )

    private static func makeHarness(
        frontApp: AppInfo? = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 400),
        windows: [WindowDescriptor]
    ) -> (eyes: ScreenCaptureEyes, system: FakeDisplaySystem) {
        let system = FakeDisplaySystem(
            ownPID: 900,
            displays: [rightStudio, leftNegative, primary], // intentionally unsorted to test stable ordering
            names: [100: "Built-in Retina Display", 200: "Dell U2723QE", 300: "Studio Display"],
            frontApp: frontApp,
            windows: windows,
            lumaByDisplay: [100: 40, 200: 140, 300: 230]
        )
        let eyes = ScreenCaptureEyes(system: system, installSystemObservers: false)
        system.storeRef.withLock { $0 = eyes.store }
        return (eyes, system)
    }

    private static func decodeMeanLuma(_ jpeg: Data) throws -> Double {
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var gray = [UInt8](repeating: 0, count: image.width * image.height)
        let ctx = try #require(CGContext(
            data: &gray, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let sum = gray.reduce(0) { $0 + Int($1) }
        return Double(sum) / Double(gray.count)
    }

    @Test func populatesDisplayLayoutTracksFrontmostWindowAndExcludesOwnWindowsAcrossDisplays() async throws {
        // Superdive's own overlay/HUD windows sit on all 3 displays; frontmost app (400) has its document window on Left.
        let windows = [
            WindowDescriptor(ownerPID: 900, layer: 0, frame: CGRect(x: 100, y: 100, width: 500, height: 400)),
            WindowDescriptor(ownerPID: 900, layer: 0, frame: CGRect(x: -1800, y: 0, width: 500, height: 400)),
            WindowDescriptor(ownerPID: 900, layer: 0, frame: CGRect(x: 1600, y: 100, width: 500, height: 400)),
            WindowDescriptor(ownerPID: 400, layer: 0, frame: CGRect(x: -1500, y: 80, width: 1000, height: 700)),
        ]
        let (eyes, system) = Self.makeHarness(windows: windows)
        try await eyes.start()
        defer { Task { await eyes.stop() } }

        // Starts directly on Left display (id 200) and excludes Superdive's ownPID (900).
        #expect(system.state.withLock { $0.startRecords } == [SwitchRecord(displayID: 200, ownPID: 900)])

        let obs1 = try await eyes.observe(after: nil, detail: .look)
        #expect(obs1.frame.displayID == 200)
        #expect(obs1.frame.displayFrame == Self.leftNegative.frame)
        #expect(abs(try Self.decodeMeanLuma(obs1.frame.image) - 140) < 12)
        #expect(obs1.displays.map(\.id) == [100, 200, 300])
        #expect(obs1.displays.map(\.index) == [1, 2, 3])
        #expect(obs1.displays.map(\.name) == ["Built-in Retina Display", "Dell U2723QE", "Studio Display"])
        #expect(obs1.displays.map(\.scaleFactor) == [2.0, 1.0, 2.0])
        #expect(obs1.displays[0].isPrimary && !obs1.displays[0].isCaptured && !obs1.displays[0].hasFrontWindow)
        #expect(!obs1.displays[1].isPrimary && obs1.displays[1].isCaptured && obs1.displays[1].hasFrontWindow)
        #expect(!obs1.displays[2].isPrimary && !obs1.displays[2].isCaptured && !obs1.displays[2].hasFrontWindow)

        // Move the frontmost window to Studio Display (300); next observe switches automatically and excludes ownPID there too.
        system.mutate {
            $0.windows = [
                WindowDescriptor(ownerPID: 900, layer: 0, frame: CGRect(x: -1800, y: 0, width: 500, height: 400)),
                WindowDescriptor(ownerPID: 400, layer: 0, frame: CGRect(x: 1700, y: 120, width: 1400, height: 900)),
            ]
        }
        let obs2 = try await eyes.observe(after: nil, detail: .glance)
        #expect(obs2.frame.displayID == 300)
        #expect(obs2.frame.displayFrame == Self.rightStudio.frame)
        #expect(abs(try Self.decodeMeanLuma(obs2.frame.image) - 230) < 12)
        #expect(obs2.capturedDisplay?.index == 3)
        #expect(obs2.displays[2].isCaptured && obs2.displays[2].hasFrontWindow)
        #expect(system.state.withLock { $0.switchRecords } == [SwitchRecord(displayID: 300, ownPID: 900)])
    }

    @Test func explicitDisplaySwitchPinsCaptureSupportsRawIDAndNilRestoresAutoTracking() async throws {
        let windows = [
            WindowDescriptor(ownerPID: 400, layer: 0, frame: CGRect(x: 100, y: 100, width: 800, height: 600)),
        ]
        let (eyes, _) = Self.makeHarness(windows: windows)
        try await eyes.start()
        defer { Task { await eyes.stop() } }

        // Starts on primary display (index 1, id 100).
        let primaryObs = try await eyes.observe(after: nil, detail: .glance)
        #expect(primaryObs.frame.displayID == 100)

        // Explicit 1-based index 2 switches to Left negative-origin display while primary still holds front window.
        let leftObs = try await eyes.observe(after: nil, detail: .look, display: 2)
        #expect(leftObs.frame.displayID == 200)
        #expect(leftObs.frame.displayFrame == Self.leftNegative.frame)
        #expect(leftObs.displays[0].hasFrontWindow && !leftObs.displays[0].isCaptured)
        #expect(leftObs.displays[1].isCaptured && !leftObs.displays[1].hasFrontWindow)

        // Calling 2-arg `observe(after:detail:)` after `switchDisplay(to: 3)` keeps the explicit pin.
        try await eyes.switchDisplay(to: 3)
        let pinnedObs = try await eyes.observe(after: nil, detail: .glance)
        #expect(pinnedObs.frame.displayID == 300)

        // Raw CGDirectDisplayID fallback (200) works too.
        let byID = try await eyes.observe(after: nil, detail: .glance, display: 200)
        #expect(byID.frame.displayID == 200)

        // Unknown display selector (99) falls back cleanly to automatic frontmost-window display (100).
        let fallback = try await eyes.observe(after: nil, detail: .glance, display: 99)
        #expect(fallback.frame.displayID == 100)

        // Explicit `display: nil` returns to automatic frontmost-window tracking.
        try await eyes.switchDisplay(to: 3)
        let autoBack = try await eyes.observe(after: nil, detail: .glance, display: nil)
        #expect(autoBack.frame.displayID == 100)
    }

    @Test func displaySwitchInvalidatesChangeHistoryAndCropFollowsTargetDisplayRegion() async throws {
        let windows = [
            WindowDescriptor(ownerPID: 400, layer: 0, frame: CGRect(x: 100, y: 100, width: 800, height: 600)),
        ]
        let (eyes, _) = Self.makeHarness(windows: windows)
        try await eyes.start()
        defer { Task { await eyes.stop() } }

        let f1 = try await eyes.observe(after: nil, detail: .look, display: 1)
        #expect(f1.frame.displayID == 100)
        #expect(await !eyes.changed(CGRect(x: 200, y: 200, width: 60, height: 40), since: f1.frame.sequence))

        // Switching to Display 2 must invalidate change history for pre-switch frames, while starting clean on f2.
        let f2 = try await eyes.observe(after: nil, detail: .look, display: 2)
        #expect(f2.frame.displayID == 200)
        #expect(await eyes.changed(CGRect(x: 200, y: 200, width: 60, height: 40), since: f1.frame.sequence))
        #expect(await eyes.changed(nil, since: f1.frame.sequence))
        #expect(await !eyes.changed(nil, since: f2.frame.sequence))

        // Cropping a negative-origin region on Display 2 returns coveredDisplayFrame inside Display 2 with displayID 200.
        let leftButton = CGRect(x: -1800, y: -50, width: 40, height: 30)
        let leftCrop = try await eyes.crop(leftButton)
        #expect(leftCrop.displayID == 200)
        #expect(leftCrop.displayFrame.contains(leftButton))
        #expect(Self.leftNegative.frame.contains(leftCrop.displayFrame.insetBy(dx: 0.5, dy: 0.5)))
        #expect(abs(try Self.decodeMeanLuma(leftCrop.image) - 140) < 12)

        // Cropping a region on Display 3 while currently on Display 2 switches capture to Display 3 first.
        let rightButton = CGRect(x: 2000, y: 400, width: 50, height: 30)
        let rightCrop = try await eyes.crop(rightButton)
        #expect(rightCrop.displayID == 300)
        #expect(rightCrop.displayFrame.contains(rightButton))
        #expect(Self.rightStudio.frame.contains(rightCrop.displayFrame.insetBy(dx: 0.5, dy: 0.5)))
        #expect(abs(try Self.decodeMeanLuma(rightCrop.image) - 230) < 12)
    }

    @Test func displayArrangementGeometryChangeReconfiguresSameDisplayID() async throws {
        let windows = [
            WindowDescriptor(ownerPID: 400, layer: 0, frame: CGRect(x: 1700, y: 100, width: 800, height: 600)),
        ]
        let (eyes, system) = Self.makeHarness(windows: windows)
        try await eyes.start()
        defer { Task { await eyes.stop() } }

        let before = try await eyes.observe(after: nil, detail: .glance)
        #expect(before.frame.displayID == 300)
        #expect(before.frame.displayFrame == CGRect(x: 1512, y: 0, width: 2560, height: 1440))

        // User drags Studio Display to the left side in System Settings (same display ID, new negative origin).
        let movedStudio = DisplayDescriptor(
            id: 300, frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440), isMain: false, scaleFactor: 2.0
        )
        system.mutate {
            $0.displays = [Self.primary, movedStudio]
            $0.windows = [WindowDescriptor(ownerPID: 400, layer: 0, frame: CGRect(x: -2000, y: 100, width: 800, height: 600))]
        }

        let after = try await eyes.observe(after: nil, detail: .glance)
        #expect(after.frame.displayID == 300)
        #expect(after.frame.displayFrame == movedStudio.frame)
        #expect(after.capturedDisplay?.frame == movedStudio.frame)
    }
}
