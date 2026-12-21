import CoreGraphics
import Foundation
import ImageIO
import SuperdiveCore
import Synchronization
import Vision

/// Tier 0 on-screen text recognizer backed by Apple Vision (`VNRecognizeTextRequest`).
///
/// Runs fast on-device OCR off the cooperative thread pool, converts Vision's normalized bottom-left
/// bounding boxes into CoreGraphics global display points (y down), splits wide-gap button bars into
/// per-control bounding boxes, and caches recent frames inside a `Mutex` LRU keyed on pixel change
/// sequence so idle-promoted static frames return in <0.1 ms.
public final class AppleVisionOCR: ScreenOCR {
    private struct CacheKey: Equatable, Sendable {
        var changeKey: UInt64
        var displayID: UInt32?
        var displayFrame: CGRect
        var regionOfInterest: CGRect?
    }

    private struct CacheEntry: Sendable {
        var key: CacheKey
        var lines: [ScreenTextLine]
    }

    internal struct TokenBox: Sendable, Equatable {
        var range: Range<String.Index>
        var box: CGRect
    }

    internal struct TextSegment: Sendable, Equatable {
        var text: String
        var box: CGRect
    }

    private static let ocrQueue = DispatchQueue(label: "com.superdive.vision-ocr", qos: .userInteractive)
    private static let minimumUITextHeight: Float = 0.009
    private static let maxCacheEntries = 3
    private static let wideGapHeightMultiplier: CGFloat = 1.8
    private static let wideGapMinimumNormalized: CGFloat = 0.025
    private static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let cachedSupportedLanguages: Set<String> = {
        let probe = VNRecognizeTextRequest()
        probe.recognitionLevel = .accurate
        return Set((try? probe.supportedRecognitionLanguages()) ?? [])
    }()

    private let recognitionLanguages: [String]
    private let cache = Mutex<[CacheEntry]>([])
    private let warmed = Mutex<Bool>(false)

    public init(recognitionLanguages: [String] = ["en-US", "fi-FI", "de-DE"]) {
        if !recognitionLanguages.isEmpty, !Self.cachedSupportedLanguages.isEmpty {
            self.recognitionLanguages = recognitionLanguages.filter {
                Self.cachedSupportedLanguages.contains($0)
            }
        } else {
            self.recognitionLanguages = []
        }
    }

