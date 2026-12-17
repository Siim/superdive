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

/// The hover X: a small dark disc at the panel's top-left corner, like a notification's close button.
struct MinimizeButton: View {
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 7, weight: .heavy))
                .foregroundStyle(HUDColor.foreground)
                .frame(width: 16, height: 16)
                .background(Circle().fill(hovering ? Color(white: 0.32) : Color(white: 0.2)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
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

/// The minimized panel: the Facet mark in a 44 pt glass circle, ringed by what the session is doing. A click brings the
/// panel back; right-click (or VoiceOver) also resumes a paused task, stops what is going on, or closes the session when
/// nothing is.
struct SessionOrb: View {
    let model: HUDModel
    let state: OrbState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            OrbRing(state: state, motion: state.motion(reduceMotion: reduceMotion), level: model.session.micLevel)
                .id(state)
                .transition(.opacity)
            FacetGlyph()
                .fill(state == .idle || state == .paused ? HUDColor.secondary : HUDColor.foreground)
                .frame(width: 14, height: 18)
                .offset(x: 0.5, y: 0.5)
        }
        .frame(width: HUDMetrics.orbSize, height: HUDMetrics.orbSize)
        .hudSurface(radius: HUDMetrics.orbSize / 2)
        .contentShape(Circle())
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.8), value: state)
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
}

/// The orb's ring: a faint hairline when idle, a green ring that swells with the mic level while listening, a blue arc
/// that turns while acting, and a still dashed ring for a paused task (the paused strip's grey). Under Reduce Motion the
/// rings stand still (`OrbMotion.still`).
struct OrbRing: View {
    let state: OrbState
    let motion: OrbMotion
    let level: Double
    @State private var turning = false

    var body: some View {
        ZStack {
            switch state {
            case .idle:
                Circle().strokeBorder(HUDColor.rule, lineWidth: 1).padding(4)
            case .listening:
                Circle().strokeBorder(HUDColor.foreground.opacity(0.85), lineWidth: 1.5)
                    .padding(4)
                    .scaleEffect(motion == .pulse ? 0.9 + 0.12 * min(1, max(0, level)) : 1)
                    .animation(.linear(duration: 0.08), value: level)
            case .acting:
                Circle().stroke(HUDColor.foreground.opacity(0.16), lineWidth: 1.5).padding(5)
                if motion == .spin {
                    Circle().trim(from: 0, to: 0.28)
                        .stroke(HUDColor.foreground.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .padding(5)
                        .rotationEffect(.degrees(turning ? 360 : 0))
                        .onAppear {
                            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { turning = true }
                        }
                } else {
                    Circle().stroke(HUDColor.foreground.opacity(0.85), lineWidth: 1.5).padding(5)
                }
            case .paused:
                Circle().strokeBorder(HUDColor.idle, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3])).padding(4)
            }
        }
        .accessibilityHidden(true)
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
            // The waveform is a button: stop listening and send what was being said.
            Button { model.stopListeningAndSend() } label: {
                MicMeter(level: model.session.micLevel, streaming: model.session.micStreaming || !model.openMic)
            }
            .buttonStyle(.plain)
            .help("Stop listening and send")
            .accessibilityLabel("Stop listening and send")
            .accessibilityValue(model.session.micStreaming ? "Hearing you" : "Listening")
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
                if model.phase != .planning, !model.openMic {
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
        case .idle, .listening, .planning, .acting, .waiting, .paused, .done, .stopped:
            true
        case .hidden, .composing, .needsYou, .teach, .failed:
            false
        }
    }
}

/// Quick toggle for ElevenLabs spoken answers (TTS) in the HUD bar.
struct VoiceReplyButton: View {
    let model: HUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var pulsing = false

    private var enabled: Bool { model.voiceRepliesEnabled }
    private var speaking: Bool { model.isSpeakingReply }

    var body: some View {
        Button { model.toggleVoiceReplies() } label: {
            Image(systemName: enabled || speaking ? "speaker.wave.2.fill" : "speaker.slash")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(foregroundColor)
                .scaleEffect(speaking && !reduceMotion ? (pulsing ? 1.08 : 0.94) : 1)
                .opacity(speaking && !reduceMotion ? (pulsing ? 1.0 : 0.62) : 1)
                .frame(width: HUDMetrics.buttonHeight, height: HUDMetrics.buttonHeight)
                .background(Circle().fill(backgroundColor))
                .overlay {
                    if speaking {
                        Circle()
                            .strokeBorder(Color.accentColor.opacity(pulsing ? 0.55 : 0.25), lineWidth: 1)
                    }
                }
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
        if speaking { return Color.accentColor }
        if enabled || hovering { return HUDColor.foreground }
        return HUDColor.muted
    }

    private var backgroundColor: Color {
        if speaking { return Color.accentColor.opacity(hovering ? 0.26 : 0.16) }
        if hovering { return HUDColor.hover }
        if enabled { return HUDColor.surface }
        return Color.clear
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
            model.session.setMicMuted(live)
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
                // "Listening…" plus the live transcript, its end kept in view; a notice stands out until words come.
                let line = model.listeningLine
                let transcript = line.words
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
            case .needsYou:
                Text("Needs you").font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.warn)
            case .paused:
                // U3: "Paused · You're in control"
                HStack(spacing: 5) {
                    Text(HUDCopy.pill(.paused)).font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.foreground)
                        .fixedSize()
                    Text("·").foregroundStyle(HUDColor.faint)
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
            if model.planExpanded, let plan = model.plan, !plan.steps.isEmpty {
                PlanList(plan: plan, current: model.currentIndex, finished: model.finished)
            }
            if model.phase == .paused {
                Text(model.hasHeldReview ? HUDCopy.pausedReviewWaiting : HUDCopy.pausedDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(model.hasHeldReview ? HUDColor.warn : HUDColor.muted)
            }
            CorrectionBar(model: model)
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
            .background(Capsule(style: .continuous).fill(Color.white.opacity(0.06)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
            Text("Esc ×2")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(HUDColor.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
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
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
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
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75))
                if let countdown = model.countdown {
                    CountdownBar(verb: review.countdownVerb, deadline: countdown.deadline, total: countdown.total)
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
                        Capsule().fill(Color.white.opacity(0.1))
                        Capsule().fill(HUDColor.warn)
                            .frame(width: proxy.size.width * (total > 0 ? remaining / total : 0))
                    }
                }
                .frame(height: 4)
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
        .background(HUDColor.warn.opacity(0.08))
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
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HUDColor.warn)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HUDColor.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(HUDColor.muted)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(HUDColor.surface))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss reminder")
            .accessibilityLabel("Dismiss reminder")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(HUDColor.warn.opacity(0.08))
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
        .background(notice.isWarning ? HUDColor.warn.opacity(0.08) : Color.clear)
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
        .background(Color.black.opacity(0.18))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Debug timing")
        .accessibilityValue("\(HUDCopy.decision(stats)). \(HUDCopy.waits(stats)). \(HUDCopy.jevUsage(stats.usage)). \(HUDCopy.brainSummary(stats)). \(HUDCopy.scribeUsage(scribe))")
    }
}
