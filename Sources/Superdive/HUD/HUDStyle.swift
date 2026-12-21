import AppKit
import SuperdiveCore
import SwiftUI

/// HUD sizes. A compact Superscribe-inspired Liquid Glass floating bar: 340 × 40, fully rounded. Cards open to 14 pt corners.
enum HUDMetrics {
    static let stripWidth: CGFloat = 340
    static let stripHeight: CGFloat = 40
    static let stripRadius: CGFloat = 20
    /// A task's HUD (strip and card) carries the step line and controls, so it runs wider than
    /// the 340 pt pill used to talk or type.
    static let taskWidth: CGFloat = 400
    static let cardRadius: CGFloat = 14
    /// Hit frame for the minimized session indicator (the bare Facet cursor arrow and its active glow).
    static let orbSize: CGFloat = 40
    static let padding: CGFloat = 12
    static let buttonHeight: CGFloat = 26
    static let planRowHeight: CGFloat = 26
    static let planVisibleRows = 5
    /// The debug strip's monospaced text and its side padding. Its rows stay on one line in a task's HUD.
    static let debugFontSize: CGFloat = 10.5
    static let debugPadding: CGFloat = 14
}

/// Superscribe-inspired Liquid Glass palette: crisp translucent dark glass with cool cyan-ice specular rims,
/// flat frosted keys, inverted crisp white primary switches, luminous sky active glow, and restrained semantic tones.
enum HUDColor {
    /// Increase Contrast lifts the dimmer text so it stays legible (U8).
    static var increased: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static let foreground = Color.white
    static let primaryInk = Color(.sRGB, red: 0.06, green: 0.07, blue: 0.09)
    static var secondary: Color { Color.white.opacity(increased ? 0.96 : 0.84) }
    static var muted: Color { Color.white.opacity(increased ? 0.86 : 0.60) }
    static var faint: Color { Color.white.opacity(increased ? 0.72 : 0.38) }
    static var doneRow: Color { Color.white.opacity(increased ? 0.74 : 0.46) }
    static let surface = Color.white.opacity(0.08)
    static let hover = Color.white.opacity(0.15)
    static let pressed = Color.white.opacity(0.22)
    static let rule = Color(.sRGB, red: 0.89, green: 0.96, blue: 0.98, opacity: 0.14)
    static let sheen = Color.white.opacity(0.09)
    static let tint = Color(.sRGB, red: 16 / 255, green: 18 / 255, blue: 22 / 255)
    static let traySunk = Color.black.opacity(0.24)
    static let edgeTop = Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.28)
    static let edgeBottom = Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.06)
    static let keyRim = Color(.sRGB, red: 0.92, green: 0.98, blue: 1.0, opacity: 0.18)

    /// Luminous sky-cyan accent for active Liquid Glass glow, listening waveform, and speaking indicator.
    static let luminousSky = Color(.sRGB, red: 0.35, green: 0.71, blue: 1.0)
    // Minimalist monochrome active highlight and restrained semantic cues (kept intact for HUD/overlay compatibility).
    static let accent = Color.white.opacity(0.92)
    static let warn = Color(.sRGB, red: 0.96, green: 0.74, blue: 0.36)
    static let ok = Color.white.opacity(0.88)
    static let bad = Color(.sRGB, red: 0.92, green: 0.48, blue: 0.48)
    static let idle = Color.white.opacity(0.42)
    static let stopText = Color.white.opacity(0.90)
}

/// Liquid Glass surface on top of `NSVisualEffectView(.hudWindow)`: subtle dark glass tint letting desktop refraction
/// shine through, a top-leading diagonal sheen, an inner top specular highlight, and a cool cyan-ice gradient rim.
/// Increase Contrast lifts the tint opacity and uses a crisp solid hairline.
struct HUDSurface: ViewModifier {
    var radius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(
                ZStack {
                    shape.fill(HUDColor.tint.opacity(contrast == .increased ? 0.88 : 0.34))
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
                        ZStack {
                            shape.inset(by: 0.75)
                                .stroke(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.16), .clear, .clear],
                                        startPoint: .top,
                                        endPoint: .center
                                    ),
                                    lineWidth: 0.75
                                )
                            shape.strokeBorder(
                                LinearGradient(colors: [HUDColor.edgeTop, HUDColor.edgeBottom],
                                               startPoint: .top, endPoint: .bottom),
                                lineWidth: 1
                            )
                        }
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

/// Superscribe-inspired frosted glass pill key: crisp inverted white switch for primary actions, flat translucent
/// frosted glass chips with cool specular rims and tactile press feedback for neutral and stop actions.
struct HUDPillButton: View {
    enum Tone { case primary, neutral, stop }

    let title: String
    var icon: String?
    var tone: Tone = .neutral
    var help: String?
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
                Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            }
        }
        .buttonStyle(HUDPillKeyStyle(tone: tone, hovering: hovering, increased: contrast == .increased,
                                     reduceMotion: reduceMotion))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help ?? title)
        .accessibilityLabel(title)
    }
}

