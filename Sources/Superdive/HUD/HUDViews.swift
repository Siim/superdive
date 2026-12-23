import Foundation
import SuperdiveCore
import SwiftUI

/// The HUD: the session panel. A 44 pt strip with the status, the current line and Stop at the top right; a card below
/// it only for the plan list, the review card and answers. With nothing going on it is the idle bar ("Control
/// computer"); minimized, the orb. The controller cross-fades the panel when it swaps between the two.
struct HUDRootView: View {
    let model: HUDModel
    let onSize: (CGSize) -> Void

    var body: some View {
        ZStack {
            if model.showsOrb, let state = model.orbState {
                SessionOrb(model: model, state: state)
            } else {
                SessionPanel(model: model)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            model.contentHeight = size.height
            onSize(size)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Superdive")
        // The hover X needs a pointer: VoiceOver gets the same as an action.
        .accessibilityActions {
            if model.canMinimize { Button("Minimize") { model.minimize() } }
        }
    }
}

/// The panel in full, with an X at its top left while the pointer is over it that minimizes it to the orb.
struct SessionPanel: View {
    let model: HUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let radius = model.isRounded ? HUDMetrics.stripRadius : HUDMetrics.cardRadius
        VStack(spacing: 0) {
            HUDStrip(model: model)
            if let reminder = model.sessionReminder {
                Rectangle().fill(HUDColor.rule).frame(height: 1).padding(.horizontal, HUDMetrics.padding)
                SessionReminderBanner(model: model, reminder: reminder)
                    .transition(.opacity)
            }
            if let rateLimit = model.rateLimitNotice {
                Rectangle().fill(HUDColor.rule).frame(height: 1).padding(.horizontal, HUDMetrics.padding)
                RateLimitBanner(notice: rateLimit) { model.dismissRateLimitNotice() }
                    .transition(.opacity)
            }
            if let reminder = model.runningReminder {
                Rectangle().fill(HUDColor.rule).frame(height: 1).padding(.horizontal, HUDMetrics.padding)
                ReminderBanner(message: reminder) { model.dismissReminder() }
                    .transition(.opacity)
            }
            if let later = model.later, let banner = later.banner {
                Rectangle().fill(HUDColor.rule).frame(height: 1).padding(.horizontal, HUDMetrics.padding)
                LaterBannerView(later: later, banner: banner)
                    .transition(.opacity)
            }
            if let card = model.card {
                Rectangle().fill(HUDColor.rule).frame(height: 1).padding(.horizontal, HUDMetrics.padding)
                HUDCardView(model: model, card: card)
                    .padding(HUDMetrics.padding)
                    .transition(.opacity)
            }
            if model.settings.app.showDebugStrip {
                DebugStrip(model: model)
            }
        }
        .frame(width: model.width)
        .hudSurface(radius: radius)
        .overlay {
            if model.phase == .needsYou {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(HUDColor.warn.opacity(0.65), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            // Offered whenever the orb can stand in for the panel, and on a paused task (reaching for the X pauses one):
            // never over a review, a teach step or the text field, which have their own way out.
            if hovering, model.canMinimize {
                MinimizeButton(help: HUDCopy.minimize) { model.minimize() }
                    .padding(3)
                    .transition(.opacity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.86), value: model.card)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.86), value: model.hasBanner)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.86), value: model.runningReminder)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// The hover X: a frosted glass mini disc at the panel's top-left corner, like a notification's close button.
struct MinimizeButton: View {
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 7, weight: .heavy))
                .foregroundStyle(hovering ? HUDColor.foreground : HUDColor.secondary)
                .frame(width: 16, height: 16)
                .background(
                    Circle().fill(
                        hovering
                            ? Color(.sRGB, red: 0.17, green: 0.19, blue: 0.23, opacity: 0.92)
                            : Color(.sRGB, red: 0.10, green: 0.12, blue: 0.15, opacity: 0.80)
                    )
                )
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(colors: [HUDColor.edgeTop, HUDColor.edgeBottom],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: Color.black.opacity(0.32), radius: 2, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.10), value: hovering)
        .help(help)
        .accessibilityLabel("Minimize")
    }
}

/// Superdive's Facet pointer as a SwiftUI shape, split by its seam.
struct FacetGlyph: Shape {
    var seam: CGFloat = 1.1

    nonisolated func path(in rect: CGRect) -> Path {
        Path(BrandMark.glyph(fitting: rect, seam: seam).cgPath)
    }
}

/// The minimized session indicator: Superdive's bare split-Facet cursor arrow with no round background,
/// glowing softly along its silhouette while active or listening. A click brings the panel back; right-click
/// (or VoiceOver) also resumes a paused task, stops what is going on, or closes the session when nothing is.
struct SessionOrb: View {
    let model: HUDModel
    let state: OrbState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false
    @State private var actingPulse = false

