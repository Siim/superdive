import CoreGraphics
import Foundation
import ImageIO
import SuperdiveCore
import Testing
@testable import SuperdiveMac

@Suite struct EyesLiveBenchTests {
    @Test func liveCaptureAndEncodeBench() async throws {
        guard ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1" else {
            return
        }

        let settings = ServiceSettings()
        let eyes = ScreenCaptureEyes(settings: settings)
        #expect(!eyes.isRunning)

        try await eyes.start()
        defer {
            Task { await eyes.stop() }
        }
        #expect(eyes.isRunning)

        // Wait for the very first frame after start.
        let warmupStart = ContinuousClock.now
        let firstObs = try await eyes.observe(after: nil, detail: .look)
        let firstObsMs = warmupStart.duration(to: .now).milliseconds

        #expect(firstObs.frame.format == .jpeg)
        #expect(firstObs.elements.isEmpty)
        #expect(firstObs.frame.sequence >= 1)
        #expect(firstObs.frame.pixelSize.width >= Double(EyesLimits.minImageSide))
        #expect(firstObs.frame.pixelSize.height >= Double(EyesLimits.minImageSide))
        #expect(firstObs.frame.pixelSize.width <= Double(EyesLimits.maxImageSide))
        #expect(firstObs.frame.pixelSize.height <= Double(EyesLimits.maxImageSide))
        #expect(firstObs.frame.displayFrame.width > 0 && firstObs.frame.displayFrame.height > 0)

        // Capture for 3.0 seconds while measuring observe latency at 768 (.glance), 1024 (.look),
        // and fresh `observe(after:)` latency.
        var observe768Latencies = LatencyHistogram(capacity: 128)
        var observe1024Latencies = LatencyHistogram(capacity: 128)
        var freshObserveLatencies = LatencyHistogram(capacity: 64)
        var lastSequence = firstObs.frame.sequence
        var sampleJPEG = firstObs.frame.image
        var samplePixelSize = firstObs.frame.pixelSize
        var glanceByteSize = 0
        var lookByteSize = 0

        let benchStart = ContinuousClock.now
        let benchEnd = benchStart.advanced(by: .seconds(3))
        var iteration = 0

        while ContinuousClock.now < benchEnd {
            let tGlance = ContinuousClock.now
            let gObs = try await eyes.observe(after: nil, detail: .glance)
            observe768Latencies.record(tGlance.duration(to: .now).milliseconds)
            glanceByteSize = gObs.frame.image.count
            #expect(gObs.frame.pixelSize.width >= 280 && gObs.frame.pixelSize.height >= 280)
            #expect(max(gObs.frame.pixelSize.width, gObs.frame.pixelSize.height) >= 768)

            let tLook = ContinuousClock.now
            let lObs = try await eyes.observe(after: nil, detail: .look)
            observe1024Latencies.record(tLook.duration(to: .now).milliseconds)
            lookByteSize = lObs.frame.image.count
            #expect(lObs.frame.pixelSize.width >= 280 && lObs.frame.pixelSize.height >= 280)
            sampleJPEG = lObs.frame.image
            samplePixelSize = lObs.frame.pixelSize

            if iteration % 4 == 0 {
                let mark = ContinuousClock.now
                let fresh = try await eyes.observe(after: mark, detail: .glance)
                freshObserveLatencies.record(mark.duration(to: .now).milliseconds)
                #expect(fresh.frame.capturedAt > mark)
                #expect(fresh.frame.sequence > lastSequence)
                lastSequence = fresh.frame.sequence
            }

            iteration += 1
            try await Task.sleep(for: .milliseconds(75))
        }

        // Snapshot achieved capture stats right at the end of the 3 s capture window.
        let captureStats = eyes.stats()

        // Measure isolated hardware JPEG encode p50/p95 at 768 (.glance) and 1024 (.look) on the live 420f buffer.
        var pureEncode768 = LatencyHistogram(capacity: 64)
        var pureEncode1024 = LatencyHistogram(capacity: 64)
        if let latest = eyes.store.latestFrame() {
            let glanceSize = EyesGeometry.encodeSize(sourcePixelSize: latest.bufferSize.cgSize, detail: .glance, settings: settings)
            let lookSize = EyesGeometry.encodeSize(sourcePixelSize: latest.bufferSize.cgSize, detail: .look, settings: settings)
            for _ in 0..<30 {
                let (_, ms768) = try eyes.encoder.encode(latest.pixelBuffer, targetWidth: glanceSize.width, targetHeight: glanceSize.height)
                pureEncode768.record(ms768)
                let (_, ms1024) = try eyes.encoder.encode(latest.pixelBuffer, targetWidth: lookSize.width, targetHeight: lookSize.height)
                pureEncode1024.record(ms1024)
            }
        }

