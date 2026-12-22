import CoreGraphics
import CoreVideo
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// A window whose content the test scripts: each shot is a 2× 420f buffer of the window's current size, grey `luma`
/// with an optional brighter patch (window-relative points).
final class FakeWindowSource: WindowShotSource, @unchecked Sendable {
    struct Script {
        var frame: CGRect? = CGRect(x: 163, y: 462, width: 230, height: 498)
        var luma: UInt8 = 90
        var patch: CGRect?
        var shotDelay: Duration = .milliseconds(4)
        /// Called before each shot with its index (0 first), to change the content as time goes by.
        var beforeShot: (@Sendable (Int, inout Script) -> Void)?
        var denyPermission = false
        /// What the window server says: on screen (while the window exists).
        var onScreen = true
    }

    let script = Mutex(Script())
    let shots = Atomic<Int>(0)
    let prepares = Atomic<Int>(0)
    static let scale = 2.0

    func set(_ change: (inout Script) -> Void) { script.withLock { change(&$0) } }

    func frame(of windowID: UInt32) -> CGRect? { script.withLock { $0.frame } }

    func isOnScreen(_ windowID: UInt32) -> Bool? { script.withLock { $0.frame == nil ? nil : $0.onScreen } }

    func prepare(_ windowID: UInt32, appName: String) async throws {
        prepares.add(1, ordering: .relaxed)
        if script.withLock({ $0.denyPermission }) { throw SuperdiveError.permission("Screen Recording") }
    }

    func shot(of windowID: UInt32, appName: String, frame: CGRect, maxLongSide: Int) async throws -> WindowShot {
        let index = shots.add(1, ordering: .relaxed).oldValue
        let current = script.withLock { script -> Script in
            script.beforeShot?(index, &script)
            return script
        }
        try await Task.sleep(for: current.shotDelay)
        let size = EyesGeometry.windowCaptureSize(pointSize: frame.size, scale: Self.scale, maxLongSide: maxLongSide)
        let patch = current.patch.map {
            CGRect(x: $0.minX * Self.scale, y: $0.minY * Self.scale, width: $0.width * Self.scale, height: $0.height * Self.scale)
        }
        return WindowShot(pixelBuffer: try Self.buffer(size: size, luma: current.luma, patch: patch), bufferSize: size)
    }

    func reset() async {}

    static func buffer(size: PixelSize, luma: UInt8, patch: CGRect?) throws -> SendablePixelBuffer {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, size.width, size.height,
                                         kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else { throw SuperdiveError.refused("no buffer") }
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let columns = patch.map { max(0, Int($0.minX))..<min(size.width, Int($0.maxX)) }
        let rows = patch.map { max(0, Int($0.minY))..<min(size.height, Int($0.maxY)) }
        for row in 0..<size.height {
            let line = y.advanced(by: row * yStride)
            memset(line, Int32(luma), size.width)
            if let columns, let rows, rows.contains(row), !columns.isEmpty {
                memset(line.advanced(by: columns.lowerBound), 230, columns.count)
            }
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<(size.height / 2) { memset(uv.advanced(by: row * uvStride), 128, size.width) }
        return SendablePixelBuffer(buffer: buffer)
    }
}

/// Answers whether the window is minimized.
final class MinimizedFlag: Sendable {
    let value = Atomic<Bool>(false)
    func set(_ minimized: Bool) { value.store(minimized, ordering: .relaxed) }
}

/// Scripted AXMinimized answers, nil (Accessibility can't tell) once they run out, and how many were read.
final class MinimizedAnswers: Sendable {
    let reads = Atomic<Int>(0)
    let queue = Mutex<[Bool?]>([])

    func next() -> Bool? {
        reads.add(1, ordering: .relaxed)
        return queue.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    }
}

@Suite(.serialized) struct WindowEyesTests {
    let target = TargetWindow(app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 4242), windowID: 213_771)

    func eyes(_ source: FakeWindowSource, minimized: MinimizedFlag = MinimizedFlag(), quiet: Duration = .milliseconds(40))
        -> WindowEyes {
        WindowEyes(target: target, source: source, minimized: { minimized.value.load(ordering: .relaxed) },
                   settle: SettleConfig(quietDuration: quiet))
    }

