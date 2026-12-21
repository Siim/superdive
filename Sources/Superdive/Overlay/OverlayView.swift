import SuperdiveCore
import SwiftUI
import enum SuperdiveCore.DrawingGeometry
import enum SuperdiveCore.DrawingShape
import struct SuperdiveCore.OverlayDrawing

// MARK: - Shared Overlay Visual Tokens & Shapes

/// Luminous Liquid Glass palette and geometry helpers shared across targets, drawings, annotations, and callouts.
enum OverlayTheme {
    enum Tone: Equatable, Sendable {
        case sky
        case amber

        var highlight: Color {
            switch self {
            case .sky: OverlayTheme.skyHighlight
            case .amber: OverlayTheme.amberHighlight
            }
        }

        var core: Color {
            switch self {
            case .sky: OverlayTheme.skyCore
            case .amber: OverlayTheme.amberCore
            }
        }

        var deep: Color {
            switch self {
            case .sky: OverlayTheme.skyDeep
            case .amber: OverlayTheme.amberDeep
            }
        }

        var strongColor: Color {
            switch self {
            case .sky: OverlayTheme.skyStrong
            case .amber: OverlayTheme.amberCore
            }
        }

        func rimGradient(brightened: Bool = false) -> LinearGradient {
            switch self {
            case .sky: OverlayTheme.skyRimGradient(brightened: brightened)
            case .amber: OverlayTheme.amberRimGradient(brightened: brightened)
            }
        }

        func bracketGradient(brightened: Bool = false) -> LinearGradient {
            switch self {
            case .sky: OverlayTheme.skyBracketGradient(brightened: brightened)
            case .amber: OverlayTheme.amberBracketGradient(brightened: brightened)
            }
        }

        func washGradient(brightened: Bool = false) -> LinearGradient {
            LinearGradient(
                colors: [
                    highlight.opacity(brightened ? 0.14 : 0.11),
                    core.opacity(brightened ? 0.045 : 0.03),
                    .clear,
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    // Action / Focus luminous sky-cyan palette
    static let skyHighlight = Color(.sRGB, red: 203.0 / 255.0, green: 232.0 / 255.0, blue: 1.0, opacity: 1.0) // #CBE8FF
    static let skyCore = Color(.sRGB, red: 88.0 / 255.0, green: 180.0 / 255.0, blue: 1.0, opacity: 1.0)       // #58B4FF
    static let skyDeep = Color(.sRGB, red: 42.0 / 255.0, green: 123.0 / 255.0, blue: 246.0 / 255.0, opacity: 1.0) // #2A7BF6
    static let skyStrong = Color(.sRGB, red: 51.0 / 255.0, green: 140.0 / 255.0, blue: 1.0, opacity: 1.0)     // #338CFF

    // Teach / Guide luminous warm amber palette
    static let amberHighlight = Color(.sRGB, red: 1.0, green: 231.0 / 255.0, blue: 179.0 / 255.0, opacity: 1.0) // #FFE7B3
    static let amberCore = Color(.sRGB, red: 246.0 / 255.0, green: 188.0 / 255.0, blue: 86.0 / 255.0, opacity: 1.0) // #F6BC56
    static let amberDeep = Color(.sRGB, red: 232.0 / 255.0, green: 154.0 / 255.0, blue: 44.0 / 255.0, opacity: 1.0) // #E89A2C

    // Liquid Glass pill surface tokens matching Superscribe / Skydive
    static let glassFill = Color(.sRGB, red: 0.06, green: 0.07, blue: 0.095, opacity: 0.84)
    static let glassFillStrong = Color(.sRGB, red: 0.06, green: 0.07, blue: 0.095, opacity: 1.0)
    static let glassShadowAmbient = Color.black.opacity(0.40)
    static let glassShadowContact = Color.black.opacity(0.26)
    static let darkInk = Color(.sRGB, red: 0.08, green: 0.06, blue: 0.04, opacity: 1.0)

    static func glassSheenGradient() -> LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.11), Color.white.opacity(0.025), .clear],
            startPoint: .top,
            endPoint: UnitPoint(x: 0.5, y: 0.58)
        )
    }

    static func glassRimGradient(accent: Color) -> LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.30), accent.opacity(0.28), Color.white.opacity(0.07)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func skyRimGradient(brightened: Bool = false) -> LinearGradient {
        LinearGradient(
            colors: brightened
                ? [Color.white.opacity(0.95), skyHighlight, skyCore]
                : [skyHighlight, skyCore, skyDeep],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func skyBracketGradient(brightened: Bool = false) -> LinearGradient {
        LinearGradient(
            colors: brightened
                ? [Color.white, skyHighlight]
                : [Color.white.opacity(0.95), skyHighlight],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func amberRimGradient(brightened: Bool = false) -> LinearGradient {
        LinearGradient(
            colors: brightened
                ? [Color.white.opacity(0.92), amberHighlight, amberCore]
                : [amberHighlight, amberCore, amberDeep],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func amberBracketGradient(brightened: Bool = false) -> LinearGradient {
        LinearGradient(
            colors: brightened
                ? [Color.white, amberHighlight]
                : [Color.white.opacity(0.92), amberHighlight],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func topSpecularGlintGradient() -> LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.75), Color.white.opacity(0.12), .clear],
            startPoint: .top,
            endPoint: UnitPoint(x: 0.5, y: 0.54)
        )
    }

    /// Builds a C1-smooth curve through `points` using quadratic midpoint interpolation while
    /// preserving the exact first and last endpoints and staying inside the polyline's convex hull.
    nonisolated static func smoothPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count >= 2 else { return path }
        path.move(to: points[0])
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        let firstMid = CGPoint(x: (points[0].x + points[1].x) * 0.5, y: (points[0].y + points[1].y) * 0.5)
        path.addLine(to: firstMid)
        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let mid = CGPoint(x: (current.x + next.x) * 0.5, y: (current.y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: current)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }
}

/// Sculpted rounded L-arc corner brackets hugging the four corners of any target or box rect.
struct CornerBracketsShape: Shape {
    let cornerRadius: CGFloat
    let armLength: CGFloat?

    nonisolated init(cornerRadius: CGFloat, armLength: CGFloat? = nil) {
        self.cornerRadius = cornerRadius
        self.armLength = armLength
    }

    nonisolated static func defaultArmLength(for size: CGSize) -> CGFloat {
        min(12, max(6, min(size.width, size.height) * 0.24))
    }

    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let minSide = min(rect.width, rect.height)
        let clampedRadius = min(max(cornerRadius, 0), minSide * 0.5)
        let requestedArm = armLength ?? Self.defaultArmLength(for: rect.size)
        let maxHalfW = rect.width * 0.42
        let maxHalfH = rect.height * 0.42
        let armX = min(max(requestedArm, clampedRadius), maxHalfW)
        let armY = min(max(requestedArm, clampedRadius), maxHalfH)
        let radius = min(clampedRadius, min(armX, armY))

        var path = Path()

        // Top-left corner bracket
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + armY))
        if radius > 0.001 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX + armX + 1, y: rect.minY),
                radius: radius
            )
            if armX > radius + 0.001 {
                path.addLine(to: CGPoint(x: rect.minX + armX, y: rect.minY))
            }
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + armX, y: rect.minY))
        }

        // Top-right corner bracket
        path.move(to: CGPoint(x: rect.maxX - armX, y: rect.minY))
        if radius > 0.001 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.minY + armY + 1),
                radius: radius
            )
            if armY > radius + 0.001 {
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + armY))
            }
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + armY))
        }

        // Bottom-right corner bracket
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - armY))
        if radius > 0.001 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX - armX - 1, y: rect.maxY),
                radius: radius
            )
            if armX > radius + 0.001 {
                path.addLine(to: CGPoint(x: rect.maxX - armX, y: rect.maxY))
            }
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX - armX, y: rect.maxY))
        }

        // Bottom-left corner bracket
        path.move(to: CGPoint(x: rect.minX + armX, y: rect.maxY))
        if radius > 0.001 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY - armY - 1),
                radius: radius
            )
            if armY > radius + 0.001 {
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - armY))
            }
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - armY))
        }

        return path
    }
}

