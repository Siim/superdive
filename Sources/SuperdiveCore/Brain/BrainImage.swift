import CoreGraphics
import Foundation
import ImageIO

/// Screenshot sizing and encoding helpers for the Brain. Re-plan turns send a 768 px JPEG: enough to read the screen,
/// and image re-plans already cost a few hundred thinking tokens.
enum BrainImage {
    static let replanMaxSide = 768
    static let jpegQuality = Double(EyesLimits.defaultQuality)

    /// `frame`'s image as a JPEG whose long side is at most `maxSide` px, and its size in pixels. Passes the frame
    /// through when it already fits as a JPEG, and when it can't be decoded (the harness then sends what it has).
    static func fitted(_ frame: Frame, maxSide: Int) -> (data: Data, format: ImageFormat, size: CGSize) {
        if frame.pixelSize.width.isFinite, frame.pixelSize.height.isFinite {
            let longSide = Int(max(frame.pixelSize.width, frame.pixelSize.height).rounded())
            if frame.format == .jpeg, longSide > 0, longSide <= maxSide {
                return (frame.image, .jpeg, frame.pixelSize)
            }
        }
        guard !frame.image.isEmpty else { return (frame.image, frame.format, frame.pixelSize) }
        guard let source = CGImageSourceCreateWithData(
            frame.image as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
                  kCGImageSourceShouldCache: false,
              ] as CFDictionary) else {
            return (frame.image, frame.format, frame.pixelSize)
        }
        let estimatedBytes = max(16_384, (image.width * image.height) / 4)
        guard let jpeg = encodeJPEG(image, quality: jpegQuality, estimatedBytes: estimatedBytes) else {
            return (frame.image, frame.format, frame.pixelSize)
        }
        return (jpeg, .jpeg, CGSize(width: image.width, height: image.height))
    }

    private final class JPEGDataBox {
        var data: Data

        init(capacity: Int) {
            data = Data()
            data.reserveCapacity(capacity)
        }
    }

    /// Encodes `image` straight into a pre-sized Swift `Data` via `CGDataConsumer`, eliminating both `NSMutableData`
    /// growth reallocations and the `NSMutableData` → `Data` bridging copy.
    private static func encodeJPEG(_ image: CGImage, quality: Double, estimatedBytes: Int) -> Data? {
        let box = JPEGDataBox(capacity: estimatedBytes)
        guard writeJPEG(image, quality: quality, into: box) else { return nil }
        return box.data
    }

    private static func writeJPEG(_ image: CGImage, quality: Double, into box: JPEGDataBox) -> Bool {
        let raw = Unmanaged.passRetained(box).toOpaque()
        var callbacks = CGDataConsumerCallbacks(
            putBytes: { info, buffer, count in
                guard let info else { return 0 }
                guard count > 0 else { return 0 }
                let target = Unmanaged<JPEGDataBox>.fromOpaque(info).takeUnretainedValue()
                target.data.append(buffer.assumingMemoryBound(to: UInt8.self), count: count)
                return count
            },
            releaseConsumer: { info in
                guard let info else { return }
                Unmanaged<JPEGDataBox>.fromOpaque(info).release()
            }
        )
        guard let consumer = CGDataConsumer(info: raw, cbks: &callbacks) else {
            Unmanaged<JPEGDataBox>.fromOpaque(raw).release()
            return false
        }
        guard let destination = CGImageDestinationCreateWithDataConsumer(
            consumer,
            "public.jpeg" as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        return CGImageDestinationFinalize(destination)
    }
}
