import CoreGraphics
import CoreImage
import Foundation

/// Generates crisp, scannable QR code `CGImage`s using `CoreImage` (`CIQRCodeGenerator`) with nearest-neighbor
/// scaling and a pure-white quiet zone so iPhone Camera and Apple Vision decode them cleanly.
public enum QRCodeGenerator: Sendable {
    /// Generates a square QR code `CGImage` for `string` at `size` × `size` pixels.
    ///
    /// Uses error correction level `"M"` and integer nearest-neighbor module scaling inside an opaque white canvas so
    /// every QR module stays razor sharp without antialiasing blur.
    public static func qrImage(
        for string: String,
        size: CGFloat = 240,
        quietZoneModules: Int = 2
    ) -> CGImage? {
        guard !string.isEmpty, size.isFinite, size > 0 else { return nil }

        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")

        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let ciContext = CIContext(options: nil)
        guard let rawImage = ciContext.createCGImage(output, from: extent) else { return nil }

        let targetSide = max(1, Int(size.rounded()))
        let moduleWidth = rawImage.width
        let moduleHeight = rawImage.height
        let clampedQuietZone = max(0, quietZoneModules)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cgContext = CGContext(
            data: nil,
            width: targetSide,
            height: targetSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Pure opaque white background provides a high-contrast quiet zone on both Light and Dark Mode surfaces.
        cgContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        cgContext.fill(CGRect(x: 0, y: 0, width: targetSide, height: targetSide))
        cgContext.setShouldAntialias(false)
        cgContext.interpolationQuality = .none

        let totalModulesX = moduleWidth + (clampedQuietZone * 2)
        let totalModulesY = moduleHeight + (clampedQuietZone * 2)
        let maxModules = max(totalModulesX, totalModulesY)

        let drawRect: CGRect
        if targetSide >= maxModules {
            let pixelsPerModule = targetSide / maxModules
            let drawWidth = moduleWidth * pixelsPerModule
            let drawHeight = moduleHeight * pixelsPerModule
            let originX = (targetSide - drawWidth) / 2
            let originY = (targetSide - drawHeight) / 2
            drawRect = CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight)
        } else {
            // Requested size is smaller than the raw module count + quiet zone: fit squarely with nearest-neighbor.
            drawRect = CGRect(x: 0, y: 0, width: targetSide, height: targetSide)
        }

        cgContext.draw(rawImage, in: drawRect)
        return cgContext.makeImage()
    }
}