// MARK: - Root Overlay Canvas

/// Everything the overlay draws on one display. `screen` is the display's frame in global CG points;
/// the view's own coordinates start at its top-left, y down, so a global rect only needs an offset.
struct OverlayView: View {
    let model: OverlayModel
    let screen: CGRect
    /// All displays, so an annotation or drawing is drawn only on the one that holds it.
    let screens: [CGRect]
    /// Optional accessibility overrides for deterministic snapshot tests (nil reads SwiftUI's environment).
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let localDisplay = CGRect(origin: .zero, size: screen.size)
        let reduce = reduceMotionOverride ?? reduceMotion
        ZStack(alignment: .topLeading) {
            Color.clear
            OverlayDrawingsLayer(
                model: model,
                screen: screen,
                screens: screens,
                localDisplay: localDisplay,
                reduceMotion: reduce,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
            OverlayTargetAndCursorLayer(
                model: model,
                screen: screen,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
            OverlayAnnotationLayer(
                model: model,
                screen: screen,
                screens: screens,
                localDisplay: localDisplay,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
            OverlaySubtitleLayer(
                model: model,
                screen: screen,
                screens: screens,
                localDisplay: localDisplay,
                reduceMotion: reduce,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private enum OverlayScreenRouting {
    static func holds(_ rect: CGRect, screen: CGRect, screens: [CGRect]) -> Bool {
        if screens.count == 1 { return screens[0] == screen }
        guard let index = ScreenGeometry.screen(holding: rect, in: screens) else { return screen == screens.first }
        return screens[index] == screen
    }

    static func localDrawing(_ drawing: OverlayDrawing, inScreen screen: CGRect) -> OverlayDrawing {
        guard screen.minX != 0 || screen.minY != 0 else { return drawing }
        var copy = drawing
        let dx = -screen.minX
        let dy = -screen.minY
        switch drawing.geometry {
        case .rect(let rect):
            copy.geometry = .rect(rect.offsetBy(dx: dx, dy: dy))
        case .arrow(let from, let to):
            copy.geometry = .arrow(from: from.offsetBy(dx: dx, dy: dy),
                                   to: to.offsetBy(dx: dx, dy: dy))
        case .path(let points):
            copy.geometry = .path(points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
        case .text(let anchor):
            copy.geometry = .text(anchor: anchor.offsetBy(dx: dx, dy: dy))
        }
        return copy
    }
}

/// Observes only `model.drawings` so subtitle, cursor, clip-region, and hover updates never re-run the drawings list.
private struct OverlayDrawingsLayer: View {
    let model: OverlayModel
    let screen: CGRect
    let screens: [CGRect]
    let localDisplay: CGRect
    let reduceMotion: Bool
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        let drawings = model.drawings
        if !drawings.isEmpty {
            ZStack(alignment: .topLeading) {
                ForEach(drawings) { entry in
                    if OverlayScreenRouting.holds(entry.drawing.bounds, screen: screen, screens: screens) {
                        OverlayDrawingSlot(
                            model: model,
                            entryID: entry.id,
                            localDrawing: OverlayScreenRouting.localDrawing(entry.drawing, inScreen: screen),
                            display: localDisplay,
                            reduceMotionOverride: reduceMotionOverride,
                            increasedContrastOverride: increasedContrastOverride
                        )
                        .id(entry.id)
                        .transition(.opacity)
                    }
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.1) : .easeOut(duration: 0.14), value: model.drawingsRevision)
        }
    }
}

/// Isolates per-drawing `hoveredDrawingID` and `textStyle` observation from `OverlayDrawingsLayer`.
private struct OverlayDrawingSlot: View {
    let model: OverlayModel
    let entryID: Int
    let localDrawing: OverlayDrawing
    let display: CGRect
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        OverlayDrawingView(
            drawing: localDrawing,
            display: display,
            isHovered: model.hoveredDrawingID == entryID,
            textStyle: model.textStyle,
            reduceMotionOverride: reduceMotionOverride,
            increasedContrastOverride: increasedContrastOverride,
            onTextSize: { size in model.setMeasuredTextSize(size, for: entryID) }
        )
    }
}

/// Observes `model.clipRegion` (`venue` + `visibleRegion`) independently from drawings, annotations, and subtitles.
private struct OverlayTargetAndCursorLayer: View {
    let model: OverlayModel
    let screen: CGRect
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        if let clip = model.clipRegion {
            let localClip = VisibleRegionShape.localRects(from: clip, inScreen: screen)
            if !localClip.isEmpty {
                OverlayClippedContent(
                    model: model,
                    screen: screen,
                    reduceMotionOverride: reduceMotionOverride,
                    increasedContrastOverride: increasedContrastOverride
                )
                .frame(width: screen.width, height: screen.height, alignment: .topLeading)
                .clipShape(VisibleRegionShape(rects: localClip))
            }
        } else {
            OverlayForegroundTarget(
                model: model,
                screen: screen,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
        }
    }
}

/// Observes `model.target` and `model.agentCursor` inside the background clip region so 10 Hz clip updates
/// do not rebuild cursor/target views, and cursor moves do not recompute `VisibleRegionShape.localRects`.
private struct OverlayClippedContent: View {
    let model: OverlayModel
    let screen: CGRect
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let target = model.target {
                TargetOutline(
                    rect: ScreenGeometry.local(target.rect, inScreen: screen),
                    shown: target.shown,
                    confirmed: target.confirmed,
                    reduceMotionOverride: reduceMotionOverride,
                    increasedContrastOverride: increasedContrastOverride
                )
                .id(target.id)
            }
            if let cursor = model.agentCursor {
                AgentCursorView(
                    point: ScreenGeometry.local(cursor.point, inScreen: screen),
                    gesture: cursor.gesture,
                    actionID: cursor.id,
                    shown: cursor.shown,
                    reduceMotionOverride: reduceMotionOverride,
                    increasedContrastOverride: increasedContrastOverride
                )
                .transition(.opacity)
            }
        }
    }
}

private struct OverlayForegroundTarget: View {
    let model: OverlayModel
    let screen: CGRect
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        if let target = model.target {
            TargetOutline(
                rect: ScreenGeometry.local(target.rect, inScreen: screen),
                shown: target.shown,
                confirmed: target.confirmed,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
            .id(target.id)
        }
    }
}

/// Observes only `model.annotation`, subscribing to `model.textStyle` only when an annotation is active on this display.
private struct OverlayAnnotationLayer: View {
    let model: OverlayModel
    let screen: CGRect
    let screens: [CGRect]
    let localDisplay: CGRect
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        if let annotation = model.annotation,
           OverlayScreenRouting.holds(annotation.rect, screen: screen, screens: screens) {
            OverlayAnnotationContent(
                model: model,
                annotation: annotation,
                screen: screen,
                localDisplay: localDisplay,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
            .id(annotation.id)
        }
    }
}

private struct OverlayAnnotationContent: View {
    let model: OverlayModel
    let annotation: OverlayModel.Annotation
    let screen: CGRect
    let localDisplay: CGRect
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        PointAnnotation(
            target: ScreenGeometry.local(annotation.rect, inScreen: screen),
            label: annotation.label,
            display: localDisplay,
            shown: annotation.shown,
            textStyle: model.textStyle,
            reduceMotionOverride: reduceMotionOverride,
            increasedContrastOverride: increasedContrastOverride
        )
    }
}

/// Routes subtitle observation strictly to the active display so inactive displays skip all live-STT subtitle redraws.
private struct OverlaySubtitleLayer: View {
    let model: OverlayModel
    let screen: CGRect
    let screens: [CGRect]
    let localDisplay: CGRect
    let reduceMotion: Bool
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        if SubtitleLayout.showsSubtitle(on: screen, screens: screens, anchor: model.subtitleScreenAnchor) {
            OverlaySubtitleContentLayer(
                model: model,
                localDisplay: localDisplay,
                reduceMotion: reduceMotion,
                reduceMotionOverride: reduceMotionOverride,
                increasedContrastOverride: increasedContrastOverride
            )
        }
    }
}

private struct OverlaySubtitleContentLayer: View {
    let model: OverlayModel
    let localDisplay: CGRect
    let reduceMotion: Bool
    let reduceMotionOverride: Bool?
    let increasedContrastOverride: Bool?