private struct HUDPillKeyStyle: ButtonStyle {
    let tone: HUDPillButton.Tone
    let hovering: Bool
    let increased: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .foregroundStyle(textColor(pressed: pressed))
            .padding(.horizontal, 10)
            .frame(height: HUDMetrics.buttonHeight)
            .background(
                ZStack {
                    Capsule(style: .continuous).fill(fill(pressed: pressed))
                    Capsule(style: .continuous).fill(
                        LinearGradient(
                            colors: [Color.white.opacity(tone == .primary ? 0.35 : 0.09), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(border(pressed: pressed), lineWidth: increased ? 1 : 0.75)
            )
            .contentShape(Capsule())
            .fixedSize()
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .animation(.easeOut(duration: 0.08), value: pressed)
    }

    private func fill(pressed: Bool) -> Color {
        switch tone {
        case .primary: Color.white.opacity(pressed ? 0.84 : (hovering ? 1.0 : 0.94))
        case .neutral: pressed ? HUDColor.pressed : (hovering ? HUDColor.hover : HUDColor.surface)
        case .stop: pressed ? HUDColor.pressed : (hovering ? Color.white.opacity(0.17) : Color.white.opacity(0.09))
        }
    }

    private func border(pressed: Bool) -> Color {
        switch tone {
        case .primary: Color.white.opacity(increased ? 0.90 : 0.45)
        case .neutral: Color.white.opacity(increased ? 0.50 : (pressed ? 0.28 : (hovering ? 0.24 : 0.18)))
        case .stop: Color.white.opacity(increased ? 0.55 : (pressed ? 0.32 : (hovering ? 0.28 : 0.18)))
        }
    }

    private func textColor(pressed: Bool) -> Color {
        switch tone {
        case .primary: HUDColor.primaryInk
        case .neutral: (hovering || pressed) ? HUDColor.foreground : HUDColor.secondary
        case .stop: (hovering || pressed) ? HUDColor.foreground : HUDColor.stopText
        }
    }
}

/// A frosted 26 pt circular glass key on the strip: clean glyph at rest, specular-rimmed glass disc on hover/active.
struct HUDIconButton: View {
    let systemName: String
    let label: String
    var active = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
        }
        .buttonStyle(HUDIconKeyStyle(active: active, hovering: hovering, increased: contrast == .increased,
                                     reduceMotion: reduceMotion))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct HUDIconKeyStyle: ButtonStyle {
    let active: Bool
    let hovering: Bool
    let increased: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let showsRim = active || hovering || pressed
        configuration.label
            .foregroundStyle(active || hovering || pressed ? HUDColor.foreground : HUDColor.muted)
            .frame(width: HUDMetrics.buttonHeight, height: HUDMetrics.buttonHeight)
            .background(
                Circle().fill(
                    pressed ? HUDColor.pressed : (hovering ? HUDColor.hover : (active ? HUDColor.surface : Color.clear))
                )
            )
            .overlay(
                Circle().strokeBorder(
                    showsRim ? Color.white.opacity(increased ? 0.50 : (pressed ? 0.28 : (hovering ? 0.22 : 0.18))) : .clear,
                    lineWidth: increased ? 1 : 0.75
                )
            )
            .contentShape(Circle())
            .scaleEffect(pressed && !reduceMotion ? 0.94 : 1)
            .animation(.easeOut(duration: 0.08), value: pressed)
    }
}

/// The status dot with a subtle luminous aura. Pulses gently while planning or waiting unless Reduce Motion is on.
struct StatusDot: View {
    let color: Color
    var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6.5, height: 6.5)
            .shadow(color: color.opacity(breathing && dim ? 0.18 : 0.55), radius: 3.5)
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

/// Five sleek Liquid Glass bars following the microphone level with Superscribe's perceptual `pow(level, 0.4)`
/// scaling and spring retargeting. Dimmed while local-only, luminous white-ice when streaming.
struct MicMeter: View {
    let level: Double
    var streaming = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var history: [Double] = Array(repeating: 0.08, count: 5)

    private static let envelope: [Double] = [0.76, 0.92, 1.0, 0.92, 0.76]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(history.indices, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(barFill)
                    .frame(width: 2.5, height: 3.5 + 10.5 * history[index] * Self.envelope[index])
            }
        }
        .frame(height: 14)
        .shadow(color: streaming ? HUDColor.luminousSky.opacity(0.35) : .clear, radius: 3)
        .animation(reduceMotion ? .none : .spring(response: 0.18, dampingFraction: 0.86), value: history)
        .onChange(of: level) { _, value in
            let perceptual = pow(min(1, max(0, value)), 0.4)
            history = Array(history.dropFirst()) + [max(0.06, perceptual)]
        }
        .accessibilityHidden(true)
    }

    private var barFill: AnyShapeStyle {
        if streaming {
            return AnyShapeStyle(LinearGradient(
                colors: [HUDColor.foreground, HUDColor.luminousSky.opacity(0.80)],
                startPoint: .top,
                endPoint: .bottom
            ))
        }
        return AnyShapeStyle(HUDColor.faint)
    }
}
