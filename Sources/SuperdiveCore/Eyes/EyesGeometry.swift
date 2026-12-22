import CoreGraphics
import Foundation

/// Sizing and encoding bounds shared by Eyes and the Jev vision API.
public enum EyesLimits {
    /// Minimum pixel length on either side accepted by the Jev vision API.
    public static let minImageSide: Int = 280
    /// Maximum pixel length on either side accepted by the Jev vision API and SCStream capture.
    public static let maxImageSide: Int = 1568
    /// Default hardware JPEG compression quality (~0.68 balances sharp UI text with tiny payloads).
    public static let defaultQuality: Float = 0.68
    /// Default ScreenCaptureKit queue depth.
    public static let defaultQueueDepth: Int = 4
    /// Default settle quiet interval, whatever the frame rate (about 5 frames at 60 fps, 2 at 24).
    public static let defaultQuietDuration: Duration = .milliseconds(85)
    /// Shorter settle quiet interval used by `SpeedPreset.fastest` (about 2 frames at 60 fps, 1 at 24).
    public static let fastestQuietDuration: Duration = .milliseconds(40)
    /// Default fraction of 64×40 cells that must change to count as a settle-resetting change (0.5%).
    public static let defaultSettleChangeFraction: Double = 0.005
    /// Default number of frames retained in the change history ring buffer.
    public static let defaultHistoryCapacity: Int = 96
}

/// Integer pixel dimensions guaranteed to be even and positive.
public struct PixelSize: Sendable, Equatable, Hashable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var cgSize: CGSize {
        CGSize(width: width, height: height)
    }
}

/// Geometry plan for cutting a region from the in-RAM capture buffer and encoding it for Jev.
public struct CropPlan: Sendable, Equatable {
    /// Even-aligned pixel rectangle inside `[0, bufferSize.width] × [0, bufferSize.height]`.
    public var sourcePixelRect: CGRect
    /// Final JPEG dimensions in pixels (even, each side in `[280, 1568]`).
    public var encodedPixelSize: PixelSize
    /// Exact region in global CoreGraphics points (origin top-left of main display, y down) covered by `sourcePixelRect`.
    public var coveredDisplayFrame: CGRect

    public init(sourcePixelRect: CGRect, encodedPixelSize: PixelSize, coveredDisplayFrame: CGRect) {
        self.sourcePixelRect = sourcePixelRect
        self.encodedPixelSize = encodedPixelSize
        self.coveredDisplayFrame = coveredDisplayFrame
    }
}

/// Pure display/window descriptors used to choose which display holds the frontmost window.
public struct DisplayDescriptor: Sendable, Equatable {
    public var id: UInt32
    /// Global CoreGraphics points (origin top-left of main display, y down).
    public var frame: CGRect
    public var isMain: Bool
    /// Backing pixel scale factor (e.g. 2.0 for Retina, 1.0 for non-Retina).
    public var scaleFactor: Double
    /// Human-readable display name, when known.
    public var name: String?

    public init(id: UInt32, frame: CGRect, isMain: Bool, scaleFactor: Double = 1.0, name: String? = nil) {
        self.id = id
        self.frame = frame
        self.isMain = isMain
        self.scaleFactor = scaleFactor
        self.name = name
    }
}

public struct WindowDescriptor: Sendable, Equatable {
    public var ownerPID: Int32
    public var layer: Int
    /// Global CoreGraphics points (origin top-left of main display, y down).
    public var frame: CGRect
    public var isOnScreen: Bool

    public init(ownerPID: Int32, layer: Int, frame: CGRect, isOnScreen: Bool = true) {
        self.ownerPID = ownerPID
        self.layer = layer
        self.frame = frame
        self.isOnScreen = isOnScreen
    }
}

/// Pure sizing, crop, coordinate-mapping, and display-selection math for Eyes.
public enum EyesGeometry {
    /// Rounds `value` to the nearest even integer within `[minEven, maxEven]`.
    public static func roundToEven(_ value: Double, min minEven: Int, max maxEven: Int) -> Int {
        let lower = minEven & ~1
        let upper = maxEven & ~1
        guard lower <= upper else { return lower }
        let rounded = Int((value / 2.0).rounded()) * 2
        return Swift.min(Swift.max(rounded, lower), upper)
    }

