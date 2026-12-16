import CoreGraphics
import Foundation
import ImageIO
import SuperdiveCore
import Synchronization
import Vision

/// Tier 0 on-screen text recognizer backed by Apple Vision (`VNRecognizeTextRequest`).
///
/// Runs fast on-device OCR off the cooperative thread pool, converts Vision's normalized bottom-left
/// bounding boxes into CoreGraphics global display points (y down), and caches the most recent frame
/// inside a `Mutex` so repeat lookups on the same `Frame` return in <0.1 ms.
public final class AppleVisionOCR: ScreenOCR {
    private struct CacheEntry: Sendable {
        var sequence: UInt64
        var displayFrame: CGRect
        var lines: [ScreenTextLine]
    }

    private static let ocrQueue = DispatchQueue(label: "com.superdive.vision-ocr", qos: .userInitiated)
    private static let minimumUITextHeight: Float = 0.008
    private static let cachedSupportedLanguages: Set<String> = {
        let probe = VNRecognizeTextRequest()
        probe.recognitionLevel = .accurate
        return Set((try? probe.supportedRecognitionLanguages()) ?? [])
    }()

    private let recognitionLanguages: [String]
    private let cache = Mutex<CacheEntry?>(nil)

    public init(recognitionLanguages: [String] = ["en-US", "fi-FI", "de-DE"]) {
        self.recognitionLanguages = recognitionLanguages
    }

    /// Recognizes visible text lines in `frame` and maps their rects to `frame.displayFrame`.
    /// Never crashes on empty or corrupt image data; returns `[]` instead.
    public func recognizeText(in frame: Frame) async -> [ScreenTextLine] {
        if let cached = cachedLines(for: frame) {
            return cached
        }

        guard !frame.image.isEmpty,
              !frame.displayFrame.isNull,
              !frame.displayFrame.isInfinite,
              frame.displayFrame.width > 0,
              frame.displayFrame.height > 0 else {
            return []
        }

        let imageData = frame.image
        let displayFrame = frame.displayFrame
        let languages = recognitionLanguages

        let recognized: [ScreenTextLine]? = await withCheckedContinuation { continuation in
            Self.ocrQueue.async {
                let lines = Self.recognizeSync(
                    imageData: imageData,
                    displayFrame: displayFrame,
                    recognitionLanguages: languages
                )
                continuation.resume(returning: lines)
            }
        }

        guard let lines = recognized else {
            return []
        }

        storeCachedLines(lines, for: frame)
        return lines
    }

    /// Clears the single-frame OCR cache.
    public func clearCache() {
        cache.withLock { $0 = nil }
    }

    /// Converts a Vision normalized bottom-left `boundingBox` (`0...1`, y up) into global
    /// CoreGraphics display points (origin top-left, y down) within `displayFrame`.
    public static func convertBoundingBox(_ box: CGRect, displayFrame: CGRect) -> CGRect {
        let minX = min(max(box.minX, 0), 1)
        let maxX = min(max(box.maxX, 0), 1)
        let minY = min(max(box.minY, 0), 1)
        let maxY = min(max(box.maxY, 0), 1)
        let width = max(0, maxX - minX)
        let height = max(0, maxY - minY)

        return CGRect(
            x: displayFrame.minX + minX * displayFrame.width,
            y: displayFrame.minY + (1.0 - maxY) * displayFrame.height,
            width: width * displayFrame.width,
            height: height * displayFrame.height
        )
    }

    // MARK: - Cache

    private func cachedLines(for frame: Frame) -> [ScreenTextLine]? {
        cache.withLock { entry in
            guard let entry,
                  entry.sequence == frame.sequence,
                  entry.displayFrame == frame.displayFrame else {
                return nil
            }
            return entry.lines
        }
    }

    private func storeCachedLines(_ lines: [ScreenTextLine], for frame: Frame) {
        cache.withLock { entry in
            entry = CacheEntry(
                sequence: frame.sequence,
                displayFrame: frame.displayFrame,
                lines: lines
            )
        }
    }

    // MARK: - Vision Execution

    /// Decodes `imageData` and executes Vision text recognition synchronously on `ocrQueue`.
    /// Returns `nil` when `imageData` cannot be decoded into a valid `CGImage`.
    private static func recognizeSync(
        imageData: Data,
        displayFrame: CGRect,
        recognitionLanguages: [String]
    ) -> [ScreenTextLine]? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cgImage.width > 0,
              cgImage.height > 0 else {
            return nil
        }

        // `.accurate` runs Apple's Neural Engine recognizer (~55-75 ms on M-series) and reads realistic
        // 11-16 px macOS UI button labels cleanly; `.fast` uses the legacy recognizer and mangles small UI text.
        return performRecognition(
            on: cgImage,
            level: .accurate,
            displayFrame: displayFrame,
            recognitionLanguages: recognitionLanguages
        )
    }

    private static func performRecognition(
        on cgImage: CGImage,
        level: VNRequestTextRecognitionLevel,
        displayFrame: CGRect,
        recognitionLanguages: [String]
    ) -> [ScreenTextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = minimumUITextHeight

        if !recognitionLanguages.isEmpty, !cachedSupportedLanguages.isEmpty {
            let filtered = recognitionLanguages.filter { cachedSupportedLanguages.contains($0) }
            if !filtered.isEmpty {
                request.recognitionLanguages = filtered
            }
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results, !observations.isEmpty else {
            return []
        }

        var lines: [ScreenTextLine] = []
        lines.reserveCapacity(observations.count)

        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let rect = convertBoundingBox(observation.boundingBox, displayFrame: displayFrame)
            guard rect.width > 0, rect.height > 0 else { continue }
            lines.append(ScreenTextLine(text: text, frame: rect, confidence: candidate.confidence))
        }

        let displayHeight = max(displayFrame.height, 1)
        lines.sort { lhs, rhs in
            let leftBand = Int((((lhs.frame.midY - displayFrame.minY) / displayHeight) * 50.0).rounded())
            let rightBand = Int((((rhs.frame.midY - displayFrame.minY) / displayHeight) * 50.0).rounded())
            if leftBand != rightBand { return leftBand < rightBand }
            if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
            if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
            return lhs.text < rhs.text
        }

        return lines
    }
}
