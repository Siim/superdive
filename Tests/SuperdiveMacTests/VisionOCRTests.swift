import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SuperdiveCore
import SuperdiveMac
import Testing
import UniformTypeIdentifiers

@Suite struct VisionOCRTests {
    private struct DrawnLabel {
        let text: String
        /// Baseline origin in `CGContext` coordinates (origin bottom-left, y up).
        let origin: CGPoint
        let fontSize: CGFloat
    }

    /// Renders crisp bold black text onto a solid white `CGContext` and encodes as PNG or JPEG.
    private func renderSyntheticImage(
        width: Int = 800,
        height: Int = 400,
        format: ImageFormat = .png,
        labels: [DrawnLabel]
    ) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)

        let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

        for label in labels {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, label.fontSize, nil)
            let attributed = NSAttributedString(
                string: label.text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): black,
                ]
            )
            let ctLine = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            context.textMatrix = .identity
            context.textPosition = label.origin
            CTLineDraw(ctLine, context)
        }

        let cgImage = try #require(context.makeImage())
        let mutableData = NSMutableData()
        let typeIdentifier: CFString = (format == .png ? UTType.png.identifier : UTType.jpeg.identifier) as CFString
        let destination = try #require(
            CGImageDestinationCreateWithData(mutableData as CFMutableData, typeIdentifier, 1, nil)
        )
        CGImageDestinationAddImage(destination, cgImage, nil)
        try #require(CGImageDestinationFinalize(destination))
        return mutableData as Data
    }

    @Test func recognizesComposeTopLeftAndArchiveBottomRightAndHitsCache() async throws {
        // CGContext is y-up: y=310 sits near the top of the 400px image; y=50 sits near the bottom.
        let imageData = try renderSyntheticImage(
            width: 800,
            height: 400,
            format: .png,
            labels: [
                DrawnLabel(text: "Compose", origin: CGPoint(x: 40, y: 310), fontSize: 44),
                DrawnLabel(text: "Archive", origin: CGPoint(x: 540, y: 50), fontSize: 44),
            ]
        )

        let displayFrame = CGRect(x: 0, y: 0, width: 800, height: 400)
        let frame = Frame(
            sequence: 1,
            capturedAt: .now,
            image: imageData,
            format: .png,
            pixelSize: CGSize(width: 800, height: 400),
            displayFrame: displayFrame
        )

        let ocr = AppleVisionOCR()
        let lines = await ocr.recognizeText(in: frame)

        guard case .matched(let compose) = OCRMatch.match(target: "Compose", in: lines) else {
            Issue.record("Expected 'Compose' to be recognized; got \(lines.map(\.text))")
            return
        }
        guard case .matched(let archive) = OCRMatch.match(target: "Archive", in: lines) else {
            Issue.record("Expected 'Archive' to be recognized; got \(lines.map(\.text))")
            return
        }

        // CoreGraphics display space is y-down: Compose in top-left quadrant, Archive in bottom-right.
        #expect(compose.frame.width > 0 && compose.frame.height > 0)
        #expect(compose.frame.midX < 400)
        #expect(compose.frame.midY < 200)

        #expect(archive.frame.width > 0 && archive.frame.height > 0)
        #expect(archive.frame.midX > 400)
        #expect(archive.frame.midY > 200)

        // Repeat lookup on the exact same Frame hits the Mutex cache.
        let repeated = await ocr.recognizeText(in: frame)
        #expect(repeated == lines)

        // Deterministic cache proof: same (sequence, displayFrame) with empty image returns cached lines
        // without re-running Vision, while a new sequence misses the cache and returns [].
        let sameKeyProbe = Frame(
            sequence: 1,
            capturedAt: .now,
            image: Data(),
            format: .png,
            pixelSize: CGSize(width: 800, height: 400),
            displayFrame: displayFrame
        )
        let cachedFromSameKey = await ocr.recognizeText(in: sameKeyProbe)
        #expect(cachedFromSameKey == lines)

        let nextSequenceEmpty = Frame(
            sequence: 2,
            capturedAt: .now,
            image: Data(),
            format: .png,
            pixelSize: CGSize(width: 800, height: 400),
            displayFrame: displayFrame
        )
        let missResult = await ocr.recognizeText(in: nextSequenceEmpty)
        #expect(missResult.isEmpty)
    }

    @Test func mapsCoordinatesOntoOffsetSecondaryDisplayAndHandlesJPEG() async throws {
        let imageData = try renderSyntheticImage(
            width: 800,
            height: 400,
            format: .jpeg,
            labels: [
                DrawnLabel(text: "Compose", origin: CGPoint(x: 40, y: 310), fontSize: 44),
                DrawnLabel(text: "Archive", origin: CGPoint(x: 540, y: 50), fontSize: 44),
            ]
        )

        let offsetDisplay = CGRect(x: 1440, y: 100, width: 800, height: 400)
        let frame = Frame(
            sequence: 7,
            capturedAt: .now,
            image: imageData,
            format: .jpeg,
            pixelSize: CGSize(width: 800, height: 400),
            displayFrame: offsetDisplay
        )

        let ocr = AppleVisionOCR()
        let lines = await ocr.recognizeText(in: frame)

        guard case .matched(let compose) = OCRMatch.match(target: "Compose button", in: lines),
              case .matched(let archive) = OCRMatch.match(target: "Archive button", in: lines) else {
            Issue.record("Expected both labels on offset display JPEG; got \(lines.map(\.text))")
            return
        }

        #expect(compose.frame.midX > 1440 && compose.frame.midX < 1840)
        #expect(compose.frame.midY > 100 && compose.frame.midY < 300)

        #expect(archive.frame.midX > 1840 && archive.frame.midX < 2240)
        #expect(archive.frame.midY > 300 && archive.frame.midY < 500)
    }

    @Test func neverCrashesOnEmptyOrCorruptImageData() async {
        let ocr = AppleVisionOCR()
        let display = CGRect(x: 0, y: 0, width: 800, height: 400)

        let emptyFrame = Frame(
            sequence: 10,
            capturedAt: .now,
            image: Data(),
            format: .png,
            pixelSize: CGSize(width: 800, height: 400),
            displayFrame: display
        )
        #expect(await ocr.recognizeText(in: emptyFrame).isEmpty)

        let corruptFrame = Frame(
            sequence: 11,
            capturedAt: .now,
            image: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF, 0x13, 0x37]),
            format: .png,
            pixelSize: CGSize(width: 800, height: 400),
            displayFrame: display
        )
        #expect(await ocr.recognizeText(in: corruptFrame).isEmpty)

        let zeroDisplayFrame = Frame(
            sequence: 12,
            capturedAt: .now,
            image: Data("not an image".utf8),
            format: .jpeg,
            pixelSize: .zero,
            displayFrame: .zero
        )
        #expect(await ocr.recognizeText(in: zeroDisplayFrame).isEmpty)
    }

    @Test func convertBoundingBoxFlipsYAxisAndClamps() {
        let display = CGRect(x: 100, y: 50, width: 800, height: 400)
        // Vision bottom-left (0.1, 0.75) size (0.2, 0.15) -> maxY = 0.90 -> CG top = 50 + 0.10 * 400 = 90.
        let visionBox = CGRect(x: 0.1, y: 0.75, width: 0.2, height: 0.15)
        let cgRect = AppleVisionOCR.convertBoundingBox(visionBox, displayFrame: display)

        #expect(abs(cgRect.minX - 180) < 0.001)
        #expect(abs(cgRect.minY - 90) < 0.001)
        #expect(abs(cgRect.width - 160) < 0.001)
        #expect(abs(cgRect.height - 60) < 0.001)

        let clamped = AppleVisionOCR.convertBoundingBox(
            CGRect(x: -0.1, y: -0.2, width: 1.5, height: 1.5),
            displayFrame: CGRect(x: 0, y: 0, width: 1000, height: 500)
        )
        #expect(clamped == CGRect(x: 0, y: 0, width: 1000, height: 500))
    }

    @Test func recognizesRealisticSmallMacOSUILabelsIncludingEstonian() async throws {
        // Simulates a 1024×640 look frame with ~11.5 px macOS toolbar buttons in English and Estonian.
        let imageData = try renderSyntheticImage(
            width: 1024,
            height: 640,
            format: .jpeg,
            labels: [
                DrawnLabel(text: "Compose", origin: CGPoint(x: 80, y: 560), fontSize: 11.5),
                DrawnLabel(text: "Settings", origin: CGPoint(x: 260, y: 560), fontSize: 11.5),
                DrawnLabel(text: "Saada", origin: CGPoint(x: 460, y: 560), fontSize: 11.5),
                DrawnLabel(text: "Sätted", origin: CGPoint(x: 640, y: 560), fontSize: 11.5),
            ]
        )

        let displayFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Frame(
            sequence: 20,
            capturedAt: .now,
            image: imageData,
            format: .jpeg,
            pixelSize: CGSize(width: 1024, height: 640),
            displayFrame: displayFrame
        )

        let ocr = AppleVisionOCR()
        let lines = await ocr.recognizeText(in: frame)

        for target in ["Compose", "Settings", "Saada", "Sätted"] {
            guard case .matched = OCRMatch.match(target: target, in: lines) else {
                Issue.record("Expected small UI label '\(target)' to match; got \(lines.map(\.text))")
                return
            }
        }
    }
}