    @Test func observesTheWindowAloneInGlobalCoordinates() async throws {
        let source = FakeWindowSource()
        let eyes = eyes(source)
        try await eyes.start()
        #expect(source.prepares.load(ordering: .relaxed) == 1)
        let observation = try await eyes.observe(after: nil, detail: .look)
        #expect(observation.app == target.app)
        #expect(observation.frame.displayFrame == CGRect(x: 163, y: 462, width: 230, height: 498))
        #expect(!observation.frame.image.isEmpty)
        // Encoded for Jev as the display frames are: 1024 on the long side.
        #expect(observation.frame.pixelSize == CGSize(width: 472, height: 1024))
        // A box in the image maps onto global points by the window's origin: pixel / scale + origin.
        let pixel = CGPoint(x: 236, y: 512)
        let global = EyesGeometry.pixelsToRect(CGRect(origin: pixel, size: .zero), displayFrame: observation.frame.displayFrame,
                                               pixelSize: observation.frame.pixelSize).origin
        #expect(abs(global.x - (163 + 115)) < 0.5 && abs(global.y - (462 + 249)) < 0.5)
        await eyes.stop()
    }

    @Test func theMeasuringStickReadsThePixelsAndFrameALookUses() async throws {
        // bgcheck's geometry and covered rows measure these, not a capture of their own: a bright patch 20 pt in and
        // 100 pt down, 40 × 30 pt, found in the RGBA copy, maps back through the look's frame to the same points.
        let source = FakeWindowSource()
        source.set { $0.patch = CGRect(x: 20, y: 100, width: 40, height: 30) }
        let eyes = eyes(source)
        try await eyes.start()
        let shot = try await MeasureCapture.window(through: eyes)
        #expect(shot.frame == CGRect(x: 163, y: 462, width: 230, height: 498))
        #expect(shot.image.width == 460 && shot.image.height == 996)
        let box = try #require(PixelMeasure.box(of: (230, 230, 230), in: shot.image, tolerance: 12))
        let global = PixelMeasure.global(box, imageSize: CGSize(width: shot.image.width, height: shot.image.height), frame: shot.frame)
        #expect(PixelMeasure.edgeError(global, CGRect(x: 183, y: 562, width: 40, height: 30)) <= 0.5)
        // The 420f buffer reads back as its grey, not some other colour.
        let pixel = shot.image.pixel(4, 4)
        #expect(abs(pixel.r - 90) <= 3 && abs(pixel.g - 90) <= 3 && abs(pixel.b - 90) <= 3)
        // After a move, the frame is where the window is now, as the look's is.
        source.set { $0.frame = CGRect(x: 600, y: 300, width: 230, height: 498) }
        let moved = try await MeasureCapture.window(through: eyes)
        #expect(moved.frame.origin == CGPoint(x: 600, y: 300))
        let look = try await eyes.observe(after: nil, detail: .glance)
        #expect(look.frame.displayFrame == moved.frame)
        await eyes.stop()
    }