    var body: some View {
        let subtitle = model.subtitle
        ZStack(alignment: .topLeading) {
            if let subtitle {
                SubtitleBannerView(
                    subtitle: subtitle,
                    textStyle: model.textStyle,
                    display: localDisplay,
                    reduceMotionOverride: reduceMotionOverride,
                    increasedContrastOverride: increasedContrastOverride
                )
                .id(subtitle.id)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom))
                )
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.24, dampingFraction: 0.86),
            value: subtitle?.id
        )
    }
}

// MARK: - Persistent Overlay Drawings

/// Renders one persistent drawing (`circle`, `box`, `arrow`, `path`, or floating `text` callout)
/// plus its optional numbered teach badge (`1`, `2`, `3`, …). Respects Reduce Motion and Increase Contrast.
struct OverlayDrawingView: View {
    let drawing: OverlayDrawing
    let display: CGRect
    let isHovered: Bool
    var textStyle = OnScreenTextStyle()
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil
    var onTextSize: (CGSize) -> Void = { _ in }
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var labelSize = CGSize(width: 180, height: 32)
    @State private var appeared = false
    @State private var circleHalo = false
    @State private var arrowProgress: CGFloat = 0
    @State private var arrowHeadShown = false

    private static let capsuleShape = Capsule(style: .continuous)
    private static let ellipseShape = Ellipse()
    private static let backingStrong = Color.black.opacity(0.95)
    private static let keylineBox = Color.black.opacity(0.36)
    private static let keylineAmber = Color.black.opacity(0.38)
    private static let headEdgeStyle = StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)

    private var tone: OverlayTheme.Tone {
        (drawing.shape == .box && drawing.stepNumber == nil) ? .sky : .amber
    }

    var body: some View {
        let isStrong = increasedContrastOverride ?? (contrast == .increased)
        let reduce = reduceMotionOverride ?? reduceMotion
        let drawingTone = tone
        let primary = isStrong ? drawingTone.strongColor : drawingTone.core

        ZStack(alignment: .topLeading) {
            switch drawing.geometry {
            case .rect(let rect):
                if drawing.shape == .box {
                    let frame = DrawingLayout.boxFrame(around: rect, display: display)
                    boxView(frame: frame, tone: drawingTone, primaryColor: primary, strong: isStrong, reduce: reduce)
                    stepBadge(forBounds: frame, primaryColor: primary, strong: isStrong)
                } else {
                    let frame = DrawingLayout.circleFrame(around: rect, display: display)
                    circleView(frame: frame, primaryColor: primary, strong: isStrong, reduce: reduce)
                    stepBadge(forBounds: frame, primaryColor: primary, strong: isStrong)
                }
            case .arrow(let from, let to):
                let (start, end) = DrawingLayout.arrowEndpoints(from: from, to: to)
                arrowView(from: from, to: to, start: start, end: end,
                          primaryColor: primary, strong: isStrong, reduce: reduce)
                if let stepNumber = drawing.stepNumber {
                    let bounds = DrawingLayout.arrowVisualBounds(from: from, to: to, start: start, end: end, display: display)
                    stepBadge(number: stepNumber, forBounds: bounds, primaryColor: primary, strong: isStrong)
                }
            case .path(let points):
                let hasLabel = !(drawing.label?.isEmpty ?? true)
                let bounds: CGRect = (drawing.stepNumber != nil || hasLabel)
                    ? DrawingLayout.visualBounds(of: drawing, display: display)
                    : .zero
                pathView(points: points, bounds: bounds, primaryColor: primary, strong: isStrong)
                stepBadge(forBounds: bounds, primaryColor: primary, strong: isStrong)
            case .text(let anchor):
                let cardRect = DrawingLayout.textCalloutRect(anchor: anchor, size: labelSize, display: display)
                textCalloutView(cardRect: cardRect, primaryColor: primary, strong: isStrong)
                stepBadge(forBounds: cardRect, primaryColor: primary, strong: isStrong)
            }
        }
        .frame(width: display.width, height: display.height, alignment: .topLeading)
        .opacity(appeared || reduce ? 1 : 0)
        .animation(reduce ? nil : .easeOut(duration: 0.14), value: isHovered)
        .onAppear {
            if !appeared {
                withAnimation(reduce ? nil : .spring(response: 0.24, dampingFraction: 0.80)) {
                    appeared = true
                }
            }
            if case .arrow = drawing.geometry, arrowProgress < 1 {
                if reduce {
                    arrowProgress = 1
                    arrowHeadShown = true
                } else {
                    withAnimation(.easeOut(duration: 0.24)) { arrowProgress = 1 }
                    withAnimation(.easeOut(duration: 0.14).delay(0.11)) { arrowHeadShown = true }
                }
            }
            startCircleHaloIfNeeded(reduce: reduce)
        }
        .onChange(of: reduce) { _, isReduced in
            if isReduced {
                appeared = true
                arrowProgress = 1
                arrowHeadShown = true
                circleHalo = false
            } else {
                startCircleHaloIfNeeded(reduce: false)
            }
        }
    }

    private func startCircleHaloIfNeeded(reduce: Bool) {
        guard !reduce, drawing.shape == .circle, drawing.stepNumber != nil, !circleHalo else { return }
        withAnimation(.easeOut(duration: 1.7).repeatForever(autoreverses: false)) {
            circleHalo = true
        }
    }

    @ViewBuilder
    private func stepBadge(forBounds bounds: CGRect, primaryColor: Color, strong: Bool) -> some View {
        if let stepNumber = drawing.stepNumber {
            stepBadge(number: stepNumber, forBounds: bounds, primaryColor: primaryColor, strong: strong)
        }
    }

    private func stepBadge(number: Int, forBounds bounds: CGRect, primaryColor: Color, strong: Bool) -> some View {
        let center = DrawingLayout.badgeCenter(forBounds: bounds, display: display)
        return StepNumberBadge(number: number, color: primaryColor, strong: strong)
            .position(x: center.x, y: center.y)
    }

    @ViewBuilder
    private func circleView(frame: CGRect, primaryColor: Color, strong: Bool, reduce: Bool) -> some View {
        let wide = frame.width > frame.height * 2.2
        ZStack(alignment: .topLeading) {
            Group {
                if wide {
                    circleShapeLayers(shape: Self.capsuleShape, frame: frame, strong: strong, reduce: reduce)
                } else {
                    circleShapeLayers(shape: Self.ellipseShape, frame: frame, strong: strong, reduce: reduce)
                }
            }
            .frame(width: frame.width, height: frame.height)
            .scaleEffect(appeared || reduce ? 1 : 0.96, anchor: .center)
            .offset(x: frame.minX, y: frame.minY)

            if let label = drawing.label, !label.isEmpty {
                let labelRect = AnnotationLayout.label(size: labelSize, ring: frame, display: display)
                DrawingLabelPill(text: label, borderColor: primaryColor, strong: strong, textStyle: textStyle)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: {
                        if labelSize != $0 { labelSize = $0 }
                    }
                    .offset(x: labelRect.minX, y: labelRect.minY)
            }
        }
    }

    @ViewBuilder
    private func circleShapeLayers<S: Shape>(shape: S, frame: CGRect, strong: Bool, reduce: Bool) -> some View {
        ZStack {
            if strong {
                shape.stroke(Self.backingStrong, lineWidth: isHovered ? 6.5 : 6.0)
                shape.stroke(OverlayTheme.amberCore, lineWidth: isHovered ? 3.75 : 3.25)
            } else {
                if drawing.stepNumber != nil && !reduce {
                    shape
                        .stroke(OverlayTheme.amberHighlight.opacity(circleHalo ? 0 : 0.45), lineWidth: 2)
                        .scaleEffect(circleHalo ? 1.24 : 1.0, anchor: .center)
                }
                shape.fill(
                    RadialGradient(
                        colors: [
                            OverlayTheme.amberHighlight.opacity(0.11),
                            OverlayTheme.amberCore.opacity(0.04),
                            .clear,
                        ],
                        center: .center,
                        startRadius: 2,
                        endRadius: max(frame.width, frame.height) * 0.55
                    )
                )
                shape.stroke(Self.keylineAmber, lineWidth: isHovered ? 3.5 : 3.0)
                shape
                    .stroke(
                        OverlayTheme.amberRimGradient(brightened: isHovered),
                        lineWidth: isHovered ? 2.75 : 2.25
                    )
                    .shadow(color: OverlayTheme.amberCore.opacity(isHovered ? 0.55 : 0.42), radius: isHovered ? 10 : 8)
                shape
                    .stroke(OverlayTheme.topSpecularGlintGradient(), lineWidth: 0.75)
                    .padding(0.75)
            }
        }
    }

    @ViewBuilder
    private func boxView(frame: CGRect, tone: OverlayTheme.Tone, primaryColor: Color,
                         strong: Bool, reduce: Bool) -> some View {
        let radius = min(12, min(frame.width, frame.height) * 0.3)
        let boxShape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let brackets = CornerBracketsShape(cornerRadius: radius)
        let bracketStyle = StrokeStyle(
            lineWidth: strong ? 2.5 : (isHovered ? 2.4 : 2.0),
            lineCap: .round,
            lineJoin: .round
        )

        ZStack(alignment: .topLeading) {
            ZStack {
                if strong {
                    boxShape.stroke(Self.backingStrong, lineWidth: isHovered ? 6.5 : 6.0)
                    boxShape.stroke(tone.strongColor, lineWidth: isHovered ? 3.5 : 3.0)
                    brackets.stroke(Color.white, style: bracketStyle)
                } else {
                    boxShape.fill(tone.washGradient(brightened: isHovered))
                    boxShape.stroke(Self.keylineBox, lineWidth: isHovered ? 3.25 : 2.75)
                    boxShape
                        .stroke(
                            tone.rimGradient(brightened: isHovered),
                            lineWidth: isHovered ? 2.25 : 1.75
                        )
                        .shadow(color: tone.core.opacity(isHovered ? 0.50 : 0.36), radius: isHovered ? 10 : 8)
                    brackets.stroke(tone.bracketGradient(brightened: isHovered), style: bracketStyle)
                }
            }
            .frame(width: frame.width, height: frame.height)
            .scaleEffect(appeared || reduce ? 1 : 1.04, anchor: .center)
            .offset(x: frame.minX, y: frame.minY)

            if let label = drawing.label, !label.isEmpty {
                let labelRect = AnnotationLayout.label(size: labelSize, ring: frame, display: display)
                DrawingLabelPill(text: label, borderColor: primaryColor, strong: strong, textStyle: textStyle)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: {
                        if labelSize != $0 { labelSize = $0 }
                    }
                    .offset(x: labelRect.minX, y: labelRect.minY)
            }
        }
    }

    @ViewBuilder
    private func arrowView(from: CGRect, to: CGRect, start: CGPoint, end: CGPoint,
                           primaryColor: Color, strong: Bool, reduce: Bool) -> some View {
        let (left, right) = DrawingLayout.arrowHead(from: start, to: end)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        let shaftEnd: CGPoint = length > 16
            ? CGPoint(x: end.x - (dx / length) * 3, y: end.y - (dy / length) * 3)
            : end
        let startUnit: UnitPoint = length > 1
            ? UnitPoint(x: start.x / max(display.width, 1), y: start.y / max(display.height, 1))
            : .topLeading
        let endUnit: UnitPoint = length > 1
            ? UnitPoint(x: end.x / max(display.width, 1), y: end.y / max(display.height, 1))
            : .bottomTrailing

        let shaft = Path { path in
            path.move(to: start)
            path.addLine(to: shaftEnd)
        }
        // Open V-head path (never closed) so backing never creates a muddy crossbar across the shaft.
        let headV = Path { path in
            path.move(to: left)
            path.addLine(to: end)
            path.addLine(to: right)
        }
        let head = Path { path in
            path.move(to: left)
            path.addLine(to: end)
            path.addLine(to: right)
            path.closeSubpath()
        }

        let progress: CGFloat = reduce ? 1 : arrowProgress
        let showHead = reduce || arrowHeadShown
        let backingColor = strong ? Self.backingStrong : Self.keylineAmber
        let shaftBackingStyle = StrokeStyle(
            lineWidth: strong ? 6.5 : (isHovered ? 4.5 : 4.0),
            lineCap: .round,
            lineJoin: .round
        )
        let headBackingStyle = StrokeStyle(
            lineWidth: strong ? 5.5 : 3.5,
            lineCap: .round,
            lineJoin: .round
        )
        let shaftStyle = StrokeStyle(
            lineWidth: strong ? (isHovered ? 4.0 : 3.5) : (isHovered ? 3.0 : 2.5),
            lineCap: .round,
            lineJoin: .round
        )

        ZStack(alignment: .topLeading) {
            if from.width > 2 && from.height > 2 {
                arrowMicroReticle(for: from, isDestination: false, strong: strong)
            }
            if to.width > 2 && to.height > 2 {
                arrowMicroReticle(for: to, isDestination: true, strong: strong)
            }

            // Separate shaft & open V-head dark separation backing
            shaft.trim(from: 0, to: progress)
                .stroke(backingColor, style: shaftBackingStyle)
            headV
                .stroke(backingColor, style: headBackingStyle)
                .opacity(showHead ? 1 : 0)

            // Luminous gradient shaft (0.72 -> 1.0 amber) + filled arrowhead with rounded joins
            if strong {
                shaft.trim(from: 0, to: progress)
                    .stroke(OverlayTheme.amberCore, style: shaftStyle)
                Group {
                    head.fill(OverlayTheme.amberCore)
                    head.stroke(OverlayTheme.amberCore, style: Self.headEdgeStyle)
                }
                .opacity(showHead ? 1 : 0)
            } else {
                shaft.trim(from: 0, to: progress)
                    .stroke(
                        LinearGradient(
                            colors: [
                                OverlayTheme.amberCore.opacity(0.72),
                                OverlayTheme.amberCore,
                                OverlayTheme.amberHighlight,
                            ],
                            startPoint: startUnit,
                            endPoint: endUnit
                        ),
                        style: shaftStyle
                    )
                    .shadow(color: OverlayTheme.amberCore.opacity(isHovered ? 0.55 : 0.42), radius: isHovered ? 9 : 7)

                ZStack(alignment: .topLeading) {
                    head.fill(
                        LinearGradient(
                            colors: [OverlayTheme.amberHighlight, OverlayTheme.amberCore],
                            startPoint: endUnit,
                            endPoint: startUnit
                        )
                    )
                    head.stroke(OverlayTheme.amberHighlight, style: Self.headEdgeStyle)
                }
                .shadow(color: OverlayTheme.amberCore.opacity(isHovered ? 0.55 : 0.42), radius: isHovered ? 9 : 7)
                .opacity(showHead ? 1 : 0)
            }

            if let label = drawing.label, !label.isEmpty {
                let labelRect = DrawingLayout.arrowLabelRect(start: start, end: end, size: labelSize, display: display)
                DrawingLabelPill(text: label, borderColor: primaryColor, strong: strong, textStyle: textStyle)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: {
                        if labelSize != $0 { labelSize = $0 }
                        onTextSize($0)
                    }
                    .offset(x: labelRect.minX, y: labelRect.minY)
            }
        }
    }

    @ViewBuilder
    private func arrowMicroReticle(for rect: CGRect, isDestination: Bool, strong: Bool) -> some View {
        let box = rect.insetBy(dx: -3, dy: -3)
        let radius = min(8, min(box.width, box.height) * 0.3)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if strong {
                shape.stroke(Self.backingStrong, lineWidth: isDestination ? 5.0 : 4.5)
                shape.stroke(OverlayTheme.amberCore, lineWidth: isDestination ? 2.75 : 2.25)
            } else if isDestination {
                shape.fill(
                    LinearGradient(
                        colors: [OverlayTheme.amberHighlight.opacity(0.14), OverlayTheme.amberCore.opacity(0.04), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                shape.stroke(Self.keylineAmber, lineWidth: 3.0)
                shape
                    .stroke(OverlayTheme.amberRimGradient(brightened: true), lineWidth: 2.0)
                    .shadow(color: OverlayTheme.amberCore.opacity(0.42), radius: 7)
            } else {
                shape.fill(OverlayTheme.amberCore.opacity(0.06))
                shape.stroke(Color.black.opacity(0.32), lineWidth: 2.25)
                shape.stroke(
                    LinearGradient(
                        colors: [OverlayTheme.amberHighlight.opacity(0.75), OverlayTheme.amberCore.opacity(0.68)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.4
                )
            }
        }
        .frame(width: box.width, height: box.height)
        .offset(x: box.minX, y: box.minY)
    }

    @ViewBuilder
    private func pathView(points: [CGPoint], bounds: CGRect, primaryColor: Color, strong: Bool) -> some View {
        let smooth = OverlayTheme.smoothPath(through: points)
        let firstPt = points.first ?? .zero
        let lastPt = points.last ?? .zero
        let dist = hypot(lastPt.x - firstPt.x, lastPt.y - firstPt.y)
        let startUnit: UnitPoint = dist > 1
            ? UnitPoint(x: firstPt.x / max(display.width, 1), y: firstPt.y / max(display.height, 1))
            : .topLeading
        let endUnit: UnitPoint = dist > 1
            ? UnitPoint(x: lastPt.x / max(display.width, 1), y: lastPt.y / max(display.height, 1))
            : .bottomTrailing
        let backingStyle = StrokeStyle(
            lineWidth: strong ? 6.5 : (isHovered ? 4.5 : 4.0),
            lineCap: .round,
            lineJoin: .round
        )
        let inkStyle = StrokeStyle(
            lineWidth: strong ? (isHovered ? 4.0 : 3.5) : (isHovered ? 3.0 : 2.5),
            lineCap: .round,
            lineJoin: .round
        )

        ZStack(alignment: .topLeading) {
            smooth.stroke(strong ? Self.backingStrong : Self.keylineAmber, style: backingStyle)
            if strong {
                smooth.stroke(OverlayTheme.amberCore, style: inkStyle)
            } else {
                smooth
                    .stroke(
                        LinearGradient(
                            colors: [
                                OverlayTheme.amberCore.opacity(0.84),
                                OverlayTheme.amberHighlight,
                                OverlayTheme.amberCore,
                            ],
                            startPoint: startUnit,
                            endPoint: endUnit
                        ),
                        style: inkStyle
                    )
                    .shadow(color: OverlayTheme.amberCore.opacity(isHovered ? 0.55 : 0.42), radius: isHovered ? 10 : 8)
            }

            if let label = drawing.label, !label.isEmpty {
                let labelRect = AnnotationLayout.label(size: labelSize, ring: bounds, display: display)
                DrawingLabelPill(text: label, borderColor: primaryColor, strong: strong, textStyle: textStyle)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: {
                        if labelSize != $0 { labelSize = $0 }
                    }
                    .offset(x: labelRect.minX, y: labelRect.minY)
            }
        }
    }

    @ViewBuilder
    private func textCalloutView(cardRect: CGRect, primaryColor: Color, strong: Bool) -> some View {
        let text = drawing.label ?? ""
        DrawingLabelPill(text: text, borderColor: primaryColor, strong: strong, lineLimit: 6, fontSize: 13.5, textStyle: textStyle)
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                if labelSize != $0 { labelSize = $0 }
                onTextSize($0)
            }
            .offset(x: cardRect.minX, y: cardRect.minY)
    }
}

// MARK: - Liquid Glass Label Pill, Step Badge, and Hover Dismiss Button

/// Liquid Glass floating pill/card for overlay captions, annotations, and text callouts.
struct DrawingLabelPill: View {
    let text: String
    let borderColor: Color
    let strong: Bool
    var lineLimit: Int = 3
    var fontSize: CGFloat = 13
    var maxWidthCap: CGFloat? = nil
    var textStyle = OnScreenTextStyle()

    private static let pillShape = RoundedRectangle(cornerRadius: 11, style: .continuous)

    var body: some View {
        let resolved = textStyle.resolved(
            defaultBackground: OnScreenTextStyle.defaultOverlayBackground,
            defaultFontSize: Double(fontSize)
        )
        let resolvedFontSize = CGFloat(resolved.fontSize)
        let baseMaxWidth = max(320, resolvedFontSize * 24)
        let maxWidth = maxWidthCap.map { min(baseMaxWidth, $0) } ?? baseMaxWidth
        let hasCustomBackground = resolved.backgroundColor != nil

        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !hasCustomBackground {
                Circle()
                    .fill(borderColor)
                    .frame(width: 5, height: 5)
                    .shadow(color: strong ? .clear : borderColor.opacity(0.75), radius: strong ? 0 : 3.5)
                    .alignmentGuide(.firstTextBaseline) { d in
                        d[VerticalAlignment.center] + resolvedFontSize * 0.28
                    }
            }
            Text(text)
                .font(.system(size: resolvedFontSize, weight: .medium))
                .foregroundStyle(resolved.textColor.swiftUIColor)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: maxWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
        .background(pillBackground(customBackground: resolved.backgroundColor))
        .overlay(pillRim(customBackground: resolved.backgroundColor, inkColor: resolved.textColor.swiftUIColor))
        .shadow(color: strong ? .clear : OverlayTheme.glassShadowAmbient, radius: strong ? 0 : 14, x: 0, y: strong ? 0 : 6)
        .shadow(color: strong ? .clear : OverlayTheme.glassShadowContact, radius: strong ? 0 : 3, x: 0, y: strong ? 0 : 1)
        .fixedSize()
    }

    @ViewBuilder
    private func pillBackground(customBackground: StyleColor?) -> some View {
        if let customBackground {
            Self.pillShape.fill(customBackground.swiftUIColor)
        } else if strong {
            Self.pillShape.fill(OverlayTheme.glassFillStrong)
        } else {
            ZStack {
                Self.pillShape.fill(OverlayTheme.glassFill)
                OverlayTheme.glassSheenGradient()
                    .clipShape(Self.pillShape)
            }
        }
    }

    @ViewBuilder
    private func pillRim(customBackground: StyleColor?, inkColor: Color) -> some View {
        if strong {
            Self.pillShape.strokeBorder(
                customBackground != nil ? inkColor.opacity(0.75) : borderColor,
                lineWidth: 1.5
            )
        } else if customBackground != nil {
            Self.pillShape.strokeBorder(inkColor.opacity(0.26), lineWidth: 1)
        } else {
            Self.pillShape.strokeBorder(OverlayTheme.glassRimGradient(accent: borderColor), lineWidth: 1)
        }
    }
}

/// Crisp numbered badge (`1`, `2`, `3`, …) shown on multi-step teach lesson drawings.
struct StepNumberBadge: View {
    let number: Int
    let color: Color
    let strong: Bool

    private static let badgeFont = Font.system(size: 12, weight: .bold, design: .rounded).monospacedDigit()
    private static let circleShape = Circle()
    private static let borderStrong = Color.black.opacity(0.95)
    private static let shadowContact = Color.black.opacity(0.30)

    var body: some View {
        Text("\(number)")
            .font(Self.badgeFont)
            .foregroundStyle(OverlayTheme.darkInk)
            .frame(width: DrawingLayout.badgeSize, height: DrawingLayout.badgeSize)
            .background(badgeBackground)
            .overlay(badgeRim)
            .shadow(color: strong ? .clear : color.opacity(0.45), radius: strong ? 0 : 6, x: 0, y: strong ? 0 : 2)
            .shadow(color: strong ? .clear : Self.shadowContact, radius: strong ? 0 : 2, x: 0, y: strong ? 0 : 1)
    }

    @ViewBuilder
    private var badgeBackground: some View {
        if strong {
            Self.circleShape.fill(color)
        } else {
            ZStack {
                Self.circleShape.fill(
                    LinearGradient(
                        colors: [OverlayTheme.amberHighlight, color, OverlayTheme.amberDeep],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                Self.circleShape
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.55), Color.white.opacity(0.08), .clear],
                            startPoint: .top,
                            endPoint: UnitPoint(x: 0.5, y: 0.52)
                        )
                    )
                    .padding(1.5)
            }
        }
    }

    @ViewBuilder
    private var badgeRim: some View {
        if strong {
            Self.circleShape.strokeBorder(Self.borderStrong, lineWidth: 2)
        } else {
            Self.circleShape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.62), Color.black.opacity(0.32)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1.0
            )
        }
    }
}

