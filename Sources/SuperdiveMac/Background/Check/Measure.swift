import Accelerate
import ApplicationServices
import CoreGraphics
import CoreML
import Foundation
import ScreenCaptureKit
import SuperdiveCore
import Vision

/// Whether live checks can run on this Mac now.
public enum CheckEnvironment {
    /// Why live checks can't run, or nil when they can. A locked screen leaves ScreenCaptureKit without a display.
    public static func screenBlocker(session: [String: Any]?, activeDisplays: Int) -> String? {
        if let locked = session?["CGSSessionScreenIsLocked"] as? NSNumber, locked.boolValue { return "screen locked" }
        if let onConsole = session?["kCGSSessionOnConsoleKey"] as? NSNumber, !onConsole.boolValue {
            return "this session isn't on the console"
        }
        if activeDisplays == 0 { return "no active display" }
        return nil
    }

    public static func screenBlocker() -> String? {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return screenBlocker(session: CGSessionCopyCurrentDictionary() as? [String: Any], activeDisplays: Int(count))
    }

    /// "macOS Version 27.0 (Build 27A123)": field 51 and the window-location function are private, so every report
    /// says which build it measured.
    public static var osBuild: String { "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)" }
}

/// An RGBA copy of an image, in RAM only, for measuring.
public struct RGBAImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// Row-major RGBA, 4 bytes a pixel.
    public let pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height * 4)
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init?(_ image: CGImage) {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: buffer)
    }

    @inline(__always)
    public func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let i = (y * width + x) * 4
        return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), Int(pixels[i + 3]))
    }
}

/// Pure measurements on captured images.
public enum PixelMeasure {
    /// The share of pixels (sampled on a grid of about 4,000) within `tolerance` of the image's most common colour.
    /// Near 1 for a blank capture (an empty or unrendered window), which differs from the screen without showing it.
    public static func dominantShare(_ image: RGBAImage, tolerance: Int = 8) -> Double {
        let step = max(1, Int((Double(image.width * image.height) / 4000).squareRoot()))
        var samples: [(Int, Int, Int)] = []
        for y in stride(from: 0, to: image.height, by: step) {
            for x in stride(from: 0, to: image.width, by: step) {
                let p = image.pixel(x, y)
                samples.append((p.r, p.g, p.b))
            }
        }
        guard !samples.isEmpty else { return 1 }
        var counts: [Int: Int] = [:]
        for (r, g, b) in samples { counts[(r / 16) << 8 | (g / 16) << 4 | (b / 16), default: 0] += 1 }
        let bucket = counts.max { $0.value < $1.value }!.key
        let centre = ((bucket >> 8) * 16 + 8, ((bucket >> 4) & 15) * 16 + 8, (bucket & 15) * 16 + 8)
        let near = samples.filter {
            abs($0.0 - centre.0) <= tolerance + 8 && abs($0.1 - centre.1) <= tolerance + 8 && abs($0.2 - centre.2) <= tolerance + 8
        }
        return Double(near.count) / Double(samples.count)
    }

    /// The pixel bounding box of pixels within `tolerance` of `color` on every channel; nil with fewer than `minimum`.
    public static func box(of color: (r: Int, g: Int, b: Int), in image: RGBAImage, tolerance: Int = 40,
                           minimum: Int = 20) -> CGRect? {
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1, count = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let p = image.pixel(x, y)
                guard abs(p.r - color.r) <= tolerance, abs(p.g - color.g) <= tolerance, abs(p.b - color.b) <= tolerance else {
                    continue
                }
                count += 1
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard count >= minimum else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    /// A pixel rectangle of an image of the window at `frame` (global points), in global points.
    public static func global(_ pixelRect: CGRect, imageSize: CGSize, frame: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .null }
        let sx = frame.width / imageSize.width, sy = frame.height / imageSize.height
        return CGRect(x: frame.minX + pixelRect.minX * sx, y: frame.minY + pixelRect.minY * sy,
                      width: pixelRect.width * sx, height: pixelRect.height * sy)
    }

