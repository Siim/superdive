import AppKit
import SuperdiveCore
import SwiftUI

/// HUD sizes. A compact Superscribe-inspired minimal floating bar: 340 × 40, fully rounded. Cards open to 14 pt corners.
enum HUDMetrics {
    static let stripWidth: CGFloat = 340
    static let stripHeight: CGFloat = 40
    static let stripRadius: CGFloat = 20
    /// A task's HUD (strip and card) carries the step line and controls, so it runs wider than
    /// the 340 pt pill used to talk or type.
    static let taskWidth: CGFloat = 400
    static let cardRadius: CGFloat = 14
    /// The minimized session panel: a 40 pt glass circle (matching the strip's height).
    static let orbSize: CGFloat = 40
    static let padding: CGFloat = 12
    static let buttonHeight: CGFloat = 26
    static let planRowHeight: CGFloat = 26
    static let planVisibleRows = 5
    /// The debug strip's monospaced text and its side padding. Its rows stay on one line in a task's HUD.
    static let debugFontSize: CGFloat = 10.5
    static let debugPadding: CGFloat = 14
}

/// Monochrome Superscribe-inspired dark glass palette: calm obsidian glass, crisp white/silver typography and
/// ghost controls, reserving restrained semantic tones only for warnings and errors.
enum HUDColor {
    /// Increase Contrast lifts the dimmer text so it stays legible (U8).
    static var increased: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static let foreground = Color.white
    static let primaryInk = Color(.sRGB, red: 0.07, green: 0.08, blue: 0.10)
    static var secondary: Color { Color.white.opacity(increased ? 0.95 : 0.82) }
    static var muted: Color { Color.white.opacity(increased ? 0.85 : 0.56) }
    static var faint: Color { Color.white.opacity(increased ? 0.72 : 0.36) }
    static var doneRow: Color { Color.white.opacity(increased ? 0.72 : 0.44) }
    static let surface = Color.white.opacity(0.08)
    static let hover = Color.white.opacity(0.14)
    static let rule = Color.white.opacity(0.10)
    static let sheen = Color.white.opacity(0.04)
    static let tint = Color(.sRGB, red: 18 / 255, green: 19 / 255, blue: 22 / 255)
    static let edgeTop = Color.white.opacity(0.16)
    static let edgeBottom = Color.white.opacity(0.05)

    // Minimalist monochrome active highlight (replaces bright saturated blue) and restrained status cues.
    static let accent = Color.white.opacity(0.92)
    static let warn = Color(.sRGB, red: 0.96, green: 0.74, blue: 0.36)
    static let ok = Color.white.opacity(0.88)
    static let bad = Color(.sRGB, red: 0.92, green: 0.48, blue: 0.48)
    static let idle = Color.white.opacity(0.42)
    static let stopText = Color.white.opacity(0.88)
}

/// The surface on top of the material: a faint diagonal sheen and a 1 pt light along the top edge that
/// fades down the sides, instead of a hard outline. Increase Contrast gets a solid hairline.
struct HUDSurface: ViewModifier {
    var radius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(
                ZStack {
                    // Deep obsidian tint keeps monochrome white text crisp over any window.
                    shape.fill(HUDColor.tint.opacity(contrast == .increased ? 0.88 : 0.66))
                    LinearGradient(colors: [HUDColor.sheen, .clear], startPoint: .topLeading,
                                   endPoint: UnitPoint(x: 0.7, y: 0.9))
                        .clipShape(shape)
                }
                .allowsHitTesting(false)
            )
            .overlay(
                Group {
                    if contrast == .increased {
                        shape.strokeBorder(Color.white.opacity(0.55), lineWidth: 1)
                    } else {
                        shape.strokeBorder(
                            LinearGradient(colors: [HUDColor.edgeTop, HUDColor.edgeBottom], startPoint: .top, endPoint: .bottom),
                            lineWidth: 1)
                    }
                }
                .allowsHitTesting(false)
            )
            .clipShape(shape)
    }
}

extension View {
    func hudSurface(radius: CGFloat) -> some View { modifier(HUDSurface(radius: radius)) }
}