/// Hover `X` button rendered inside the small hit-testable dismiss panel at a hovered drawing's upper-left corner.
struct DrawingDismissButton: View {
    let onDismiss: () -> Void
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private static let iconFont = Font.system(size: 8.5, weight: .heavy)
    private static let circleShape = Circle()
    private static let visualDiscSize: CGFloat = 18.5
    private static let hoverFillGlass = Color(.sRGB, red: 0.16, green: 0.18, blue: 0.24, opacity: 0.92)
    private static let hoverFillStrong = Color(.sRGB, red: 0.28, green: 0.30, blue: 0.36, opacity: 1.0)
    private static let borderStrong = Color.white.opacity(0.92)

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let reduce = reduceMotionOverride ?? reduceMotion
        Button(action: onDismiss) {
            ZStack {
                if strong {
                    Self.circleShape.fill(hovering ? Self.hoverFillStrong : OverlayTheme.glassFillStrong)
                    Self.circleShape.strokeBorder(Self.borderStrong, lineWidth: 1.25)
                } else {
                    Self.circleShape.fill(hovering ? Self.hoverFillGlass : OverlayTheme.glassFill)
                    OverlayTheme.glassSheenGradient()
                        .clipShape(Self.circleShape)
                    Self.circleShape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(hovering ? 0.44 : 0.30),
                                Color.white.opacity(hovering ? 0.14 : 0.08),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.9
                    )
                }
                Image(systemName: "xmark")
                    .font(Self.iconFont)
                    .foregroundStyle(Color.white.opacity(hovering || strong ? 1.0 : 0.90))
            }
            .frame(width: Self.visualDiscSize, height: Self.visualDiscSize)
            .scaleEffect(hovering && !reduce ? 1.08 : 1.0, anchor: .center)
            .frame(width: DrawingLayout.dismissButtonSize, height: DrawingLayout.dismissButtonSize)
            .contentShape(Self.circleShape)
        }
        .buttonStyle(.plain)
        .onHover { if hovering != $0 { hovering = $0 } }
        .animation(reduce ? nil : .spring(response: 0.20, dampingFraction: 0.72), value: hovering)
        .help("Dismiss drawing")
        .accessibilityLabel("Dismiss drawing")
    }
}