        // Separate cold vs warm crop timing as well.
        let df = firstObs.frame.displayFrame
        let smallRegion = CGRect(x: df.minX + 24, y: df.minY + 24, width: 80, height: 60)
        var cropLatencies = LatencyHistogram(capacity: 32)
        var coldCropMs = 0.0
        var lastCrop: Frame?
        for i in 0..<15 {
            let tCrop = ContinuousClock.now
            let cropped = try await eyes.crop(smallRegion)
            let ms = tCrop.duration(to: .now).milliseconds
            if i == 0 {
                coldCropMs = ms
            } else {
                cropLatencies.record(ms)
            }
            #expect(cropped.format == .jpeg)
            #expect(cropped.pixelSize.width >= 280 && cropped.pixelSize.height >= 280)
            #expect(cropped.pixelSize.width <= 1568 && cropped.pixelSize.height <= 1568)
            #expect(cropped.displayFrame.contains(smallRegion))
            lastCrop = cropped
        }

        // Exercise settle(after:timeout:) and changed(_:since:).
        let settleMark = ContinuousClock.now
        try await eyes.settle(after: settleMark, timeout: .milliseconds(400))
        let settleMs = settleMark.duration(to: .now).milliseconds
        let didChange = await eyes.changed(nil, since: firstObs.frame.sequence)

        // Write ONE sample JPEG to /tmp for inspection, verify size & decoding, then delete it.
        let tmpPath = "/tmp/superdive-eyes-bench-\(UUID().uuidString).jpg"
        let tmpURL = URL(fileURLWithPath: tmpPath)
        defer {
            try? FileManager.default.removeItem(at: tmpURL)
        }
        try sampleJPEG.write(to: tmpURL, options: .atomic)
        let attrs = try FileManager.default.attributesOfItem(atPath: tmpPath)
        let fileSize = try #require(attrs[.size] as? NSNumber).intValue
        #expect(fileSize == sampleJPEG.count)
        #expect(fileSize > 1_000)

        let diskData = try Data(contentsOf: tmpURL)
        let imgSource = try #require(CGImageSourceCreateWithData(diskData as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(imgSource, 0, nil))
        #expect(cgImage.width == Int(samplePixelSize.width))
        #expect(cgImage.height == Int(samplePixelSize.height))

        try FileManager.default.removeItem(at: tmpURL)
        #expect(!FileManager.default.fileExists(atPath: tmpPath))

        let finalStats = eyes.stats()
        await eyes.stop()
        #expect(!eyes.isRunning)

        let cropSizeDesc = lastCrop.map { "\(Int($0.pixelSize.width))x\(Int($0.pixelSize.height))" } ?? "n/a"
        let appDesc = firstObs.app.map { "\($0.name) (\($0.bundleID ?? "no-bundle"), pid=\($0.pid))" } ?? "nil"
        print(
            """
            === SUPERDIVE EYES LIVE BENCH (3 s) ===
            displayFrame:      \(df)
            frontmostApp:      \(appDesc)
            achievedFPS:       \(String(format: "%.2f", captureStats.fps)) complete fps (captured=\(captureStats.framesCaptured), idle=\(captureStats.idleCallbacks), dropped=\(captureStats.framesDropped))
            statsEncodeMs:     p50=\(String(format: "%.2f", finalStats.encodeMsP50)) ms, p95=\(String(format: "%.2f", finalStats.encodeMsP95)) ms (total=\(finalStats.framesEncoded))
            encode 768px:      p50=\(String(format: "%.2f", pureEncode768.p50)) ms, p95=\(String(format: "%.2f", pureEncode768.p95)) ms (\(glanceByteSize) B)
            encode 1024px:     p50=\(String(format: "%.2f", pureEncode1024.p50)) ms, p95=\(String(format: "%.2f", pureEncode1024.p95)) ms (\(lookByteSize) B)
            observe 768px:     p50=\(String(format: "%.2f", observe768Latencies.p50)) ms, p95=\(String(format: "%.2f", observe768Latencies.p95)) ms
            observe 1024px:    p50=\(String(format: "%.2f", observe1024Latencies.p50)) ms, p95=\(String(format: "%.2f", observe1024Latencies.p95)) ms
            observe(after:)Ms: p50=\(String(format: "%.2f", freshObserveLatencies.p50)) ms, p95=\(String(format: "%.2f", freshObserveLatencies.p95)) ms (firstObs=\(String(format: "%.2f", firstObsMs)) ms)
            cropMs (warm):     p50=\(String(format: "%.2f", cropLatencies.p50)) ms, p95=\(String(format: "%.2f", cropLatencies.p95)) ms (cold=\(String(format: "%.2f", coldCropMs)) ms, size=\(cropSizeDesc))
            settleMs:          \(String(format: "%.2f", settleMs)) ms (changedSinceFirst=\(didChange))
            sampleJPEG (/tmp): \(Int(samplePixelSize.width))x\(Int(samplePixelSize.height)), \(fileSize) bytes (verified & deleted)
            ======================================
            """
        )
    }
}
