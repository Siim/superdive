import AppKit

/// Superdive's mark drawn in code: a bold cursor arrow diving down-right, with a short motion trail.
/// `menuBarImage` is the monochrome template for the menu bar.
///
/// Swap point: `drawGlyph(in:color:)` is the only place that draws the glyph. To use the final cursor
/// glyph from the icon family, replace its body (or `arrowPath`/`trailPaths`) with that path, drawn into a
/// 24-unit box. The menu bar image and the Setup header both go through it.
@MainActor
enum BrandMark {
    /// Draws the glyph into `box` (y down) in `color`: the arrow filled, the trail strokes at `trailAlpha`.
    static func drawGlyph(in box: CGRect, color: NSColor, trailAlpha: CGFloat = 1) {
        let scale = box.width / 24
        color.withAlphaComponent(trailAlpha).setStroke()
        for trail in trailPaths(in: box) { trail.stroke() }
        color.setFill()
        color.setStroke()
        let arrow = arrowPath(in: box)
        arrow.lineWidth = 1.1 * scale
        arrow.fill()
        arrow.stroke()
    }

    /// The arrow in a 24 × 24 box (y down), tip at the lower right, as in the app icon.
    /// A classic pointer outline, turned so it dives down-right instead of pointing up-left.
    static func arrowPath(in box: CGRect) -> NSBezierPath {
        // Pointer in its own units, tip at (0, 0), pointing up: left edge, tail notch, right wing.
        let pointer: [CGPoint] = [
            CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 15.5), CGPoint(x: 4.0, y: 11.9), CGPoint(x: 6.9, y: 18.0),
            CGPoint(x: 9.6, y: 16.8), CGPoint(x: 6.8, y: 10.9), CGPoint(x: 12.2, y: 10.9),
        ]
        // Turn 150° so the tip leads downward and to the right, then place the tip near the bottom-right.
        let angle = 150.0 * Double.pi / 180
        let tip = CGPoint(x: box.minX + box.width * (20.5 / 24), y: box.minY + box.height * (21.0 / 24))
        let scale = box.width / 24 * 0.82
        let path = NSBezierPath()
        for (index, point) in pointer.enumerated() {
            let x = point.x * cos(angle) - point.y * sin(angle)
            let y = point.x * sin(angle) + point.y * cos(angle)
            let placed = CGPoint(x: tip.x + x * scale, y: tip.y + y * scale)
            index == 0 ? path.move(to: placed) : path.line(to: placed)
        }
        path.close()
        path.lineJoinStyle = .round
        return path
    }

    /// Three trail strokes above-left of the arrow, parallel to its dive and clear of it, longest in the middle.
    static func trailPaths(in box: CGRect) -> [NSBezierPath] {
        let scale = box.width / 24
        let strokes: [(CGPoint, CGPoint)] = [
            (CGPoint(x: 1.6, y: 4.2), CGPoint(x: 6.4, y: 7.6)),
            (CGPoint(x: 5.2, y: 1.4), CGPoint(x: 11.6, y: 5.9)),
            (CGPoint(x: 1.2, y: 8.8), CGPoint(x: 4.0, y: 10.8)),
        ]
        return strokes.map { start, end in
            let path = NSBezierPath()
            path.move(to: CGPoint(x: box.minX + start.x * scale, y: box.minY + start.y * scale))
            path.line(to: CGPoint(x: box.minX + end.x * scale, y: box.minY + end.y * scale))
            path.lineWidth = 1.6 * scale
            path.lineCapStyle = .round
            return path
        }
    }

    /// 18 pt template images for the menu bar status item. While the mic is live or the screen is observed it carries a
    /// dot at the top right; while computer audio is on, a ring at the bottom right, so that state shows on its own
    /// (U8) also when the HUD is hidden.
    static func menuBarImage(sensing: Bool, computerAudio: Bool = false) -> NSImage {
        menuBarImages[(sensing ? 1 : 0) + (computerAudio ? 2 : 0)]
    }

    static func menuBarDescription(sensing: Bool, computerAudio: Bool) -> String {
        switch (sensing, computerAudio) {
        case (false, false): "Superdive"
        case (true, false): "Superdive, active"
        case (false, true): "Superdive, computer audio on"
        case (true, true): "Superdive, active, computer audio on"
        }
    }

    private static let menuBarImages = [(false, false), (true, false), (false, true), (true, true)]
        .map { makeMenuBarImage(sensing: $0.0, computerAudio: $0.1) }

    private static func makeMenuBarImage(sensing: Bool, computerAudio: Bool) -> NSImage {
        let badged = sensing || computerAudio
        let image = NSImage(size: NSSize(width: badged ? 22 : 18, height: 18), flipped: true) { rect in
            drawGlyph(in: CGRect(x: 0.5, y: 0.5, width: 17, height: 17), color: .black)
            NSColor.black.setFill()
            NSColor.black.setStroke()
            if sensing {
                NSBezierPath(ovalIn: CGRect(x: rect.maxX - 5, y: 1, width: 5, height: 5)).fill()
            }
            if computerAudio {
                let ring = NSBezierPath(ovalIn: CGRect(x: rect.maxX - 5.5, y: 11.5, width: 5, height: 5))
                ring.lineWidth = 1.2
                ring.stroke()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = menuBarDescription(sensing: sensing, computerAudio: computerAudio)
        return image
    }

    /// A colour rendering of the app icon for the Setup window header.
    static func appIcon(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let radius = rect.width * 0.2237
            let squircle = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSGradient(colors: [
                NSColor(srgbRed: 0.62, green: 0.86, blue: 1.0, alpha: 1),
                NSColor(srgbRed: 0.18, green: 0.48, blue: 0.98, alpha: 1),
                NSColor(srgbRed: 0.05, green: 0.13, blue: 0.42, alpha: 1),
            ])?.draw(in: squircle, angle: 90)
            drawGlyph(in: rect.insetBy(dx: rect.width * 0.16, dy: rect.width * 0.16), color: .white, trailAlpha: 0.6)
            return true
        }
    }
}