// MARK: - Precision Target Reticle & Teach Annotation

/// U6: precision luminous glass reticle 4 pt outside the target, with spring lock-on and click confirmation ripple.
/// Increase Contrast uses solid `#338CFF` + crisp dark outer border + solid corner brackets with zero blur/shadow.
struct TargetOutline: View {
    let rect: CGRect
    let shown: Bool
    var confirmed: Bool = false
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var rippleExpanded = false

    private static let darkSeparation = Color.black.opacity(0.32)
    private static let outerBorderStrong = Color.black.opacity(0.95)
    private static let bracketStyleRegular = StrokeStyle(lineWidth: 2.25, lineCap: .round, lineJoin: .round)
    private static let bracketStyleStrong = StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let reduce = reduceMotionOverride ?? reduceMotion
        let frame = rect.insetBy(dx: -4, dy: -4)
        let width = max(frame.width, 0)
        let height = max(frame.height, 0)
        let radius = min(10, min(width, height) * 0.28)
        let frameShape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let brackets = CornerBracketsShape(cornerRadius: radius)
        let pulseDiameter = min(22, max(10, min(width, height) * 0.48))

        ZStack {
            // Base 4-layer precision glass reticle (scales cleanly around its own center)
            ZStack {
                if strong {
                    RoundedRectangle(cornerRadius: radius + 2.5, style: .continuous)
                        .stroke(Self.outerBorderStrong, lineWidth: 2.5)
                        .padding(-2.5)
                    frameShape
                        .stroke(OverlayTheme.skyStrong, lineWidth: 2.5)
                    brackets
                        .stroke(Color.white, style: Self.bracketStyleStrong)
                } else {
                    frameShape
                        .fill(OverlayTheme.Tone.sky.washGradient())
                    frameShape
                        .stroke(Self.darkSeparation, lineWidth: 2.0)
                    frameShape
                        .stroke(OverlayTheme.skyRimGradient(), lineWidth: 1.25)
                        .shadow(color: OverlayTheme.skyCore.opacity(0.42), radius: 10)
                    brackets
                        .stroke(OverlayTheme.skyBracketGradient(), style: Self.bracketStyleRegular)
                }
            }
            .scaleEffect(appeared || reduce ? 1.0 : 1.07, anchor: .center)
            .opacity(shown && (appeared || reduce) ? 1 : 0)
            .animation(.easeOut(duration: confirmed ? 0.20 : 0.12), value: shown)

            // Click confirmation ripple when the step finishes on this target
            if confirmed && !reduce {
                ZStack {
                    // Crisp inner flash
                    frameShape
                        .fill(OverlayTheme.skyHighlight.opacity(rippleExpanded ? 0 : 0.34))

                    // Expanding luminous confirmation outline (scale 1.0 -> 1.13, opacity 0.85 -> 0)
                    frameShape
                        .stroke(strong ? OverlayTheme.skyStrong : OverlayTheme.skyHighlight,
                                lineWidth: strong ? 2.5 : 1.75)
                        .shadow(color: strong ? .clear : OverlayTheme.skyCore.opacity(0.65),
                                radius: strong ? 0 : 8)
                        .scaleEffect(rippleExpanded ? 1.13 : 1.0, anchor: .center)
                        .opacity(rippleExpanded ? 0 : 0.85)

                    // Subtle center click pulse
                    Circle()
                        .stroke(OverlayTheme.skyHighlight.opacity(rippleExpanded ? 0 : 0.78), lineWidth: 1.5)
                        .frame(width: pulseDiameter, height: pulseDiameter)
                        .scaleEffect(rippleExpanded ? 1.65 : 0.45, anchor: .center)
                    Circle()
                        .fill(Color.white.opacity(rippleExpanded ? 0 : 0.75))
                        .frame(width: 5, height: 5)
                        .scaleEffect(rippleExpanded ? 1.2 : 0.6, anchor: .center)
                }
            }
        }
        .frame(width: width, height: height)
        .offset(x: frame.minX, y: frame.minY)
        .onAppear {
            if !appeared {
                withAnimation(reduce ? nil : .spring(response: 0.22, dampingFraction: 0.78)) {
                    appeared = true
                }
            }
            if confirmed {
                triggerConfirmationRipple(reduce: reduce)
            }
        }
        .onChange(of: confirmed) { _, isConfirmed in
            if isConfirmed {
                triggerConfirmationRipple(reduce: reduce)
            }
        }
    }

    private func triggerConfirmationRipple(reduce: Bool) {
        guard !reduce else { return }
        rippleExpanded = false
        withAnimation(.easeOut(duration: 0.22)) {
            rippleExpanded = true
        }
    }
}