    /// The largest difference between the edges of two rectangles, in points.
    public static func edgeError(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }

    /// Of the window image's pixels inside `rects` (global), sampled every `step` pixels, the share equal (sum of
    /// channel differences at most `tolerance`) to the display image's pixel at the same global point. The capture
    /// probe measured 1.3% for a fully covered Calculator: the window capture shows the window, not what covers it.
    public static func matchingFraction(window: RGBAImage, windowFrame: CGRect, display: RGBAImage, displayRect: CGRect,
                                        in rects: [CGRect], tolerance: Int = 30, step: Int = 2,
                                        detailOnly: Bool = false) -> (fraction: Double, samples: Int) {
        guard windowFrame.width > 0, windowFrame.height > 0, displayRect.width > 0, displayRect.height > 0 else { return (0, 0) }
        let wx = Double(window.width) / windowFrame.width, wy = Double(window.height) / windowFrame.height
        let dx = Double(display.width) / displayRect.width, dy = Double(display.height) / displayRect.height
        typealias Pixel = (r: Int, g: Int, b: Int, a: Int)
        func same(_ p: Pixel, _ q: Pixel) -> Bool { abs(p.r - q.r) + abs(p.g - q.g) + abs(p.b - q.b) <= tolerance }
        /// The window image's pixel at a global point, clamped to the image.
        func windowPixel(_ global: CGPoint) -> Pixel {
            window.pixel(min(window.width - 1, max(0, Int((global.x - windowFrame.minX) * wx))),
                         min(window.height - 1, max(0, Int((global.y - windowFrame.minY) * wy))))
        }
        var samples = 0, equal = 0
        for y in stride(from: 0, to: window.height, by: max(1, step)) {
            for x in stride(from: 0, to: window.width, by: max(1, step)) {
                let point = CGPoint(x: windowFrame.minX + (Double(x) + 0.5) / wx, y: windowFrame.minY + (Double(y) + 0.5) / wy)
                guard RectRegion.contains(rects, point), displayRect.contains(point) else { continue }
                let a = window.pixel(x, y)
                guard a.a >= 250 else { continue }
                let px = Int((point.x - displayRect.minX) * dx), py = Int((point.y - displayRect.minY) * dy)
                guard px >= 0, py >= 0, px < display.width, py < display.height else { continue }
                let b = display.pixel(px, py)
                if detailOnly {
                    // Only where the screen has detail (an edge, text): flat areas of a similar colour match by chance.
                    let rightX = min(display.width - 1, px + 2), belowY = min(display.height - 1, py + 2)
                    let right = display.pixel(rightX, py)
                    let below = display.pixel(px, belowY)
                    guard !same(right, b) || !same(below, b) else { continue }
                    samples += 1
                    // Equal only where the window image repeats the screen's edge, both sides of it: a light window
                    // under a light page with text matches the light side of every stroke by chance (46% seen live),
                    // while a capture of the screen would repeat the strokes themselves.
                    let rightPoint = CGPoint(x: displayRect.minX + (Double(rightX) + 0.5) / dx, y: point.y)
                    let belowPoint = CGPoint(x: point.x, y: displayRect.minY + (Double(belowY) + 0.5) / dy)
                    if same(a, b), same(windowPixel(rightPoint), right), same(windowPixel(belowPoint), below) { equal += 1 }
                    continue
                }
                samples += 1
                if same(a, b) { equal += 1 }
            }
        }
        return (samples == 0 ? 0 : Double(equal) / Double(samples), samples)
    }

    /// `matchingFraction` over several displays' images, each with the part of the screen it shows (`displayRect`),
    /// combined by their samples. Displays don't overlap, so no point is counted twice; points no image shows (off
    /// every screen) aren't counted at all.
    public static func matchingFraction(window: RGBAImage, windowFrame: CGRect, displays: [(image: RGBAImage, rect: CGRect)],
                                        in rects: [CGRect], tolerance: Int = 30, step: Int = 2,
                                        detailOnly: Bool = false) -> (fraction: Double, samples: Int) {
        var samples = 0
        var equal = 0.0
        for display in displays {
            let part = matchingFraction(window: window, windowFrame: windowFrame, display: display.image,
                                        displayRect: display.rect, in: rects, tolerance: tolerance, step: step,
                                        detailOnly: detailOnly)
            samples += part.samples
            equal += part.fraction * Double(part.samples)
        }
        return (samples == 0 ? 0 : equal / Double(samples), samples)
    }