    @Test func the420fPixelsReadBackInTheirColours() throws {
        // The fixture's red and blue boxes, as BT.601 full-range YCbCr, read back as the colours the geometry row looks
        // for (within its tolerance of 40).
        func buffer(y: UInt8, cb: UInt8, cr: UInt8) throws -> CVPixelBuffer {
            var created: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
            guard CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                      attributes as CFDictionary, &created) == kCVReturnSuccess, let made = created else {
                throw SuperdiveError.refused("no buffer")
            }
            CVPixelBufferLockBaseAddress(made, [])
            defer { CVPixelBufferUnlockBaseAddress(made, []) }
            let luma = CVPixelBufferGetBaseAddressOfPlane(made, 0)!.assumingMemoryBound(to: UInt8.self)
            for row in 0..<8 { memset(luma.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(made, 0)), Int32(y), 8) }
            let chroma = CVPixelBufferGetBaseAddressOfPlane(made, 1)!.assumingMemoryBound(to: UInt8.self)
            for row in 0..<4 {
                let line = chroma.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(made, 1))
                for pair in 0..<4 { line[pair * 2] = cb; line[pair * 2 + 1] = cr }
            }
            return made
        }
        let red = try #require(MeasureCapture.rgba(try buffer(y: 76, cb: 85, cr: 255))).pixel(3, 3)
        #expect(red.r >= 240 && red.g <= 15 && red.b <= 15, "\(red)")
        let blue = try #require(MeasureCapture.rgba(try buffer(y: 29, cb: 255, cr: 107))).pixel(3, 3)
        #expect(blue.r <= 15 && blue.g <= 15 && blue.b >= 240, "\(blue)")
        // Anything but 420f isn't read.
        var bgra: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, nil, &bgra)
        #expect(MeasureCapture.rgba(try #require(bgra)) == nil)
    }

    @Test func rereadsTheWindowPositionOnEveryCapture() async throws {
        let source = FakeWindowSource()
        let eyes = eyes(source)
        try await eyes.start()
        let before = try await eyes.observe(after: .now, detail: .glance)
        #expect(before.frame.displayFrame.origin == CGPoint(x: 163, y: 462))
        // The user drags the window: the next frame has the new origin, and everything counts as changed.
        source.set { $0.frame = CGRect(x: 600, y: 300, width: 230, height: 498) }
        let after = try await eyes.observe(after: .now, detail: .glance)
        #expect(after.frame.displayFrame.origin == CGPoint(x: 600, y: 300))
        // A move is a display switch for the change history: every region counts as changed, even one whose pixels
        // are the same.
        #expect(await eyes.changed(CGRect(x: 600, y: 300, width: 5, height: 5), since: before.frame.sequence))
        #expect(await eyes.changed(nil, since: before.frame.sequence))
        // A resize changes the captured size too.
        source.set { $0.frame = CGRect(x: 600, y: 300, width: 400, height: 300) }
        let resized = try await eyes.observe(after: .now, detail: .look)
        #expect(resized.frame.displayFrame.size == CGSize(width: 400, height: 300))
        #expect(resized.frame.pixelSize == CGSize(width: 1024, height: 768))
        await eyes.stop()
    }

    @Test func aMinimizedWindowThrowsInsteadOfReturningAStaleImage() async throws {
        let source = FakeWindowSource()
        let minimized = MinimizedFlag()
        let eyes = eyes(source, minimized: minimized)
        try await eyes.start()
        _ = try await eyes.observe(after: nil, detail: .glance)
        let shots = source.shots.load(ordering: .relaxed)
        minimized.set(true)
        await #expect(throws: SuperdiveError.refused("Calculator's window is minimized.")) {
            try await eyes.observe(after: .now, detail: .glance)
        }
        #expect(source.shots.load(ordering: .relaxed) == shots)
        // A look that can't capture says the window changed rather than guessing it didn't.
        #expect(await eyes.changed(nil, since: 1))
        minimized.set(false)
        source.set { $0.frame = nil }
        await #expect(throws: SuperdiveError.refused("Calculator's window closed.")) {
            try await eyes.observe(after: .now, detail: .glance)
        }
        await eyes.stop()
    }

    @Test func aMinimizedStateAccessibilityCantReadIsAskedAgainThenCheckedAgainstTheWindowServer() async throws {
        let source = FakeWindowSource()
        let answers = MinimizedAnswers()
        answers.queue.withLock { $0 = [false] }
        let eyes = WindowEyes(target: target, source: source, minimized: { answers.next() }, reuseWithin: .zero)
        try await eyes.start()
        answers.reads.store(0, ordering: .relaxed)
        // Unknown twice, but the window server shows it on screen: a minimized window never is, so the look goes on.
        _ = try await eyes.observe(after: .now, detail: .glance)
        #expect(answers.reads.load(ordering: .relaxed) == 2)
        // Unknown on the first read, minimized on the second: refused.
        answers.queue.withLock { $0 = [nil, true] }
        await #expect(throws: SuperdiveError.refused("Calculator's window is minimized.")) {
            try await eyes.observe(after: .now, detail: .glance)
        }
        // Unknown, and not on screen (minimized, hidden or on another Space): a capture may be the old image, so no.
        source.set { $0.onScreen = false }
        let shots = source.shots.load(ordering: .relaxed)
        await #expect(throws: SuperdiveError.refused("Can't tell whether Calculator's window is minimized.")) {
            try await eyes.observe(after: .now, detail: .glance)
        }
        #expect(source.shots.load(ordering: .relaxed) == shots)
        #expect(await eyes.changed(nil, since: 1))
        // Accessibility knows it isn't minimized: off screen is fine (another Space captures fresh, measured).
        answers.queue.withLock { $0 = [false] }
        _ = try await eyes.observe(after: .now, detail: .glance)
        // Unknown and gone from the window server: closed.
        source.set { $0.frame = nil }
        await #expect(throws: SuperdiveError.refused("Calculator's window closed.")) {
            try await eyes.observe(after: .now, detail: .glance)
        }
        await eyes.stop()
    }

    @Test func reusesAFreshCaptureAndSharesOneUnderWay() async throws {
        let source = FakeWindowSource()
        source.set { $0.shotDelay = .milliseconds(20) }
        let eyes = WindowEyes(target: target, source: source, minimized: { false }, reuseWithin: Starved.patience)
        try await eyes.start()
        let warm = source.shots.load(ordering: .relaxed)
        #expect(warm == 1)
        // Within the reuse window, a look with no lower bound takes the warm capture.
        let first = try await eyes.observe(after: nil, detail: .glance)
        #expect(source.shots.load(ordering: .relaxed) == 1)
        // Three looks at once that must postdate now share one new capture.
        let now = ContinuousClock.now
        async let a = eyes.observe(after: now, detail: .glance)
        async let b = eyes.observe(after: now, detail: .look)
        async let c = eyes.observe(after: now, detail: .glance)
        let sequences = try await [a.frame.sequence, b.frame.sequence, c.frame.sequence]
        #expect(Set(sequences).count == 1)
        #expect(sequences[0] > first.frame.sequence)
        #expect(source.shots.load(ordering: .relaxed) == 2)
        await eyes.stop()
    }

    @Test func settlesOnceSuccessiveCapturesStopChanging() async throws {
        let source = FakeWindowSource()
        // The first three captures after the action each show a different value, then it stays.
        source.set {
            $0.beforeShot = { index, script in
                if (1...3).contains(index) { script.luma = UInt8(100 + index * 30) }
            }
        }
        let eyes = eyes(source, quiet: .milliseconds(40))
        try await eyes.start()
        let action = ContinuousClock.now
        try await eyes.settle(after: action, timeout: Starved.patience)
        let elapsed = action.duration(to: .now)
        let shots = source.shots.load(ordering: .relaxed)
        // The first, captures 1-3 that changed, and at least one that shows the window quiet since.
        #expect(shots >= 5)
        #expect(elapsed >= .milliseconds(40))
        #expect(elapsed < Starved.hang)
        await eyes.stop()
    }

    /// On a busy Mac one capture can take longer than the quiet time. The one that shows a change is no proof that the window
    /// is quiet since.
    @Test func aCaptureSlowerThanTheQuietTimeDoesNotSettleAMovingWindow() async throws {
        let source = FakeWindowSource()
        source.set {
            $0.shotDelay = .milliseconds(60)
            $0.beforeShot = { index, script in
                if (1...3).contains(index) { script.luma = UInt8(100 + index * 30) }
            }
        }
        let eyes = eyes(source, quiet: .milliseconds(40))
        try await eyes.start()
        try await eyes.settle(after: .now, timeout: Starved.patience)
        // The first look, the three that show a change, and one that shows none.
        #expect(source.shots.load(ordering: .relaxed) == 5)
        await eyes.stop()
    }

    @Test func aStillWindowSettlesAfterOneQuietPeriodWithAtLeastOneNewCapture() async throws {
        let source = FakeWindowSource()
        let eyes = eyes(source, quiet: .milliseconds(30))
        try await eyes.start()
        let before = source.shots.load(ordering: .relaxed)
        let action = ContinuousClock.now
        try await eyes.settle(after: action, timeout: Starved.patience)
        #expect(source.shots.load(ordering: .relaxed) > before)
        #expect(action.duration(to: .now) >= .milliseconds(30))
        #expect(action.duration(to: .now) < Starved.hang)
        await eyes.stop()
    }

    @Test func settleGivesUpAtItsTimeoutWithoutThrowing() async throws {
        let source = FakeWindowSource()
        source.set { $0.beforeShot = { index, script in script.luma = index % 2 == 0 ? 40 : 200 } }
        // It is never quiet for that long, so only the timeout can end it.
        let eyes = eyes(source, quiet: Starved.never)
        try await eyes.start()
        let start = ContinuousClock.now
        try await eyes.settle(after: start, timeout: .milliseconds(150))
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(150))
        #expect(elapsed < Starved.hang)
        await eyes.stop()
        // Stopped: returns at once.
        try await eyes.settle(after: .now, timeout: .seconds(5))
    }

    @Test func changeDetectionIsPerRegionOnAFreshCapture() async throws {
        let source = FakeWindowSource()
        let eyes = WindowEyes(target: target, source: source, minimized: { false }, reuseWithin: .zero)
        try await eyes.start()
        let seen = try await eyes.observe(after: nil, detail: .glance)
        // The 7 key (window-relative 57..114 × 300..347) lights up.
        source.set { $0.patch = CGRect(x: 57, y: 300, width: 57, height: 47) }
        let seven = CGRect(x: 163 + 57, y: 462 + 300, width: 57, height: 47)
        let display = CGRect(x: 163, y: 462, width: 230, height: 120)
        let before = source.shots.load(ordering: .relaxed)
        #expect(await eyes.changed(seven, since: seen.frame.sequence))
        #expect(source.shots.load(ordering: .relaxed) == before + 1)
        #expect(await eyes.changed(display, since: seen.frame.sequence) == false)
        #expect(await eyes.changed(nil, since: seen.frame.sequence))
        await eyes.stop()
    }

    @Test func cropsComeFromTheWindowBuffer() async throws {
        let source = FakeWindowSource()
        let eyes = eyes(source)
        try await eyes.start()
        let region = CGRect(x: 163 + 57, y: 462 + 300, width: 57, height: 47)
        let crop = try await eyes.crop(region)
        #expect(crop.displayFrame.contains(CGPoint(x: region.midX, y: region.midY)))
        #expect(CGRect(x: 163, y: 462, width: 230, height: 498).contains(crop.displayFrame.insetBy(dx: 0.5, dy: 0.5)))
        #expect(crop.pixelSize.width >= 280 && crop.pixelSize.height >= 280)
        #expect(!crop.image.isEmpty)
        await eyes.stop()
    }

    @Test func stoppedEyesRefuseAndFramesFromBeforeAStopCountAsChanged() async throws {
        let source = FakeWindowSource()
        let eyes = eyes(source)
        try await eyes.start()
        let old = try await eyes.observe(after: nil, detail: .glance)
        await eyes.stop()
        #expect(!eyes.isRunning)
        await #expect(throws: WindowEyes.notRunning) { try await eyes.observe(after: nil, detail: .glance) }
        #expect(await eyes.changed(nil, since: old.frame.sequence))
        try await eyes.start()
        let new = try await eyes.observe(after: .now, detail: .glance)
        #expect(new.frame.sequence > old.frame.sequence)
        #expect(await eyes.changed(CGRect(x: 170, y: 470, width: 5, height: 5), since: old.frame.sequence))
        #expect(await eyes.changed(CGRect(x: 170, y: 470, width: 5, height: 5), since: new.frame.sequence) == false)
        await eyes.stop()
    }

    @Test func framesHandedOutBeforeAStopCountAsChangedEvenAfterAFailedCapture() async throws {
        let source = FakeWindowSource()
        let minimized = MinimizedFlag()
        let eyes = WindowEyes(target: target, source: source, minimized: { minimized.value.load(ordering: .relaxed) },
                              reuseWithin: .zero)
        try await eyes.start()
        let seen = try await eyes.observe(after: nil, detail: .glance)
        // The window is minimized: the next look fails, which drops the latest capture.
        minimized.set(true)
        await #expect(throws: SuperdiveError.refused("Calculator's window is minimized.")) {
            try await eyes.observe(after: .now, detail: .glance)
        }
        await eyes.stop()
        // While stopped, it comes back with the 7 key lit.
        minimized.set(false)
        source.set { $0.patch = CGRect(x: 57, y: 300, width: 57, height: 47) }
        try await eyes.start()
        let seven = CGRect(x: 163 + 57, y: 462 + 300, width: 57, height: 47)
        #expect(await eyes.changed(seven, since: seen.frame.sequence))
        await eyes.stop()
    }

    @Test func aMoveWhileSettlingStartsTheQuietPeriodAgain() async throws {
        let source = FakeWindowSource()
        let lastMove = Mutex<ContinuousClock.Instant?>(nil)
        // The user drags the window, its pixels the same, from the start's capture on: each capture sees where the
        // window was moved during the one before (its frame is read first), so the first four after the action move.
        source.set {
            $0.beforeShot = { index, script in
                guard (0...3).contains(index) else { return }
                script.frame = CGRect(x: 183 + Double(index) * 20, y: 462, width: 230, height: 498)
                lastMove.withLock { $0 = .now }
            }
        }
        let eyes = eyes(source, quiet: .milliseconds(40))
        try await eyes.start()
        let action = ContinuousClock.now
        try await eyes.settle(after: action, timeout: .seconds(2))
        let settled = ContinuousClock.now
        let moved = try #require(lastMove.withLock { $0 })
        // Quiet for the whole period after the last move, not just after the action.
        #expect(moved.duration(to: settled) >= .milliseconds(40))
        await eyes.stop()
    }

    @Test func startFailsWithoutPermission() async {
        let source = FakeWindowSource()
        source.set { $0.denyPermission = true }
        await #expect(throws: SuperdiveError.permission("Screen Recording")) { try await eyes(source).start() }
    }

    @Test func taskEyesPausesAndResumesWindowCapture() async throws {
        let source = FakeWindowSource()
        let window = eyes(source)
        let task = TaskEyes(window)
        try await task.begin()
        let seen = try await task.observe(after: nil, detail: .glance)
        task.pause()
        await task.settled()
        #expect(!window.isRunning)
        // A look while paused waits for resume, then sees the window again.
        async let look = task.observe(after: nil, detail: .glance)
        try await Task.sleep(for: .milliseconds(30))
        task.resume()
        let after = try await look
        #expect(after.frame.sequence > seen.frame.sequence)
        // The user had the screen meanwhile: what was seen before the pause is stale.
        #expect(await task.changed(nil, since: seen.frame.sequence))
        task.end()
        await task.settled()
        #expect(!window.isRunning)
    }

    @Test func noWindowStreamOnThisPath() throws {
        let eyesFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/SuperdiveMac/Eyes")
        for file in ["WindowEyes.swift", "WindowCapture.swift"] {
            let source = try String(contentsOf: eyesFolder.appendingPathComponent(file), encoding: .utf8)
            let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
                .joined(separator: "\n")
            #expect(!code.contains("SCStream("), "\(file)")
            #expect(!code.contains("startCapture"), "\(file)")
            #expect(!code.contains("addStreamOutput"), "\(file)")
        }
        let capture = try String(contentsOf: eyesFolder.appendingPathComponent("WindowCapture.swift"), encoding: .utf8)
        #expect(capture.contains("SCScreenshotManager.captureSampleBuffer"))
        #expect(capture.contains("SCContentFilter(desktopIndependentWindow:"))
    }

    @Test func screenshotConfigurationIsTheWindowAloneAtItsOwnSize() {
        let config = ScreenshotWindowSource.configuration(size: PixelSize(width: 460, height: 996))
        #expect(config.width == 460 && config.height == 996)
        #expect(config.ignoreShadowsSingleWindow)
        #expect(!config.showsCursor)
        #expect(config.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        #expect(config.includeChildWindows)
    }

    @Test func startWarmupDoesNotExpireInitialShotReuseWindow() async throws {
        let source = FakeWindowSource()
        let eyes = WindowEyes(target: target, source: source, minimized: { false })
        #expect(eyes.reuseWithin == .milliseconds(100))
        try await eyes.start()
        #expect(source.shots.load(ordering: .relaxed) == 1)
        // Because encoder warmup runs concurrently/detached instead of blocking after the initial shot,
        // an immediate `observe(after: nil)` reuses the initial shot with zero double-capture.
        _ = try await eyes.observe(after: nil, detail: .look)
        #expect(source.shots.load(ordering: .relaxed) == 1)
        await eyes.stop()
    }

    @Test func settleAcceleratesOnTwoConsecutiveIdenticalShots35MsApart() async throws {
        let source = FakeWindowSource()
        source.set {
            $0.shotDelay = .milliseconds(38)
            $0.beforeShot = { index, script in
                if index == 1 { script.luma = 180 }
            }
        }
        // Quiet for longer than the test waits: only the 2-identical-shots >= 35 ms `onIdle` path can end the settle.
        let eyes = WindowEyes(
            target: target,
            source: source,
            minimized: { false },
            settle: SettleConfig(quietDuration: Starved.never, minIdleConfirmationLag: .milliseconds(35))
        )
        try await eyes.start()
        let action = ContinuousClock.now
        try await eyes.settle(after: action, timeout: Starved.never)
        let elapsed = action.duration(to: .now)
        #expect(elapsed < Starved.hang)
        #expect(source.shots.load(ordering: .relaxed) <= 4)
        await eyes.stop()
    }

    @Test func settleBurstCachesNotMinimizedFor250MsWhileObserveChecksLive() async throws {
        let source = FakeWindowSource()
        source.set {
            $0.shotDelay = .milliseconds(2)
            $0.beforeShot = { index, script in
                if (1...3).contains(index) { script.luma = UInt8(100 + index * 25) }
            }
        }
        let minimizedChecks = Atomic<Int>(0)
        let eyes = WindowEyes(
            target: target,
            source: source,
            minimized: {
                minimizedChecks.add(1, ordering: .relaxed)
                return false
            },
            settle: SettleConfig(quietDuration: .milliseconds(30)),
            shotSpacing: .milliseconds(10)
        )
        try await eyes.start()
        minimizedChecks.store(0, ordering: .relaxed)

        let began = ContinuousClock.now
        try await eyes.settle(after: .now, timeout: Starved.patience)
        let took = began.duration(to: .now)
        // One AX minimized check is good for 250 ms: a settle that is over by then asks once, and one that a busy Mac holds up
        // once more for each 250 ms. Never for every shot, as without the cache.
        let shots = source.shots.load(ordering: .relaxed), checks = minimizedChecks.load(ordering: .relaxed)
        #expect(shots >= 5)
        #expect(checks >= 1 && checks <= 1 + Int(took / .milliseconds(250)))
        #expect(checks < shots - 1, "one shot was taken before the settle")

        // Outside settle, `observe` still performs a live minimized check.
        _ = try await eyes.observe(after: .now, detail: .glance)
        #expect(minimizedChecks.load(ordering: .relaxed) == checks + 1)
        await eyes.stop()
    }
}

