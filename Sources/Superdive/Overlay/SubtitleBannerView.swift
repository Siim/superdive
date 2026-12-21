import CoreGraphics
import SuperdiveCore
import SwiftUI

/// Pure bottom-center cinema subtitle geometry inside one display (top-left origin, y down).
enum SubtitleLayout {
    /// Clearance above the bottom edge of the display so the pill sits cleanly above the macOS Dock.
    static let bottomMargin: CGFloat = 76
    /// Minimum horizontal inset from the display's left and right edges on narrow displays.
    static let horizontalMargin: CGFloat = 24
    /// Minimum clearance from the top edge on very short displays.
    static let topMargin: CGFloat = 24
    /// Maximum cinema subtitle pill width in points.
    static let maxWidthCap: CGFloat = 760
    /// Fraction of display width used as the subtitle's maximum width before clamping to `maxWidthCap`.
    static let maxWidthRatio: CGFloat = 0.72

    /// Maximum allowable pill width for `display`: `min(display.width * 0.72, 760)`,
    /// never exceeding `display.width - 2 * horizontalMargin` on narrow displays.
    static func maxWidth(for display: CGRect) -> CGFloat {
        let available = max(0, display.width - horizontalMargin * 2)
        let preferred = min(display.width * maxWidthRatio, maxWidthCap)
        return max(0, min(preferred, available))
    }

    /// Bottom-center frame for a subtitle pill of `textSize` inside `display` (top-left origin, y down).
    /// Horizontally centered, positioned `bottomMargin` above `display.maxY`, and clamped safely inside `display`.
    static func frame(textSize: CGSize, display: CGRect) -> CGRect {
        let width = min(max(textSize.width, 0), maxWidth(for: display))
        let height = min(max(textSize.height, 0), max(0, display.height))
        let x = display.midX - width / 2
        let y = display.maxY - bottomMargin - height
        let candidate = CGRect(x: x, y: y, width: width, height: height)
        let safeTop = min(display.minY + topMargin, display.maxY)
        let safeBottom = max(safeTop, display.maxY - min(bottomMargin, display.height))
        let safeInsetX = min(horizontalMargin, display.width / 2)
        let safeRect = CGRect(
            x: display.minX + safeInsetX,
            y: safeTop,
            width: max(0, display.width - safeInsetX * 2),
            height: max(0, safeBottom - safeTop)
        )
        if width <= safeRect.width, height <= safeRect.height {
            return HUDPlacement.clamp(candidate, into: safeRect)
        }
        return HUDPlacement.clamp(candidate, into: display)
    }

    /// True when `screen` should render the subtitle banner for `anchor` among `screens`.
    /// Uses the display holding `anchor` when provided, otherwise falls back to the primary display (`screens.first`).
    static func showsSubtitle(on screen: CGRect, screens: [CGRect], anchor: CGPoint?) -> Bool {
        if let anchor {
            if let index = screens.firstIndex(where: { $0.contains(anchor) }) {
                return screens[index] == screen
            }
            let probe = CGRect(x: anchor.x - 1, y: anchor.y - 1, width: 2, height: 2)
            if let index = ScreenGeometry.screen(holding: probe, in: screens) {
                return screens[index] == screen
            }
        }
        return screen == screens.first
    }
}

/// Floating Skydive-inspired bottom-center cinema subtitle pill rendered inside the transparent click-through overlay.
/// Respects `OnScreenTextStyle` (with WCAG AA contrast enforcement), Reduce Motion, and Increase Contrast.
struct SubtitleBannerView: View {
    let subtitle: OverlayModel.Subtitle
    var textStyle = OnScreenTextStyle()
    let display: CGRect
    /// Optional accessibility overrides for deterministic snapshot tests (nil reads SwiftUI's environment).
    var reduceMotionOverride: Bool? = nil
    var increasedContrastOverride: Bool? = nil

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let strong = increasedContrastOverride ?? (contrast == .increased)
        let reduce = reduceMotionOverride ?? reduceMotion
        let resolved = textStyle.resolved(
            defaultBackground: OnScreenTextStyle.defaultOverlayBackground,
            defaultFontSize: OnScreenTextStyle.defaultSubtitleFontSize
        )
        let fontSize = CGFloat(textStyle.subtitleFontSize)
        let inkColor = resolved.textColor.swiftUIColor
        let maxPillWidth = SubtitleLayout.maxWidth(for: display)
        let bottomPadding = min(SubtitleLayout.bottomMargin, max(0, display.height - SubtitleLayout.topMargin - 44))
        let horizontalPadding: CGFloat = fontSize >= 28 ? 22 : 18
        let verticalPadding: CGFloat = fontSize >= 28 ? 14 : 11
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