    /// The share of pixels inside `region` (global) that differ between two images of the same window at `frame`.
    public static func changedFraction(_ a: RGBAImage, _ b: RGBAImage, frame: CGRect, in region: CGRect, tolerance: Int = 30) -> Double {
        guard a.width == b.width, a.height == b.height, frame.width > 0, frame.height > 0 else { return 1 }
        let sx = Double(a.width) / frame.width, sy = Double(a.height) / frame.height
        let local = region.intersection(frame)
        guard !local.isNull, local.width > 0, local.height > 0 else { return 0 }
        let x0 = max(0, Int((local.minX - frame.minX) * sx)), x1 = min(a.width, Int((local.maxX - frame.minX) * sx))
        let y0 = max(0, Int((local.minY - frame.minY) * sy)), y1 = min(a.height, Int((local.maxY - frame.minY) * sy))
        var total = 0, changed = 0
        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                let p = a.pixel(x, y), q = b.pixel(x, y)
                total += 1
                if abs(p.r - q.r) + abs(p.g - q.g) + abs(p.b - q.b) > tolerance { changed += 1 }
            }
        }
        return total == 0 ? 0 : Double(changed) / Double(total)
    }
}

/// Text found in an image: its string and pixel box (top-left origin).
public struct TextBox: Sendable, Equatable {
    public var text: String
    public var box: CGRect
}

/// Captures for measuring only: in RAM, never written to disk, never handed to the Pilot or a Brain. The display
/// capture holds whatever covers the target (the user's windows) and is only compared pixel by pixel.
enum MeasureCapture {
    /// One capture of the window through `eyes` (started): the very pixels a look hands to grounding (420f, scaled to
    /// fit, child windows included, before JPEG encoding) and the frame they map onto, as RGBA, with the text Vision
    /// finds in it when `readText`. Never a capture of its own, so the rows measure `WindowEyes`.
    static func window(through eyes: WindowEyes, readText: Bool = false) async throws
        -> (image: RGBAImage, frame: CGRect, text: [TextBox]) {
        let (buffer, frame) = try await eyes.capturedPixels(after: .now)
        guard let rgba = rgba(buffer.buffer) else { throw FixtureError.missing("The capture couldn't be read.") }
        guard readText else { return (rgba, frame, []) }
        guard let image = cgImage(rgba) else { throw FixtureError.missing("The capture couldn't be read.") }
        return (rgba, frame, try recognizeText(image))
    }

    /// One capture of `target` through a `WindowEyes` started for it and stopped after.
    static func window(_ target: TargetWindow, scoped: ScopedAccessibility, readText: Bool = false) async throws
        -> (image: RGBAImage, frame: CGRect, text: [TextBox]) {
        let eyes = WindowEyes(target: target, accessibility: scoped)
        try await eyes.start()
        do {
            let shot = try await window(through: eyes, readText: readText)
            await eyes.stop()
            return shot
        } catch {
            await eyes.stop()
            throw error
        }
    }