/// The screenshot source's window lookups, with the lookup and the capture stood in.
@Suite struct ScreenshotWindowSourceTests {
    final class Calls: Sendable {
        let lookups = Atomic<Int>(0)
        let failNext = Atomic<Bool>(false)
        let sizes = Mutex<[PixelSize]>([])
        /// The display scale under the window now; nil: on no display.
        let displayScale = Mutex<Double?>(2)
    }

    func source(_ calls: Calls) -> ScreenshotWindowSource {
        ScreenshotWindowSource(server: FakeWindowServer(), lookup: { _, _ in
            calls.lookups.add(1, ordering: .relaxed)
            return WindowFilter(filter: nil, scale: 2)
        }, capture: { _, size, _ in
            if calls.failNext.exchange(false, ordering: .relaxed) { throw SuperdiveError.refused("gone") }
            calls.sizes.withLock { $0.append(size) }
            return try FakeWindowSource.buffer(size: size, luma: 90, patch: nil)
        }, scale: { _ in calls.displayScale.withLock { $0 } })
    }

    @Test func eachShotUsesTheScaleOfTheDisplayTheWindowIsOnNow() async throws {
        let calls = Calls()
        let source = source(calls)
        let frame = CGRect(x: 163, y: 462, width: 230, height: 498)
        // Found on a 2x display.
        #expect(try await source.shot(of: 7, appName: "Calculator", frame: frame, maxLongSide: 4000).bufferSize
                == PixelSize(width: 460, height: 996))
        // Dragged to a 1x display: the same cached filter, captured at the new display's scale.
        calls.displayScale.withLock { $0 = 1 }
        #expect(try await source.shot(of: 7, appName: "Calculator", frame: frame, maxLongSide: 4000).bufferSize
                == PixelSize(width: 230, height: 498))
        #expect(calls.lookups.load(ordering: .relaxed) == 1)
        // On no display: the filter's own scale.
        calls.displayScale.withLock { $0 = nil }
        #expect(try await source.shot(of: 7, appName: "Calculator", frame: frame, maxLongSide: 4000).bufferSize
                == PixelSize(width: 460, height: 996))
    }

    @Test func theBackingScaleIsTheDisplayHoldingMostOfTheWindow() {
        let builtIn = (bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2.0)
        let external = (bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080), scale: 1.0)
        let displays = [builtIn, external]
        #expect(ScreenshotWindowSource.backingScale(of: CGRect(x: 100, y: 100, width: 400, height: 400), displays: displays) == 2)
        #expect(ScreenshotWindowSource.backingScale(of: CGRect(x: 1600, y: 100, width: 400, height: 400), displays: displays) == 1)
        // Across the edge: mostly on the external one.
        #expect(ScreenshotWindowSource.backingScale(of: CGRect(x: 1412, y: 100, width: 400, height: 400), displays: displays) == 1)
        #expect(ScreenshotWindowSource.backingScale(of: CGRect(x: 1212, y: 100, width: 400, height: 400), displays: displays) == 2)
        #expect(ScreenshotWindowSource.backingScale(of: CGRect(x: -900, y: -900, width: 400, height: 400), displays: displays) == nil)
    }

    @Test func findsTheWindowOnceAndAgainOnlyAfterAFailedShotOrForAnotherWindow() async throws {
        let calls = Calls()
        let source = source(calls)
        let frame = CGRect(x: 163, y: 462, width: 230, height: 498)
        try await source.prepare(7, appName: "Calculator")
        for _ in 0..<5 {
            let shot = try await source.shot(of: 7, appName: "Calculator", frame: frame, maxLongSide: 4000)
            // The window's points × its scale.
            #expect(shot.bufferSize == PixelSize(width: 460, height: 996))
        }
        #expect(calls.lookups.load(ordering: .relaxed) == 1)
        // A failed shot (the window may have closed) forgets it: the next shot looks it up again.
        calls.failNext.store(true, ordering: .relaxed)
        await #expect(throws: SuperdiveError.refused("gone")) {
            _ = try await source.shot(of: 7, appName: "Calculator", frame: frame, maxLongSide: 4000)
        }
        _ = try await source.shot(of: 7, appName: "Calculator", frame: frame, maxLongSide: 4000)
        #expect(calls.lookups.load(ordering: .relaxed) == 2)
        // Another window is looked up for itself.
        _ = try await source.shot(of: 8, appName: "Calculator", frame: frame, maxLongSide: 4000)
        #expect(calls.lookups.load(ordering: .relaxed) == 3)
        // And reset forgets it too.
        await source.reset()
        _ = try await source.shot(of: 8, appName: "Calculator", frame: frame, maxLongSide: 4000)
        #expect(calls.lookups.load(ordering: .relaxed) == 4)
    }
}
