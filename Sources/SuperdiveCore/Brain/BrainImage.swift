import CoreGraphics
import Foundation
import ImageIO

/// Screenshot sizing for the Brain. Re-plan turns send a 768 px JPEG: enough to read the screen, and image re-plans
/// already cost a few hundred thinking tokens.
enum BrainImage {
    static let replanMaxSide = 768
    static let jpegQuality = Double(EyesLimits.defaultQuality)

    /// `frame`'s image as a JPEG whose long side is at most `maxSide` px, and its size in pixels. Passes the frame
    /// through when it already fits as a JPEG, and when it can't be decoded (the harness then sends what it has).
    static func fitted(_ frame: Frame, maxSide: Int) -> (data: Data, format: ImageFormat, size: CGSize) {
        let longSide = Int(max(frame.pixelSize.width, frame.pixelSize.height).rounded())
        if frame.format == .jpeg, longSide > 0, longSide <= maxSide { return (frame.image, .jpeg, frame.pixelSize) }
        guard let source = CGImageSourceCreateWithData(frame.image as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else {
            return (frame.image, frame.format, frame.pixelSize)
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            return (frame.image, frame.format, frame.pixelSize)
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return (frame.image, frame.format, frame.pixelSize) }
        return (output as Data, .jpeg, CGSize(width: image.width, height: image.height))
    }
}