        HStack(alignment: .center, spacing: 11) {
            SubtitleAccentIndicator(
                kind: subtitle.kind,
                speaking: subtitle.speaking,
                tint: inkColor,
                strong: strong,
                reduceMotion: reduce
            )
            Text(subtitle.text)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(inkColor)
                .lineSpacing(max(3, fontSize * 0.16))
                .lineLimit(3)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(pillBackground(shape: shape, customBackground: resolved.backgroundColor, strong: strong))
        .overlay(pillBorder(shape: shape, customBackground: resolved.backgroundColor, inkColor: inkColor, strong: strong))
        .shadow(color: Color.black.opacity(strong ? 0 : 0.42), radius: strong ? 0 : 18, x: 0, y: strong ? 0 : 8)
        .shadow(color: Color.black.opacity(strong ? 0 : 0.28), radius: strong ? 0 : 4, x: 0, y: strong ? 0 : 1)
        .frame(maxWidth: maxPillWidth)
        .scaleEffect(reduce ? 1 : (subtitle.shown ? 1 : 0.96), anchor: .bottom)
        .opacity(subtitle.shown ? 1 : 0)
        .animation(
            reduce ? .easeOut(duration: 0.12) : .spring(response: 0.24, dampingFraction: 0.86),
            value: subtitle.shown
        )
        .padding(.horizontal, SubtitleLayout.horizontalMargin)
        .padding(.bottom, bottomPadding)
        .frame(width: display.width, height: display.height, alignment: .bottom)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func pillBackground(shape: RoundedRectangle, customBackground: StyleColor?, strong: Bool) -> some View {
        if let customBackground {
            shape.fill(customBackground.swiftUIColor)
        } else {
            ZStack {
                shape.fill(Color(.sRGB, red: 0.06, green: 0.07, blue: 0.095, opacity: strong ? 1.0 : 0.80))
                if !strong {
                    LinearGradient(
                        colors: [Color.white.opacity(0.11), Color.white.opacity(0.025), .clear],
                        startPoint: .top,
                        endPoint: UnitPoint(x: 0.5, y: 0.58)
                    )
                    .clipShape(shape)
                    LinearGradient(
                        colors: [Color(.sRGB, red: 0.86, green: 0.95, blue: 1.0, opacity: 0.06), .clear],
                        startPoint: .topLeading,
                        endPoint: UnitPoint(x: 0.65, y: 0.85)
                    )
                    .clipShape(shape)
                }
            }
        }
    }

    @ViewBuilder
    private func pillBorder(shape: RoundedRectangle, customBackground: StyleColor?, inkColor: Color, strong: Bool) -> some View {
        if strong {
            shape.strokeBorder(inkColor.opacity(0.75), lineWidth: 1.5)
        } else if customBackground != nil {
            shape.strokeBorder(inkColor.opacity(0.22), lineWidth: 1)
        } else {
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.28),
                        Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.13),
                        Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.06),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
        }
    }
}

/// Minimal left-side cue for the floating subtitle pill: pulsing listening dot, Superdive facet mark / speaking wave, or status badge.
private struct SubtitleAccentIndicator: View {
    let kind: OverlayModel.Subtitle.Kind
    let speaking: Bool
    let tint: Color
    let strong: Bool
    let reduceMotion: Bool

    @State private var pulsing = false
    @State private var wavePhase = false

    var body: some View {
        Group {
            switch kind {
            case .listening:
                listeningIndicator
            case .reply:
                if speaking {
                    speakingWaveIndicator
                } else {
                    SubtitleFacetShape()
                        .fill(tint.opacity(strong ? 0.95 : 0.85))
                        .frame(width: 12, height: 13)
                }
            case .status:
                statusBadgeIndicator
            }
        }
        .frame(width: 16, height: 16)
        .onAppear { syncAnimations() }
        .onChange(of: kind) { syncAnimations() }
        .onChange(of: speaking) { syncAnimations() }
        .onChange(of: reduceMotion) { syncAnimations() }
        .accessibilityHidden(true)
    }

    private var listeningIndicator: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(reduceMotion ? 0.24 : (pulsing ? 0.12 : 0.34)))
                .frame(width: 14, height: 14)
                .scaleEffect(reduceMotion ? 1 : (pulsing ? 1.28 : 0.85))
            Circle()
                .fill(tint)
                .frame(width: 6.5, height: 6.5)
        }
    }

    private var speakingWaveIndicator: some View {
        HStack(spacing: 2) {
            Capsule(style: .continuous)
                .fill(tint.opacity(0.92))
                .frame(width: 2.2, height: reduceMotion ? 6 : (wavePhase ? 12 : 5))
            Capsule(style: .continuous)
                .fill(tint)
                .frame(width: 2.2, height: reduceMotion ? 12 : (wavePhase ? 6 : 13))
            Capsule(style: .continuous)
                .fill(tint.opacity(0.92))
                .frame(width: 2.2, height: reduceMotion ? 8 : (wavePhase ? 11 : 6))
        }
        .frame(height: 14)
    }

    private var statusBadgeIndicator: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(strong ? 0.24 : 0.14))
            Circle()
                .strokeBorder(tint.opacity(strong ? 0.72 : 0.30), lineWidth: 1)
            Circle()
                .fill(tint.opacity(strong ? 1.0 : 0.90))
                .frame(width: 5, height: 5)
        }
        .frame(width: 14, height: 14)
    }

    private func syncAnimations() {
        pulsing = false
        wavePhase = false
        guard !reduceMotion else { return }
        switch kind {
        case .listening:
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        case .reply where speaking:
            withAnimation(.easeInOut(duration: 0.42).repeatForever(autoreverses: true)) {
                wavePhase = true
            }
        case .reply, .status:
            break
        }
    }
}

/// Superdive's Facet pointer mark rendered compactly inside `.reply` subtitles.
private struct SubtitleFacetShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        Path(BrandMark.glyph(fitting: rect, seam: 0.7).cgPath)
    }
}
