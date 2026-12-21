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

    private static let standardFill = Color(.sRGB, red: 0.20, green: 0.56, blue: 0.99, opacity: 1)
    private static let standardFillTop = Color(.sRGB, red: 0.42, green: 0.74, blue: 1.0, opacity: 1)
    private static let standardFillBottom = Color(.sRGB, red: 0.14, green: 0.44, blue: 0.94, opacity: 1)
    private static let highContrastFill = Color(.sRGB, red: 0.2, green: 0.55, blue: 1, opacity: 1)

    /// Subtle top-to-bottom sky gradient aligned to the Facet arrow inside `AgentCursorMetrics.canvasSize`.
    static var standardFillGradient: LinearGradient {
        LinearGradient(
            colors: [standardFillTop, standardFill, standardFillBottom],
            startPoint: UnitPoint(x: 0.5, y: AgentCursorMetrics.canvasPadding / AgentCursorMetrics.canvasSize.height),
            endPoint: UnitPoint(x: 0.5, y: (AgentCursorMetrics.canvasPadding + AgentCursorMetrics.height) / AgentCursorMetrics.canvasSize.height)
        )
    }

    static func forContrast(increased: Bool) -> AgentCursorStyle {
        increased ? Self.increased : Self.standard
    }

    var fillColor: Color {
        contrastBorderWidth > 0 ? Self.highContrastFill : Self.standardFill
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
    /// Optional overrides for deterministic snapshot tests (nil reads SwiftUI's environment or live motion state).
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil
    var moveGlowOverride: Double? = nil

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseExpanded = false
    @State private var moveGlow: Double = 0
    @State private var glowTask: Task<Void, Never>?

    private struct PulseTrigger: Equatable {
        let actionID: Int
        let gesture: AgentGesture
    }

    private struct GlowTrigger: Equatable {
        let point: CGPoint
        let actionID: Int
    }

    private static let tipPoint = CGPoint(x: AgentCursorMetrics.canvasPadding, y: AgentCursorMetrics.canvasPadding)
    private static let pointerShape = AgentCursorPointerShape(tip: tipPoint)
    private static let badgeOffset = AgentCursorMetrics.canvasPadding + 14
    private static let contrastBorderColor = Color.black.opacity(0.95)
    private static let shadowColor = Color.black.opacity(0.35)
    private static let glowOuterColor = Color(.sRGB, red: 0.23, green: 0.62, blue: 1.0, opacity: 1)
    private static let glowInnerColor = Color(.sRGB, red: 0.76, green: 0.91, blue: 1.0, opacity: 1)
    private static let pressRingBackingColor = Color.black.opacity(0.32)
    private static let pressRingColor = Color(.sRGB, red: 0.78, green: 0.92, blue: 1.0, opacity: 1)
    private static let ringShape = Circle()

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let motion = AgentCursorMotion.forAccessibility(reduceMotion: reduceMotionOverride ?? reduceMotion)
        let style = AgentCursorStyle.forContrast(increased: strong)
        let pad = AgentCursorMetrics.canvasPadding
        let hasShadow = style.shadowRadius > 0
        let activeGlow = hasShadow && motion.glides ? (moveGlowOverride ?? moveGlow) : 0

        ZStack(alignment: .topLeading) {
            Color.clear
            if gesture == .press {
                pressRing(at: Self.tipPoint, motion: motion, style: style)
            }
            if hasShadow && motion.glides {
                ZStack {
                    Self.pointerShape
                        .fill(Self.glowOuterColor)
                        .shadow(color: Self.glowOuterColor.opacity(0.62), radius: 10, x: 0, y: 0)
                    Self.pointerShape
                        .stroke(Self.glowInnerColor.opacity(0.9),
                                style: StrokeStyle(lineWidth: (style.outerStrokeWidth + 1.1) * 2, lineJoin: .round))
                        .shadow(color: Self.glowInnerColor.opacity(0.88), radius: 4, x: 0, y: 0)
                }
                .opacity(activeGlow)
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
            if style.contrastBorderWidth > 0 {
                Self.pointerShape
                    .fill(style.fillColor)
            } else {
                Self.pointerShape
                    .fill(AgentCursorStyle.standardFillGradient)
            }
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
        .onAppear {
            triggerPulse(motion: motion)
            triggerMoveGlow(motion: motion, style: style)
        }
        .onChange(of: PulseTrigger(actionID: actionID, gesture: gesture)) { triggerPulse(motion: motion) }
        .onChange(of: GlowTrigger(point: point, actionID: actionID)) { triggerMoveGlow(motion: motion, style: style) }
        .onChange(of: shown) {
            if !shown {
                glowTask?.cancel()
                glowTask = nil
                moveGlow = 0
            }
        }
        .onDisappear {
            glowTask?.cancel()
            glowTask = nil
        }
    }

    @ViewBuilder
    private func pressRing(at tip: CGPoint, motion: AgentCursorMotion, style: AgentCursorStyle) -> some View {
        let radius: CGFloat = motion.pulses
            ? (pulseExpanded ? AgentCursorMetrics.pressRingEndRadius : AgentCursorMetrics.pressRingStartRadius)
            : AgentCursorMetrics.staticRingRadius
        let ringOpacity: Double = motion.pulses ? (pulseExpanded ? 0 : 0.92) : 0.92
        let diameter = radius * 2
        let highContrast = style.contrastBorderWidth > 0
        ZStack {
            if !highContrast {
                Self.ringShape
                    .fill(
                        RadialGradient(
                            colors: [Self.glowInnerColor.opacity(motion.pulses ? 0.34 : 0.16),
                                     Self.glowOuterColor.opacity(0)],
                            center: .center,
                            startRadius: 0,
                            endRadius: radius
                        )
                    )
                Self.ringShape
                    .stroke(Self.pressRingBackingColor, lineWidth: style.ringStrokeWidth + 2)
                Self.ringShape
                    .stroke(Self.pressRingColor, lineWidth: style.ringStrokeWidth)
                    .shadow(color: Self.glowOuterColor.opacity(0.55), radius: 3, x: 0, y: 0)
            } else {
                Self.ringShape
                    .stroke(Self.contrastBorderColor, lineWidth: style.ringStrokeWidth + style.contrastBorderWidth * 2)
                Self.ringShape
                    .stroke(style.fillColor, lineWidth: style.ringStrokeWidth)
            }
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

    private func triggerMoveGlow(motion: AgentCursorMotion, style: AgentCursorStyle) {
        glowTask?.cancel()
        glowTask = nil
        guard motion.glides, style.shadowRadius > 0, shown else {
            if moveGlow != 0 { moveGlow = 0 }
            return
        }
        withAnimation(.easeOut(duration: 0.06)) {
            moveGlow = 1
        }
        let hold = Duration.milliseconds(Int((motion.glideDuration * 1000).rounded()))
        glowTask = Task {
            try? await Task.sleep(for: hold)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.24)) {
                moveGlow = 0
            }
        }
    }
}

private struct AgentCaretBadge: View {
    let increasedContrast: Bool

    private static let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
    private static let fillRegular = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.94)
    private static let fillStrong = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 1)
    private static var topSheen: LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.22), Color.white.opacity(0.03), .clear],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    private static var specularRim: LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.68), Color.white.opacity(0.20)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    private static let badgeShadow = Color.black.opacity(0.32)

    var body: some View {
        ZStack {
            Self.shape.fill(increasedContrast ? Self.fillStrong : Self.fillRegular)
            if !increasedContrast {
                Self.shape.fill(Self.topSheen)
                Self.shape.strokeBorder(Self.specularRim, lineWidth: 0.9)
            } else {
                Self.shape.strokeBorder(Color.white, lineWidth: 1.5)
            }
            VStack(spacing: 0) {
                Rectangle().fill(Color.white).frame(width: 5, height: 1.2)
                Rectangle().fill(Color.white).frame(width: 1.5, height: 8)
                Rectangle().fill(Color.white).frame(width: 5, height: 1.2)
            }
        }
        .shadow(color: increasedContrast ? .clear : Self.badgeShadow, radius: increasedContrast ? 0 : 2.5, x: 0, y: 1)
        .frame(width: 13, height: 17)
    }
}