    /// Rounds `value` up to the next even integer (minimum 2).
    public static func ceilToEven(_ value: Double) -> Int {
        let ceiled = Int(ceil(value))
        let even = ceiled % 2 == 0 ? ceiled : ceiled + 1
        return Swift.max(2, even)
    }

    /// Rounds `value` down to the nearest even integer (minimum 0).
    public static func floorToEven(_ value: Double) -> Int {
        let floored = Int(floor(value))
        return Swift.max(0, floored & ~1)
    }

    /// Computes the even-sized `SCStream` capture buffer dimensions for a display's physical pixel size.
    /// Never exceeds `maxLongSide` (default 1568) and never upscales past `displayPixelSize` unless needed
    /// to keep both sides at least `EyesLimits.minImageSide` (280).
    public static func captureSize(
        displayPixelSize: CGSize,
        maxLongSide: Int = EyesLimits.maxImageSide
    ) -> PixelSize {
        let srcW = max(2.0, Double(displayPixelSize.width))
        let srcH = max(2.0, Double(displayPixelSize.height))
        let cappedMax = roundToEven(
            Double(maxLongSide),
            min: EyesLimits.minImageSide,
            max: EyesLimits.maxImageSide
        )
        let longSource = max(srcW, srcH)
        let targetLong = min(longSource, Double(cappedMax))
        return boundedEvenSize(
            aspectWidth: srcW,
            aspectHeight: srcH,
            targetLongSide: targetLong,
            minSide: EyesLimits.minImageSide,
            maxSide: cappedMax
        )
    }

    /// The pixel size of a single-window screenshot: the window's point size × its backing scale (sharp crops come
    /// from it), even on both sides, scaled down evenly when the long side would pass `maxLongSide`, at least 2 × 2.
    /// A default capture configuration instead gives a 1920 × 1080 letterboxed image (measured).
    public static func windowCaptureSize(pointSize: CGSize, scale: Double, maxLongSide: Int) -> PixelSize {
        let factor = scale.isFinite && scale > 0 ? scale : 1
        var width = max(0, Double(pointSize.width)) * factor
        var height = max(0, Double(pointSize.height)) * factor
        let longSide = max(width, height)
        let cap = Double(max(2, maxLongSide))
        if longSide > cap {
            width *= cap / longSide
            height *= cap / longSide
        }
        func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        let evenCap = max(2, Int(cap) & ~1)
        return PixelSize(width: min(even(width), evenCap), height: min(even(height), evenCap))
    }

    /// Computes the encoded JPEG pixel size for a `FrameDetail` target long side (768 for `.glance`, 1024 for `.look`).
    /// Guarantees even width & height and both sides within `[280, 1568]` for Jev compatibility.
    public static func encodeSize(
        sourcePixelSize: CGSize,
        targetLongSide: Int
    ) -> PixelSize {
        let srcW = max(2.0, Double(sourcePixelSize.width))
        let srcH = max(2.0, Double(sourcePixelSize.height))
        let clampedTarget = roundToEven(
            Double(targetLongSide),
            min: EyesLimits.minImageSide,
            max: EyesLimits.maxImageSide
        )
        return boundedEvenSize(
            aspectWidth: srcW,
            aspectHeight: srcH,
            targetLongSide: Double(clampedTarget),
            minSide: EyesLimits.minImageSide,
            maxSide: EyesLimits.maxImageSide
        )
    }

    /// Convenience overload taking `FrameDetail` and `ServiceSettings`.
    public static func encodeSize(
        sourcePixelSize: CGSize,
        detail: FrameDetail,
        settings: ServiceSettings
    ) -> PixelSize {
        let target = detail == .glance ? settings.effectiveGlancePixels : settings.effectiveLookPixels
        return encodeSize(sourcePixelSize: sourcePixelSize, targetLongSide: target)
    }

