import AppKit
import SuperdiveCore
import SwiftUI

/// HUD sizes. The strip is the Superscribe floater's: 340 × 44, fully rounded. Cards open to 16 pt corners.
enum HUDMetrics {
    static let stripWidth: CGFloat = 340
    static let stripHeight: CGFloat = 44
    static let stripRadius: CGFloat = 22
    /// A task's HUD (strip and card) carries the step line and two or three buttons, so it runs wider than
    /// the 340 pt pill used to talk or type.
    static let taskWidth: CGFloat = 400
    static let cardRadius: CGFloat = 16
    /// The minimized session panel: a 44 pt glass circle (the strip's height, so its radius is the strip's).
    static let orbSize: CGFloat = 44
    static let padding: CGFloat = 12
    static let buttonHeight: CGFloat = 28
    static let planRowHeight: CGFloat = 28
    static let planVisibleRows = 5
    /// The debug strip's monospaced text and its side padding. Its rows stay on one line in a task's HUD.
    static let debugFontSize: CGFloat = 10.5
    static let debugPadding: CGFloat = 14
}

/// The HUD is always dark (it sits on the HUD material), so these are the dark values of Superscribe's
/// Theme plus the mock's status colours.
enum HUDColor {
    /// Increase Contrast lifts the dimmer text so it stays legible (U8).
    static var increased: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static let foreground = Color.white
    static var secondary: Color { Color.white.opacity(increased ? 0.95 : 0.85) }
    static var muted: Color { Color.white.opacity(increased ? 0.85 : 0.62) }
    static var faint: Color { Color.white.opacity(increased ? 0.75 : 0.45) }
    static var doneRow: Color { Color.white.opacity(increased ? 0.75 : 0.5) }
    static let surface = Color.white.opacity(0.09)
    static let hover = Color(.sRGB, red: 0.93, green: 0.98, blue: 1.0, opacity: 0.11)
    static let rule = Color(.sRGB, red: 0.89, green: 0.96, blue: 0.98, opacity: 0.13)
    static let sheen = Color.white.opacity(0.07)
    static let tint = Color(.sRGB, red: 30 / 255, green: 32 / 255, blue: 38 / 255)
    static let edgeTop = Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.20)
    static let edgeBottom = Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.04)

    static let accent = Color(.sRGB, red: 0x3D / 255, green: 0x8B / 255, blue: 1.0)
    static let warn = Color(.sRGB, red: 1.0, green: 0xB0 / 255, blue: 0x20 / 255)
    static let ok = Color(.sRGB, red: 0x33 / 255, green: 0xC2 / 255, blue: 0x7F / 255)
    static let bad = Color(.sRGB, red: 1.0, green: 0x5A / 255, blue: 0x5F / 255)
    static let idle = Color(.sRGB, red: 0xA0 / 255, green: 0xA6 / 255, blue: 0xB4 / 255)
    static let stopText = Color(.sRGB, red: 1.0, green: 0xB3 / 255, blue: 0xB5 / 255)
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
                    // The mock's glass is rgba(30,32,38,.78): a dark tint keeps white text readable over bright windows.
                    shape.fill(HUDColor.tint.opacity(contrast == .increased ? 0.85 : 0.5))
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

/// The HUD's pill button. Blue starts something, red ends it, everything else is the surface chip.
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
                if let icon { Image(systemName: icon).font(.system(size: 9.5, weight: .bold)) }
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(textColor)
            .padding(.horizontal, 11)
            .frame(height: HUDMetrics.buttonHeight)
            .background(Capsule(style: .continuous).fill(fill))
            .overlay(Capsule(style: .continuous).strokeBorder(border, lineWidth: 1))
            .overlay(Capsule(style: .continuous).fill(hovering ? HUDColor.hover : .clear))
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help ?? title)
        .accessibilityLabel(title)
    }

    private var fill: Color {
        switch tone {
        case .primary: HUDColor.accent
        case .neutral: HUDColor.surface
        case .stop: HUDColor.bad.opacity(contrast == .increased ? 0.4 : 0.18)
        }
    }

    private var border: Color {
        switch tone {
        case .stop: HUDColor.bad.opacity(contrast == .increased ? 0.9 : 0.35)
        case .neutral where contrast == .increased: Color.white.opacity(0.4)
        default: .clear
        }
    }

    private var textColor: Color {
        switch tone {
        case .primary: .white
        case .neutral: HUDColor.secondary
        case .stop: contrast == .increased ? .white : HUDColor.stopText
        }
    }
}

/// A round 28 pt icon button on the strip.
struct HUDIconButton: View {
    let systemName: String
    let label: String
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? HUDColor.accent : HUDColor.secondary)
                .frame(width: HUDMetrics.buttonHeight, height: HUDMetrics.buttonHeight)
                .background(Circle().fill(hovering ? HUDColor.hover : HUDColor.surface))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The status dot. Planning breathes unless Reduce Motion is on.
struct StatusDot: View {
    let color: Color
    var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(breathing && dim ? 0.35 : 1)
            .onAppear { startBreathing() }
            .onChange(of: breathing) { startBreathing() }
            .accessibilityHidden(true) // The strip line carries the status in words.
    }

    private func startBreathing() {
        dim = false
        guard breathing, !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { dim = true }
    }
}

/// Five bars following the microphone level. Dimmed while the open mic only listens locally (nothing is sent), full
/// while speech streams to ElevenLabs.
struct MicMeter: View {
    let level: Double
    var streaming = true
    @State private var history: [Double] = Array(repeating: 0.1, count: 5)

    var body: some View {
        HStack(spacing: 2) {
            ForEach(history.indices, id: \.self) { index in
                Capsule()
                    .fill(streaming ? HUDColor.ok : HUDColor.muted)
                    .frame(width: 3, height: 4 + 10 * history[index])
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
