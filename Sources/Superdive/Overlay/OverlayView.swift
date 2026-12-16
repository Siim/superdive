import SuperdiveCore
import SwiftUI
import enum SuperdiveCore.DrawingGeometry
import enum SuperdiveCore.DrawingShape
import struct SuperdiveCore.OverlayDrawing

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
                reduceMotion: reduce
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
                localDisplay: localDisplay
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
                            display: localDisplay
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

    var body: some View {
        OverlayDrawingView(
            drawing: localDrawing,
            display: display,
            isHovered: model.hoveredDrawingID == entryID,
            textStyle: model.textStyle,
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
            OverlayForegroundTarget(model: model, screen: screen)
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
                TargetOutline(rect: ScreenGeometry.local(target.rect, inScreen: screen), shown: target.shown)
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

    var body: some View {
        if let target = model.target {
            TargetOutline(rect: ScreenGeometry.local(target.rect, inScreen: screen), shown: target.shown)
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

    var body: some View {
        if let annotation = model.annotation,
           OverlayScreenRouting.holds(annotation.rect, screen: screen, screens: screens) {
            OverlayAnnotationContent(
                model: model,
                annotation: annotation,
                screen: screen,
                localDisplay: localDisplay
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

    var body: some View {
        PointAnnotation(
            target: ScreenGeometry.local(annotation.rect, inScreen: screen),
            label: annotation.label,
            display: localDisplay,
            shown: annotation.shown,
            textStyle: model.textStyle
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

/// Renders one persistent drawing (`circle`, `box`, `arrow`, `path`, or floating `text` callout)
/// plus its optional numbered teach badge (`1`, `2`, `3`, …). Respects Reduce Motion and Increase Contrast.
struct OverlayDrawingView: View {
    let drawing: OverlayDrawing
    let display: CGRect
    let isHovered: Bool
    var textStyle = OnScreenTextStyle()
    var onTextSize: (CGSize) -> Void = { _ in }
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var labelSize = CGSize(width: 180, height: 32)
    @State private var appeared = false

    private static let capsuleShape = Capsule(style: .continuous)
    private static let ellipseShape = Ellipse()
    private static let boxShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    private static let anchorBoxShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
    private static let highContrastBoxColor = Color(.sRGB, red: 0.2, green: 0.55, blue: 1, opacity: 1)
    private static let backingStrong = Color.black.opacity(0.95)
    private static let backingRegular = Color.black.opacity(0.55)
    private static let arrowBackingRegular = Color.black.opacity(0.6)
    private static let anchorBackingStrong = Color.black.opacity(0.9)
    private static let anchorBackingRegular = Color.black.opacity(0.45)
    private static let headEdgeStyle = StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)

    private var strong: Bool { contrast == .increased }
    private var primaryColor: Color {
        if drawing.shape == .box && drawing.stepNumber == nil {
            return strong ? Self.highContrastBoxColor : HUDColor.accent
        }
        return HUDColor.warn
    }

    var body: some View {
        let isStrong = strong
        let strokeWidth: CGFloat = (isStrong ? 3.5 : 2.5) + (isHovered ? 0.5 : 0)
        let backingWidth: CGFloat = isStrong ? 6.5 : 5.5
        let primary = primaryColor
        ZStack(alignment: .topLeading) {
            switch drawing.geometry {
            case .rect(let rect):
                if drawing.shape == .box {
                    let frame = DrawingLayout.boxFrame(around: rect, display: display)
                    boxView(frame: frame, primaryColor: primary, strong: isStrong,
                            strokeWidth: strokeWidth, backingWidth: backingWidth)
                    stepBadge(forBounds: frame, primaryColor: primary, strong: isStrong)
                } else {
                    let frame = DrawingLayout.circleFrame(around: rect, display: display)
                    circleView(frame: frame, primaryColor: primary, strong: isStrong,
                               strokeWidth: strokeWidth, backingWidth: backingWidth)
                    stepBadge(forBounds: frame, primaryColor: primary, strong: isStrong)
                }
            case .arrow(let from, let to):
                let (start, end) = DrawingLayout.arrowEndpoints(from: from, to: to)
                arrowView(from: from, to: to, start: start, end: end, primaryColor: primary,
                          strong: isStrong, strokeWidth: strokeWidth, backingWidth: backingWidth)
                if let stepNumber = drawing.stepNumber {
                    let bounds = DrawingLayout.arrowVisualBounds(from: from, to: to, start: start, end: end, display: display)
                    stepBadge(number: stepNumber, forBounds: bounds, primaryColor: primary, strong: isStrong)
                }
            case .path(let points):
                let hasLabel = !(drawing.label?.isEmpty ?? true)
                let bounds: CGRect = (drawing.stepNumber != nil || hasLabel)
                    ? DrawingLayout.visualBounds(of: drawing, display: display)
                    : .zero
                pathView(points: points, bounds: bounds, primaryColor: primary,
                         strong: isStrong, strokeWidth: strokeWidth, backingWidth: backingWidth)
                stepBadge(forBounds: bounds, primaryColor: primary, strong: isStrong)
            case .text(let anchor):
                let cardRect = DrawingLayout.textCalloutRect(anchor: anchor, size: labelSize, display: display)
                textCalloutView(cardRect: cardRect, primaryColor: primary, strong: isStrong)
                stepBadge(forBounds: cardRect, primaryColor: primary, strong: isStrong)
            }
        }
        .opacity(appeared || reduceMotion ? 1 : 0)
        .onAppear {
            guard !appeared else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { appeared = true }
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
    private func circleView(frame: CGRect, primaryColor: Color, strong: Bool,
                            strokeWidth: CGFloat, backingWidth: CGFloat) -> some View {
        let wide = frame.width > frame.height * 2.2
        let backingColor = strong ? Self.backingStrong : Self.backingRegular
        ZStack(alignment: .topLeading) {
            Group {
                if wide {
                    Self.capsuleShape
                        .stroke(backingColor, lineWidth: backingWidth)
                        .overlay(Self.capsuleShape.stroke(primaryColor, lineWidth: strokeWidth))
                } else {
                    Self.ellipseShape
                        .stroke(backingColor, lineWidth: backingWidth)
                        .overlay(Self.ellipseShape.stroke(primaryColor, lineWidth: strokeWidth))
                }
            }
            .frame(width: frame.width, height: frame.height)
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
    private func boxView(frame: CGRect, primaryColor: Color, strong: Bool,
                         strokeWidth: CGFloat, backingWidth: CGFloat) -> some View {
        let backingColor = strong ? Self.backingStrong : Self.backingRegular
        ZStack(alignment: .topLeading) {
            ZStack {
                if !strong {
                    Self.boxShape.fill(primaryColor.opacity(0.06))
                }
                Self.boxShape.stroke(backingColor, lineWidth: backingWidth)
                Self.boxShape.stroke(primaryColor, lineWidth: strokeWidth)
            }
            .frame(width: frame.width, height: frame.height)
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
                           primaryColor: Color, strong: Bool,
                           strokeWidth: CGFloat, backingWidth: CGFloat) -> some View {
        let (left, right) = DrawingLayout.arrowHead(from: start, to: end)
        let style = StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
        let backingStyle = StrokeStyle(lineWidth: backingWidth, lineCap: .round, lineJoin: .round)
        let backingPath = Path { path in
            path.move(to: start)
            path.addLine(to: end)
            path.move(to: left)
            path.addLine(to: end)
            path.addLine(to: right)
            path.closeSubpath()
        }
        let shaft = Path { path in
            path.move(to: start)
            path.addLine(to: end)
        }
        let head = Path { path in
            path.move(to: left)
            path.addLine(to: end)
            path.addLine(to: right)
            path.closeSubpath()
        }
        let anchorBacking = strong ? Self.anchorBackingStrong : Self.anchorBackingRegular
        let anchorBackingWidth: CGFloat = strong ? 4 : 3
        ZStack(alignment: .topLeading) {
            // Subtle anchor ring at source control if anchored to a real rect.
            if from.width > 2 && from.height > 2 {
                let fromBox = from.insetBy(dx: -3, dy: -3)
                Self.anchorBoxShape
                    .stroke(anchorBacking, lineWidth: anchorBackingWidth)
                    .overlay(
                        Self.anchorBoxShape
                            .stroke(primaryColor.opacity(strong ? 1 : 0.85), lineWidth: strong ? 2 : 1.5)
                    )
                    .frame(width: fromBox.width, height: fromBox.height)
                    .offset(x: fromBox.minX, y: fromBox.minY)
            }
            if to.width > 2 && to.height > 2 {
                let toBox = to.insetBy(dx: -3, dy: -3)
                Self.anchorBoxShape
                    .stroke(anchorBacking, lineWidth: anchorBackingWidth)
                    .overlay(
                        Self.anchorBoxShape
                            .stroke(primaryColor, lineWidth: strong ? 2.5 : 2)
                    )
                    .frame(width: toBox.width, height: toBox.height)
                    .offset(x: toBox.minX, y: toBox.minY)
            }
            backingPath.stroke(strong ? Self.backingStrong : Self.arrowBackingRegular, style: backingStyle)
            shaft.stroke(primaryColor, style: style)
            head.fill(primaryColor)
            head.stroke(primaryColor, style: Self.headEdgeStyle)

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
    private func pathView(points: [CGPoint], bounds: CGRect, primaryColor: Color, strong: Bool,
                          strokeWidth: CGFloat, backingWidth: CGFloat) -> some View {
        let polyline = Path { path in
            guard points.count >= 2 else { return }
            path.addLines(points)
        }
        let style = StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
        let backingStyle = StrokeStyle(lineWidth: backingWidth, lineCap: .round, lineJoin: .round)
        ZStack(alignment: .topLeading) {
            polyline.stroke(strong ? Self.backingStrong : Self.backingRegular, style: backingStyle)
            polyline.stroke(primaryColor, style: style)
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

/// High-contrast floating pill/card for overlay captions and text callouts.
struct DrawingLabelPill: View {
    let text: String
    let borderColor: Color
    let strong: Bool
    var lineLimit: Int = 3
    var fontSize: CGFloat = 13
    var textStyle = OnScreenTextStyle()

    private static let pillShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
    private static let defaultFillStrong = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 1)
    private static let defaultFillRegular = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.96)
    private static let shadowColor = Color.black.opacity(0.35)

    var body: some View {
        let resolved = textStyle.resolved(
            defaultBackground: OnScreenTextStyle.defaultOverlayBackground,
            defaultFontSize: Double(fontSize)
        )
        let resolvedFontSize = CGFloat(resolved.fontSize)
        let maxWidth = max(320, resolvedFontSize * 24)
        let fill: Color = if let background = resolved.backgroundColor {
            background.swiftUIColor
        } else {
            strong ? Self.defaultFillStrong : Self.defaultFillRegular
        }
        Text(text)
            .font(.system(size: resolvedFontSize, weight: .medium))
            .foregroundStyle(resolved.textColor.swiftUIColor)
            .lineLimit(lineLimit)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: maxWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(Self.pillShape.fill(fill))
            .overlay(
                Self.pillShape
                    .strokeBorder(borderColor.opacity(strong ? 1 : 0.72), lineWidth: strong ? 1.5 : 1)
            )
            .shadow(color: strong ? .clear : Self.shadowColor, radius: strong ? 0 : 6, y: strong ? 0 : 2)
            .fixedSize()
    }
}

/// Crisp numbered badge (`1`, `2`, `3`, …) shown on multi-step teach lesson drawings.
struct StepNumberBadge: View {
    let number: Int
    let color: Color
    let strong: Bool

    private static let badgeFont = Font.system(size: 12, weight: .bold, design: .rounded)
    private static let textColor = Color(.sRGB, red: 0.06, green: 0.07, blue: 0.09, opacity: 1)
    private static let circleShape = Circle()
    private static let borderStrong = Color.black.opacity(0.95)
    private static let borderRegular = Color.black.opacity(0.7)
    private static let shadowColor = Color.black.opacity(0.35)

    var body: some View {
        Text("\(number)")
            .font(Self.badgeFont)
            .foregroundStyle(Self.textColor)
            .frame(width: DrawingLayout.badgeSize, height: DrawingLayout.badgeSize)
            .background(Self.circleShape.fill(color))
            .overlay(Self.circleShape.strokeBorder(strong ? Self.borderStrong : Self.borderRegular,
                                                   lineWidth: strong ? 2 : 1.5))
            .shadow(color: strong ? .clear : Self.shadowColor, radius: strong ? 0 : 4, y: strong ? 0 : 1)
    }
}

/// Hover `X` button rendered inside the small hit-testable dismiss panel at a hovered drawing's upper-left corner.
struct DrawingDismissButton: View {
    let onDismiss: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    private static let iconFont = Font.system(size: 8.5, weight: .heavy)
    private static let circleShape = Circle()
    private static let hoverFill = Color(.sRGB, red: 0.28, green: 0.3, blue: 0.36, opacity: 1)
    private static let restFillStrong = Color(.sRGB, red: 0.12, green: 0.13, blue: 0.17, opacity: 1)
    private static let restFillRegular = Color(.sRGB, red: 0.12, green: 0.13, blue: 0.17, opacity: 0.94)
    private static let borderStrong = Color.white.opacity(0.9)
    private static let borderRegular = Color.white.opacity(0.38)

    var body: some View {
        let strong = contrast == .increased
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(Self.iconFont)
                .foregroundStyle(Color.white)
                .frame(width: DrawingLayout.dismissButtonSize, height: DrawingLayout.dismissButtonSize)
                .background(
                    Self.circleShape.fill(hovering
                                          ? Self.hoverFill
                                          : (strong ? Self.restFillStrong : Self.restFillRegular))
                )
                .overlay(
                    Self.circleShape.strokeBorder(strong ? Self.borderStrong : Self.borderRegular,
                                                  lineWidth: strong ? 1.25 : 0.75)
                )
                .contentShape(Self.circleShape)
        }
        .buttonStyle(.plain)
        .onHover { if hovering != $0 { hovering = $0 } }
        .help("Dismiss drawing")
        .accessibilityLabel("Dismiss drawing")
    }
}

/// U6: a 2 pt accent outline with a contrasting outer stroke, 4 pt outside the target, no fill.
/// Shown at once, faded over 120 ms. Increase Contrast thickens both strokes.
struct TargetOutline: View {
    let rect: CGRect
    let shown: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private static let accentShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    private static let outerShapeStrong = RoundedRectangle(cornerRadius: 11, style: .continuous)
    private static let outerShapeRegular = RoundedRectangle(cornerRadius: 10, style: .continuous)
    private static let outerStrokeStrong = Color.black.opacity(0.95)
    private static let outerStrokeRegular = Color.black.opacity(0.6)
    private static let accentStrong = Color(.sRGB, red: 0.2, green: 0.55, blue: 1, opacity: 1)
    private static let accentShadow = HUDColor.accent.opacity(0.55)

    var body: some View {
        let strong = contrast == .increased
        let accentWidth: CGFloat = strong ? 3 : 2
        let outerWidth: CGFloat = strong ? 3 : 2
        let accentRect = rect.insetBy(dx: -4, dy: -4)
        let outerInset = -(accentWidth + outerWidth) * 0.5
        let outerRect = accentRect.insetBy(dx: outerInset, dy: outerInset)
        ZStack(alignment: .topLeading) {
            (strong ? Self.outerShapeStrong : Self.outerShapeRegular)
                .stroke(strong ? Self.outerStrokeStrong : Self.outerStrokeRegular, lineWidth: outerWidth)
                .frame(width: outerRect.width, height: outerRect.height)
                .offset(x: outerRect.minX, y: outerRect.minY)
            Self.accentShape
                .stroke(strong ? Self.accentStrong : HUDColor.accent, lineWidth: accentWidth)
                .frame(width: accentRect.width, height: accentRect.height)
                .offset(x: accentRect.minX, y: accentRect.minY)
                .shadow(color: strong ? .clear : Self.accentShadow, radius: strong ? 0 : 8)
        }
        .scaleEffect(appeared || reduceMotion ? 1 : 1.04, anchor: UnitPoint(x: rect.midX / max(rect.maxX, 1), y: 0.5))
        .opacity(shown && (appeared || reduceMotion) ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: shown)
        .onAppear {
            guard !appeared else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.1)) { appeared = true }
        }
    }
}

/// Point and teach mode: a persistent ring and a styled callout label kept inside the display.
struct PointAnnotation: View {
    let target: CGRect
    let label: String
    let display: CGRect
    let shown: Bool
    var textStyle = OnScreenTextStyle()
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var labelSize = CGSize(width: 160, height: 28)
    @State private var appeared = false
    @State private var halo = false

    private static let labelShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    private static let defaultFillStrong = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 1)
    private static let defaultFillRegular = Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: 0.96)
    private static let backingStrong = Color.black.opacity(0.95)
    private static let backingRegular = Color.black.opacity(0.5)

    var body: some View {
        let strong = contrast == .increased
        let resolved = textStyle.resolved(
            defaultBackground: OnScreenTextStyle.defaultOverlayBackground,
            defaultFontSize: OnScreenTextStyle.defaultOverlayFontSize
        )
        let labelMaxWidth = min(max(320, CGFloat(resolved.fontSize) * 24), max(display.width - 32, 320))
        let labelFill: Color = if let background = resolved.backgroundColor {
            background.swiftUIColor
        } else {
            strong ? Self.defaultFillStrong : Self.defaultFillRegular
        }
        let ring = AnnotationLayout.ring(around: target, display: display)
        let labelFrame = AnnotationLayout.label(size: labelSize, ring: ring, display: display)
        let shape = RoundedRectangle(cornerRadius: min(ring.width, ring.height) * 0.5, style: .continuous)
        ZStack(alignment: .topLeading) {
            ZStack {
                if !reduceMotion {
                    // A soft halo that breathes out of the ring, so the eye finds it. Off with Reduce Motion.
                    shape
                        .stroke(HUDColor.warn.opacity(halo ? 0 : 0.5), lineWidth: 2)
                        .scaleEffect(halo ? 1.35 : 1)
                }
                shape.stroke(strong ? Self.backingStrong : Self.backingRegular, lineWidth: strong ? 6 : 5)
                shape.stroke(HUDColor.warn, lineWidth: strong ? 3.5 : 2.5)
            }
            .frame(width: ring.width, height: ring.height)
            .offset(x: ring.minX, y: ring.minY)

            Text(label)
                .font(.system(size: CGFloat(resolved.fontSize), weight: .medium))
                .foregroundStyle(resolved.textColor.swiftUIColor)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: labelMaxWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Self.labelShape.fill(labelFill))
                .overlay(Self.labelShape.strokeBorder(HUDColor.warn.opacity(strong ? 1 : 0.6), lineWidth: 1))
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { $0.size } action: {
                    if labelSize != $0 { labelSize = $0 }
                }
                .offset(x: labelFrame.minX, y: labelFrame.minY)
        }
        .scaleEffect(appeared || reduceMotion ? 1 : 0.92, anchor: UnitPoint(x: ring.midX / max(display.width, 1),
                                                                            y: ring.midY / max(display.height, 1)))
        .opacity(shown && appeared ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: shown)
        .onAppear {
            if !appeared {
                withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.8)) {
                    appeared = true
                }
            }
            guard !reduceMotion, !halo else { return }
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { halo = true }
        }
    }
}