    private static let inkRim = Color(.sRGB, red: 0x15 / 255, green: 0x12 / 255, blue: 0x0F / 255)
    private static let glassBottom = Color(.sRGB, red: 0xEA / 255, green: 0xEC / 255, blue: 0xEF / 255)

    var body: some View {
        let motion = state.motion(reduceMotion: reduceMotion)
        let arrow = FacetGlyph(seam: 1.35)
        let increased = contrast == .increased

        ZStack {
            glowLayers(arrow: arrow, motion: motion)
                .id(state)
                .transition(.opacity)

            // Crisp dark ink outline + soft drop shadow matching Superdive's pointer so the bare arrow reads cleanly
            // over both pure white and pure black desktops (inner half covered by the glass fill above it).
            arrow
                .stroke(
                    Self.inkRim.opacity(increased ? 1.0 : 0.90),
                    style: StrokeStyle(lineWidth: increased ? 2.8 : 2.1, lineJoin: .round)
                )
                .shadow(color: Color.black.opacity(increased ? 0 : 0.40), radius: 2.8, x: 0, y: 1.4)

            arrow
                .fill(
                    LinearGradient(
                        colors: [Color.white, Self.glassBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .frame(width: 22, height: 26)
        .opacity(state == .paused ? 0.68 : 1.0)
        .scaleEffect(hovering && !reduceMotion ? 1.06 : 1.0)
        .frame(width: HUDMetrics.orbSize, height: HUDMetrics.orbSize)
        .contentShape(Circle())
        .onHover { hovering = $0 }
        .onAppear { syncActingPulse() }
        .onChange(of: state) { syncActingPulse() }
        .onChange(of: reduceMotion) { syncActingPulse() }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.32, dampingFraction: 0.82), value: state)
        .onTapGesture { model.restore() }
        .contextMenu {
            ForEach(model.orbActions, id: \.self) { action in
                Button(action.title) { model.perform(action) }
            }
        }
        .help("\(HUDCopy.controlComputer) · click to open")
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(HUDCopy.controlComputer)
        .accessibilityValue(state.label)
        .accessibilityHint("Opens the Superdive panel")
        .accessibilityAction { model.restore() }
        .accessibilityActions {
            // Open is the default action above.
            ForEach(model.orbActions.filter { $0 != .open }, id: \.self) { action in
                Button(action.title) { model.perform(action) }
            }
        }
    }

    @ViewBuilder
    private func glowLayers(arrow: FacetGlyph, motion: OrbMotion) -> some View {
        switch state {
        case .acting:
            let outerOpacity: Double = motion == .spin ? (actingPulse ? 0.84 : 0.40) : 0.65
            let innerOpacity: Double = motion == .spin ? (actingPulse ? 0.96 : 0.58) : 0.80
            let blurRadius: CGFloat = motion == .spin ? (actingPulse ? 6.0 : 4.2) : 5.0
            ZStack {
                arrow
                    .fill(HUDColor.luminousSky.opacity(outerOpacity))
                    .blur(radius: blurRadius)
                    .scaleEffect(motion == .spin && actingPulse ? 1.07 : 1.02)
                arrow
                    .stroke(
                        HUDColor.luminousSky.opacity(innerOpacity),
                        style: StrokeStyle(lineWidth: 2.2, lineJoin: .round)
                    )
                    .blur(radius: 1.6)
            }
            .accessibilityHidden(true)
        case .listening:
            let energy = motion == .pulse ? pow(min(1, max(0, model.session.micLevel)), 0.4) : 0.48
            ZStack {
                arrow
                    .fill(HUDColor.luminousSky.opacity(0.36 + 0.54 * energy))
                    .blur(radius: 3.5 + 3.0 * energy)
                    .scaleEffect(1.01 + 0.08 * energy)
                arrow
                    .stroke(
                        HUDColor.luminousSky.opacity(0.62 + 0.34 * energy),
                        style: StrokeStyle(lineWidth: 1.8 + 0.9 * energy, lineJoin: .round)
                    )
                    .blur(radius: 1.4)
            }
            .animation(reduceMotion ? .none : .spring(response: 0.16, dampingFraction: 0.82),
                       value: model.session.micLevel)
            .accessibilityHidden(true)
        case .idle, .paused:
            EmptyView()
        }
    }

    private func syncActingPulse() {
        actingPulse = false
        guard state == .acting, !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
            actingPulse = true
        }
    }
}

// MARK: - Strip

struct HUDStrip: View {
    let model: HUDModel

    var body: some View {
        if model.phase == .composing {
            ComposeStrip(model: model)
        } else {
            HStack(spacing: 8) {
                lead
                StripLine(model: model)
                    .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: HUDMetrics.stripHeight)
        }
    }

