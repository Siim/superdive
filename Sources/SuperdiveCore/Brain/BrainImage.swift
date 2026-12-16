import CoreGraphics
import Foundation
import ImageIO

/// Screenshot sizing and encoding helpers for the Brain. Re-plan turns send a 768 px JPEG: enough to read the screen,
/// and image re-plans already cost a few hundred thinking tokens.
enum BrainImage {
    static let replanMaxSide = 768
    static let jpegQuality = Double(EyesLimits.defaultQuality)

    private static let base64Alphabet: [UInt8] = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8
    )
    private static let jpegDataURLPrefix: [UInt8] = Array("data:image/jpeg;base64,".utf8)
    private static let pngDataURLPrefix: [UInt8] = Array("data:image/png;base64,".utf8)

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

    /// Formats `data` as a `data:<mime>;base64,<payload>` URL in a single exact-sized allocation, avoiding an
    /// intermediate base64 `String` copy.
    static func dataURL(data: Data, format: ImageFormat) -> String {
        let prefix = switch format {
        case .jpeg: jpegDataURLPrefix
        case .png: pngDataURLPrefix
        }
        let encodedCount = ((data.count + 2) / 3) * 4
        let totalCount = prefix.count + encodedCount
        return String(unsafeUninitializedCapacity: totalCount) { dst in
            prefix.withUnsafeBufferPointer { prefixBuf in
                guard let srcBase = prefixBuf.baseAddress, let dstBase = dst.baseAddress else { return }
                dstBase.initialize(from: srcBase, count: prefixBuf.count)
            }
            let written = encodeBase64(data, into: dst, offset: prefix.count)
            return prefix.count + written
        }
    }

    /// Fits `frame` within `maxSide` and encodes the result directly into a pre-sized data URL without double-encoding.
    static func dataURL(for frame: Frame, maxSide: Int) -> (url: String, size: CGSize) {
        let image = fitted(frame, maxSide: maxSide)
        return (dataURL(data: image.data, format: image.format), image.size)
    }

    /// Encodes `data` as standard RFC 4648 Base64 in a single exact-sized allocation.
    static func base64EncodedString(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let encodedCount = ((data.count + 2) / 3) * 4
        return String(unsafeUninitializedCapacity: encodedCount) { dst in
            encodeBase64(data, into: dst, offset: 0)
        }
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

    @inline(__always)
    private static func encodeBase64(
        _ data: Data,
        into dst: UnsafeMutableBufferPointer<UInt8>,
        offset: Int
    ) -> Int {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { rawBuf in
            let src = rawBuf.bindMemory(to: UInt8.self)
            let count = src.count
            var s = 0
            var d = offset
            let fullTriplesEnd = count &- (count % 3)
            base64Alphabet.withUnsafeBufferPointer { table in
                while s < fullTriplesEnd {
                    let b0 = Int(src[s])
                    let b1 = Int(src[s &+ 1])
                    let b2 = Int(src[s &+ 2])
                    dst[d] = table[b0 >> 2]
                    dst[d &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                    dst[d &+ 2] = table[((b1 & 0x0F) << 2) | (b2 >> 6)]
                    dst[d &+ 3] = table[b2 & 0x3F]
                    s &+= 3
                    d &+= 4
                }
                let rem = count &- fullTriplesEnd
                if rem == 1 {
                    let b0 = Int(src[s])
                    dst[d] = table[b0 >> 2]
                    dst[d &+ 1] = table[(b0 & 0x03) << 4]
                    dst[d &+ 2] = 0x3D // '='
                    dst[d &+ 3] = 0x3D // '='
                    d &+= 4
                } else if rem == 2 {
                    let b0 = Int(src[s])
                    let b1 = Int(src[s &+ 1])
                    dst[d] = table[b0 >> 2]
                    dst[d &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                    dst[d &+ 2] = table[(b1 & 0x0F) << 2]
                    dst[d &+ 3] = 0x3D // '='
                    d &+= 4
                }
            }
            return d &- offset
        }
    }
}
