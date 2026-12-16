import SuperdiveCore
import SwiftUI

/// Everything the overlay draws on one display. `screen` is the display's frame in global CG points;
/// the view's own coordinates start at its top-left, y down, so a global rect only needs an offset.
struct OverlayView: View {
    let model: OverlayModel
    let screen: CGRect
    /// All displays, so an annotation is drawn only on the one that holds it (its ring is clamped into that display).
    let screens: [CGRect]

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let target = model.target {
                TargetOutline(rect: ScreenGeometry.local(target.rect, inScreen: screen), shown: target.shown)
                    .id(target.id)
            }
            if let annotation = model.annotation, holds(annotation.rect) {
                PointAnnotation(
                    target: ScreenGeometry.local(annotation.rect, inScreen: screen),
                    label: annotation.label,
                    display: CGRect(origin: .zero, size: screen.size),
                    shown: annotation.shown,
                    textStyle: model.textStyle
                )
                .id(annotation.id)
            }
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func holds(_ rect: CGRect) -> Bool {
        guard let index = ScreenGeometry.screen(holding: rect, in: screens) else { return screen == screens.first }
        return screens[index] == screen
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

    var body: some View {
        let strong = contrast == .increased
        let accentWidth: CGFloat = strong ? 3 : 2
        let outerWidth: CGFloat = strong ? 3 : 2
        let accentRect = rect.insetBy(dx: -4, dy: -4)
        let outerRect = accentRect.insetBy(dx: -(accentWidth + outerWidth) / 2, dy: -(accentWidth + outerWidth) / 2)
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8 + outerWidth, style: .continuous)
                .stroke(Color.black.opacity(strong ? 0.95 : 0.6), lineWidth: outerWidth)
                .frame(width: outerRect.width, height: outerRect.height)
                .offset(x: outerRect.minX, y: outerRect.minY)
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(strong ? Color(.sRGB, red: 0.2, green: 0.55, blue: 1, opacity: 1) : HUDColor.accent,
                        lineWidth: accentWidth)
                .frame(width: accentRect.width, height: accentRect.height)
                .offset(x: accentRect.minX, y: accentRect.minY)
                .shadow(color: HUDColor.accent.opacity(strong ? 0 : 0.55), radius: 8)
        }
        .scaleEffect(appeared || reduceMotion ? 1 : 1.04, anchor: UnitPoint(x: rect.midX / max(rect.maxX, 1), y: 0.5))
        .opacity(shown && (appeared || reduceMotion) ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: shown)
        .onAppear {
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
            Color(.sRGB, red: 0.08, green: 0.09, blue: 0.12, opacity: strong ? 1 : 0.96)
        }
        let ring = AnnotationLayout.ring(around: target, display: display)
        let labelFrame = AnnotationLayout.label(size: labelSize, ring: ring, display: display)
        let shape = RoundedRectangle(cornerRadius: min(ring.width, ring.height) / 2, style: .continuous)
        ZStack(alignment: .topLeading) {
            if !reduceMotion {
                // A soft halo that breathes out of the ring, so the eye finds it. Off with Reduce Motion.
                shape
                    .stroke(HUDColor.warn.opacity(halo ? 0 : 0.5), lineWidth: 2)
                    .frame(width: ring.width, height: ring.height)
                    .scaleEffect(halo ? 1.35 : 1)
                    .offset(x: ring.minX, y: ring.minY)
            }
            shape
                .stroke(Color.black.opacity(strong ? 0.95 : 0.5), lineWidth: strong ? 6 : 5)
                .frame(width: ring.width, height: ring.height)
                .offset(x: ring.minX, y: ring.minY)
            shape
                .stroke(HUDColor.warn, lineWidth: strong ? 3.5 : 2.5)
                .frame(width: ring.width, height: ring.height)
                .offset(x: ring.minX, y: ring.minY)
            Group {
                Text(label)
                    .font(.system(size: CGFloat(resolved.fontSize), weight: .medium))
                    .foregroundStyle(resolved.textColor.swiftUIColor)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: labelMaxWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(labelFill))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(HUDColor.warn.opacity(strong ? 1 : 0.6), lineWidth: 1))
                    .fixedSize()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { labelSize = $0 }
                    .offset(x: labelFrame.minX, y: labelFrame.minY)
            }
        }
        .scaleEffect(appeared || reduceMotion ? 1 : 0.92, anchor: UnitPoint(x: ring.midX / max(display.width, 1),
                                                                            y: ring.midY / max(display.height, 1)))
        .opacity(shown && appeared ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: shown)
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.8)) {
                appeared = true
            }
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { halo = true }
        }
    }
}