/// Point and teach mode: a persistent luminous ring with breathing halos and a Liquid Glass callout label kept inside the display.
struct PointAnnotation: View {
    let target: CGRect
    let label: String
    let display: CGRect
    let shown: Bool
    var textStyle = OnScreenTextStyle()
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var labelSize = CGSize(width: 160, height: 28)
    @State private var appeared = false
    @State private var haloPrimary = false
    @State private var haloSecondary = false

    private static let backingStrong = Color.black.opacity(0.95)
    private static let keylineRegular = Color.black.opacity(0.38)

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let reduce = reduceMotionOverride ?? reduceMotion
        let ring = AnnotationLayout.ring(around: target, display: display)
        let labelFrame = AnnotationLayout.label(size: labelSize, ring: ring, display: display)
        let shape = RoundedRectangle(cornerRadius: min(ring.width, ring.height) * 0.5, style: .continuous)
        let anchor = UnitPoint(
            x: ring.midX / max(display.width, 1),
            y: ring.midY / max(display.height, 1)
        )

        ZStack(alignment: .topLeading) {
            ZStack {
                if strong {
                    shape.stroke(Self.backingStrong, lineWidth: 6)
                    shape.stroke(OverlayTheme.amberCore, lineWidth: 3.5)
                } else {
                    if !reduce {
                        // Dual out-of-phase breathing halo waves so the eye immediately finds the teach target.
                        shape
                            .stroke(OverlayTheme.amberHighlight.opacity(haloPrimary ? 0 : 0.48), lineWidth: 1.75)
                            .scaleEffect(haloPrimary ? 1.42 : 1.0, anchor: .center)
                        shape
                            .stroke(OverlayTheme.amberCore.opacity(haloSecondary ? 0 : 0.34), lineWidth: 1.5)
                            .scaleEffect(haloSecondary ? 1.42 : 1.0, anchor: .center)
                    }
                    shape.fill(
                        RadialGradient(
                            colors: [
                                OverlayTheme.amberHighlight.opacity(0.12),
                                OverlayTheme.amberCore.opacity(0.04),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 2,
                            endRadius: max(ring.width, ring.height) * 0.55
                        )
                    )
                    shape.stroke(Self.keylineRegular, lineWidth: 3.25)
                    shape
                        .stroke(OverlayTheme.amberRimGradient(), lineWidth: 2.5)
                        .shadow(color: OverlayTheme.amberCore.opacity(0.45), radius: 9)
                    shape
                        .stroke(OverlayTheme.topSpecularGlintGradient(), lineWidth: 0.75)
                        .padding(0.75)
                }
            }
            .frame(width: ring.width, height: ring.height)
            .offset(x: ring.minX, y: ring.minY)

            DrawingLabelPill(
                text: label,
                borderColor: OverlayTheme.amberCore,
                strong: strong,
                lineLimit: 3,
                fontSize: CGFloat(OnScreenTextStyle.defaultOverlayFontSize),
                maxWidthCap: max(display.width - 32, 320),
                textStyle: textStyle
            )
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                if labelSize != $0 { labelSize = $0 }
            }
            .offset(x: labelFrame.minX, y: labelFrame.minY)
        }
        .frame(width: display.width, height: display.height, alignment: .topLeading)
        .scaleEffect(appeared || reduce ? 1 : 0.92, anchor: anchor)
        .opacity(shown && (appeared || reduce) ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: shown)
        .onAppear {
            if !appeared {
                withAnimation(reduce ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.8)) {
                    appeared = true
                }
            }
        }
        .task(id: reduce) {
            haloPrimary = false
            haloSecondary = false
            guard !reduce else { return }
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                haloPrimary = true
            }
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                haloSecondary = true
            }
        }
    }
}