    @ViewBuilder private var lead: some View {
        switch model.phase {
        case .idle:
            FacetGlyph(seam: 0.9).fill(HUDColor.foreground).frame(width: 10, height: 13).accessibilityHidden(true)
        case .listening:
            // The waveform is a button: stop listening and send what was being said (or finish direct dictation).
            Button { model.stopListeningAndSend() } label: {
                MicMeter(level: model.session.micLevel,
                         streaming: model.isDictating || model.session.micStreaming || !model.openMic)
            }
            .buttonStyle(.plain)
            .help(model.isDictating ? "Finish dictation" : "Stop listening and send")
            .accessibilityLabel(model.isDictating ? "Finish dictation" : "Stop listening and send")
            .accessibilityValue(model.isDictating ? "Dictating" : (model.session.micStreaming ? "Hearing you" : "Listening"))
        case .planning: StatusDot(color: HUDColor.accent, breathing: true)
        case .acting: StatusDot(color: HUDColor.accent)
        case .waiting: StatusDot(color: HUDColor.idle, breathing: true)
        case .needsYou: StatusDot(color: HUDColor.warn, breathing: true)
        case .teach: StatusDot(color: HUDColor.warn)
        case .paused, .stopped, .hidden, .composing: StatusDot(color: HUDColor.idle)
        case .done: StatusDot(color: HUDColor.ok)
        case .failed: StatusDot(color: HUDColor.bad)
        }
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 6) {
            if model.session.computerAudioOn {
                ComputerAudioBadge()
            }
            if model.openMic, model.phase != .listening, model.phase.isActive || model.session.micLive {
                MuteButton(model: model)
            }
            if showsVoiceReplyButton {
                VoiceReplyButton(model: model)
            }
            switch model.phase {
            case .idle:
                HUDIconButton(systemName: "mic", label: "Talk") { model.toggleListening() }
                HUDIconButton(systemName: "keyboard", label: "Type") { model.beginComposing() }
            case .teach:
                EmptyView()
            case .acting, .waiting, .planning:
                if (model.plan?.steps.count ?? 0) > 1 || model.request != nil {
                    HUDIconButton(systemName: model.planExpanded ? "chevron.down" : "chevron.up",
                                  label: model.planExpanded ? "Hide the plan" : "Show the plan") {
                        model.planExpanded.toggle()
                    }
                }
                if model.cardWaitsBehindField {
                    HUDPillButton(title: HUDCopy.showReview, tone: .primary,
                                  help: "Close the text field, keeping what you typed, and show the waiting review") {
                        model.showWaitingReview()
                    }
                } else if model.phase != .planning, !model.openMic {
                    HUDIconButton(systemName: "mic", label: "Correct by voice. Pauses the task.") { model.correctByVoice() }
                }
            case .paused:
                HUDPillButton(title: model.resumeButtonTitle, tone: .primary,
                              help: model.hasHeldReview
                                  ? "Bring the app back and show the waiting review"
                                  : "Look at the screen again, then continue") { model.resume() }
            case .done:
                if let showTitle = model.showBackgroundAppTitle {
                    HUDPillButton(title: showTitle, tone: .primary,
                                  help: "Bring \(model.backgroundTarget?.app.name ?? "the app") to the front") {
                        model.showBackgroundApp()
                    }
                }
                HUDPillButton(title: "Dismiss") { model.dismiss() }
            case .failed:
                if model.card != .failure {
                    if let showTitle = model.showBackgroundAppTitle {
                        HUDPillButton(title: showTitle,
                                      help: "Bring \(model.backgroundTarget?.app.name ?? "the app") to the front") {
                            model.showBackgroundApp()
                        }
                    }
                    if model.failureOpensSettings, let openSettings = model.onOpenSettings {
                        HUDPillButton(title: "Try again", tone: .neutral) { model.tryAgain() }
                        HUDPillButton(title: "Open Settings", tone: .primary, action: openSettings)
                    } else {
                        HUDPillButton(title: "Try again", tone: .primary) { model.tryAgain() }
                    }
                }
                HUDIconButton(systemName: "xmark", label: "Dismiss") { model.dismiss() }
            case .stopped:
                HUDIconButton(systemName: "xmark", label: "Dismiss") { model.dismiss() }
            default:
                EmptyView()
            }
            if model.phase.isActive {
                StopButton { model.stop() }
            }
        }
    }

    private var showsVoiceReplyButton: Bool {
        switch model.phase {
        case .idle, .planning, .acting, .waiting, .paused, .done, .stopped:
            true
        case .listening:
            !model.isDictating
        case .hidden, .composing, .needsYou, .teach, .failed:
            false
        }
    }
}

/// Quick toggle for ElevenLabs spoken answers (TTS) in the HUD bar, styled in monochrome glass with a luminous
/// ice-sky aura while actively speaking.
struct VoiceReplyButton: View {
    let model: HUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false
    @State private var pulsing = false

    private var enabled: Bool { model.voiceRepliesEnabled }
    private var speaking: Bool { model.isSpeakingReply }

