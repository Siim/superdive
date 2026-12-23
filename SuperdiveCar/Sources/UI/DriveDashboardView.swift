import SuperdiveCore
import SwiftUI
import UIKit

// MARK: - iOS StyleColor SwiftUI Bridge

extension StyleColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue)
    }

    init?(swiftUIColor color: Color) {
        let uiColor = UIColor(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        self.init(red: Double(r), green: Double(g), blue: Double(b))
    }
}

// MARK: - DriveDashboardView

/// High-contrast, thumb-friendly Drive Mode screen for controlling T3 Code and Mac Superdive hands-free.
struct DriveDashboardView: View {
    let controller: CarAppController
    var onOpenThreads: (() -> Void)? = nil
    var onOpenMac: (() -> Void)? = nil

    @State private var typedCommand = ""
    @FocusState private var isCommandFieldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    topStatusBar

                    if let review = controller.macStatus?.pendingReview {
                        pendingReviewBanner(review)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    if controller.settings.subtitlesEnabled {
                        subtitleCard
                    }

                    talkOrbSection

                    typedCommandBar

                    routingSection

                    quickActionChips

                    recentActivitySection
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Image(systemName: "car.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("Superdive")
                            .font(.headline.weight(.bold))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await controller.refreshAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("Refresh connections")
                }
            }
            .animation(
                reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.85),
                value: controller.macStatus?.pendingReview != nil
            )
        }
    }

    // MARK: - Top Status Bar

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            statusPill(
                title: "T3 Code",
                dotColor: connectionDotColor(connected: controller.t3Connected, paired: controller.isT3Paired),
                accessibilityState: controller.t3Connected ? "connected" : (controller.isT3Paired ? "paired" : "not paired")
            ) {
                onOpenThreads?()
            }

            statusPill(
                title: "Mac",
                dotColor: connectionDotColor(connected: controller.macConnected, paired: controller.isMacPaired),
                accessibilityState: controller.macConnected ? "connected" : (controller.isMacPaired ? "paired" : "not paired")
            ) {
                onOpenMac?()
            }

            languagePill

            Spacer(minLength: 4)

            speakerToggleButton
        }
    }

    private func statusPill(
        title: String,
        dotColor: Color,
        accessibilityState: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color(.separator).opacity(contrast == .increased ? 0.8 : 0.35), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title): \(accessibilityState)")
    }

    private var languagePill: some View {
        Text(languageBadgeText)
            .font(.caption.weight(.bold).monospaced())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color(.separator).opacity(contrast == .increased ? 0.8 : 0.35), lineWidth: 1)
            )
            .accessibilityLabel("Active language: \(languageBadgeText)")
    }

    private var languageBadgeText: String {
        let primary = controller.settings.voiceLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let secondary = controller.settings.secondaryVoiceLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard !primary.isEmpty, primary != "AUTO" else { return "AUTO" }
        if !secondary.isEmpty, secondary != "AUTO", secondary != primary {
            return "\(primary)+\(secondary)"
        }
        return primary
    }

    private var speakerToggleButton: some View {
        let enabled = controller.settings.voiceReply.enabled
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            controller.toggleVoiceReplies()
        } label: {
            Image(systemName: enabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .frame(width: 36, height: 32)
                .background(
                    Capsule(style: .continuous)
                        .fill(enabled ? Color.accentColor : Color(.secondarySystemGroupedBackground))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            enabled ? Color.clear : Color(.separator).opacity(contrast == .increased ? 0.8 : 0.35),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(enabled ? "Spoken replies on" : "Spoken replies muted")
        .accessibilityHint("Double tap to toggle spoken replies")
    }

    private func connectionDotColor(connected: Bool, paired: Bool) -> Color {
        if connected { return .green }
        if paired { return .orange }
        return Color(.tertiaryLabel)
    }

    // MARK: - Pending Mac Safety Review Banner

    private func pendingReviewBanner(_ review: RemotePendingReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Mac Safety Review")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)

                    Text(review.summary)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let app = review.app, !app.isEmpty {
                        Text(app)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let warning = review.warning, !warning.isEmpty {
                        Text(warning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }

            HStack(spacing: 12) {
                Button(role: .destructive) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await controller.sendMacControl(.decline, review: review) }
                } label: {
                    Label("Decline", systemImage: "xmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 46)
                }
                .buttonStyle(.bordered)
                .tint(.red)

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await controller.sendMacControl(.approve, review: review) }
                } label: {
                    Label("Approve", systemImage: "checkmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.18 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.65), lineWidth: 1.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pending Mac safety review: \(review.summary)")
    }

    // MARK: - Skydive-Style Floating Subtitle Card

    private var subtitleCard: some View {
        let style = controller.settings.textStyle
        let resolved = style.resolved(
            defaultBackground: OnScreenTextStyle.defaultOverlayBackground,
            defaultFontSize: OnScreenTextStyle.defaultSubtitleFontSize
        )
        let fontSize = CGFloat(style.subtitleFontSize)
        let inkColor = resolved.textColor.swiftUIColor
        let rawText = controller.subtitleText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmpty = rawText.isEmpty
        let displayText = isEmpty ? idleSubtitlePlaceholder : rawText
        let strong = contrast == .increased
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

        return HStack(alignment: .center, spacing: 12) {
            DriveSubtitleIndicator(
                isListening: controller.subtitleKind == .listening || controller.isListening,
                isReply: controller.subtitleKind == .reply && !isEmpty,
                isSpeaking: controller.isSpeaking,
                tint: inkColor,
                strong: strong,
                reduceMotion: reduceMotion
            )

            Text(displayText)
                .font(.system(size: fontSize, weight: isEmpty ? .regular : .medium))
                .foregroundStyle(isEmpty ? inkColor.opacity(0.62) : inkColor)
                .lineSpacing(max(3, fontSize * 0.14))
                .lineLimit(4)
                .minimumScaleFactor(0.75)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            if controller.isSpeaking {
                Button {
                    controller.stopSpeaking()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(inkColor.opacity(0.9))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop speaking")
            }
        }
        .padding(.horizontal, fontSize >= 28 ? 20 : 16)
        .padding(.vertical, fontSize >= 28 ? 16 : 14)
        .frame(maxWidth: .infinity, minHeight: 68)
        .background(subtitleBackground(shape: shape, customBackground: resolved.backgroundColor, strong: strong))
        .overlay(subtitleBorder(shape: shape, customBackground: resolved.backgroundColor, inkColor: inkColor, strong: strong))
        .shadow(
            color: Color.black.opacity(strong ? 0 : (colorScheme == .dark ? 0.35 : 0.14)),
            radius: strong ? 0 : 14,
            x: 0,
            y: strong ? 0 : 6
        )
        .animation(.easeOut(duration: 0.16), value: displayText)
    }

    private var idleSubtitlePlaceholder: String {
        if !controller.hasElevenLabsKey {
            return "Add your ElevenLabs API key in Settings for voice, or type a command below."
        }
        if !controller.isT3Paired && !controller.isMacPaired {
            return "Pair T3 Code or your Mac in Settings, then tap the orb to talk."
        }
        return "Ready — tap the orb to speak in English, Estonian, or any language."
    }

    @ViewBuilder
    private func subtitleBackground(shape: RoundedRectangle, customBackground: StyleColor?, strong: Bool) -> some View {
        if let customBackground {
            shape.fill(customBackground.swiftUIColor)
        } else {
            ZStack {
                shape.fill(Color(.sRGB, red: 0.06, green: 0.07, blue: 0.09, opacity: strong ? 1.0 : 0.92))
                if !strong {
                    LinearGradient(
                        colors: [Color.white.opacity(0.08), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .clipShape(shape)
                }
            }
        }
    }

    @ViewBuilder
    private func subtitleBorder(
        shape: RoundedRectangle,
        customBackground: StyleColor?,
        inkColor: Color,
        strong: Bool
    ) -> some View {
        if strong {
            shape.strokeBorder(inkColor.opacity(0.75), lineWidth: 1.5)
        } else if customBackground != nil {
            shape.strokeBorder(inkColor.opacity(0.24), lineWidth: 1)
        } else {
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.22), Color.white.opacity(0.06)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
        }
    }

    // MARK: - Center Talk Orb

    private var talkOrbSection: some View {
        let clampedLevel = min(max(Double(controller.micLevel), 0), 1)
        let ringScale1 = controller.isListening && !reduceMotion ? (1.06 + clampedLevel * 0.34) : 1.0
        let ringScale2 = controller.isListening && !reduceMotion ? (1.16 + clampedLevel * 0.52) : 1.0

        return VStack(spacing: 14) {
            ZStack {
                if controller.isListening {
                    Circle()
                        .fill(orbTintColor.opacity(0.14))
                        .frame(width: 144, height: 144)
                        .scaleEffect(ringScale2)
                        .animation(.linear(duration: 0.08), value: clampedLevel)

                    Circle()
                        .strokeBorder(orbTintColor.opacity(0.45), lineWidth: 2.5)
                        .frame(width: 136, height: 136)
                        .scaleEffect(ringScale1)
                        .animation(.linear(duration: 0.08), value: clampedLevel)
                } else if controller.isSpeaking {
                    Circle()
                        .strokeBorder(Color.green.opacity(0.42), lineWidth: 3)
                        .frame(width: 138, height: 138)
                }

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    controller.toggleListening()
                } label: {
                    ZStack {
                        Circle()
                            .fill(orbGradient)
                            .frame(width: 124, height: 124)
                            .overlay(
                                Circle()
                                    .strokeBorder(.white.opacity(controller.isListening ? 0.45 : 0.22), lineWidth: 1.5)
                            )
                            .shadow(
                                color: orbTintColor.opacity(controller.isListening ? 0.48 : 0.24),
                                radius: controller.isListening ? 22 : 14,
                                x: 0,
                                y: 8
                            )

                        if controller.isBusy && !controller.isListening {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                                .scaleEffect(1.55)
                        } else {
                            Image(systemName: orbSymbolName)
                                .font(.system(size: 42, weight: .semibold))
                                .foregroundStyle(.white)
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(orbStateLabel)
                .accessibilityHint(controller.isListening ? "Double tap to send your voice command" : "Double tap to start listening")
            }
            .frame(height: 176)

            VStack(spacing: 6) {
                Text(orbStateLabel)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)

                if controller.isListening {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        controller.stopListening(commit: false)
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } else if let thread = controller.activeTargetThread {
                    HStack(spacing: 5) {
                        Image(systemName: "terminal.fill")
                            .font(.caption2)
                        Text("Thread: \(thread.title)")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var orbTintColor: Color {
        if controller.isListening { return .red }
        if controller.isBusy { return .indigo }
        if controller.isSpeaking { return .green }
        return Color.accentColor
    }

    private var orbGradient: LinearGradient {
        if controller.isListening {
            return LinearGradient(
                colors: [Color(red: 0.98, green: 0.28, blue: 0.25), Color(red: 0.80, green: 0.12, blue: 0.18)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        if controller.isBusy {
            return LinearGradient(
                colors: [Color.indigo, Color.blue],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        if controller.isSpeaking {
            return LinearGradient(
                colors: [Color.green, Color.teal],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        return LinearGradient(
            colors: [Color.accentColor, Color.accentColor.opacity(0.78)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var orbSymbolName: String {
        if controller.isListening { return "waveform" }
        if controller.isSpeaking { return "speaker.wave.3.fill" }
        return "mic.fill"
    }

    private var orbStateLabel: String {
        if controller.isListening { return "Listening… Tap to Send" }
        if controller.isBusy { return "Working…" }
        if controller.isSpeaking { return "Speaking… Tap to Talk" }
        return "Tap to Talk"
    }

    // MARK: - Inline Type Command Bar

    private var typedCommandBar: some View {
        HStack(spacing: 10) {
            TextField("Type command…", text: $typedCommand)
                .textFieldStyle(.plain)
                .font(.body)
                .submitLabel(.send)
                .focused($isCommandFieldFocused)
                .onSubmit { sendTypedCommand() }

            Button {
                sendTypedCommand()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(canSendTypedCommand ? Color.accentColor : Color(.tertiaryLabel))
            }
            .buttonStyle(.plain)
            .disabled(!canSendTypedCommand)
            .accessibilityLabel("Send typed command")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(.separator).opacity(contrast == .increased ? 0.8 : 0.35), lineWidth: 1)
        )
    }

    private var canSendTypedCommand: Bool {
        !typedCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !controller.isBusy
    }

    private func sendTypedCommand() {
        let trimmed = typedCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        typedCommand = ""
        isCommandFieldFocused = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            _ = await controller.submitCommand(
                trimmed,
                targetThreadID: nil,
                forceTarget: nil,
                source: "typed"
            )
        }
    }

    // MARK: - Target Routing Segmented Picker

    private var routingSection: some View {
        Picker(
            "Target",
            selection: Binding(
                get: { controller.settings.routingMode },
                set: { controller.settings.routingMode = $0 }
            )
        ) {
            ForEach(CarRoutingMode.allCases, id: \.self) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Command routing target")
    }

    // MARK: - 3 Large Quick-Tap Chips

    private var quickActionChips: some View {
        HStack(spacing: 10) {
            quickChip(
                title: "T3 Threads",
                systemImage: "list.bullet.rectangle.portrait",
                tint: .blue
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task {
                    _ = await controller.submitCommand(
                        "list t3 threads",
                        targetThreadID: nil,
                        forceTarget: .t3Code,
                        source: "quick_chip"
                    )
                }
            }

            quickChip(
                title: "Mac Status",
                systemImage: "desktopcomputer",
                tint: .indigo
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task {
                    await controller.refreshMacStatus()
                }
            }

            quickChip(
                title: "Stop",
                systemImage: "stop.fill",
                tint: .red
            ) {
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                stopEverything()
            }
        }
    }

    private func quickChip(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 68)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(tint.opacity(contrast == .increased ? 0.7 : 0.25), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func stopEverything() {
        controller.stopSpeaking()
        if controller.isListening {
            controller.stopListening(commit: false)
        }
        Task {
            if controller.isMacPaired {
                await controller.sendMacControl(.stop)
            }
            if let activeThread = controller.activeTargetThread {
                await controller.interruptT3Thread(activeThread.id)
            }
        }
    }

    // MARK: - Recent Activity List

    private var recentActivitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recent Activity")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !controller.history.isEmpty {
                    Text("\(controller.history.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if controller.history.isEmpty {
                VStack(spacing: 6) {
                    Text("No commands yet")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("Voice and typed commands to T3 Code or your Mac appear here.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 16)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                )
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(controller.history.prefix(12)) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.targetLabel)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(Color.accentColor.opacity(0.14))
                                    )

                                Spacer()

                                Text(item.timestamp, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            Text(item.prompt)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)

                            if !item.reply.isEmpty {
                                Text(item.reply)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Animated Subtitle Accent Indicator

private struct DriveSubtitleIndicator: View {
    let isListening: Bool
    let isReply: Bool
    let isSpeaking: Bool
    let tint: Color
    let strong: Bool
    let reduceMotion: Bool

    @State private var pulsing = false
    @State private var wavePhase = false

    var body: some View {
        Group {
            if isListening {
                ZStack {
                    Circle()
                        .fill(tint.opacity(reduceMotion ? 0.25 : (pulsing ? 0.14 : 0.38)))
                        .frame(width: 18, height: 18)
                        .scaleEffect(reduceMotion ? 1 : (pulsing ? 1.25 : 0.85))
                    Circle()
                        .fill(tint)
                        .frame(width: 8, height: 8)
                }
            } else if isReply && isSpeaking {
                HStack(spacing: 2.5) {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.92))
                        .frame(width: 2.8, height: reduceMotion ? 7 : (wavePhase ? 15 : 6))
                    Capsule(style: .continuous)
                        .fill(tint)
                        .frame(width: 2.8, height: reduceMotion ? 15 : (wavePhase ? 7 : 16))
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.92))
                        .frame(width: 2.8, height: reduceMotion ? 10 : (wavePhase ? 13 : 7))
                }
                .frame(height: 18)
            } else if isReply {
                Image(systemName: "sparkle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint.opacity(strong ? 1 : 0.88))
            } else {
                ZStack {
                    Circle()
                        .fill(tint.opacity(strong ? 0.26 : 0.16))
                    Circle()
                        .strokeBorder(tint.opacity(strong ? 0.72 : 0.34), lineWidth: 1)
                    Circle()
                        .fill(tint.opacity(strong ? 1 : 0.9))
                        .frame(width: 6, height: 6)
                }
                .frame(width: 16, height: 16)
            }
        }
        .frame(width: 20, height: 20)
        .onAppear { syncAnimations() }
        .onChange(of: isListening) { syncAnimations() }
        .onChange(of: isSpeaking) { syncAnimations() }
        .onChange(of: reduceMotion) { syncAnimations() }
        .accessibilityHidden(true)
    }

    private func syncAnimations() {
        pulsing = false
        wavePhase = false
        guard !reduceMotion else { return }
        if isListening {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        } else if isReply && isSpeaking {
            withAnimation(.easeInOut(duration: 0.42).repeatForever(autoreverses: true)) {
                wavePhase = true
            }
        }
    }
}
