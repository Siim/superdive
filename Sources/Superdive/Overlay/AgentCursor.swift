import CoreGraphics
import SwiftUI
import enum SuperdiveCore.AgentGesture

/// Geometry and timing constants for the drawn background agent cursor (BG9).
enum AgentCursorMetrics {
    /// Tall enough to read clearly over native controls while staying compact (~24 pt tall).
    static let height: CGFloat = 24
    /// Spine seam width in points so the Facet split never reads as the user's system pointer.
    static let seam: CGFloat = 1.4
    /// Padding around the pointer tip inside the local cursor canvas so press rings, badges and shadows never clip.
    static let canvasPadding: CGFloat = 24
    static let canvasSize = CGSize(width: 80, height: 80)
    /// 180 ms ease-out glide between action points when Reduce Motion is off.
    static let glideDuration: Double = 0.18
    /// 200 ms expanding ring pulse on `.press` when Reduce Motion is off.
    static let pressPulseDuration: Double = 0.20
    /// 120 ms opacity fade in/out.
    static let fadeDuration: Double = 0.12
    static let pressRingStartRadius: CGFloat = 5
    static let pressRingEndRadius: CGFloat = 18
    /// Static ring radius shown on `.press` when Reduce Motion is on.
    static let staticRingRadius: CGFloat = 11
}

/// Pure motion policy for the agent cursor, driven by Reduce Motion.
struct AgentCursorMotion: Equatable, Sendable {
    var glides: Bool
    var pulses: Bool
    var glideDuration: Double
    var pulseDuration: Double
    var fadeDuration: Double

    private static let reduced = AgentCursorMotion(
        glides: false,
        pulses: false,
        glideDuration: 0,
        pulseDuration: 0,
        fadeDuration: AgentCursorMetrics.fadeDuration
    )

    private static let normal = AgentCursorMotion(
        glides: true,
        pulses: true,
        glideDuration: AgentCursorMetrics.glideDuration,
        pulseDuration: AgentCursorMetrics.pressPulseDuration,
        fadeDuration: AgentCursorMetrics.fadeDuration
    )

    static func forAccessibility(reduceMotion: Bool) -> AgentCursorMotion {
        reduceMotion ? reduced : normal
    }
}

/// Pure stroke and contrast styling for the agent cursor, driven by Increase Contrast.
struct AgentCursorStyle: Equatable, Sendable {
    /// White outer border width around the accent-filled Facet pointer.
    var outerStrokeWidth: CGFloat
    /// Extra crisp dark outline outside the white border under Increase Contrast.
    var contrastBorderWidth: CGFloat
    /// Stroke width of the press ring.
    var ringStrokeWidth: CGFloat
    /// Soft drop shadow radius (0 under Increase Contrast, where crisp borders replace blur).
    var shadowRadius: CGFloat

    private static let increased = AgentCursorStyle(
        outerStrokeWidth: 2.5,
        contrastBorderWidth: 1.5,
        ringStrokeWidth: 3.0,
        shadowRadius: 0
    )

    private static let standard = AgentCursorStyle(
        outerStrokeWidth: 1.5,
        contrastBorderWidth: 0,
        ringStrokeWidth: 2.0,
        shadowRadius: 3.5
    )

    private static let highContrastFill = Color(.sRGB, red: 0.2, green: 0.55, blue: 1, opacity: 1)

    static func forContrast(increased: Bool) -> AgentCursorStyle {
        increased ? Self.increased : Self.standard
    }

    var fillColor: Color {
        contrastBorderWidth > 0 ? Self.highContrastFill : HUDColor.accent
    }
}

/// A SwiftUI clip shape built from disjoint screen-local rectangles (the visible portion of a background window).
struct VisibleRegionShape: Shape {
    let rects: [CGRect]

    nonisolated func path(in rect: CGRect) -> Path {
        if rects.isEmpty { return Path() }
        if rects.count == 1 {
            let piece = rects[0]
            return (piece.width > 0 && piece.height > 0) ? Path(piece) : Path()
        }
        var path = Path()
        for piece in rects where piece.width > 0 && piece.height > 0 {
            path.addRect(piece)
        }
        return path
    }