    var body: some View {
        Button { model.toggleVoiceReplies() } label: {
            Image(systemName: enabled || speaking ? "speaker.wave.2.fill" : "speaker.slash")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(foregroundColor)
                .shadow(color: speaking ? HUDColor.luminousSky.opacity(0.55) : .clear, radius: 3)
                .scaleEffect(speaking && !reduceMotion ? (pulsing ? 1.07 : 0.95) : 1)
                .opacity(speaking && !reduceMotion ? (pulsing ? 1.0 : 0.72) : 1)
                .frame(width: HUDMetrics.buttonHeight, height: HUDMetrics.buttonHeight)
                .background(Circle().fill(backgroundColor))
                .overlay(
                    Circle().strokeBorder(borderColor, lineWidth: contrast == .increased ? 1 : 0.75)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .onAppear { syncPulse() }
        .onChange(of: speaking) { syncPulse() }
        .onChange(of: reduceMotion) { syncPulse() }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("Toggle spoken answers")
        .accessibilityLabel(accessibilityLabel)
    }

    private var foregroundColor: Color {
        if speaking { return HUDColor.luminousSky }
        if enabled || hovering { return HUDColor.foreground }
        return HUDColor.muted
    }

    private var backgroundColor: Color {
        if speaking { return HUDColor.luminousSky.opacity(hovering ? 0.24 : 0.15) }
        if hovering { return HUDColor.hover }
        if enabled { return HUDColor.surface }
        return Color.clear
    }

    private var borderColor: Color {
        if speaking { return HUDColor.luminousSky.opacity(pulsing ? 0.65 : 0.30) }
        if enabled || hovering {
            return contrast == .increased ? Color.white.opacity(0.50) : HUDColor.keyRim
        }
        return .clear
    }

    private var accessibilityLabel: String {
        if speaking { return "Spoken answers on, speaking. Click to turn off." }
        return enabled ? "Spoken answers on" : "Spoken answers off"
    }

    private func syncPulse() {
        pulsing = false
        guard speaking, !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
            pulsing = true
        }
    }
}

/// The open mic's mute toggle: Talk does the same. Muting closes the microphone (the orange dot goes off).
struct MuteButton: View {
    let model: HUDModel

    var body: some View {
        let live = model.session.micLive
        HUDIconButton(systemName: live ? "mic.fill" : "mic.slash", label: live ? "Mute the microphone" : "Unmute the microphone",
                      active: live) {
            model.toggleMute()
        }
    }
}

/// U8: the computer's own audio is being transcribed (Settings › Listen to computer audio).
struct ComputerAudioBadge: View {
    var body: some View {
        Image(systemName: "speaker.wave.2.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(HUDColor.muted)
            .help("Listening to computer audio")
            .accessibilityLabel("Computer audio is on")
    }
}

struct StopButton: View {
    let action: () -> Void

    var body: some View {
        HUDPillButton(title: "Stop", icon: "stop.fill", tone: .stop, help: "Stop now (Esc twice)", action: action)
            .accessibilityLabel("Stop")
            .accessibilityHint("Stops Superdive now")
    }
}

/// The one line of text on the strip.
struct StripLine: View {
    let model: HUDModel

