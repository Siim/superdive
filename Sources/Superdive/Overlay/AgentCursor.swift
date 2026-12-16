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

    static func forAccessibility(reduceMotion: Bool) -> AgentCursorMotion {
        if reduceMotion {
            return AgentCursorMotion(glides: false, pulses: false, glideDuration: 0, pulseDuration: 0,
                                     fadeDuration: AgentCursorMetrics.fadeDuration)
        }
        return AgentCursorMotion(glides: true, pulses: true, glideDuration: AgentCursorMetrics.glideDuration,
                                 pulseDuration: AgentCursorMetrics.pressPulseDuration,
                                 fadeDuration: AgentCursorMetrics.fadeDuration)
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

    static func forContrast(increased: Bool) -> AgentCursorStyle {
        if increased {
            return AgentCursorStyle(outerStrokeWidth: 2.5, contrastBorderWidth: 1.5, ringStrokeWidth: 3.0, shadowRadius: 0)
        }
        return AgentCursorStyle(outerStrokeWidth: 1.5, contrastBorderWidth: 0, ringStrokeWidth: 2.0, shadowRadius: 3.5)
    }

    var fillColor: Color {
        contrastBorderWidth > 0 ? Color(.sRGB, red: 0.2, green: 0.55, blue: 1, opacity: 1) : HUDColor.accent
    }
}

/// A SwiftUI clip shape built from disjoint screen-local rectangles (the visible portion of a background window).
struct VisibleRegionShape: Shape {
    let rects: [CGRect]

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        for piece in rects where piece.width > 0 && piece.height > 0 {
            path.addRect(piece)
        }
        return path
    }

    /// Converts global visible rectangles into screen-local rectangles clamped to `screen`.
    static func localRects(from globalRegion: [CGRect], inScreen screen: CGRect) -> [CGRect] {
        let bounds = CGRect(origin: .zero, size: screen.size)
        return globalRegion.compactMap { piece in
            let local = ScreenGeometry.local(piece, inScreen: screen).intersection(bounds)
            guard !local.isNull, local.width > 0, local.height > 0 else { return nil }
            return local
        }
    }
}

/// Superdive's Facet pointer placed with its tip at `tip`, for the drawn background agent cursor.
struct AgentCursorPointerShape: Shape {
    var tip: CGPoint = .zero
    var height: CGFloat = AgentCursorMetrics.height
    var seam: CGFloat = AgentCursorMetrics.seam

    nonisolated func path(in rect: CGRect) -> Path {
        Path(BrandMark.agentCursorPath(tip: tip, height: height, seam: seam).cgPath)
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

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let motion = AgentCursorMotion.forAccessibility(reduceMotion: reduceMotionOverride ?? reduceMotion)
        let style = AgentCursorStyle.forContrast(increased: strong)
        let pad = AgentCursorMetrics.canvasPadding
        let tip = CGPoint(x: pad, y: pad)
        let pointer = AgentCursorPointerShape(tip: tip)

        ZStack(alignment: .topLeading) {
            Color.clear
            if gesture == .press {
                pressRing(at: tip, motion: motion, style: style)
            }
            if style.contrastBorderWidth > 0 {
                pointer
                    .stroke(Color.black.opacity(0.95),
                            style: StrokeStyle(lineWidth: (style.outerStrokeWidth + style.contrastBorderWidth) * 2,
                                               lineJoin: .round))
            }
            pointer
                .stroke(Color.white, style: StrokeStyle(lineWidth: style.outerStrokeWidth * 2, lineJoin: .round))
                .shadow(color: Color.black.opacity(style.shadowRadius > 0 ? 0.35 : 0),
                        radius: style.shadowRadius, x: 0, y: 1.5)
            pointer
                .fill(style.fillColor)
            if gesture == .type {
                caretBadge(style: style)
                    .offset(x: pad + 14, y: pad + 14)
            } else if gesture == .menu {
                menuBadge(style: style)
                    .offset(x: pad + 14, y: pad + 14)
            }
        }
        .frame(width: AgentCursorMetrics.canvasSize.width, height: AgentCursorMetrics.canvasSize.height, alignment: .topLeading)
        .offset(x: point.x - pad, y: point.y - pad)
        .opacity(shown ? 1 : 0)
        .animation(motion.glides ? .easeOut(duration: motion.glideDuration) : nil, value: point)
        .animation(.easeOut(duration: motion.fadeDuration), value: shown)
        .onAppear { triggerPulse(motion: motion) }
        .onChange(of: actionID) { triggerPulse(motion: motion) }
        .onChange(of: gesture) { triggerPulse(motion: motion) }
    }

    @ViewBuilder
    private func pressRing(at tip: CGPoint, motion: AgentCursorMotion, style: AgentCursorStyle) -> some View {
        let radius: CGFloat = motion.pulses
            ? (pulseExpanded ? AgentCursorMetrics.pressRingEndRadius : AgentCursorMetrics.pressRingStartRadius)
            : AgentCursorMetrics.staticRingRadius
        let ringOpacity: Double = motion.pulses ? (pulseExpanded ? 0 : 0.9) : 0.9
        ZStack {
            if style.contrastBorderWidth > 0 {
                Circle()
                    .stroke(Color.black.opacity(0.95), lineWidth: style.ringStrokeWidth + style.contrastBorderWidth * 2)
            }
            Circle()
                .stroke(style.fillColor, lineWidth: style.ringStrokeWidth)
        }
        .frame(width: radius * 2, height: radius * 2)
        .offset(x: tip.x - radius, y: tip.y - radius)
        .opacity(ringOpacity)
    }

    private func caretBadge(style: AgentCursorStyle) -> some View {
        let border = style.contrastBorderWidth > 0 ? Color.white : Color.white.opacity(0.85)
        let borderWidth: CGFloat = style.contrastBorderWidth > 0 ? 1.5 : 1
        return ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.96))
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(border, lineWidth: borderWidth)
            VStack(spacing: 0) {
                Rectangle().fill(Color.white).frame(width: 5, height: 1.2)
                Rectangle().fill(Color.white).frame(width: 1.5, height: 8)
                Rectangle().fill(Color.white).frame(width: 5, height: 1.2)
            }
        }
        .frame(width: 13, height: 17)
    }

    private func menuBadge(style: AgentCursorStyle) -> some View {
        let border = style.contrastBorderWidth > 0 ? Color.white : Color.white.opacity(0.85)
        let borderWidth: CGFloat = style.contrastBorderWidth > 0 ? 1.5 : 1
        return ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.96))
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(border, lineWidth: borderWidth)
            VStack(spacing: 2) {
                Capsule().fill(Color.white).frame(width: 7, height: 1.3)
                Capsule().fill(Color.white).frame(width: 7, height: 1.3)
                Capsule().fill(Color.white).frame(width: 7, height: 1.3)
            }
        }
        .frame(width: 15, height: 15)
    }

    private func triggerPulse(motion: AgentCursorMotion) {
        pulseExpanded = false
        guard gesture == .press, motion.pulses else { return }
        withAnimation(.easeOut(duration: motion.pulseDuration)) {
            pulseExpanded = true
        }
    }
}
