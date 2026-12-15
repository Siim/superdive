import SuperdiveCore
import SwiftUI

/// The HUD: a 44 pt strip with the status, the current line and Stop at the top right; a card below it
/// only for the plan list, the review card and answers.
struct HUDRootView: View {
    let model: HUDModel
    let onSize: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HUDStrip(model: model)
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
        .hudSurface(radius: model.isRounded ? HUDMetrics.stripRadius : HUDMetrics.cardRadius)
        .fixedSize(horizontal: false, vertical: true)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.86), value: model.card)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            model.contentHeight = size.height
            onSize(size)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Superdive")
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
        case .needsYou, .teach: StatusDot(color: HUDColor.warn)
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
            switch model.phase {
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
                HUDPillButton(title: "Resume", tone: .primary,
                              help: "Look at the screen again, then continue") { model.resume() }
            case .done:
                HUDPillButton(title: "Dismiss") { model.dismiss() }
            case .failed:
                if model.card != .failure {
                    HUDPillButton(title: "Try again", tone: .primary) { model.tryAgain() }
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
            case .acting:
                HStack(spacing: 5) {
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
                // "Listening…" plus the live transcript, its end kept in view.
                let transcript = model.session.partialTranscript
                HStack(spacing: 6) {
                    Text(model.isTaskActive ? HUDCopy.correctionPrompt : HUDCopy.listening)
                        .foregroundStyle(HUDColor.muted)
                        .fixedSize()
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
                    // A notice (a correction that went unheard) stands out from the usual line.
                    Text(model.stripText)
                        .foregroundStyle(model.session.notice != nil ? HUDColor.warn : HUDColor.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            case .failed where model.card == .failure:
                Text("Couldn't finish").font(.system(size: 13, weight: .semibold)).foregroundStyle(HUDColor.foreground)
            case .done where model.reply != nil:
                Text(model.request.map { "“\($0)”" } ?? "Answer").foregroundStyle(HUDColor.secondary).lineLimit(1)
            default:
                Text(model.stripText).foregroundStyle(HUDColor.foreground).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(.system(size: 13))
        .help(model.phase == .paused ? (model.session.notice ?? HUDCopy.pausedDetail) : model.stripText)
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
                         onCancel: { model.cancelComposing() },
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
            if model.planExpanded, let plan = model.plan, !plan.steps.isEmpty {
                PlanList(plan: plan, current: model.currentIndex, finished: model.finished)
            }
            if model.phase == .paused {
                Text(HUDCopy.pausedDetail).font(.system(size: 12)).foregroundStyle(HUDColor.muted)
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
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(iconColor)
                .frame(width: 14)
            Text(step.summary.replacingOccurrences(of: "\n", with: "⏎"))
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
                .fill(status == .current ? HUDColor.accent.opacity(0.16) : .clear)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(index + 1) of \(count), \(statusWord): \(step.summary)")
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

/// Mic plus "Type a correction…". Using either pauses the task.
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
                                 onCancel: { model.cancelComposing() },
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
                    .accessibilityLabel("Type a correction. Pauses the task.")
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
        if let review = model.review {
            VStack(alignment: .leading, spacing: 10) {
                Text(review.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(HUDColor.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(review.rows) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.label).font(.system(size: 11.5)).foregroundStyle(HUDColor.muted)
                            Text(row.value).font(.system(size: 12.5)).foregroundStyle(HUDColor.foreground)
                                .lineLimit(4)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(HUDColor.warn.opacity(0.35), lineWidth: 1))
                if let countdown = model.countdown {
                    CountdownBar(verb: review.countdownVerb, deadline: countdown.deadline, total: countdown.total)
                }
                HStack(spacing: 8) {
                    Spacer()
                    HUDPillButton(title: "Cancel", help: "Cancel (Esc)") { model.answer(false) }
                    // No keyboard shortcut on purpose: Return never approves.
                    HUDPillButton(title: review.approve, tone: .primary) { model.answer(true) }
                }
            }
        }
    }
}

/// The opt-in countdown: "Sending in 8s" over a draining bar.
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
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.vertical) {
                Text(model.reply ?? model.outcomeText)
                    .font(.system(size: 13.5))
                    .foregroundStyle(HUDColor.foreground)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if model.usage.input + model.usage.output > 0 {
                    Text(HUDCopy.usage(model.usage))
                        .font(.system(size: 11))
                        .foregroundStyle(HUDColor.muted)
                        .accessibilityLabel("Jev usage: \(HUDCopy.usage(model.usage)) tokens")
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
        VStack(alignment: .leading, spacing: 10) {
            Text(model.outcomeText)
                .font(.system(size: 13))
                .foregroundStyle(HUDColor.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Spacer()
                HUDPillButton(title: "Try again", tone: .primary) { model.tryAgain() }
            }
        }
    }
}

/// Hidden unless turned on in Settings: the last decision's times, the last Brain wait and step, and the task's Jev
/// usage. It changes with every decision the Pilot reports.
struct DebugStrip: View {
    let model: HUDModel

    var body: some View {
        let stats = model.stats
        VStack(alignment: .leading, spacing: 2) {
            Text(HUDCopy.decision(stats))
            HStack(spacing: 8) {
                Text(HUDCopy.waits(stats))
                Spacer(minLength: 4)
                Text(HUDCopy.jevUsage(stats.usage))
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
        .accessibilityValue("\(HUDCopy.decision(stats)). \(HUDCopy.waits(stats)). \(HUDCopy.jevUsage(stats.usage))")
    }
}