    /// `WindowEyes`' 420f buffer (full range, BT.601, sRGB, as `ScreenshotWindowSource.configuration` asks for) as
    /// RGBA, converted with vImage: no Core Image or GPU start-up. Nil for any other format.
    static func rgba(_ buffer: CVPixelBuffer) -> RGBAImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        var range = vImage_YpCbCrPixelRange(Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255, YpMax: 255, YpMin: 0,
                                            CbCrMax: 255, CbCrMin: 0)
        var conversion = vImage_YpCbCrToARGB()
        // ITU-R BT.601 (vImage's kvImage_YpCbCrToARGBMatrix_ITU_R_601_4, a global Swift 6 won't share).
        var matrix = vImage_YpCbCrToARGBMatrix(Yp: 1, Cr_R: 1.402, Cr_G: -0.714136, Cb_G: -0.344136, Cb_B: 1.772)
        guard vImageConvert_YpCbCrToARGB_GenerateConversion(&matrix, &range, &conversion,
                                                             kvImage420Yp8_CbCr8, kvImageARGB8888,
                                                             vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        var y = vImage_Buffer(data: luma, height: vImagePixelCount(height), width: vImagePixelCount(width),
                              rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
        var cbcr = vImage_Buffer(data: chroma, height: vImagePixelCount(height / 2), width: vImagePixelCount(width / 2),
                                 rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let converted = pixels.withUnsafeMutableBytes { raw -> Bool in
            var out = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                    rowBytes: width * 4)
            // ARGB as the conversion writes it, permuted to RGBA.
            let order: [UInt8] = [1, 2, 3, 0]
            return vImageConvert_420Yp8_CbCr8ToARGB8888(&y, &cbcr, &out, &conversion, order, 255,
                                                        vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        return converted ? RGBAImage(width: width, height: height, pixels: pixels) : nil
    }

    /// An RGBA copy as an sRGB image, for Vision.
    static func cgImage(_ image: RGBAImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(image.pixels) as CFData) else { return nil }
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The screen's pixels inside `rect` (global points), whatever window is on top there: one image per display the
    /// rect touches, each with the part of `rect` it shows (never the whole of `rect` when some of it is off screen or
    /// on another display).
    static func displays(_ rect: CGRect) async throws -> [(image: RGBAImage, rect: CGRect)] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var parts: [(image: RGBAImage, rect: CGRect)] = []
        for display in content.displays {
            let bounds = CGDisplayBounds(display.displayID)
            let part = rect.intersection(bounds)
            guard !part.isNull, part.width >= 1, part.height >= 1 else { continue }
            let scale = CGDisplayCopyDisplayMode(display.displayID).map { Double($0.pixelWidth) / Double(max(1, $0.width)) } ?? 2
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(x: part.minX - bounds.minX, y: part.minY - bounds.minY, width: part.width, height: part.height)
            config.width = Int(part.width * scale)
            config.height = Int(part.height * scale)
            config.showsCursor = false
            config.captureResolution = .best
            config.pixelFormat = kCVPixelFormatType_32BGRA
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let rgba = RGBAImage(image) else { throw FixtureError.missing("The capture couldn't be read.") }
            parts.append((rgba, part))
        }
        guard !parts.isEmpty else { throw FixtureError.missing("No display shows that part of the screen.") }
        return parts
    }

    /// Throws Vision's error rather than reading nothing.
    static func recognizeText(_ image: CGImage) throws -> [TextBox] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            // The Neural Engine runtime can fail ("e5rtError ... 13", seen live); the CPU reads the same text, slower.
            guard let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { true } else { false } }),
                  let stages = try? request.supportedComputeStageDevices.keys else { throw error }
            for stage in stages { request.setComputeDevice(cpu, for: stage) }
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        }
        let width = Double(image.width), height = Double(image.height)
        func pixels(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height)
        }
        return (request.results ?? []).flatMap { observation -> [TextBox] in
            guard let candidate = observation.topCandidates(1).first else { return [] }
            var boxes = [TextBox(text: candidate.string, box: pixels(observation.boundingBox))]
            // Vision reads a row of keys ("1 2 3") as one line: each word gets its own box too.
            let string = candidate.string
            var words: [Range<String.Index>] = []
            var start: String.Index?
            for index in string.indices {
                if string[index].isWhitespace {
                    if let begun = start { words.append(begun..<index); start = nil }
                } else if start == nil {
                    start = index
                }
            }
            if let begun = start { words.append(begun..<string.endIndex) }
            if words.count > 1 {
                for word in words {
                    guard let box = try? candidate.boundingBox(for: word)?.boundingBox else { continue }
                    boxes.append(TextBox(text: String(string[word]), box: pixels(box)))
                }
            }
            return boxes
        }
    }
}
