import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SuperdiveCore
import Testing
@testable import SuperdiveMac

@Suite struct EyesEncoderTests {
    /// Creates an IOSurface-backed `420f` pixel buffer with 4 distinct-luma quadrants:
    /// top-left: 30 (dark), top-right: 100 (mid-dark), bottom-left: 170 (mid-bright), bottom-right: 240 (bright).
    private func makeQuadrant420fBuffer(width: Int, height: Int) throws -> SendablePixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attrs as CFDictionary,
            &pb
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
        let halfW = width / 2
        let halfH = height / 2

        for y in 0..<height {
            let row = yBase.advanced(by: y * yStride)
            let isBottom = y >= halfH
            let leftVal: UInt8 = isBottom ? 170 : 30
            let rightVal: UInt8 = isBottom ? 240 : 100
            for x in 0..<halfW { row[x] = leftVal }
            for x in halfW..<width { row[x] = rightVal }
        }

        // Neutral chroma (Cb = 128, Cr = 128) -> pure grayscale
        let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<(height / 2) {
            memset(uvBase.advanced(by: y * uvStride), 128, width)
        }

        return SendablePixelBuffer(buffer: buffer)
    }

    private func decodeJPEG(_ data: Data) throws -> (width: Int, height: Int, meanLuma: Double) {
        // Verify JPEG SOI / EOI markers
        try #require(data.count > 4)
        #expect(data[0] == 0xFF && data[1] == 0xD8)
        #expect(data[data.count - 2] == 0xFF && data[data.count - 1] == 0xD9)

        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = cgImage.width
        let h = cgImage.height

        var gray = [UInt8](repeating: 0, count: w * h)
        let ctx = try #require(
            CGContext(
                data: &gray,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
        )
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sum = gray.reduce(0) { $0 + Int($1) }
        return (w, h, Double(sum) / Double(gray.count))
    }

    @Test func hardwareJPEGEncoderProducesValidGlanceAndLookJPEGsFrom420f() throws {
        let buffer = try makeQuadrant420fBuffer(width: 1568, height: 1018)
        let encoder = HardwareJPEGEncoder(quality: EyesLimits.defaultQuality)
        defer { encoder.invalidateAll() }

        try encoder.warmUp(width: 768, height: 498)
        try encoder.warmUp(width: 1024, height: 664)

        let (glanceData, glanceMs) = try encoder.encode(buffer, targetWidth: 768, targetHeight: 498)
        let decodedGlance = try decodeJPEG(glanceData)
        #expect(decodedGlance.width == 768)
        #expect(decodedGlance.height == 498)
        #expect(glanceMs >= 0)
        // Average of (30, 100, 170, 240) == 135
        #expect(abs(decodedGlance.meanLuma - 135.0) < 12.0)

        let (lookData, lookMs) = try encoder.encode(buffer, targetWidth: 1024, targetHeight: 664)
        let decodedLook = try decodeJPEG(lookData)
        #expect(decodedLook.width == 1024)
        #expect(decodedLook.height == 664)
        #expect(lookMs >= 0)
    }

    @Test func hardwareJPEGEncoderCropsExactQuadrantsFromInRAM420fBuffer() throws {
        let buffer = try makeQuadrant420fBuffer(width: 1568, height: 1018)
        let encoder = HardwareJPEGEncoder(quality: EyesLimits.defaultQuality)
        defer { encoder.invalidateAll() }

        let cases: [(rect: CGRect, expectedLuma: Double)] = [
            (CGRect(x: 100, y: 80, width: 280, height: 280), 30.0),    // top-left
            (CGRect(x: 900, y: 80, width: 280, height: 280), 100.0),   // top-right
            (CGRect(x: 100, y: 600, width: 280, height: 280), 170.0),  // bottom-left
            (CGRect(x: 900, y: 600, width: 280, height: 280), 240.0),  // bottom-right
        ]

        for item in cases {
            let (jpeg, _) = try encoder.encodeCrop(
                buffer,
                sourcePixelRect: item.rect,
                targetWidth: Int(item.rect.width),
                targetHeight: Int(item.rect.height)
            )
            let decoded = try decodeJPEG(jpeg)
            #expect(decoded.width == Int(item.rect.width))
            #expect(decoded.height == Int(item.rect.height))
            #expect(
                abs(decoded.meanLuma - item.expectedLuma) < 12.0,
                "Expected luma ~\(item.expectedLuma), got \(decoded.meanLuma) for rect \(item.rect)"
            )
        }
    }

    @Test func frameStoreDeliversStrictlyAfterFramesAndSupportsSettleAndStats() async throws {
        let store = FrameStore(settleConfig: SettleConfig(quietDuration: .milliseconds(30), minIdleConfirmationLag: .milliseconds(10)))
        let displayFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let start = ContinuousClock.now
        store.markStarted(displayID: 1, displayFrame: displayFrame, at: start)

        let buf = try makeQuadrant420fBuffer(width: 1568, height: 1018)
        let t1 = ContinuousClock.now
        store.ingestFrame(
            pixelBuffer: buf,
            bufferSize: PixelSize(width: 1568, height: 1018),
            displayID: 1,
            displayFrame: displayFrame,
            changedCells: CellChangeMask(),
            dirtyRects: [],
            hasDirtyRects: false,
            capturedAt: t1
        )

        // Immediate observation when `after == nil`
        let f1 = try await store.waitForFrame(after: nil)
        #expect(f1.sequence == 1)

        // Waiting for a frame strictly after `t1` resumes when frame 2 arrives.
        // Give `staticFallbackDelay` plenty of headroom so a starved CI runner can't fire the static fallback
        // before the 15 ms sleep below ingests frame 2.
        let waiterTask = Task {
            try await store.waitForFrame(after: t1, staticFallbackDelay: Starved.never)
        }
        try await Task.sleep(for: .milliseconds(15))

        var mask = CellChangeMask()
        mask.set(column: 10, row: 10)
        store.ingestFrame(
            pixelBuffer: buf,
            bufferSize: PixelSize(width: 1568, height: 1018),
            displayID: 1,
            displayFrame: displayFrame,
            changedCells: mask,
            dirtyRects: [],
            hasDirtyRects: true,
            capturedAt: .now
        )

        let f2 = try await waiterTask.value
        #expect(f2.sequence == 2)
        #expect(f2.capturedAt > t1)
        #expect(store.hasChanged(in: nil, since: 1))
        #expect(!store.hasChanged(in: nil, since: 2))

        // Settle waits for the 30 ms quiet timer and returns without throwing.
        let settleStart = ContinuousClock.now
        try await store.waitForSettle(after: settleStart, timeout: .milliseconds(250))
        #expect(settleStart.duration(to: .now) >= .milliseconds(20))

        store.recordDroppedFrame()
        store.recordEncodeLatency(1.2)
        store.recordEncodeLatency(2.4)
        let stats = store.stats()
        #expect(stats.framesCaptured == 2)
        #expect(stats.framesDropped == 1)
        #expect(stats.framesEncoded == 2)
        #expect(stats.encodeMsP50 > 0)

        store.markStopped()
        #expect(!store.isRunning)
    }

    @Test func screenCaptureEyesRefusesObserveAndCropBeforeStart() async {
        let eyes = ScreenCaptureEyes()
        #expect(!eyes.isRunning)
        #expect(eyes.stats().fps == 0)

        await #expect(throws: SuperdiveError.self) {
            _ = try await eyes.observe(after: nil, detail: .glance)
        }
        await #expect(throws: SuperdiveError.self) {
            _ = try await eyes.crop(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        // Idempotent stop when never started
        await eyes.stop()
        #expect(!eyes.isRunning)
    }
}