private struct AgentMenuBadge: View {
    let increasedContrast: Bool

    private static let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
    private static let fillRegular = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.94)
    private static let fillStrong = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 1)
    private static var topSheen: LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.22), Color.white.opacity(0.03), .clear],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    private static var specularRim: LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.68), Color.white.opacity(0.20)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    private static let badgeShadow = Color.black.opacity(0.32)
    private static let barShape = Capsule()

    var body: some View {
        ZStack {
            Self.shape.fill(increasedContrast ? Self.fillStrong : Self.fillRegular)
            if !increasedContrast {
                Self.shape.fill(Self.topSheen)
                Self.shape.strokeBorder(Self.specularRim, lineWidth: 0.9)
            } else {
                Self.shape.strokeBorder(Color.white, lineWidth: 1.5)
            }
            VStack(spacing: 2) {
                Self.barShape.fill(Color.white).frame(width: 7, height: 1.3)
                Self.barShape.fill(Color.white).frame(width: 7, height: 1.3)
                Self.barShape.fill(Color.white).frame(width: 7, height: 1.3)
            }
        }
        .shadow(color: increasedContrast ? .clear : Self.badgeShadow, radius: increasedContrast ? 0 : 2.5, x: 0, y: 1)
        .frame(width: 15, height: 15)
    }
}