extension StyleColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue)
    }

    init?(swiftUIColor color: Color) {
        guard let nsColor = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        self.init(
            red: Double(nsColor.redComponent),
            green: Double(nsColor.greenComponent),
            blue: Double(nsColor.blueComponent)
        )
    }
}

/// Wraps on-screen reply text in a solid rounded surface when a custom background color is set; keeps the default
/// translucent HUD glass when `background` is `nil`.
struct HUDTextBoxSurface: ViewModifier {
    var background: StyleColor?

    func body(content: Content) -> some View {
        if let background {
            content
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(background.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            WCAGContrast.bestReadableTextColor(on: background).swiftUIColor.opacity(0.2),
                            lineWidth: 1
                        )
                )
        } else {
            content
        }
    }
}

/// Minimalistic monochrome pill button: crisp inverted white for primary actions, quiet translucent ghost chips
/// for secondary and stop controls.
struct HUDPillButton: View {
    enum Tone { case primary, neutral, stop }

    let title: String
    var icon: String?
    var tone: Tone = .neutral
    var help: String?
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
                Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(textColor)
            .padding(.horizontal, 10)
            .frame(height: HUDMetrics.buttonHeight)
            .background(Capsule(style: .continuous).fill(fill))
            .overlay(Capsule(style: .continuous).strokeBorder(border, lineWidth: contrast == .increased ? 1 : 0.75))
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help ?? title)
        .accessibilityLabel(title)
    }

    private var fill: Color {
        switch tone {
        case .primary: Color.white.opacity(hovering ? 1.0 : 0.90)
        case .neutral: hovering ? HUDColor.hover : HUDColor.surface
        case .stop: hovering ? Color.white.opacity(0.16) : Color.white.opacity(0.08)
        }
    }

    private var border: Color {
        switch tone {
        case .primary: .clear
        case .neutral: Color.white.opacity(contrast == .increased ? 0.42 : (hovering ? 0.18 : 0.10))
        case .stop: Color.white.opacity(contrast == .increased ? 0.50 : (hovering ? 0.24 : 0.14))
        }
    }

    private var textColor: Color {
        switch tone {
        case .primary: HUDColor.primaryInk
        case .neutral: hovering ? HUDColor.foreground : HUDColor.secondary
        case .stop: hovering ? HUDColor.foreground : HUDColor.stopText
        }
    }
}

/// A minimal borderless 26 pt icon button on the strip: clean glyph at rest, subtle translucent disc on hover.
struct HUDIconButton: View {
    let systemName: String
    let label: String
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active || hovering ? HUDColor.foreground : HUDColor.muted)
                .frame(width: HUDMetrics.buttonHeight, height: HUDMetrics.buttonHeight)
                .background(
                    Circle().fill(
                        hovering ? HUDColor.hover : (active ? HUDColor.surface : Color.clear)
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The status dot. Minimal monochrome pulse while planning or waiting unless Reduce Motion is on.
struct StatusDot: View {
    let color: Color
    var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6.5, height: 6.5)
            .opacity(breathing && dim ? 0.28 : 1)
            .onAppear { startBreathing() }
            .onChange(of: breathing) { startBreathing() }
            .accessibilityHidden(true) // The strip line carries the status in words.
    }

    private func startBreathing() {
        dim = false
        guard breathing, !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) { dim = true }
    }
}

/// Five sleek monochrome bars following the microphone level. Dimmed while local-only, crisp white when streaming.
struct MicMeter: View {
    let level: Double
    var streaming = true
    @State private var history: [Double] = Array(repeating: 0.1, count: 5)

    var body: some View {
        HStack(spacing: 2) {
            ForEach(history.indices, id: \.self) { index in
                Capsule()
                    .fill(streaming ? HUDColor.foreground : HUDColor.faint)
                    .frame(width: 2.5, height: 3.5 + 10.5 * history[index])
            }
        }
        .frame(height: 14)
        .animation(.linear(duration: 0.08), value: history)
        .onChange(of: level) { _, value in
            history = Array(history.dropFirst()) + [min(1, max(0.05, value))]
        }
        .accessibilityHidden(true)
    }
}