    /// Converts global visible rectangles into screen-local rectangles clamped to `screen`.
    static func localRects(from globalRegion: [CGRect], inScreen screen: CGRect) -> [CGRect] {
        guard !globalRegion.isEmpty, screen.width > 0, screen.height > 0 else { return [] }
        let originX = screen.minX
        let originY = screen.minY
        let screenWidth = screen.width
        let screenHeight = screen.height
        var result: [CGRect] = []
        result.reserveCapacity(globalRegion.count)
        for piece in globalRegion {
            guard !piece.isNull else { continue }
            let minX = max(piece.minX - originX, 0)
            let minY = max(piece.minY - originY, 0)
            let maxX = min(piece.maxX - originX, screenWidth)
            let maxY = min(piece.maxY - originY, screenHeight)
            let width = maxX - minX
            let height = maxY - minY
            if width > 0 && height > 0 {
                result.append(CGRect(x: minX, y: minY, width: width, height: height))
            }
        }
        return result
    }
}

/// Superdive's Facet pointer placed with its tip at `tip`, for the drawn background agent cursor.
struct AgentCursorPointerShape: Shape {
    var tip: CGPoint = .zero
    var height: CGFloat = AgentCursorMetrics.height
    var seam: CGFloat = AgentCursorMetrics.seam

    /// Precomputed default-metric Facet pointer paths, avoiding repeated trig + NSBezierPath -> CGPath allocations.
    private nonisolated static let originDefaultPath = Path(
        BrandMark.agentCursorPath(
            tip: .zero,
            height: AgentCursorMetrics.height,
            seam: AgentCursorMetrics.seam
        ).cgPath
    )

    private nonisolated static let paddedDefaultPath = Path(
        BrandMark.agentCursorPath(
            tip: CGPoint(x: AgentCursorMetrics.canvasPadding, y: AgentCursorMetrics.canvasPadding),
            height: AgentCursorMetrics.height,
            seam: AgentCursorMetrics.seam
        ).cgPath
    )

    nonisolated func path(in rect: CGRect) -> Path {
        if height == AgentCursorMetrics.height && seam == AgentCursorMetrics.seam {
            if tip.x == AgentCursorMetrics.canvasPadding && tip.y == AgentCursorMetrics.canvasPadding {
                return Self.paddedDefaultPath
            }
            if tip == .zero {
                return Self.originDefaultPath
            }
            return Self.originDefaultPath.offsetBy(dx: tip.x, dy: tip.y)
        }
        return Path(BrandMark.agentCursorPath(tip: tip, height: height, seam: seam).cgPath)
    }
}

/// The drawn agent cursor (BG9): the Facet pointer with its tip at `point` (screen-local, y down), plus a press ring,
/// typing caret badge, or menu badge. Clipped to the target window's visible region by `OverlayView`.
struct AgentCursorView: View {
    let point: CGPoint
    let gesture: AgentGesture
    let actionID: Int
    let shown: Bool
    /// Optional overrides for deterministic snapshot tests (nil reads SwiftUI's environment).
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseExpanded = false

    private struct PulseTrigger: Equatable {
        let actionID: Int
        let gesture: AgentGesture
    }

    private static let tipPoint = CGPoint(x: AgentCursorMetrics.canvasPadding, y: AgentCursorMetrics.canvasPadding)
    private static let pointerShape = AgentCursorPointerShape(tip: tipPoint)
    private static let badgeOffset = AgentCursorMetrics.canvasPadding + 14
    private static let contrastBorderColor = Color.black.opacity(0.95)
    private static let shadowColor = Color.black.opacity(0.35)
    private static let ringShape = Circle()

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let motion = AgentCursorMotion.forAccessibility(reduceMotion: reduceMotionOverride ?? reduceMotion)
        let style = AgentCursorStyle.forContrast(increased: strong)
        let pad = AgentCursorMetrics.canvasPadding
        let hasShadow = style.shadowRadius > 0