    /// Computes an even `(width, height)` preserving `aspectWidth / aspectHeight` as closely as possible
    /// while placing the long side near `targetLongSide` and keeping both sides inside `[minSide, maxSide]`.
    private static func boundedEvenSize(
        aspectWidth: Double,
        aspectHeight: Double,
        targetLongSide: Double,
        minSide: Int,
        maxSide: Int
    ) -> PixelSize {
        let landscape = aspectWidth >= aspectHeight
        let longSrc = landscape ? aspectWidth : aspectHeight
        let shortSrc = landscape ? aspectHeight : aspectWidth
        let aspect = longSrc / shortSrc // >= 1.0

        var longDim = min(max(targetLongSide, Double(minSide)), Double(maxSide))
        var shortDim = longDim / aspect

        if shortDim < Double(minSide) {
            // Bump proportionally so short side reaches `minSide` (e.g. 32:9 ultrawide at .glance)
            shortDim = Double(minSide)
            longDim = min(shortDim * aspect, Double(maxSide))
        }

        let longEven = roundToEven(longDim, min: minSide, max: maxSide)
        let shortEven = roundToEven(shortDim, min: minSide, max: maxSide)
        return landscape
            ? PixelSize(width: longEven, height: shortEven)
            : PixelSize(width: shortEven, height: longEven)
    }

    // MARK: - Point <-> Pixel mapping

    /// Maps a point in global CoreGraphics coordinates (origin top-left of main display, y down)
    /// into continuous pixel coordinates `[0, pixelSize.width] × [0, pixelSize.height]`.
    public static func pointToPixel(
        _ point: CGPoint,
        displayFrame: CGRect,
        pixelSize: CGSize
    ) -> CGPoint {
        guard displayFrame.width > 0, displayFrame.height > 0 else { return .zero }
        let nx = (point.x - displayFrame.minX) / displayFrame.width
        let ny = (point.y - displayFrame.minY) / displayFrame.height
        return CGPoint(x: nx * pixelSize.width, y: ny * pixelSize.height)
    }