    var body: some View {
        Group {
            switch model.phase {
            case .idle:
                Text(model.stripText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.session.notice != nil ? HUDColor.foreground : HUDColor.secondary)
                    .lineLimit(1).truncationMode(.tail)
            case .acting:
                HStack(spacing: 5) {
                    if model.session.notice != nil {
                        Text(model.stripText).foregroundStyle(HUDColor.warn).lineLimit(1).truncationMode(.tail)
                    } else {
                        if model.planUpdated {
                            Text(HUDCopy.planUpdated)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HUDColor.accent)
                                .fixedSize()
                        } else if model.saysReusedSteps {
                            Text(HUDCopy.reusingSteps)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(HUDColor.muted)
                                .fixedSize()
                        } else if let progress = model.progressText {
                            Text(progress).font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.foreground)
                                .fixedSize()
                        }
                        Text(model.stripText).foregroundStyle(HUDColor.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
            case .teach:
                HStack(spacing: 5) {
                    Text(HUDCopy.yourTurn).font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.warn)
                        .fixedSize()
                    Text("·").foregroundStyle(HUDColor.faint)
                    Text(model.stripText).foregroundStyle(HUDColor.foreground).lineLimit(1)
                    if let progress = model.progressText {
                        Text(progress).foregroundStyle(HUDColor.muted).fixedSize()
                    }
                }
            case .listening:
                // "Listening…" (or luminous sky "Dictating…" in pure dictation mode) plus the live transcript, its
                // end kept in view; a notice stands out until words come.
                let line = model.listeningLine
                let transcript = line.words
                if model.isDictating {
                    HStack(spacing: 6) {
                        if transcript.isEmpty {
                            if line.isNotice {
                                Text(line.lead)
                                    .foregroundStyle(HUDColor.warn)
                                    .lineLimit(1).truncationMode(.tail)
                            } else {
                                HStack(spacing: 5) {
                                    Image(systemName: "text.cursor")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(HUDColor.luminousSky)
                                        .accessibilityHidden(true)
                                    Text(line.lead)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(HUDColor.luminousSky)
                                        .lineLimit(1).truncationMode(.tail)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule(style: .continuous).fill(HUDColor.luminousSky.opacity(0.14)))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(HUDColor.luminousSky.opacity(0.32), lineWidth: 0.75)
                                )
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        } else {
                            StatusDot(color: HUDColor.luminousSky, breathing: true)
                            Text(transcript)
                                .foregroundStyle(HUDColor.foreground)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(line.lead)
                            .foregroundStyle(line.isNotice ? HUDColor.warn : HUDColor.muted)
                            .lineLimit(1).truncationMode(.tail)
                            .fixedSize(horizontal: !transcript.isEmpty, vertical: false)
                        if !transcript.isEmpty {
                            Text(transcript)
                                .foregroundStyle(HUDColor.foreground)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                }
            case .needsYou:
                Text("Needs you").font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.warn)
            case .paused:
                // U3: "Paused · You're in control", or "Paused: you clicked in Mail"
                HStack(spacing: model.showsPauseReason ? 4 : 5) {
                    Text(HUDCopy.pill(.paused) + (model.showsPauseReason ? ":" : ""))
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.foreground)
                        .fixedSize()
                    if !model.showsPauseReason { Text("·").foregroundStyle(HUDColor.faint) }
                    // A notice or held review stands out from the usual line.
                    Text(model.stripText)
                        .foregroundStyle((model.session.notice != nil || model.hasHeldReview) ? HUDColor.warn : HUDColor.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            case .failed where model.card == .failure:
                Text("Couldn't finish").font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.foreground)
            case .done where model.reply != nil:
                Text(model.request.map { "“\($0)”" } ?? "Answer").foregroundStyle(HUDColor.secondary).lineLimit(1)
            default:
                Text(model.stripText)
                    .foregroundStyle(model.phase == .planning && model.session.notice != nil ? HUDColor.warn : HUDColor.foreground)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
        .font(.system(size: 13))
        .help(model.phase == .paused ? (model.session.notice ?? (model.hasHeldReview ? HUDCopy.pausedReviewWaiting : HUDCopy.pausedDetail)) : model.stripText)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// The strip as a text field: the Type shortcut with no task running.
struct ComposeStrip: View {
    let model: HUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            strip
            if model.showsDictationUnderField {
                DictationLine(model: model)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            if let notice = model.noticeUnderField {
                FieldNotice(text: notice)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
    }

    private var strip: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: "text.cursor")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HUDColor.muted)
                .accessibilityHidden(true)
            CommandField(text: Binding(get: { model.draft }, set: { model.draft = $0 }),
                         placeholder: HUDCopy.requestPlaceholder,
                         accessibilityLabel: "Request for Superdive",
                         focusToken: model.focusToken,
                         onSubmit: { model.submitDraft() },
                         onCancel: { model.escapeComposing() },
                         onActivity: { model.disarmEscape() },
                         onToggleVoice: { model.toggleVoiceAndTyping() })
                .fixedSize(horizontal: false, vertical: true)
            if model.session.computerAudioOn {
                ComputerAudioBadge()
            }
            HUDIconButton(systemName: "mic", label: "Talk instead (Command-D). Keeps what you typed.") { model.switchToVoice() }
            HUDIconButton(systemName: "xmark", label: "Close") { model.cancelComposing() }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: HUDMetrics.stripHeight)
    }
}

/// Under the text field: what the user has to know while they look there, such as that dictated words went on the clipboard.
struct FieldNotice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(HUDColor.warn)
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Under the text field while the user dictates: the words being said, before they go in. A click finishes, as Dictate does.
struct DictationLine: View {
    let model: HUDModel

    var body: some View {
        let line = model.listeningLine
        Button { model.stopListeningAndSend() } label: {
            HStack(spacing: 8) {
                MicMeter(level: model.session.micLevel, streaming: true)
                Text(line.words.isEmpty ? line.lead : line.words)
                    .font(.system(size: 12))
                    .foregroundStyle(line.isNotice ? HUDColor.warn : HUDColor.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Finish dictation")
        .accessibilityLabel("Finish dictation")
        .accessibilityValue(line.words.isEmpty ? line.lead : line.words)
    }
}

// MARK: - Cards

struct HUDCardView: View {
    let model: HUDModel
    let card: HUDCard

    var body: some View {
        switch card {
        case .plan: PlanCard(model: model)
        case .review: ReviewCard(model: model)
        case .answer: AnswerCard(model: model)
        case .failure: FailureCard(model: model)
        }
    }
}

struct PlanCard: View {
    let model: HUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let request = model.request, !request.isEmpty {
                Text("“\(request)”")
                    .font(.system(size: 13.5))
                    .foregroundStyle(HUDColor.foreground)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Request: \(request)")
            }
            if let target = model.backgroundTarget, let showTitle = model.showBackgroundAppTitle {
                HStack(spacing: 8) {
                    Text(HUDCopy.workingInBackground(app: target.app.name))
                        .font(.system(size: 12))
                        .foregroundStyle(HUDColor.muted)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HUDPillButton(title: showTitle, help: "Bring \(target.app.name) to the front") {
                        model.showBackgroundApp()
                    }
                }
            }
            if model.reusesSteps {
                Text(HUDCopy.reusingSteps)
                    .font(.system(size: 12))
                    .foregroundStyle(HUDColor.muted)
                    .lineLimit(1)
            }
            if model.planExpanded, let plan = model.plan, !plan.steps.isEmpty {
                PlanList(plan: plan, current: model.currentIndex, finished: model.finished)
            }
            if model.phase == .paused {
                Text(model.hasHeldReview ? HUDCopy.pausedReviewWaiting : HUDCopy.pausedDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(model.hasHeldReview ? HUDColor.warn : HUDColor.muted)
            }
            CorrectionBar(model: model)
            if model.showsDictationUnderField { DictationLine(model: model) }
            if let notice = model.noticeUnderField { FieldNotice(text: notice) }
        }
    }
}

struct PlanList: View {
    let plan: Plan
    let current: Int?
    let finished: Set<Int>

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 2) {
                    ForEach(Array(plan.steps.enumerated()), id: \.offset) { index, step in
                        PlanRow(step: step, index: index, count: plan.steps.count, status: status(index))
                            .id(index)
                    }
                }
            }
            .scrollIndicators(plan.steps.count > HUDMetrics.planVisibleRows ? .automatic : .never)
            .frame(height: min(CGFloat(plan.steps.count), CGFloat(HUDMetrics.planVisibleRows)) * (HUDMetrics.planRowHeight + 2))
            .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            .onChange(of: current) { _, value in
                if let value { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(value, anchor: .center) } }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Plan, \(plan.steps.count) steps")
    }

    private func status(_ index: Int) -> PlanRow.Status {
        if finished.contains(index) { return .done }
        if index == current { return .current }
        return .upcoming
    }
}

struct PlanRow: View {
    enum Status { case done, current, upcoming }
    let step: Step
    let index: Int
    let count: Int
    let status: Status

    var body: some View {
        let safeSummary = SensitiveDataScanner.redact(in: step.summary)
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(iconColor)
                .frame(width: 14)
            Text(safeSummary.replacingOccurrences(of: "\n", with: "⏎"))
                .font(.system(size: 12.5, weight: status == .current ? .medium : .regular))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: HUDMetrics.planRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(status == .current ? HUDColor.surface : .clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(status == .current ? HUDColor.keyRim : .clear, lineWidth: 0.75)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(index + 1) of \(count), \(statusWord): \(safeSummary)")
    }

    private var icon: String {
        switch status {
        case .done: "checkmark"
        case .current: "circle.fill"
        case .upcoming: "circle"
        }
    }

    private var iconColor: Color {
        switch status {
        case .done: HUDColor.ok
        case .current: HUDColor.accent
        case .upcoming: HUDColor.faint
        }
    }

    private var textColor: Color {
        switch status {
        case .done: HUDColor.doneRow
        case .current: HUDColor.foreground
        case .upcoming: HUDColor.muted
        }
    }

    private var statusWord: String {
        switch status {
        case .done: "done"
        case .current: "current"
        case .upcoming: "upcoming"
        }
    }
}

/// Mic plus "Type a correction…". Under Keep focus in Superdive (Automatic), typing steers without pausing.
struct CorrectionBar: View {
    let model: HUDModel

    var body: some View {
        HStack(spacing: 8) {
            if model.openMic {
                // The open mic hears corrections without pausing: this is its mute toggle.
                MuteButton(model: model)
            } else {
                HUDIconButton(systemName: model.session.micLive ? "mic.fill" : "mic",
                              label: "Correct by voice. Pauses the task.", active: model.session.micLive) {
                    model.session.micLive ? model.session.stopListening() : model.correctByVoice()
                }
            }
            Group {
                if model.isComposing {
                    CommandField(text: Binding(get: { model.draft }, set: { model.draft = $0 }),
                                 placeholder: HUDCopy.correctionPrompt,
                                 accessibilityLabel: "Correction",
                                 focusToken: model.focusToken,
                                 onSubmit: { model.submitDraft() },
                                 onCancel: { model.escapeComposing() },
                                 onActivity: { model.disarmEscape() },
                                 onToggleVoice: { model.toggleVoiceAndTyping() })
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Button { model.beginComposing() } label: {
                        Text(HUDCopy.correctionPlaceholder)
                            .font(.system(size: 12))
                            .foregroundStyle(HUDColor.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.keepsFocusWithoutPausing
                                        ? "Type a correction. Steers the task without pausing."
                                        : "Type a correction. Pauses the task.")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: HUDMetrics.buttonHeight)
            .background(Capsule(style: .continuous).fill(HUDColor.traySunk))
            .overlay(
                Capsule(style: .continuous).strokeBorder(
                    LinearGradient(
                        colors: [Color.black.opacity(0.32), HUDColor.edgeTop.opacity(0.65)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            Text("Esc ×2")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(HUDColor.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule(style: .continuous).fill(HUDColor.surface))
                .overlay(Capsule(style: .continuous).strokeBorder(HUDColor.keyRim, lineWidth: 0.75))
                .help("Press Escape twice to stop")
                .accessibilityLabel("Press Escape twice to stop")
        }
    }
}

struct ReviewCard: View {
    let model: HUDModel

    var body: some View {
        if let review = model.activeReview {
            VStack(alignment: .leading, spacing: 10) {
                Text(review.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(HUDColor.foreground)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                if let preview = model.previewImage {
                    Image(nsImage: preview)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(HUDColor.edgeTop, lineWidth: 0.75))
                        .accessibilityLabel("Preview of the background window")
                }
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(review.rows) { row in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.label)
                                    .font(.system(size: 11.5, weight: row.emphasized ? .semibold : .regular))
                                    .foregroundStyle(row.emphasized ? HUDColor.warn : HUDColor.muted)
                                Text(row.value)
                                    .font(.system(size: 12.5, weight: row.emphasized ? .medium : .regular))
                                    .foregroundStyle(row.emphasized ? HUDColor.warn : HUDColor.foreground)
                                    .lineLimit(6)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(HUDColor.traySunk))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(
                        LinearGradient(
                            colors: [Color.black.opacity(0.32), HUDColor.edgeTop.opacity(0.55)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )
                if let countdown = model.countdown {
                    if model.countdownLeft != nil {
                        Text(HUDCopy.countdownHeld)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(HUDColor.warn)
                            .frame(minHeight: CountdownBar.height, alignment: .topLeading)
                    } else {
                        CountdownBar(verb: review.countdownVerb, deadline: countdown.deadline, total: countdown.total)
                    }
                } else if model.countdownStopped {
                    // As tall as the bar it takes the place of, so the buttons under the pointer don't move.
                    Text(HUDCopy.countdownStopped)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HUDColor.warn)
                        .frame(minHeight: CountdownBar.height, alignment: .topLeading)
                }
                if let line = model.reviewVoiceLine {
                    Text(line)
                        .font(.system(size: 12))
                        .foregroundStyle(HUDColor.secondary)
                        .lineLimit(2)
                        .truncationMode(.head)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice = model.session.notice, !notice.isEmpty {
                    Text(notice)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HUDColor.warn)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(notice)
                }
                HStack(spacing: 8) {
                    Spacer()
                    HUDPillButton(title: review.cancel, help: "\(review.cancel) (Esc)") { model.answer(false) }
                    // No keyboard shortcut on purpose: Return never approves.
                    HUDPillButton(title: review.approve, tone: .primary) { model.answer(true) }
                }
            }
        }
    }
}

/// The countdown bar: "Sending in 5s" over a draining bar.
struct CountdownBar: View {
    /// The line (12 pt), the gap and the bar.
    static let height: CGFloat = 24.5

    let verb: String
    let deadline: Date
    let total: Double

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05)) { context in
            let remaining = max(0, deadline.timeIntervalSince(context.date))
            VStack(alignment: .leading, spacing: 5) {
                Text("\(verb) in \(Int(remaining.rounded(.up)))s")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HUDColor.warn)
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(HUDColor.traySunk)
                            .overlay(Capsule(style: .continuous).strokeBorder(HUDColor.rule, lineWidth: 0.5))
                        Capsule(style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [HUDColor.warn, HUDColor.warn.opacity(0.76)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .shadow(color: HUDColor.warn.opacity(0.45), radius: 3)
                            .frame(width: proxy.size.width * (total > 0 ? remaining / total : 0))
                    }
                }
                .frame(height: 4.5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(verb) in \(Int(remaining.rounded(.up))) seconds. Escape cancels.")
        }
    }
}

struct AnswerCard: View {
    let model: HUDModel

    var body: some View {
        let resolved = model.settings.app.textStyle.resolved(
            defaultBackground: OnScreenTextStyle.defaultBackground,
            defaultFontSize: OnScreenTextStyle.defaultAnswerFontSize
        )
        let scrollMaxHeight = min(max(220, CGFloat(resolved.fontSize) * 14), 380)
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.vertical) {
                Text(model.reply ?? model.outcomeText)
                    .font(.system(size: CGFloat(resolved.fontSize)))
                    .foregroundStyle(resolved.textColor.swiftUIColor)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: scrollMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(HUDTextBoxSurface(background: resolved.backgroundColor))
            HStack(spacing: 8) {
                if let summary = HUDCopy.answerUsage(stats: model.stats, scribeSeconds: model.session.scribeSeconds) {
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(HUDColor.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityLabel("Usage: \(summary)")
                }
                Spacer()
                HUDPillButton(title: "Copy", icon: "doc.on.doc") { model.copyReply() }
            }
        }
    }
}

struct FailureCard: View {
    let model: HUDModel

    var body: some View {
        let resolved = model.settings.app.textStyle.resolved(
            defaultBackground: OnScreenTextStyle.defaultBackground,
            defaultFontSize: 13
        )
        VStack(alignment: .leading, spacing: 10) {
            Text(model.outcomeText)
                .font(.system(size: CGFloat(resolved.fontSize)))
                .foregroundStyle(resolved.textColor.swiftUIColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .modifier(HUDTextBoxSurface(background: resolved.backgroundColor))
            HStack(spacing: 8) {
                Spacer()
                if let showTitle = model.showBackgroundAppTitle {
                    HUDPillButton(title: showTitle,
                                  help: "Bring \(model.backgroundTarget?.app.name ?? "the app") to the front") {
                        model.showBackgroundApp()
                    }
                }
                if model.failureOpensSettings, let openSettings = model.onOpenSettings {
                    HUDPillButton(title: "Try again", tone: .neutral) { model.tryAgain() }
                    HUDPillButton(title: "Open Settings", tone: .primary, action: openSettings)
                } else {
                    HUDPillButton(title: "Try again", tone: .primary) { model.tryAgain() }
                }
            }
        }
    }
}

/// Long-session listening reminder (computer audio or session mic on past the reminder threshold).
struct SessionReminderBanner: View {
    let model: HUDModel
    let reminder: SessionReminder

    var body: some View {
        let message = HUDCopy.sessionReminder(reminder)
        HStack(spacing: 8) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HUDColor.warn)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HUDColor.foreground)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            HUDPillButton(title: reminder.kind.stopTitle) { model.stopRemindedSensors() }
            HUDIconButton(systemName: "xmark", label: "Dismiss reminder") { model.dismissSessionReminder() }
        }
        .padding(.horizontal, HUDMetrics.padding)
        .padding(.vertical, 8)
        .background(
            LinearGradient(
                colors: [HUDColor.warn.opacity(0.11), HUDColor.warn.opacity(0.05)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(message)
    }
}

/// Gentle, dismissible notice shown after a task has been actively running past the reminder threshold (5 min).
/// Never pauses or interrupts the task.
struct ReminderBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HUDColor.warn)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HUDColor.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            HUDIconButton(systemName: "xmark", label: "Dismiss reminder", action: dismiss)
        }
        .padding(.horizontal, HUDMetrics.padding)
        .padding(.vertical, 8)
        .background(
            LinearGradient(
                colors: [HUDColor.warn.opacity(0.11), HUDColor.warn.opacity(0.05)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .accessibilityElement(children: .contain)
    }
}

/// Sanitized harness rate-limit notice (e.g. Codex `account/rateLimits/updated`).
struct RateLimitBanner: View {
    let notice: RateLimitNotice
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "gauge.with.dots.needle.67percent")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(notice.isWarning ? HUDColor.warn : HUDColor.accent)
                .accessibilityHidden(true)
            Text(notice.message)
                .font(.system(size: 12))
                .foregroundStyle(notice.isWarning ? HUDColor.warn : HUDColor.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(notice.message)
            Spacer(minLength: 4)
            HUDIconButton(systemName: "xmark", label: "Dismiss usage notice", action: onDismiss)
        }
        .padding(.horizontal, HUDMetrics.padding)
        .padding(.vertical, 6)
        .background(
            Group {
                if notice.isWarning {
                    LinearGradient(
                        colors: [HUDColor.warn.opacity(0.11), HUDColor.warn.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    Color.clear
                }
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(notice.message)
    }
}

/// Hidden unless turned on in Settings: the last decision's times, the last Brain wait and step, Jev usage,
/// per-task Brain time/tokens and transmitted Scribe audio seconds.
struct DebugStrip: View {
    let model: HUDModel

    var body: some View {
        let stats = model.stats
        let scribe = model.session.scribeSeconds
        VStack(alignment: .leading, spacing: 2) {
            Text(HUDCopy.decision(stats))
            HStack(spacing: 8) {
                Text(HUDCopy.waits(stats))
                Spacer(minLength: 4)
                Text(HUDCopy.jevUsage(stats.usage))
            }
            HStack(spacing: 8) {
                Text(HUDCopy.brainSummary(stats))
                Spacer(minLength: 4)
                Text(HUDCopy.scribeUsage(scribe))
            }
        }
        .font(.system(size: HUDMetrics.debugFontSize, design: .monospaced))
        .foregroundStyle(HUDColor.muted)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, HUDMetrics.debugPadding)
        .padding(.vertical, 6)
        .background(HUDColor.traySunk)
        .overlay(alignment: .top) {
            Rectangle().fill(HUDColor.rule).frame(height: 0.75)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Debug timing")
        .accessibilityValue("\(HUDCopy.decision(stats)). \(HUDCopy.waits(stats)). \(HUDCopy.jevUsage(stats.usage)). \(HUDCopy.brainSummary(stats)). \(HUDCopy.scribeUsage(scribe))")
    }
}