    /// Pre-warms Apple Vision's Neural Engine text recognition pipeline on `ocrQueue` once per instance
    /// using a tiny 64×32 synthetic image so the first real click avoids 150–400 ms cold ANE load latency.
    public func warmUp() async {
        let shouldWarm = warmed.withLock { alreadyWarmed -> Bool in
            guard !alreadyWarmed else { return false }
            alreadyWarmed = true
            return true
        }
        guard shouldWarm else { return }

        let languages = recognitionLanguages
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.ocrQueue.async {
                Self.performWarmUpSync(recognitionLanguages: languages)
                continuation.resume()
            }
        }
    }

    /// Recognizes visible text lines in `frame` and maps their rects to `frame.displayFrame`.
    /// Never crashes on empty or corrupt image data; returns `[]` instead.
    public func recognizeText(in frame: Frame) async -> [ScreenTextLine] {
        await recognizeText(in: frame, regionOfInterest: nil)
    }

    /// Recognizes visible text lines in `frame`, optionally restricted to a normalized Vision bottom-left
    /// `regionOfInterest` (`0...1` on both axes, y up), and maps their rects to `frame.displayFrame`.
    /// Never crashes on empty or corrupt image data; returns `[]` instead.
    public func recognizeText(in frame: Frame, regionOfInterest: CGRect?) async -> [ScreenTextLine] {
        let normalizedROI: CGRect?
        if let roi = regionOfInterest {
            guard !roi.isNull, !roi.isInfinite else { return [] }
            let clamped = roi.standardized.intersection(Self.unitRect)
            guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
                return []
            }
            normalizedROI = clamped == Self.unitRect ? nil : clamped
        } else {
            normalizedROI = nil
        }

        let cacheKey = Self.makeCacheKey(for: frame, regionOfInterest: normalizedROI)
        if let cached = cachedLines(for: cacheKey) {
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
                    recognitionLanguages: languages,
                    regionOfInterest: normalizedROI
                )
                continuation.resume(returning: lines)
            }
        }

        guard let lines = recognized else {
            return []
        }

        storeCachedLines(lines, for: cacheKey)
        return lines
    }

    /// Clears the OCR cache.
    public func clearCache() {
        cache.withLock { $0.removeAll(keepingCapacity: false) }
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

    /// Splits a multi-token OCR line into separate segments whenever adjacent tokens are separated by a
    /// horizontal gap exceeding `max(lineHeight * 1.8, 0.025)` (normalized Vision coordinates), so button
    /// bars like `"Cancel    Save"` or `"File   Edit   View"` get exact per-control bounding boxes.
    internal static func splitWideGapTokens(
        in rawText: String,
        tokens: [TokenBox],
        lineHeight: CGFloat,
        fallbackBox: CGRect
    ) -> [TextSegment] {
        guard tokens.count > 1 else {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [TextSegment(text: trimmed, box: fallbackBox)]
        }

        let gapThreshold = max(lineHeight * wideGapHeightMultiplier, wideGapMinimumNormalized)
        var segments: [TextSegment] = []
        var segmentStart = 0
        var segmentBox = tokens[0].box
        var didSplit = false

        for idx in 1..<tokens.count {
            let gap = tokens[idx].box.minX - tokens[idx - 1].box.maxX
            if gap > gapThreshold {
                let range = tokens[segmentStart].range.lowerBound..<tokens[idx - 1].range.upperBound
                let piece = String(rawText[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    segments.append(TextSegment(text: piece, box: segmentBox))
                }
                didSplit = true
                segmentStart = idx
                segmentBox = tokens[idx].box
            } else {
                segmentBox = segmentBox.union(tokens[idx].box)
            }
        }

        if !didSplit {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [TextSegment(text: trimmed, box: fallbackBox)]
        }

        let lastRange = tokens[segmentStart].range.lowerBound..<tokens[tokens.count - 1].range.upperBound
        let lastPiece = String(rawText[lastRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !lastPiece.isEmpty {
            segments.append(TextSegment(text: lastPiece, box: segmentBox))
        }
        return segments
    }

    // MARK: - Cache

    private static func makeCacheKey(for frame: Frame, regionOfInterest: CGRect?) -> CacheKey {
        CacheKey(
            changeKey: frame.lastChangeSequence ?? frame.sequence,
            displayID: frame.displayID,
            displayFrame: frame.displayFrame,
            regionOfInterest: regionOfInterest
        )
    }

    private func cachedLines(for key: CacheKey) -> [ScreenTextLine]? {
        cache.withLock { entries in
            guard let idx = entries.firstIndex(where: { $0.key == key }) else {
                return nil
            }
            let entry = entries.remove(at: idx)
            entries.append(entry)
            return entry.lines
        }
    }

    private func storeCachedLines(_ lines: [ScreenTextLine], for key: CacheKey) {
        cache.withLock { entries in
            if let idx = entries.firstIndex(where: { $0.key == key }) {
                entries.remove(at: idx)
            } else if entries.count >= Self.maxCacheEntries {
                entries.removeFirst()
            }
            entries.append(CacheEntry(key: key, lines: lines))
        }
    }

    // MARK: - Vision Execution

    private static func makeTextRequest(
        level: VNRequestTextRecognitionLevel,
        recognitionLanguages: [String],
        regionOfInterest: CGRect?
    ) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        request.minimumTextHeight = minimumUITextHeight
        if !recognitionLanguages.isEmpty {
            request.recognitionLanguages = recognitionLanguages
            request.automaticallyDetectsLanguage = false
        } else {
            request.automaticallyDetectsLanguage = true
        }
        if let roi = regionOfInterest {
            request.regionOfInterest = roi
        }
        return request
    }

    private static func performWarmUpSync(recognitionLanguages: [String]) {
        guard let context = CGContext(
            data: nil,
            width: 64,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        guard let cgImage = context.makeImage() else { return }

        let request = makeTextRequest(
            level: .accurate,
            recognitionLanguages: recognitionLanguages,
            regionOfInterest: nil
        )
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        try? handler.perform([request])
    }

    /// Decodes `imageData` and executes Vision text recognition synchronously on `ocrQueue`.
    /// Returns `nil` when `imageData` cannot be decoded into a valid `CGImage`.
    private static func recognizeSync(
        imageData: Data,
        displayFrame: CGRect,
        recognitionLanguages: [String],
        regionOfInterest: CGRect?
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
            recognitionLanguages: recognitionLanguages,
            regionOfInterest: regionOfInterest
        )
    }

    private static func performRecognition(
        on cgImage: CGImage,
        level: VNRequestTextRecognitionLevel,
        displayFrame: CGRect,
        recognitionLanguages: [String],
        regionOfInterest: CGRect?
    ) -> [ScreenTextLine] {
        let request = makeTextRequest(
            level: level,
            recognitionLanguages: recognitionLanguages,
            regionOfInterest: regionOfInterest
        )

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
            let segments = extractSegments(from: observation, candidate: candidate)
            for segment in segments {
                let rect = convertBoundingBox(segment.box, displayFrame: displayFrame)
                guard rect.width > 0, rect.height > 0 else { continue }
                lines.append(ScreenTextLine(text: segment.text, frame: rect, confidence: candidate.confidence))
            }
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

    private static func extractSegments(
        from observation: VNRecognizedTextObservation,
        candidate: VNRecognizedText
    ) -> [TextSegment] {
        let rawText = candidate.string
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var tokenRanges: [Range<String.Index>] = []
        var tokenStart: String.Index?
        for idx in rawText.indices {
            if rawText[idx].isWhitespace {
                if let start = tokenStart {
                    tokenRanges.append(start..<idx)
                    tokenStart = nil
                }
            } else if tokenStart == nil {
                tokenStart = idx
            }
        }
        if let start = tokenStart {
            tokenRanges.append(start..<rawText.endIndex)
        }

        guard tokenRanges.count > 1 else {
            return [TextSegment(text: trimmed, box: observation.boundingBox)]
        }

        var tokenBoxes: [TokenBox] = []
        tokenBoxes.reserveCapacity(tokenRanges.count)
        for range in tokenRanges {
            guard let box = (try? candidate.boundingBox(for: range))?.boundingBox,
                  !box.isNull, !box.isInfinite, box.width > 0, box.height > 0 else {
                return [TextSegment(text: trimmed, box: observation.boundingBox)]
            }
            tokenBoxes.append(TokenBox(range: range, box: box))
        }

        return splitWideGapTokens(
            in: rawText,
            tokens: tokenBoxes,
            lineHeight: observation.boundingBox.height,
            fallbackBox: observation.boundingBox
        )
    }
}
