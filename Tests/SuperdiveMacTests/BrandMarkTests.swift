import AppKit
import Testing

/// The menu-bar mark is the Facet pointer, split by its seam at every scale: a solid arrow at 1x reads as the real
/// pointer resting in the menu bar.
@MainActor
@Suite struct BrandMarkTests {
    /// The image's alpha, row by row, drawn at `scale`.
    private func alpha(_ image: NSImage, scale: CGFloat) -> [[UInt8]] {
        let width = Int(image.size.width * scale), height = Int(image.size.height * scale)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        // Bitmap rows run top down, as the image is drawn (y down).
        return (0..<height).map { y in (0..<width).map { x in UInt8((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255) } }
    }

    /// Rows where solid pointer, a clear gap and solid pointer again follow each other: the seam splitting the planes.
    private func splitRows(_ rows: [[UInt8]]) -> Int {
        rows.filter { row in
            guard let left = row.firstIndex(where: { $0 >= 200 }), let right = row.lastIndex(where: { $0 >= 200 }),
                  left < right else { return false }
            return row[left...right].contains { $0 <= 40 }
        }.count
    }

    @Test func theSeamSplitsThePointerAtOneXAndTwoX() {
        let image = BrandMark.makeMenuBarImage(sensing: false, computerAudio: false)
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: 18, height: 18))
        // At 1x, rows 5 to 15 are the head and stem below where the seam starts.
        #expect(splitRows(alpha(image, scale: 1)) >= 8, "a clear cut, not a grey line, at 18 px")
        #expect(splitRows(alpha(image, scale: 2)) >= 10, "the shipped @2x seam at 36 px")
    }

    @Test func theOneXSeamIsOnePixelPerRowAlongTheSpine() {
        let pixels = BrandMark.seamPixels(at: .zero)
        #expect(pixels.allSatisfy { $0.width == 1 && $0.height == 1 && $0.minX == $0.minX.rounded() })
        #expect(zip(pixels, pixels.dropFirst()).allSatisfy { $1.minY == $0.minY + 1 && $1.minX - $0.minX <= 1 })
        // It starts below the tip (4, 1), which stays whole.
        #expect(pixels.first.map { $0.minY >= 4 } == true)
    }

    @Test func badgesStayClearOfThePointer() {
        let rows = alpha(BrandMark.makeMenuBarImage(sensing: true, computerAudio: true), scale: 2)
        // The pointer ends at x = 14 pt; the dot starts at 17 pt and the ring's stroke at about 15.9 pt (22 pt wide).
        let gap = rows.map { Array($0[29..<31]) }
        #expect(gap.allSatisfy { $0.allSatisfy { $0 <= 40 } })
    }
}