        ZStack(alignment: .topLeading) {
            Color.clear
            if gesture == .press {
                pressRing(at: Self.tipPoint, motion: motion, style: style)
            }
            if style.contrastBorderWidth > 0 {
                Self.pointerShape
                    .stroke(Self.contrastBorderColor,
                            style: StrokeStyle(lineWidth: (style.outerStrokeWidth + style.contrastBorderWidth) * 2,
                                               lineJoin: .round))
            }
            Self.pointerShape
                .stroke(Color.white, style: StrokeStyle(lineWidth: style.outerStrokeWidth * 2, lineJoin: .round))
                .shadow(color: hasShadow ? Self.shadowColor : .clear,
                        radius: style.shadowRadius, x: 0, y: hasShadow ? 1.5 : 0)
            Self.pointerShape
                .fill(style.fillColor)
            if gesture == .type {
                AgentCaretBadge(increasedContrast: style.contrastBorderWidth > 0)
                    .offset(x: Self.badgeOffset, y: Self.badgeOffset)
            } else if gesture == .menu {
                AgentMenuBadge(increasedContrast: style.contrastBorderWidth > 0)
                    .offset(x: Self.badgeOffset, y: Self.badgeOffset)
            }
        }
        .frame(width: AgentCursorMetrics.canvasSize.width, height: AgentCursorMetrics.canvasSize.height, alignment: .topLeading)
        .offset(x: point.x - pad, y: point.y - pad)
        .opacity(shown ? 1 : 0)
        .animation(motion.glides ? .easeOut(duration: motion.glideDuration) : nil, value: point)
        .animation(.easeOut(duration: motion.fadeDuration), value: shown)
        .onAppear { triggerPulse(motion: motion) }
        .onChange(of: PulseTrigger(actionID: actionID, gesture: gesture)) { triggerPulse(motion: motion) }
    }

    @ViewBuilder
    private func pressRing(at tip: CGPoint, motion: AgentCursorMotion, style: AgentCursorStyle) -> some View {
        let radius: CGFloat = motion.pulses
            ? (pulseExpanded ? AgentCursorMetrics.pressRingEndRadius : AgentCursorMetrics.pressRingStartRadius)
            : AgentCursorMetrics.staticRingRadius
        let ringOpacity: Double = motion.pulses ? (pulseExpanded ? 0 : 0.9) : 0.9
        let diameter = radius * 2
        ZStack {
            if style.contrastBorderWidth > 0 {
                Self.ringShape
                    .stroke(Self.contrastBorderColor, lineWidth: style.ringStrokeWidth + style.contrastBorderWidth * 2)
            }
            Self.ringShape
                .stroke(style.fillColor, lineWidth: style.ringStrokeWidth)
        }
        .frame(width: diameter, height: diameter)
        .offset(x: tip.x - radius, y: tip.y - radius)
        .opacity(ringOpacity)
    }

    private func triggerPulse(motion: AgentCursorMotion) {
        guard gesture == .press, motion.pulses else {
            if pulseExpanded { pulseExpanded = false }
            return
        }
        pulseExpanded = false
        withAnimation(.easeOut(duration: motion.pulseDuration)) {
            pulseExpanded = true
        }
    }
}

private struct AgentCaretBadge: View {
    let increasedContrast: Bool

    private static let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
    private static let fillColor = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.96)
    private static let regularBorder = Color.white.opacity(0.85)

    var body: some View {
        ZStack {
            Self.shape.fill(Self.fillColor)
            Self.shape.strokeBorder(increasedContrast ? Color.white : Self.regularBorder,
                                    lineWidth: increasedContrast ? 1.5 : 1)
            VStack(spacing: 0) {
                Rectangle().fill(Color.white).frame(width: 5, height: 1.2)
                Rectangle().fill(Color.white).frame(width: 1.5, height: 8)
                Rectangle().fill(Color.white).frame(width: 5, height: 1.2)
            }
        }
        .frame(width: 13, height: 17)
    }
}

private struct AgentMenuBadge: View {
    let increasedContrast: Bool

    private static let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
    private static let fillColor = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.96)
    private static let regularBorder = Color.white.opacity(0.85)
    private static let barShape = Capsule()

    var body: some View {
        ZStack {
            Self.shape.fill(Self.fillColor)
            Self.shape.strokeBorder(increasedContrast ? Color.white : Self.regularBorder,
                                    lineWidth: increasedContrast ? 1.5 : 1)
            VStack(spacing: 2) {
                Self.barShape.fill(Color.white).frame(width: 7, height: 1.3)
                Self.barShape.fill(Color.white).frame(width: 7, height: 1.3)
                Self.barShape.fill(Color.white).frame(width: 7, height: 1.3)
            }
        }
        .frame(width: 15, height: 15)
    }
}
