import AppKit
import CoreGraphics

/// How Superdive's pointer looks while it moves the pointer in the foreground (Settings › Speed › Pointer).
enum AgentPointerStyle: String, Codable, CaseIterable, Sendable {
    /// The app icon's pointer: bright glass split by the seam, its right plane a touch cooler, with a thin ink rim so it
    /// reads on white pages as on dark ones.
    case glass
    /// The same pointer in the original icon's sky blue, for a pointer that never reads as the user's own.
    case sky
    /// The pointer the user already has: Superdive moves it and doesn't redraw it.
    case system

    var label: String {
        switch self {
        case .glass: "Superdive"
        case .sky: "Sky"
        case .system: "Mac pointer"
        }
    }

    var detail: String {
        switch self {
        case .glass: "While Superdive moves the pointer, it is Superdive's own: the app icon's split pointer."
        case .sky: "While Superdive moves the pointer, it is Superdive's own, in blue."
        case .system: "Superdive moves your Mac's pointer as it is."
        }
    }

    /// Whether Superdive draws its own pointer in place of the Mac's while it moves the pointer.
    var drawsOwnPointer: Bool { self != .system }
}

/// The drawn foreground pointer: the Facet mark (`BrandMark.Facet`) with its tip at the hot spot, plus the motion it
/// carries. Pure drawing on a CGContext (y down), so the live pointer, tests and the design sheet share it.
nonisolated enum AgentPointerArt {
    /// Pointer height in points at the system's normal pointer size, the background agent cursor's.
    static let height: CGFloat = 24
    /// The seam's width at rest; it closes as the pointer presses.
    static let seam: CGFloat = 1.5

    struct Palette: Sendable {
        var fillTop: CGColor
        var fillBottom: CGColor
        /// Laid over the right plane, so the two planes read as facets.
        var plane: CGColor
        var rim: CGColor
        /// Rim width outside the fill, in points.
        var rimWidth: CGFloat
        var shadow: CGColor
        var shadowBlur: CGFloat
        /// The press ripple and the dive streaks.
        var accent: CGColor
        /// Silhouette-hugging atmospheric glow cast while moving or acting (zero alpha under Increase Contrast).
        var glowOuter: CGColor
        /// Tight luminous perimeter bloom hugging the arrow outline (zero alpha under Increase Contrast).
        var glowInner: CGColor
    }

    /// Where the pointer is in its motion. All zero is the pointer at rest.
    struct Pose: Equatable, Sendable {
        /// Bank around the tip in radians, positive clockwise on screen: the body trails the way it travels.
        var tilt: CGFloat = 0
        /// 0 at rest, 1 fully pressed: the seam closes and the pointer settles a little toward the tip.
        var press: CGFloat = 0
        /// Grows in from the tip as it takes over (0 to 1), and fades as it lets go.
        var presence: CGFloat = 1
        /// Ripple progress after a press (nil: none): a ring widening from the tip and fading.
        var ripple: CGFloat?
        /// Direction of travel (unit vector, y down) and how strongly the dive streaks show (0 to 1).
        var travel: CGVector = .zero
        var streak: CGFloat = 0
        /// Dynamic silhouette-hugging movement/action aura intensity (0 at rest, 1 in full motion).
        var glow: CGFloat = 0
    }

    static func palette(for style: AgentPointerStyle, increasedContrast: Bool = false) -> Palette {
        switch style {
        case .glass, .system:
            return Palette(
                fillTop: srgb(0xFFFFFF), fillBottom: srgb(0xECE9E6),
                plane: srgb(0x4D4A4C, increasedContrast ? 0.22 : 0.16),
                rim: srgb(0x15120F, increasedContrast ? 1 : 0.9), rimWidth: increasedContrast ? 1.6 : 1.1,
                shadow: srgb(0x000000, increasedContrast ? 0 : 0.38), shadowBlur: 3.2,
                accent: srgb(0xFFFFFF, 0.95),
                glowOuter: srgb(0x3B9EFF, increasedContrast ? 0 : 0.58),
                glowInner: srgb(0xC2E8FF, increasedContrast ? 0 : 0.88))
        case .sky:
            return Palette(
                fillTop: srgb(0x6FBFFF), fillBottom: srgb(0x1F5FE0),
                plane: srgb(0x06103A, increasedContrast ? 0.3 : 0.22),
                rim: srgb(0xFFFFFF, 1), rimWidth: increasedContrast ? 1.8 : 1.3,
                shadow: srgb(0x06103A, increasedContrast ? 0 : 0.45), shadowBlur: 3.2,
                accent: srgb(0x2F7BFA, 0.95),
                glowOuter: srgb(0x2F7BFA, increasedContrast ? 0 : 0.65),
                glowInner: srgb(0xA6D8FF, increasedContrast ? 0 : 0.92))
        }
    }

    /// Draws the pointer with its tip at `tip` (y down). `pixelScale` is device pixels per point, for the shadow,
    /// which Core Graphics measures in device space.
    static func draw(in context: CGContext, tip: CGPoint, height: CGFloat = height, pose: Pose = Pose(),
                     palette: Palette, pixelScale: CGFloat = 2, yUpDevice: Bool = true) {
        let presence = min(max(pose.presence, 0), 1)
        guard presence > 0.001, height > 0 else { return }
        let unit = height / Self.height
        context.saveGState()
        context.setAlpha(presence)

        if let ripple = pose.ripple, ripple < 1 {
            drawRipple(in: context, at: tip, progress: ripple, unit: unit, palette: palette, pixelScale: pixelScale)
        }
        if pose.streak > 0.01, pose.travel.dx != 0 || pose.travel.dy != 0 {
            drawStreaks(in: context, tip: tip, travel: pose.travel, strength: min(pose.streak, 1), unit: unit,
                        palette: palette, pixelScale: pixelScale)
        }

        // Around the tip: grow in, settle on a press, bank with the dive.
        let press = min(max(pose.press, 0), 1)
        let scale = (0.82 + 0.18 * easeOut(presence)) * (1 - 0.1 * press)
        context.translateBy(x: tip.x, y: tip.y)
        context.rotate(by: pose.tilt)
        context.scaleBy(x: scale, y: scale)

        let seam = Self.seam * unit * (1 - press)
        let outline = BrandMark.agentCursorPath(tip: .zero, height: height, seam: seam).cgPath
        let planeRegion = BrandMark.Facet.rightPlane { CGPoint(x: $0.x * unit, y: $0.y * unit) }.cgPath

        // Silhouette-hugging dynamic movement/action glow (zero round background; skipped at rest or Increase Contrast).
        let glow = min(max(pose.glow, 0), 1)
        if glow > 0.005 {
            // Pass 1: directional atmospheric aura trailing behind travel.
            if palette.glowOuter.alpha > 0.001 {
                context.saveGState()
                let lag = 2.5 * glow * unit * pixelScale
                let offset = CGSize(width: -pose.travel.dx * lag,
                                    height: (yUpDevice ? 1 : -1) * pose.travel.dy * lag)
                context.setShadow(offset: offset,
                                  blur: (5.5 + 8.5 * glow) * unit * pixelScale,
                                  color: scaledAlpha(palette.glowOuter, glow))
                context.addPath(outline)
                context.setFillColor(palette.glowOuter.copy(alpha: 1) ?? palette.glowOuter)
                context.fillPath()
                context.restoreGState()
            }
            // Pass 2: luminous perimeter bloom lighting up the arrow outline.
            if palette.glowInner.alpha > 0.001 {
                context.saveGState()
                context.setShadow(offset: .zero,
                                  blur: 3.5 * unit * pixelScale,
                                  color: scaledAlpha(palette.glowInner, glow))
                context.addPath(outline)
                context.setLineJoin(.round)
                context.setLineWidth((palette.rimWidth * 2 + 2.2 * glow) * unit)
                context.setStrokeColor(scaledAlpha(palette.glowInner, glow))
                context.strokePath()
                context.restoreGState()
            }
        }

        // Rim, with the shadow under it: stroked twice as wide as it shows, then the fill covers the inner half.
        context.saveGState()
        let shadowOffset = 1.4 * unit * pixelScale
        context.setShadow(offset: CGSize(width: 0, height: yUpDevice ? -shadowOffset : shadowOffset),
                          blur: palette.shadowBlur * unit * pixelScale, color: palette.shadow)
        context.addPath(outline)
        context.setLineJoin(.round)
        context.setLineWidth(palette.rimWidth * 2 * unit)
        context.setStrokeColor(palette.rim)
        context.strokePath()
        context.restoreGState()

        // Glass: lit from above, the right plane a touch cooler.
        context.saveGState()
        context.addPath(outline)
        context.clip()
        let bounds = outline.boundingBoxOfPath
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                     colors: [palette.fillTop, palette.fillBottom] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: bounds.midX, y: bounds.minY),
                                       end: CGPoint(x: bounds.midX, y: bounds.maxY), options: [])
        }
        context.addPath(planeRegion)
        context.clip()
        context.setFillColor(palette.plane)
        context.fill(bounds)
        context.restoreGState()

        context.restoreGState()
    }

    /// Airy luminous tip bloom and widening glowing ring: where the press landed.
    private static func drawRipple(in context: CGContext, at tip: CGPoint, progress: CGFloat, unit: CGFloat,
                                   palette: Palette, pixelScale: CGFloat) {
        let clamped = min(max(progress, 0), 1)
        let eased = easeOut(clamped)
        let fade = 1 - clamped
        let energy = fade * fade
        let radius = (3 + 11 * eased) * unit
        let ring = CGRect(x: tip.x - radius, y: tip.y - radius, width: radius * 2, height: radius * 2)

        context.saveGState()
        // Soft radial tip impact bloom (skipped under Increase Contrast where glow alpha is 0).
        if palette.glowInner.alpha > 0.001,
           let bloom = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [scaledAlpha(palette.glowInner, energy * 0.52),
                                           scaledAlpha(palette.glowOuter, 0)] as CFArray,
                                  locations: [0, 1]) {
            let bloomRadius = (4.5 + 7 * eased) * unit
            context.drawRadialGradient(bloom, startCenter: tip, startRadius: 0,
                                       endCenter: tip, endRadius: bloomRadius, options: [])
        }

        // Luminous outer ring glow.
        if palette.glowInner.alpha > 0.001 {
            context.saveGState()
            context.setShadow(offset: .zero,
                              blur: 3.5 * unit * pixelScale,
                              color: scaledAlpha(palette.glowOuter, energy * 0.9))
            context.setLineWidth((2.2 - 0.8 * eased) * unit)
            context.setStrokeColor(scaledAlpha(palette.glowInner, energy * 0.85))
            context.strokeEllipse(in: ring)
            context.restoreGState()
        }

        // Crisp luminous core ring (no heavy dark-rimmed circle).
        context.setLineWidth((1.4 - 0.4 * eased) * unit)
        context.setStrokeColor(scaledAlpha(palette.accent, energy * 0.9))
        context.strokeEllipse(in: ring)
        context.restoreGState()
    }

    /// Three sleek luminous speed trails behind the pointer on a fast glide, like the motion trail of the first icon.
    private static func drawStreaks(in context: CGContext, tip: CGPoint, travel: CGVector, strength: CGFloat,
                                    unit: CGFloat, palette: Palette, pixelScale: CGFloat) {
        let length = hypot(travel.dx, travel.dy)
        guard length > 0 else { return }
        let back = CGVector(dx: -travel.dx / length, dy: -travel.dy / length)
        let across = CGVector(dx: -back.dy, dy: back.dx)
        // Behind the body's centre, fanned across the line of travel.
        let centre = CGPoint(x: tip.x + 5 * unit, y: tip.y + 11 * unit)
        let lines: [(offset: CGFloat, start: CGFloat, length: CGFloat)] = [(-6, 9, 10), (0, 12, 15), (6, 9, 8)]
        context.saveGState()
        context.setLineCap(.round)
        for line in lines {
            let from = CGPoint(x: centre.x + back.dx * line.start * unit + across.dx * line.offset * unit,
                               y: centre.y + back.dy * line.start * unit + across.dy * line.offset * unit)
            let reach = line.length * strength * unit
            let to = CGPoint(x: from.x + back.dx * reach, y: from.y + back.dy * reach)
            if palette.glowInner.alpha > 0.001 {
                context.saveGState()
                context.setShadow(offset: .zero,
                                  blur: 2.5 * unit * pixelScale,
                                  color: scaledAlpha(palette.glowOuter, 0.75 * strength))
                context.setLineWidth(2.2 * unit)
                context.setStrokeColor(scaledAlpha(palette.glowInner, 0.65 * strength))
                context.move(to: from)
                context.addLine(to: to)
                context.strokePath()
                context.restoreGState()
            }
            context.setLineWidth(1.2 * unit)
            context.setStrokeColor(scaledAlpha(palette.accent, 0.78 * strength))
            context.move(to: from)
            context.addLine(to: to)
            context.strokePath()
        }
        context.restoreGState()
    }

    /// The pointer alone as an image `size` points square with its tip at `tip`, at `scale` pixels per point.
    static func image(style: AgentPointerStyle, size: CGSize, tip: CGPoint, pose: Pose = Pose(), scale: CGFloat = 2,
                      increasedContrast: Bool = false) -> CGImage? {
        let width = Int((size.width * scale).rounded()), pixels = Int((size.height * scale).rounded())
        guard width > 0, pixels > 0,
              let context = CGContext(data: nil, width: width, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: scale, y: -scale)
        draw(in: context, tip: tip, pose: pose, palette: palette(for: style, increasedContrast: increasedContrast),
             pixelScale: scale)
        return context.makeImage()
    }

    static func easeOut(_ t: CGFloat) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        let inverse = 1 - clamped
        return 1 - inverse * inverse * inverse
    }

    private static func scaledAlpha(_ color: CGColor, _ factor: CGFloat) -> CGColor {
        color.copy(alpha: color.alpha * min(max(factor, 0), 1)) ?? color
    }

    private static func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