    /// Maps a continuous pixel coordinate `[0, pixelSize.width] × [0, pixelSize.height]`
    /// back into global CoreGraphics points on `displayFrame`.
    public static func pixelToPoint(
        _ pixel: CGPoint,
        displayFrame: CGRect,
        pixelSize: CGSize
    ) -> CGPoint {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return displayFrame.origin }
        let nx = pixel.x / pixelSize.width
        let ny = pixel.y / pixelSize.height
        return CGPoint(
            x: displayFrame.minX + nx * displayFrame.width,
            y: displayFrame.minY + ny * displayFrame.height
        )
    }

    /// Maps a rectangle in global CoreGraphics points into continuous buffer pixel coordinates.
    public static func rectToPixels(
        _ rect: CGRect,
        displayFrame: CGRect,
        pixelSize: CGSize
    ) -> CGRect {
        let std = rect.standardized
        guard displayFrame.width > 0, displayFrame.height > 0 else { return .zero }
        let sx = pixelSize.width / displayFrame.width
        let sy = pixelSize.height / displayFrame.height
        return CGRect(
            x: (std.minX - displayFrame.minX) * sx,
            y: (std.minY - displayFrame.minY) * sy,
            width: std.width * sx,
            height: std.height * sy
        )
    }

    /// Maps a rectangle in buffer pixel coordinates back into global CoreGraphics points.
    public static func pixelsToRect(
        _ pixelRect: CGRect,
        displayFrame: CGRect,
        pixelSize: CGSize
    ) -> CGRect {
        let std = pixelRect.standardized
        guard pixelSize.width > 0, pixelSize.height > 0 else { return displayFrame }
        let sx = displayFrame.width / pixelSize.width
        let sy = displayFrame.height / pixelSize.height
        return CGRect(
            x: displayFrame.minX + std.minX * sx,
            y: displayFrame.minY + std.minY * sy,
            width: std.width * sx,
            height: std.height * sy
        )
    }

    // MARK: - Crop Planning

    private static let cropSizeBuckets: [Int] = [280, 384, 512, 768, 1024]

    /// Quantizes a crop target dimension to the nearest clean bucket (`280, 384, 512, 768, 1024`)
    /// so `HardwareJPEGEncoder`'s 6-slot `VTCompressionSession` LRU stays warm across varied crop sizes.
    public static func quantizeCropSide(_ value: Int) -> Int {
        var best = cropSizeBuckets[0]
        var bestDistance = abs(value - best)
        for bucket in cropSizeBuckets.dropFirst() {
            let distance = abs(value - bucket)
            if distance <= bestDistance {
                best = bucket
                bestDistance = distance
            }
        }
        return best
    }

    /// Plans an even-aligned crop from the in-RAM buffer covering `region` (global CG points).
    ///
    /// - Expands around the region's centre when either side would be below `280` pixels.
    /// - Clamps smoothly inside `[0, bufferSize]` so edge regions keep their full minimum extent.
    /// - Produces `coveredDisplayFrame` matching `sourcePixelRect` linearly, and `encodedPixelSize`
    ///   with even dimensions guaranteed in `[280, 1568]` on both axes.
    public static func planCrop(
        region: CGRect,
        displayFrame: CGRect,
        bufferSize: CGSize
    ) -> CropPlan {
        let bufW = max(2, floorToEven(Double(bufferSize.width)))
        let bufH = max(2, floorToEven(Double(bufferSize.height)))
        let evenBufferSize = CGSize(width: bufW, height: bufH)
        let bufferBounds = CGRect(origin: .zero, size: evenBufferSize)

        let rawPixels = rectToPixels(region.standardized, displayFrame: displayFrame, pixelSize: evenBufferSize)
        let intersection = rawPixels.intersection(bufferBounds)

        let targetCenter: CGPoint
        let baseWidth: Double
        let baseHeight: Double

        if !intersection.isNull && (intersection.width > 0 || intersection.height > 0) {
            targetCenter = CGPoint(x: intersection.midX, y: intersection.midY)
            baseWidth = Double(intersection.width)
            baseHeight = Double(intersection.height)
        } else {
            // Region is zero-sized or outside the display: clamp its centre into the display.
            let clampedX = min(max(Double(rawPixels.midX), 0), Double(bufW))
            let clampedY = min(max(Double(rawPixels.midY), 0), Double(bufH))
            targetCenter = CGPoint(x: clampedX, y: clampedY)
            baseWidth = min(Double(rawPixels.width), Double(bufW))
            baseHeight = min(Double(rawPixels.height), Double(bufH))
        }

        let minCutW = min(EyesLimits.minImageSide, bufW)
        let minCutH = min(EyesLimits.minImageSide, bufH)

        let cutW: Int
        let cutH: Int
        let cutX: Int
        let cutY: Int

        if !intersection.isNull && (intersection.width > 0 || intersection.height > 0) {
            let needMinX = max(0, floorToEven(Double(intersection.minX)))
            let needMaxX = min(bufW, ceilToEven(Double(intersection.maxX)))
            let needMinY = max(0, floorToEven(Double(intersection.minY)))
            let needMaxY = min(bufH, ceilToEven(Double(intersection.maxY)))
            cutW = min(bufW, max(minCutW, needMaxX - needMinX))
            cutH = min(bufH, max(minCutH, needMaxY - needMinY))
            let maxX = bufW - cutW
            let maxY = bufH - cutH
            let centeredX = roundToEven(Double(targetCenter.x) - Double(cutW) / 2.0, min: 0, max: maxX)
            let centeredY = roundToEven(Double(targetCenter.y) - Double(cutH) / 2.0, min: 0, max: maxY)
            let loX = max(0, needMaxX - cutW)
            let hiX = min(maxX, needMinX)
            let loY = max(0, needMaxY - cutH)
            let hiY = min(maxY, needMinY)
            cutX = loX <= hiX ? min(max(centeredX, loX), hiX) : centeredX
            cutY = loY <= hiY ? min(max(centeredY, loY), hiY) : centeredY
        } else {
            cutW = min(bufW, max(minCutW, ceilToEven(baseWidth)))
            cutH = min(bufH, max(minCutH, ceilToEven(baseHeight)))
            let maxX = bufW - cutW
            let maxY = bufH - cutH
            cutX = roundToEven(Double(targetCenter.x) - Double(cutW) / 2.0, min: 0, max: maxX)
            cutY = roundToEven(Double(targetCenter.y) - Double(cutH) / 2.0, min: 0, max: maxY)
        }

        let sourceRect = CGRect(x: cutX, y: cutY, width: cutW, height: cutH)
        let covered = pixelsToRect(sourceRect, displayFrame: displayFrame, pixelSize: evenBufferSize)

        let encoded: PixelSize
        if cutW >= EyesLimits.minImageSide && cutW <= EyesLimits.maxImageSide
            && cutH >= EyesLimits.minImageSide && cutH <= EyesLimits.maxImageSide {
            // Quantize target dimensions to clean buckets so VideoToolbox's 6-slot session LRU stays warm.
            encoded = PixelSize(
                width: quantizeCropSide(cutW),
                height: quantizeCropSide(cutH)
            )
        } else {
            let targetLong = min(max(max(cutW, cutH), EyesLimits.minImageSide), EyesLimits.maxImageSide)
            encoded = boundedEvenSize(
                aspectWidth: Double(cutW),
                aspectHeight: Double(cutH),
                targetLongSide: Double(targetLong),
                minSide: EyesLimits.minImageSide,
                maxSide: EyesLimits.maxImageSide
            )
        }

        return CropPlan(
            sourcePixelRect: sourceRect,
            encodedPixelSize: encoded,
            coveredDisplayFrame: covered
        )
    }

    // MARK: - Display Selection & Layout

    /// Aligns a display mode's pixel dimensions with the display's logical `displayBounds` orientation
    /// (handles 90°/270° rotated portrait displays whose `CGDisplayMode` reports unrotated pixel dimensions).
    public static func orientedPixelSize(modePixelSize: CGSize, displayBounds: CGRect) -> CGSize {
        let pw = max(2.0, Double(modePixelSize.width))
        let ph = max(2.0, Double(modePixelSize.height))
        let bw = Double(displayBounds.width)
        let bh = Double(displayBounds.height)
        if bw > 0, bh > 0, bw != bh, pw != ph, (bw > bh) != (pw > ph) {
            return CGSize(width: ph, height: pw)
        }
        return CGSize(width: pw, height: ph)
    }

    /// Computes backing pixel scale from a display mode's pixel/point widths (orientation-independent),
    /// falling back to `displayBounds.width` and then `1.0`.
    public static func backingScaleFactor(
        modePixelWidth: Int,
        modePointWidth: Int,
        displayBounds: CGRect
    ) -> Double {
        if modePixelWidth > 0, modePointWidth > 0 {
            let scale = Double(modePixelWidth) / Double(modePointWidth)
            if scale.isFinite && scale > 0 { return scale }
        }
        if modePixelWidth > 0, displayBounds.width > 0 {
            let scale = Double(modePixelWidth) / Double(displayBounds.width)
            if scale.isFinite && scale > 0 { return scale }
        }
        return 1.0
    }

    /// Orders displays stably: primary first, then left-to-right (`minX`), top-to-bottom (`minY`), and `id`.
    public static func orderedDisplays(_ displays: [DisplayDescriptor]) -> [DisplayDescriptor] {
        displays.sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
            if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
            return lhs.id < rhs.id
        }
    }

    /// Builds the ordered 1-based multi-display layout (`[DisplayInfo]`) with primary, captured and front-window flags.
    public static func displayLayout(
        displays: [DisplayDescriptor],
        capturedID: UInt32?,
        frontWindowDisplayID: UInt32? = nil
    ) -> [DisplayInfo] {
        let ordered = orderedDisplays(displays)
        return ordered.enumerated().map { offset, display in
            let scale = display.scaleFactor.isFinite && display.scaleFactor > 0 ? display.scaleFactor : 1.0
            return DisplayInfo(
                id: display.id,
                index: offset + 1,
                name: display.name,
                frame: display.frame,
                scaleFactor: scale,
                isPrimary: display.isMain,
                isCaptured: capturedID.map { $0 == display.id } ?? false,
                hasFrontWindow: frontWindowDisplayID.map { $0 == display.id } ?? false
            )
        }
    }

    /// Resolves an integer display selector (`target`: 1-based index in `orderedDisplays`, or raw display ID fallback).
    public static func resolveDisplay(
        target: Int,
        in displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        guard target > 0, !displays.isEmpty else { return nil }
        let ordered = orderedDisplays(displays)
        if target >= 1, target <= ordered.count {
            return ordered[target - 1]
        }
        return ordered.first(where: { Int($0.id) == target })
    }

    /// Resolves an integer display selector (`target`: 1-based `DisplayInfo.index`, or raw `DisplayInfo.id` fallback).
    public static func resolveDisplay(
        target: Int,
        in displays: [DisplayInfo]
    ) -> DisplayInfo? {
        guard target > 0, !displays.isEmpty else { return nil }
        if let byIndex = displays.first(where: { $0.index == target }) {
            return byIndex
        }
        return displays.first(where: { Int($0.id) == target })
    }

    /// Picks the display overlapping most of `rect` (global CG points), breaking ties by centre containment.
    public static func displayHolding(
        rect: CGRect,
        in displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        guard !displays.isEmpty else { return nil }
        let standardized = rect.standardized
        let center = CGPoint(x: standardized.midX, y: standardized.midY)

        var bestDisplay: DisplayDescriptor?
        var bestArea: CGFloat = 0

        for display in displays {
            let overlap = display.frame.intersection(standardized)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestDisplay = display
            } else if area == bestArea, area > 0, display.frame.contains(center) {
                bestDisplay = display
            }
        }

        if let bestDisplay {
            return bestDisplay
        }
        return displays.first(where: { $0.frame.contains(center) })
    }

    /// Picks the `DisplayInfo` overlapping most of `rect` (global CG points), breaking ties by centre containment.
    public static func displayHolding(
        rect: CGRect,
        in displays: [DisplayInfo]
    ) -> DisplayInfo? {
        guard !displays.isEmpty else { return nil }
        let standardized = rect.standardized
        let center = CGPoint(x: standardized.midX, y: standardized.midY)

        var bestDisplay: DisplayInfo?
        var bestArea: CGFloat = 0

        for display in displays {
            let overlap = display.frame.intersection(standardized)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestDisplay = display
            } else if area == bestArea, area > 0, display.frame.contains(center) {
                bestDisplay = display
            }
        }

        if let bestDisplay {
            return bestDisplay
        }
        return displays.first(where: { $0.frame.contains(center) })
    }

    /// Picks the `DisplayInfo` containing `point` (global CG points), or nil when outside every display.
    public static func displayContaining(
        point: CGPoint,
        in displays: [DisplayInfo]
    ) -> DisplayInfo? {
        displays.first(where: { $0.frame.contains(point) })
    }

    /// Picks the display holding the topmost normal-layer on-screen window of `frontmostPID`, ignoring `ownPID`.
    /// Returns nil when `frontmostPID` is nil, equals `ownPID`, or has no on-screen normal-layer window on any display.
    public static func frontWindowDisplay(
        frontmostPID: Int32?,
        ownPID: Int32,
        windows: [WindowDescriptor],
        displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        guard !displays.isEmpty, let pid = frontmostPID, pid != ownPID else {
            return nil
        }

        guard let frontWindow = windows.first(where: {
            $0.isOnScreen && $0.ownerPID == pid && $0.layer == 0
                && $0.frame.width >= 1 && $0.frame.height >= 1
        }) else {
            return nil
        }

        return displayHolding(rect: frontWindow.frame, in: displays)
    }

    /// Picks the display that holds the topmost normal-layer window of `frontmostPID`,
    /// ignoring Superdive's own windows (`ownPID`) and falling back to the main display.
    public static func selectDisplay(
        frontmostPID: Int32?,
        ownPID: Int32,
        windows: [WindowDescriptor],
        displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        guard !displays.isEmpty else { return nil }
        let mainDisplay = displays.first(where: \.isMain) ?? displays[0]
        return frontWindowDisplay(frontmostPID: frontmostPID, ownPID: ownPID, windows: windows, displays: displays) ?? mainDisplay
    }

    /// Resolves the display to capture: explicit `target` (1-based index in `orderedDisplays` or raw display ID)
    /// when provided and present, otherwise the display holding the frontmost app's topmost normal-layer window
    /// (ignoring `ownPID`), falling back to the primary display.
    public static func resolveTargetDisplay(
        target: Int?,
        frontmostPID: Int32?,
        ownPID: Int32,
        windows: [WindowDescriptor],
        displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        if let target, let resolved = resolveDisplay(target: target, in: displays) {
            return resolved
        }
        return selectDisplay(frontmostPID: frontmostPID, ownPID: ownPID, windows: windows, displays: displays)
    }
}
