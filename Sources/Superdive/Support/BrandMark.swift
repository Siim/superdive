import AppKit

/// Superdive's mark drawn in code: the Facet pointer, a mouse pointer split down its spine into two planes by a seam,
/// like a paper dart in a dive. Its geometry is the icon family's (tools/icons/make_icons.py: `P`, `outline_uv`,
/// `menubar_svg`; assets/icons/menubar/MenuBarIcon.svg). The seam is what no system pointer has, so the menu-bar mark
/// never reads as the real pointer resting in the menu bar, at 1x as at 2x.
///
/// `menuBarImage` is the monochrome template for the menu bar; `appIcon` the Ink tile for the Setup header.
@MainActor
enum BrandMark {
    // MARK: Geometry

    /// The pointer in its own units. u runs from the tip down the spine, v across it (+v is the right wing). The spine
    /// sits 22.5° off vertical, so the left edge is exactly vertical and the right edge exactly 45°. Pure geometry: image
    /// drawing handlers may run off the main thread.
    nonisolated enum Facet {
        typealias Corner = (u: Double, v: Double, radius: Double)

        static let half = 22.5 * Double.pi / 180
        static let head = 100.0, headRight = 106.0
        static let notch = 84.0, notchRight = 81.0
        static let tail = 128.0, tailWidth = 16.0
        /// Where the seam stops short of the tip: the tip stays one point.
        static let seamStart = 34.0

        /// A point in units on screen (y down), the tip at the origin.
        static func screen(_ u: Double, _ v: Double) -> CGPoint {
            CGPoint(x: u * sin(half) + v * cos(half), y: u * cos(half) - v * sin(half))
        }

        /// How far right of the tip the right wing reaches.
        static let wingReach = screen(headRight, headRight * tan(half)).x

        /// The outline's corners, clockwise on screen, each with its fillet radius. With a `gap`, a slot that wide runs
        /// from the tail end up the spine to `seamStart`: the seam, splitting the stem and lower head into two planes.
        static func corners(gap: Double) -> [Corner] {
            let w: Double = head * tan(half)
            let wR: Double = headRight * tan(half)
            let g: Double = gap / 2
            var points: [Corner] = []
            points.append((u: 0, v: 0, radius: 4.6))
            points.append((u: headRight, v: wR, radius: 4.0))
            points.append((u: notchRight, v: tailWidth, radius: 3.0))
            points.append((u: tail, v: tailWidth, radius: 5.5))
            if g > 0 {
                points.append((u: tail, v: g, radius: 0.9))
                points.append((u: seamStart, v: g, radius: g * 0.98))
                points.append((u: seamStart, v: -g, radius: g * 0.98))
                points.append((u: tail, v: -g, radius: 0.9))
            }
            points.append((u: tail, v: -tailWidth, radius: 5.5))
            points.append((u: notch, v: -tailWidth, radius: 3.0))
            points.append((u: head, v: -w, radius: 5.5))
            return points
        }

        /// The pointer's outline placed by `place` (units to points), corners rounded `scale` points per unit.
        static func path(gap: Double, scale: Double, place: (CGPoint) -> CGPoint) -> NSBezierPath {
            let outline = corners(gap: gap)
            let points: [CGPoint] = outline.map { place(screen($0.u, $0.v)) }
            let radii: [Double] = outline.map { max($0.radius * scale, 0.05) }
            let path = NSBezierPath()
            let last = points[points.count - 1], first = points[0]
            path.move(to: CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
            for index in points.indices {
                path.appendArc(from: points[index], to: points[(index + 1) % points.count], radius: radii[index])
            }
            path.close()
            return path
        }

        /// The region right of the spine (`make_icons.py`'s `RP`): clipped to it, the pointer is its right plane.
        static func rightPlane(place: (CGPoint) -> CGPoint) -> NSBezierPath {
            let corners: [CGPoint] = [screen(-60, 0), screen(260, 0), screen(260, 240), screen(-60, 240)].map(place)
            let path = NSBezierPath()
            path.move(to: corners[0])
            for corner in corners.dropFirst() { path.line(to: corner) }
            path.close()
            return path
        }
    }

    // MARK: Menu bar

    /// Units to points in the menu bar's 18-point square, as `menubar_svg` lays it out: the tip on a whole pixel at
    /// (4, 1), the right wing reaching 10 points across, so the left edge sits on a pixel line and the 45° edge is an
    /// even staircase at 1x and 2x.
    nonisolated static let menuBarUnit: Double = 10 / Facet.wingReach

    /// The mark in an 18-point square at `origin` (y down). At 2x and up the seam is the shipped MenuBarIcon@2x's: a
    /// 1.15 px slot up the spine. At 1x the outline is solid and the seam is cut as whole pixels (`seamPixels`): a line
    /// that thin would land between pixels and only grey the pointer, which then reads as the real one.
    nonisolated static func menuBarGlyph(at origin: CGPoint, scale: CGFloat) -> NSBezierPath {
        let k = menuBarUnit
        let tip = CGPoint(x: origin.x + 4, y: origin.y + 1)
        let gap: Double = scale >= 1.5 ? 1.15 / Double(scale) / k : 0
        return Facet.path(gap: gap, scale: k) { CGPoint(x: tip.x + $0.x * k, y: tip.y + $0.y * k) }
    }

    /// The 1x seam: one whole pixel per row, on the spine, from where the seam starts down past the tail end. Each row's
    /// pixel is the one the spine crosses at its middle, so the cut is a crisp 1 px staircase splitting the stem and the
    /// lower head into two planes, the tip left whole.
    nonisolated static func seamPixels(at origin: CGPoint) -> [CGRect] {
        let k = menuBarUnit
        let tipX = origin.x + 4, tipY = origin.y + 1
        let first = Int((tipY + Facet.screen(Facet.seamStart, 0).y * k).rounded())
        let last = Int((tipY + Facet.screen(Facet.tail, Facet.tailWidth).y * k).rounded(.up))
        return (first..<last).map { row in
            let middle = Double(row) + 0.5
            let x = tipX + (middle - tipY) * tan(Facet.half)
            return CGRect(x: x.rounded(.down), y: Double(row), width: 1, height: 1)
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

    static func makeMenuBarImage(sensing: Bool, computerAudio: Bool) -> NSImage {
        let badged = sensing || computerAudio
        // Drawn again for each backing scale it is shown at, so the seam suits the pixels it lands on.
        let image = NSImage(size: NSSize(width: badged ? 22 : 18, height: 18), flipped: true) { rect in
            let transform = NSGraphicsContext.current?.cgContext.userSpaceToDeviceSpaceTransform
            let scale = transform.map { max(hypot($0.a, $0.b), 1) } ?? 2
            NSColor.black.setFill()
            NSColor.black.setStroke()
            menuBarGlyph(at: .zero, scale: scale).fill()
            if scale < 1.5 {
                for pixel in seamPixels(at: .zero) { pixel.fill(using: .clear) }
            }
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

    // MARK: App icon

    /// The Ink app icon for the Setup window header: a dark glassy charcoal tile with faint warm and cool light, and the
    /// pointer as bright glass, its right plane a touch cooler, split by the seam.
    static func appIcon(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let unit = rect.width / 1024
            let radius = rect.width * 0.2237
            let tile = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSGraphicsContext.saveGraphicsState()
            tile.addClip()
            NSGradient(colors: [srgb(0x231F1D), srgb(0x0E0C0B)])?.draw(in: rect, angle: 90)
            func light(_ hex: UInt32, alpha: CGFloat, at x: CGFloat, _ y: CGFloat, radius r: CGFloat) {
                let colors = [srgb(hex, alpha).cgColor, srgb(hex, 0).cgColor] as CFArray
                guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors,
                                                locations: [0, 1]) else { return }
                let center = CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
                context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                                           endRadius: r * rect.width, options: [])
            }
            light(0xC79A74, alpha: 0.18, at: 0.22, 0.18, radius: 0.62)
            light(0x6F93A8, alpha: 0.16, at: 0.88, 0.86, radius: 0.62)
            light(0xFFFFFF, alpha: 0.11, at: 0.5, -0.15, radius: 0.95)

            // The pointer: centred and as tall as the icon family's GLY.
            let (place, k) = tilePlacement(in: rect)
            let pointer = Facet.path(gap: 3.6, scale: k, place: place)
            NSGraphicsContext.saveGraphicsState()
            let drop = NSShadow()
            drop.shadowColor = NSColor.black.withAlphaComponent(0.45)
            drop.shadowBlurRadius = 22 * unit
            drop.shadowOffset = NSSize(width: 0, height: -20 * unit)
            drop.set()
            NSColor.white.withAlphaComponent(0.95).setFill()
            pointer.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGraphicsContext.saveGraphicsState()
            Facet.rightPlane(place: place).addClip()
            srgb(0x4D4A4C, 0.08).setFill()
            pointer.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSGraphicsContext.restoreGraphicsState()
            let rimInset = 7 * unit
            let rimRect = rect.insetBy(dx: rimInset, dy: rimInset)
            let rimRadius = max(radius - rimInset, 0)
            let rimPath = CGPath(roundedRect: rimRect, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil)
            context.saveGState()
            context.addPath(rimPath)
            context.setLineWidth(max(14 * unit, 0.5))
            context.replacePathWithStrokedPath()
            context.clip()
            let rimColors = [
                srgb(0xFFFFFF, 0.50).cgColor,
                srgb(0xFFFFFF, 0.12).cgColor,
                srgb(0xFFFFFF, 0.24).cgColor,
            ] as CFArray
            if let rimGradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: rimColors,
                locations: [0, 0.5, 1]
            ) {
                context.drawLinearGradient(
                    rimGradient,
                    start: CGPoint(x: rect.minX, y: rect.minY),
                    end: CGPoint(x: rect.maxX, y: rect.maxY),
                    options: []
                )
            }
            context.restoreGState()
            return true
        }
    }

    // MARK: Glyph

    /// The pointer as large as fits inside `rect` (y down) and centred there, split by a seam `seam` points wide: the
    /// session orb's mark. Pure geometry, so SwiftUI shapes can draw it off the main thread.
    nonisolated static func glyph(fitting rect: CGRect, seam: CGFloat = 1.1) -> NSBezierPath {
        let outline: [CGPoint] = Facet.corners(gap: 0).map { Facet.screen($0.u, $0.v) }
        let xs: [CGFloat] = outline.map(\.x), ys: [CGFloat] = outline.map(\.y)
        let minX = xs.min() ?? 0, maxX = xs.max() ?? 1, minY = ys.min() ?? 0, maxY = ys.max() ?? 1
        let k: Double = min(rect.width / (maxX - minX), rect.height / (maxY - minY))
        guard k > 0, k.isFinite else { return NSBezierPath() }
        let dx: Double = rect.midX - (minX + maxX) / 2 * k
        let dy: Double = rect.midY - (minY + maxY) / 2 * k
        return Facet.path(gap: Double(seam) / k, scale: k) { CGPoint(x: dx + $0.x * k, y: dy + $0.y * k) }
    }

    /// The Facet pointer `height` points tall with its tip at `tip` (y down), split down its spine by a seam `seam`
    /// points wide: the drawn background agent cursor. Pure geometry, so SwiftUI shapes can draw it off the main thread.
    nonisolated static func agentCursorPath(tip: CGPoint = .zero, height: CGFloat = 24, seam: CGFloat = 1.4) -> NSBezierPath {
        let outline: [CGPoint] = Facet.corners(gap: 0).map { Facet.screen($0.u, $0.v) }
        let ys: [CGFloat] = outline.map(\.y)
        let minY = ys.min() ?? 0, maxY = ys.max() ?? 1
        let span = maxY - minY
        guard height > 0, span > 0 else { return NSBezierPath() }
        let k = Double(height / span)
        return Facet.path(gap: Double(seam) / k, scale: k) { CGPoint(x: tip.x + $0.x * k, y: tip.y + $0.y * k) }
    }

    /// Places the pointer (units to points) centred in `rect`, and the points per unit. The icon family makes the
    /// rounded outline 0.585 of the tile tall; measured here by its corners (a little taller than its fillets), that is
    /// 0.6.
    private nonisolated static func tilePlacement(in rect: CGRect) -> ((CGPoint) -> CGPoint, Double) {
        let outline: [CGPoint] = Facet.corners(gap: 0).map { Facet.screen($0.u, $0.v) }
        let xs: [CGFloat] = outline.map(\.x), ys: [CGFloat] = outline.map(\.y)
        let minX = xs.min() ?? 0, maxX = xs.max() ?? 1, minY = ys.min() ?? 0, maxY = ys.max() ?? 1
        let k: Double = 0.6 * rect.height / (maxY - minY)
        let dx: Double = rect.midX - (minX + maxX) / 2 * k
        let dy: Double = rect.midY - (minY + maxY) / 2 * k
        return ({ CGPoint(x: dx + $0.x * k, y: dy + $0.y * k) }, k)
    }

    private nonisolated static func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
