import Foundation
import SuperdiveCore
import SuperdiveMac
import SwiftUI

/// Settings, saved as you change them (UserDefaults, Codable).
struct SettingsView: View {
    @Bindable var settings: SettingsStore
    var keys: KeyCenter? = nil
    let shortcutProblem: (Shortcut, HotKeyCenter.Slot) -> String?
    let recordingShortcut: (Bool) -> Void
    /// Why computer audio went off although it was turned on.
    var computerAudioProblem: () -> String? = { nil }
    /// Clears recent-task memory immediately.
    var forgetRecentTasks: () -> Void = {}
    /// Speaks a short sample phrase using the current ElevenLabs voice reply settings for the given language code (or primary).
    var onTestVoice: (String?) -> Void = { _ in }
    /// Live observable state for the opt-in Mac Remote Relay (`CarPlay & iPhone Remote`).
    var remoteRelayState = RemoteRelayViewState()
    var onRegenerateRemoteQR: @MainActor () async -> Void = {}
    var onRevokeRemoteDevices: @MainActor () async -> Void = {}
    /// Live observable state and callbacks for Local Vision & Reflexes (`MLX`, `Ollama`, `Jev`, `OCR`).
    var localVisionState = LocalVisionUIState()
    var onDownloadVisionModel: @MainActor (String) -> Void = { _ in }
    var onDownloadActiveVisionProfile: @MainActor () -> Void = {}
    var onCancelVisionDownloads: @MainActor () -> Void = {}
    var onDeleteVisionModel: @MainActor (String) -> Void = { _ in }
    var onWarmUpVision: @MainActor () -> Void = {}
    var onDetectOllama: @MainActor () -> Void = {}
    var onOpenVisionDownloadAssistant: @MainActor () -> Void = {}
    /// Live observable state for on-device speech recognition models (Superscribe Lite / sherpa-onnx).
    var speechState = LocalSpeechUIState()
    /// Automatic updates. Nil in the demo and outside an app bundle.
    var updater: Updater? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var advanced = false
    @State private var newRuleSound: SoundKind = .fingerSnap
    @State private var newRuleCommand = ""
    @State private var newRuleApp = ""
    @State private var confirmingMemoryReset = false
    @State private var savedStepsCount: Int?
    @State private var forgotRecent = false
    @State private var forgotTask: Task<Void, Never>?
    @State private var t3Paired = T3CodeTokenStore().hasToken

    var body: some View {
        Form {
            instructionsSection
            memorySection
            repeatedTasksSection
            brainSection
            t3CodeSection
            remoteRelaySection
            speedSection
            jevSection
            controlSection
            backgroundSection
            listeningSection
            voiceRepliesSection
            soundTriggersSection
            onScreenTextSection
            shortcutsSection
            appSection
            if let updater { UpdatesSection(updater: updater) }
            Section {
                DisclosureGroup("Advanced thresholds", isExpanded: $advanced) {
                    ThresholdsView(settings: settings)
                }
                Toggle("Show the debug strip in the HUD", isOn: $settings.app.showDebugStrip)
                    .help("Last decision's observe, reflex and act times, Brain wait, time and tokens, Jev usage, and Scribe audio seconds")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(maxHeight: .infinity)
        .onAppear {
            t3Paired = T3CodeTokenStore().hasToken
            speechState.refresh()
            Task { await settings.reloadMemory() }
        }
    }

    // MARK: Custom instructions

    private var instructionsSection: some View {
        let editorShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Section {
            TextEditor(text: $settings.app.customInstructions)
                .font(.body)
                .frame(minHeight: 72, maxHeight: 140)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background {
                    ZStack {
                        editorShape.fill(.ultraThinMaterial)
                        editorShape.fill(Color(nsColor: .textBackgroundColor).opacity(0.48))
                    }
                }
                .overlay(
                    editorShape
                        .strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.35 : 0.10),
                            lineWidth: contrast == .increased ? 1 : 0.75
                        )
                        .allowsHitTesting(false)
                )
                .overlay(alignment: .topLeading) {
                    if settings.app.customInstructions.isEmpty {
                        Text("For example: Use Apple Mail for email.")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Custom instructions")
        } header: {
            Text("Custom instructions")
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Text("How you like things done. Superdive follows them in every new task unless you ask otherwise.")
                Spacer()
                Text("\(settings.app.customInstructions.count)/\(AppPreferences.customInstructionsLimit)")
                    .monospacedDigit()
            }
        }
    }

    // MARK: Memory

    private var memorySection: some View {
        Section {
            Toggle("Remember facts across sessions", isOn: $settings.pilot.memoryEnabled)
                .help("Off by default. When on, facts you explicitly ask Superdive to remember are saved privately on this Mac and shared with the Brain when relevant.")
            if settings.memories.isEmpty {
                Text("No memories saved yet. Say or type “remember my work email is …” to save a fact.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(settings.memories) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.fact)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(role: .destructive) {
                            Task { await settings.removeMemory(id: entry.id) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Delete memory")
                        .accessibilityLabel("Delete \(entry.fact)")
                    }
                }
            }
            HStack {
                Text(settings.memories.count == 1 ? "1 fact stored" : "\(settings.memories.count) facts stored")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Reset memory", role: .destructive) {
                    confirmingMemoryReset = true
                }
                .disabled(settings.memories.isEmpty)
            }
            .confirmationDialog("Reset memory?", isPresented: $confirmingMemoryReset, titleVisibility: .visible) {
                Button("Reset memory", role: .destructive) {
                    Task { await settings.resetMemory() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes all saved facts from this Mac.")
            }
        } header: {
            Text("Memory")
        } footer: {
            Text("Saved privately on this Mac only (~/Library/Application Support/Superdive/memory.json). Superdive only saves facts you explicitly ask it to remember, never passwords or screen text.")
        }
    }

    // MARK: Repeated tasks

    private var repeatedTasksSection: some View {
        Section {
            Toggle("Reuse steps for repeated tasks", isOn: $settings.pilot.reuseSteps)
                .help("When a task the Brain planned finishes cleanly, Superdive keeps its steps. Asked the same thing again from the same app, it runs them without waiting for the Brain, and hands over to the Brain at the first step that doesn't fit.")
            HStack {
                Text(savedStepsCount.map { $0 == 1 ? "1 task kept" : "\($0) tasks kept" } ?? " ")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Forget saved steps", role: .destructive) {
                    Task {
                        await RecipeStore.shared.removeAll()
                        savedStepsCount = 0
                    }
                }
                .disabled(savedStepsCount == 0)
            }
        } header: {
            Text("Repeated tasks")
        } footer: {
            Text("Saved privately on this Mac only (~/Library/Application Support/Superdive/recipes.json). Never kept: tasks in sensitive apps, tasks you corrected, stopped or declined, questions, and anything typed that wasn't in your own words.")
        }
        .task { savedStepsCount = await RecipeStore.shared.count() }
    }

    // MARK: Brain

    private var brainModelBinding: Binding<String> {
        Binding(get: {
            settings.service.speedPreset == .custom ? settings.service.brainModel : settings.service.effectiveBrainModel
        }, set: { value in
            guard value != (settings.service.speedPreset == .custom ? settings.service.brainModel : settings.service.effectiveBrainModel) else { return }
            settings.setCustomBrainModel(value)
        })
    }

    private var brainEffortBinding: Binding<String> {
        Binding(get: {
            settings.service.speedPreset == .custom ? settings.service.brainEffort : settings.service.effectiveBrainEffort
        }, set: { value in
            guard value != (settings.service.speedPreset == .custom ? settings.service.brainEffort : settings.service.effectiveBrainEffort) else { return }
            settings.setCustomBrainEffort(value)
        })
    }

    private var brainSpeedTierBinding: Binding<BrainSpeedTier> {
        Binding(get: {
            let raw = settings.service.speedPreset == .custom
                ? settings.service.brainSpeedTier
                : settings.service.effectiveBrainSpeedTier
            return raw.effective(for: settings.service.brain)
        }, set: { value in
            let current = (settings.service.speedPreset == .custom
                           ? settings.service.brainSpeedTier
                           : settings.service.effectiveBrainSpeedTier).effective(for: settings.service.brain)
            guard value != current else { return }
            settings.setCustomBrainSpeedTier(value)
        })
    }

    private var brainSection: some View {
        Section {
            Picker("Brain", selection: Binding(get: { settings.service.brain }, set: { settings.selectHarness($0) })) {
                ForEach(HarnessKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            SuggestedField(title: "Model", text: brainModelBinding,
                           suggestions: BrainFactory.liveSuggestedModels(for: settings.service.brain))
            let efforts = BrainFactory.efforts[settings.service.brain] ?? []
            if efforts.isEmpty {
                LabeledContent("Effort") { Text("Not used by \(settings.service.brain.label)").foregroundStyle(.secondary) }
            } else {
                SuggestedField(title: "Effort", text: brainEffortBinding, suggestions: efforts)
            }
            let speedTiers = BrainSpeedTier.supported(for: settings.service.brain)
            if speedTiers.count > 1 {
                Picker("Speed tier", selection: brainSpeedTierBinding) {
                    ForEach(speedTiers, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Fast mode uses a higher speed/priority tier when available on your account.")
            } else {
                LabeledContent("Speed tier") {
                    Text("Not used by \(settings.service.brain.label)").foregroundStyle(.secondary)
                }
            }
            LabeledContent("Recent tasks") {
                HStack(spacing: 8) {
                    if forgotRecent {
                        Text(HUDCopy.forgotRecentTasks)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Button(AppMenuItem.forgetRecentTasks.title) {
                        forgetRecentTasks()
                        forgotRecent = true
                        forgotTask?.cancel()
                        forgotTask = Task {
                            try? await Task.sleep(for: .seconds(3))
                            guard !Task.isCancelled else { return }
                            forgotRecent = false
                        }
                    }
                }
            }
        } header: {
            Text("Brain")
        } footer: {
            Text("The Brain plans multi-step tasks and writes the text Superdive types. It runs through the CLI you're signed in to. Fast mode uses a higher speed/priority tier when available on your account.")
        }
    }

    // MARK: T3 Code

    private var t3CodeSection: some View {
        T3CodeSettingsSection(
            settings: $settings.app.t3Code,
            isPaired: t3Paired,
            onPair: { link in await pairT3Code(with: link) },
            onScanQR: { await scanT3CodeQR() },
            onRefresh: { await refreshT3CodeSnapshot() },
            onDisconnect: { disconnectT3Code() }
        )
    }

    // MARK: CarPlay & iPhone Remote

    private var remoteRelaySection: some View {
        RemoteRelaySettingsSection(
            settings: $settings.app.remoteRelay,
            isRunning: remoteRelayState.isRunning,
            listeningPort: remoteRelayState.listeningPort,
            pairingToken: remoteRelayState.pairingToken,
            pairedCount: remoteRelayState.pairedCount,
            serverError: remoteRelayState.serverError,
            onRegenerateQR: onRegenerateRemoteQR,
            onRevokeAll: onRevokeRemoteDevices
        )
    }

    private func pairT3Code(with link: T3CodePairingLink) async -> Result<T3CodeSnapshot, any Error> {
        let client = T3CodeClient()
        let tokenStore = T3CodeTokenStore()
        do {
            let (serverURL, bearerToken) = try await client.pair(with: link)
            try tokenStore.save(bearerToken)
            settings.app.t3Code.serverURL = serverURL.absoluteString
            if let label = link.label, !label.isEmpty,
               settings.app.t3Code.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                settings.app.t3Code.label = label
            }
            settings.app.t3Code.enabled = true
            t3Paired = true
            let snapshot = try await client.snapshot(serverURL: serverURL, bearerToken: bearerToken)
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }

    private func scanT3CodeQR() async -> Result<T3CodePairingLink, any Error> {
        let rawFallback = settings.app.t3Code.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = rawFallback.isEmpty ? T3CodeSettings.defaultServerURLString : rawFallback
        do {
            guard let link = try await QRCodeScanner.scanScreenForPairingLink(fallbackServerURL: fallback) else {
                return .failure(SuperdiveError.refused("No T3 Code pairing QR code is visible on screen. Open the pairing QR code in T3 Code and try again."))
            }
            return .success(link)
        } catch {
            return .failure(error)
        }
    }

    private func refreshT3CodeSnapshot() async -> Result<T3CodeSnapshot, any Error> {
        let tokenStore = T3CodeTokenStore()
        guard let bearerToken = tokenStore.load() else {
            t3Paired = false
            return .failure(SuperdiveError.refused("Superdive is not paired with T3 Code yet. Pair in Settings."))
        }
        let rawURL = settings.app.t3Code.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let serverURL = rawURL.isEmpty
            ? T3CodePairingLink.normalizeServerURL(T3CodeSettings.defaultServerURLString)
            : settings.app.t3Code.normalizedServerURL else {
            return .failure(SuperdiveError.refused("Enter a valid T3 Code server URL (e.g. \(T3CodeSettings.defaultServerURLString))."))
        }
        do {
            let snapshot = try await T3CodeClient().snapshot(serverURL: serverURL, bearerToken: bearerToken)
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }

    private func disconnectT3Code() {
        try? T3CodeTokenStore().delete()
        settings.app.t3Code.enabled = false
        t3Paired = false
    }

    // MARK: Speed

    private var settleQuietMilliseconds: Binding<Int> {
        Binding(get: {
            let duration = settings.service.settleQuietDuration
            let ms = Int((Double(duration.components.seconds) * 1000
                          + Double(duration.components.attoseconds) / 1e15).rounded())
            return min(max(ms, SpeedPreset.customSettleQuietRangeMs.lowerBound),
                       SpeedPreset.customSettleQuietRangeMs.upperBound)
        }, set: { ms in
            settings.setCustomSettleQuietDuration(.milliseconds(ms))
        })
    }

    private var speedSection: some View {
        Section {
            Picker("Speed preset", selection: $settings.service.speedPreset) {
                ForEach(SpeedPreset.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if settings.service.speedPreset == .custom {
                Stepper(value: settleQuietMilliseconds, in: SpeedPreset.customSettleQuietRangeMs, step: 5) {
                    LabeledContent("Settle quiet window", value: "\(settleQuietMilliseconds.wrappedValue) ms")
                }
            }
            Picker("Action speed", selection: $settings.app.actionSpeed) {
                ForEach(ActionSpeed.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Pointer", selection: $settings.app.agentPointer) {
                ForEach(AgentPointerStyle.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Speed")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(settings.service.resolvedSpeed(pilot: settings.pilot).summary(for: settings.service.brain))
                Text(settings.app.actionSpeed.detail)
                Text(settings.app.agentPointer.detail)
                Text("Applies to the next task")
            }
        }
    }

    private var jevSection: some View {
        LocalVisionSettingsSection(
            localVision: $settings.service.localVision,
            jevModel: $settings.service.jevModel,
            framesPerSecond: $settings.service.framesPerSecond,
            visionState: localVisionState,
            keys: keys,
            onDownloadModel: onDownloadVisionModel,
            onDownloadActiveProfile: onDownloadActiveVisionProfile,
            onCancelDownloads: onCancelVisionDownloads,
            onDeleteModel: onDeleteVisionModel,
            onWarmUp: onWarmUpVision,
            onDetectOllama: onDetectOllama,
            onOpenDownloadAssistant: onOpenVisionDownloadAssistant
        )
    }

    // MARK: Control

    private enum ApprovalChoice: Hashable {
        case explicit
        case countdown
        case automatic
    }

    private var approvalChoice: Binding<ApprovalChoice> {
        Binding(get: {
            switch settings.pilot.approval {
            case .explicit: .explicit
            case .countdown: .countdown
            case .automatic: .automatic
            }
        }, set: { choice in
            switch choice {
            case .explicit:
                settings.pilot.approval = .explicit
            case .countdown:
                let seconds: Int
                if case .countdown(let existing) = settings.pilot.approval {
                    seconds = existing
                } else {
                    seconds = ApprovalMode.defaultCountdownSeconds
                }
                settings.pilot.approval = .countdown(seconds: seconds)
            case .automatic:
                settings.pilot.approval = .automatic
            }
        })
    }

    private var countdownSeconds: Binding<Int> {
        Binding(get: {
            if case .countdown(let seconds) = settings.pilot.approval { return seconds }
            return ApprovalMode.defaultCountdownSeconds
        }, set: { settings.pilot.approval = .countdown(seconds: $0) })
    }

    private var approvalFooterText: String {
        switch settings.pilot.approval {
        case .explicit:
            "Superdive shows what it's about to do and waits for you. Return never approves."
        case .countdown:
            "Escape, Cancel or touching the mouse stops the countdown. Payments, new recipients, sensitive data, off-scope actions, deleting several files, Terminal, password managers and System Settings always ask."
        case .automatic:
            "Superdive acts immediately with no confirmation dialogs (including Terminal, Gmail, sending, deleting, and bringing background apps forward). Catastrophic shell wipes and macOS password prompts are still blocked."
        }
    }

    private var controlSection: some View {
        Section {
            Picker("Before sending, deleting, paying or posting", selection: approvalChoice) {
                Text("Ask me every time").tag(ApprovalChoice.explicit)
                Text("Count down, then go ahead").tag(ApprovalChoice.countdown)
                Text("Never ask (fully automatic)").tag(ApprovalChoice.automatic)
            }
            .pickerStyle(.radioGroup)
            if approvalChoice.wrappedValue == .countdown {
                Stepper(value: countdownSeconds, in: 3...30) {
                    LabeledContent("Countdown", value: "\(countdownSeconds.wrappedValue) s")
                }
            }
            Picker("Keep focus in Superdive", selection: $settings.pilot.keepFocus) {
                ForEach(KeepFocusMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("Automatic: type a correction while a task runs without pausing. Non-typing steps keep going while typing and key steps wait until you send or close the field. Off: opening the correction field pauses the task.")
            Toggle("Go on by itself after I let go of the mouse", isOn: $settings.app.autoResume)
                .help("Off: after you take over, Superdive waits for Resume. On: once you let go of the mouse and keyboard, the HUD counts down and Superdive looks at the screen again and goes on. Touching the mouse or keyboard during the countdown cancels it, and Superdive waits for Resume.")
            if settings.app.autoResume {
                Stepper(value: $settings.app.autoResumeSeconds, in: AutoResume.secondsRange) {
                    LabeledContent("After", value: "\(settings.app.autoResumeSeconds) s without input")
                }
            }
        } header: {
            Text("Staying in control")
        } footer: {
            Text(approvalFooterText)
        }
    }

    // MARK: Background mode

    /// Private clicks run only after a self-test against the fixture app: without it, the switch could do nothing.
    private static let canTestPrivateClicks = FixtureSelfTestRunner().hasFixture
    private static let privateClicksUnavailable = "Private event routing for clicks isn't available in this copy: it is "
        + "tested against a small test app first, which comes only with Superdive built from source."

    private var backgroundSection: some View {
        Section {
            Toggle("Work in the background when possible", isOn: $settings.pilot.backgroundModeEnabled)
                .help("Act in another app's window behind yours using Accessibility, so you keep your pointer and keyboard.")
            if Self.canTestPrivateClicks {
                Toggle("Use private event routing for clicks", isOn: $settings.pilot.allowPrivateBackgroundClicks)
                    .disabled(!settings.pilot.backgroundModeEnabled)
                    .help("Allow background clicks on native controls without Accessibility press, after a self-test passes (once per session).")
            } else {
                Text(Self.privateClicksUnavailable)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            AlwaysInFrontEditor(apps: $settings.pilot.alwaysInFrontApps)
        } header: {
            Text("Background mode")
        } footer: {
            Text("Off by default. Sensitive apps, games and Screen Sharing always stay in front. Steps that need the app in front (right-click, drag, hover, menus, or document shortcuts like Save and Undo) ask before bringing it forward.")
        }
    }

    private var listeningSection: some View {
        Section {
            LocalSpeechControls(settings: settings, speechState: speechState)
            Picker("Voice", selection: $settings.app.voiceMode) {
                ForEach(VoiceMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .help(voiceModeHelp)
            if settings.app.voiceMode == .openMic {
                Toggle("Ignore background & side talk", isOn: $settings.app.filterSideTalk)
                    .help("On: checks whether each open-mic sentence was addressed to Superdive before acting (filters room chatter, calls, and TV). Off: treats every spoken sentence as addressed to Superdive for zero ignored questions when working solo.")
            }
            Picker("Language", selection: $settings.app.voiceLanguage) {
                Text("Same as the Mac (\(VoiceRouting.languageCode(setting: "") ?? "auto"))").tag("")
                Text("Detect automatically").tag(VoiceRouting.autoLanguage)
                ForEach(VoiceRouting.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            .help("Telling ElevenLabs the language makes the first words come out right and commits sooner.")
            let isAutoLanguage = settings.app.voiceLanguage == VoiceRouting.autoLanguage
            Picker("Secondary language", selection: $settings.app.secondaryVoiceLanguage) {
                Text("None").tag("")
                ForEach(VoiceRouting.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            .disabled(isAutoLanguage)
            .help(
                isAutoLanguage
                    ? "Unavailable while Language is set to Detect automatically — Scribe v3 Live automatically enables multilingual mode across all languages."
                    : "Optional second language for mid-sentence code-switching. Picking e.g. Primary = Estonian and Secondary = English (or English + Estonian) restricts Scribe v3 Live strictly to those two languages for faster, cleaner code-switching."
            )
            Toggle("Listen to computer audio", isOn: $settings.app.listenToComputerAudio)
        } header: {
            Text("Listening")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let problem = computerAudioProblem(), !settings.app.listenToComputerAudio {
                    Text(problem).foregroundStyle(.red)
                }
                Text(voiceModeHelp)
                Text("Lets you say “reply to what she just said”. What the computer says is transcribed by ElevenLabs and kept in memory for 5 minutes only. Turning this off forgets it.")
            }
        }
    }

    private var voiceModeHelp: String {
        switch settings.app.voiceMode {
        case .openMic:
            settings.app.filterSideTalk
                ? "The mic stays open while you work. Only speech leaves the Mac, Superdive ignores what isn't said to it, and the mic closes after a minute of silence or when the screen locks."
                : "The mic stays open while you work and responds directly to every spoken sentence without side-talk filtering. The mic closes after a minute of silence or when the screen locks."
        case .wakePhrase:
            "The mic stays open, but only sentences that start with “Superdive” are acted on. Good for calls."
        case .pushToTalk:
            "Talk opens the mic for one request: press it again to send, or hold it while you speak and let go. Good for noisy rooms."
        }
    }

    // MARK: Voice replies & Subtitles

    private var voiceRepliesSection: some View {
        Section {
            Toggle("Floating subtitles", isOn: $settings.app.subtitlesEnabled)
                .help("Shows Superdive's responses at the bottom of the screen. Style them anytime by voice, e.g. “yellow subtitles on black”, “bigger subtitles”, or “suuremad subtiitrid”.")

            Toggle("Speak answers aloud (ElevenLabs)", isOn: $settings.app.voiceReply.enabled)
                .help("Speaks Superdive's answers aloud with ElevenLabs. Toggle anytime by voice (“turn on voice”, “mute voice”, “hääl sisse”, “hääl välja”), the HUD speaker button, or the menu bar.")

            Picker("Speech model", selection: $settings.app.voiceReply.modelID) {
                ForEach(VoiceModelPreset.all) { preset in
                    Text("\(preset.name) — \(preset.note)").tag(preset.id)
                }
                if VoiceModelPreset.find(id: settings.app.voiceReply.modelID) == nil {
                    Text("Custom (\(settings.app.voiceReply.effectiveModelID))").tag(settings.app.voiceReply.modelID)
                }
            }
            .help("Eleven v4 Turbo is the default with 90+ languages including Estonian and low latency.")

            let primaryLangCode = VoiceRouting.languageCode(setting: settings.app.voiceLanguage)
            let secondaryLangCode = VoiceRouting.secondaryLanguages(
                primarySetting: settings.app.voiceLanguage,
                secondarySetting: settings.app.secondaryVoiceLanguage
            ).first

            if let primaryLangCode {
                let primaryName = Self.languageDisplayName(for: primaryLangCode)
                languageVoiceControls(
                    title: "\(primaryName) voice (Primary)",
                    languageCode: primaryLangCode,
                    isPrimary: true
                )
            } else {
                Picker("Voice", selection: $settings.app.voiceReply.voiceID) {
                    ForEach(VoicePreset.curated) { preset in
                        Text("\(preset.name) — \(preset.note)").tag(preset.id)
                    }
                    if VoicePreset.find(id: settings.app.voiceReply.voiceID) == nil {
                        Text("Custom").tag(settings.app.voiceReply.voiceID)
                    }
                }

                LabeledContent("Voice ID") {
                    TextField(
                        "Voice ID",
                        text: $settings.app.voiceReply.voiceID,
                        prompt: Text(VoiceReplySettings.defaultVoiceID)
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .autocorrectionDisabled()
                    .accessibilityLabel("Custom ElevenLabs voice ID")
                }
                .help("Enter any custom ElevenLabs cloned or library voice ID, or choose a curated voice above.")
            }

            if let secondaryLangCode {
                let secondaryName = Self.languageDisplayName(for: secondaryLangCode)
                languageVoiceControls(
                    title: "\(secondaryName) voice (Secondary)",
                    languageCode: secondaryLangCode,
                    isPrimary: false
                )
            }

            LabeledContent("Speech speed") {
                HStack(spacing: 8) {
                    Slider(value: $settings.app.voiceReply.speed, in: VoiceReplySettings.speedRange, step: 0.05)
                        .accessibilityLabel("Speech speed")
                        .accessibilityValue(formattedSpeechSpeed)
                    Text(formattedSpeechSpeed)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 42, alignment: .trailing)
                }
            }

            HStack {
                Spacer()
                if let primaryLangCode, let secondaryLangCode {
                    Button("Test \(Self.languageDisplayName(for: primaryLangCode))") {
                        onTestVoice(primaryLangCode)
                    }
                    Button("Test \(Self.languageDisplayName(for: secondaryLangCode))") {
                        onTestVoice(secondaryLangCode)
                    }
                } else {
                    Button("Test voice") {
                        onTestVoice(primaryLangCode)
                    }
                }
            }
        } header: {
            Text("Voice replies & Subtitles")
        } footer: {
            Text("Subtitles follow your On-screen text colors and size. When a secondary language is selected, Superdive automatically picks the matching ElevenLabs voice for each reply. Spoken replies ignore background noise and self-echo while still stopping immediately on “stop”, “wait”, or clear speech.")
        }
    }

    private static func languageDisplayName(for code: String) -> String {
        if let match = VoiceRouting.languages.first(where: { $0.code.caseInsensitiveCompare(code) == .orderedSame }) {
            return match.name
        }
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code.uppercased()
    }

    private func voiceIDBinding(for languageCode: String, isPrimary: Bool) -> Binding<String> {
        Binding(
            get: {
                if let override = settings.app.voiceReply.customVoiceID(for: languageCode) {
                    return override
                }
                return isPrimary ? settings.app.voiceReply.voiceID : ""
            },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.app.voiceReply.setVoiceID(trimmed.isEmpty ? nil : trimmed, for: languageCode)
                if isPrimary, !trimmed.isEmpty {
                    settings.app.voiceReply.voiceID = trimmed
                }
            }
        )
    }

    @ViewBuilder
    private func languageVoiceControls(title: String, languageCode: String, isPrimary: Bool) -> some View {
        let binding = voiceIDBinding(for: languageCode, isPrimary: isPrimary)
        let current = binding.wrappedValue
        Picker(title, selection: binding) {
            if !isPrimary {
                Text("Same as primary voice").tag("")
            }
            ForEach(VoicePreset.curated) { preset in
                Text("\(preset.name) — \(preset.note)").tag(preset.id)
            }
            if !current.isEmpty && VoicePreset.find(id: current) == nil {
                Text("Custom (\(current.prefix(10))…)").tag(current)
            }
        }

        LabeledContent("\(Self.languageDisplayName(for: languageCode)) Voice ID") {
            TextField(
                "Voice ID",
                text: binding,
                prompt: Text(isPrimary ? VoiceReplySettings.defaultVoiceID : "Paste custom ElevenLabs voice ID")
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospaced())
            .autocorrectionDisabled()
            .accessibilityLabel("\(Self.languageDisplayName(for: languageCode)) ElevenLabs voice ID")
        }
        .help("Choose a curated ElevenLabs voice or paste any custom cloned/library voice ID for \(Self.languageDisplayName(for: languageCode)) replies.")
    }

    private var formattedSpeechSpeed: String {
        let speed = settings.app.voiceReply.clampedSpeed
        let hundredths = Int((speed * 100).rounded())
        if hundredths % 10 == 0 {
            return String(format: "%.1f×", Double(hundredths) / 100)
        }
        return String(format: "%.2f×", Double(hundredths) / 100)
    }

    // MARK: Sound triggers

    private var soundTriggersSection: some View {
        Section {
            Toggle("Listen for sound triggers (on-device)", isOn: $settings.soundTriggers.soundTriggersEnabled)
                .help("Runs Apple's on-device SoundAnalysis classifier on the session mic. Off by default (zero CPU).")

            if settings.soundTriggers.standingRules.isEmpty {
                Text("No standing rules yet. Add one below, or say “when I snap, send the draft”.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach($settings.soundTriggers.standingRules) { $rule in
                    StandingRuleRow(rule: $rule) {
                        removeStandingRule(id: rule.id)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Picker("New rule sound", selection: $newRuleSound) {
                        ForEach(SoundKind.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    .accessibilityLabel("Sound for new standing rule")

                    TextField("App filter", text: $newRuleApp, prompt: Text("Any app (e.g. Mail)"))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("App filter for new standing rule")

                    Button("Add rule", action: addStandingRule)
                        .disabled(newRuleCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                TextField("Command", text: $newRuleCommand, prompt: Text("Command to run (e.g. send the draft)"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Command for new standing rule")
                    .onSubmit(addStandingRule)
            }
            .padding(.vertical, 2)
        } header: {
            Text("Sound triggers")
        } footer: {
            Text("Runs Apple's on-device SoundAnalysis classifier while the session mic is open; uses zero CPU when off or with no enabled rules. Suppressed while you speak, type, or speakers play. Triggered commands always go through Superdive's normal safety guard and review card.")
        }
    }

    private func addStandingRule() {
        let trimmedCommand = newRuleCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else { return }
        let rule = StandingRule(
            sound: newRuleSound,
            command: trimmedCommand,
            appFilter: StandingRule.normalizedFilter(newRuleApp)
        )
        settings.soundTriggers.standingRules.append(rule)
        newRuleCommand = ""
        newRuleApp = ""
    }

    private func removeStandingRule(id: UUID) {
        settings.soundTriggers.standingRules.removeAll { $0.id == id }
    }

    private var onScreenTextSection: some View {
        let style = settings.app.textStyle
        let resolved = style.resolved()
        let rawRatio = style.contrastRatio
        return Section {
            // Live preview of reply text and overlay callout label.
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Preview")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    let ok = style.meetsContrastRequirement
                    Label(
                        ok ? "Contrast \(WCAGContrast.formatted(rawRatio)) · WCAG AA"
                           : "Contrast \(WCAGContrast.formatted(rawRatio)) (< 4.5:1; adjusted)",
                        systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(ok ? Color.green : Color.orange)
                }
                OnScreenTextPreview(style: style, resolved: resolved)
                if !style.meetsContrastRequirement {
                    HStack {
                        Text("Selected colors have too little contrast; on-screen text adjusts to stay readable.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Fix contrast") {
                            settings.app.textStyle = settings.app.textStyle.ensuringReadableContrast()
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.vertical, 2)

            LabeledContent("Text color") {
                HStack(spacing: 8) {
                    Menu(style.textColor?.displayName.capitalized ?? "Default") {
                        Button("Default") { settings.app.textStyle.textColor = nil }
                        Divider()
                        ForEach(StyleColor.textPresets, id: \.self) { preset in
                            Button(preset.displayName.capitalized) { settings.app.textStyle.textColor = preset }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Text color preset")
                    ColorPicker("Custom text color", selection: textColorBinding, supportsOpacity: false)
                        .labelsHidden()
                        .accessibilityLabel("Custom text color")
                }
            }

            LabeledContent("Background") {
                HStack(spacing: 8) {
                    Menu(style.backgroundColor?.displayName.capitalized ?? "Default (glass)") {
                        Button("Default (glass)") { settings.app.textStyle.backgroundColor = nil }
                        Divider()
                        ForEach(StyleColor.backgroundPresets, id: \.self) { preset in
                            Button(preset.displayName.capitalized) { settings.app.textStyle.backgroundColor = preset }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Background color preset")
                    ColorPicker("Custom background color", selection: backgroundColorBinding, supportsOpacity: false)
                        .labelsHidden()
                        .accessibilityLabel("Custom background color")
                }
            }

            LabeledContent("Text size") {
                HStack(spacing: 8) {
                    Menu(textSizePresetLabel) {
                        ForEach(TextSizePreset.allCases, id: \.self) { preset in
                            Button(preset.label) { settings.app.textStyle.fontSize = preset.points }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Text size preset")
                    Stepper(value: fontSizeBinding, in: OnScreenTextStyle.minFontSize...OnScreenTextStyle.maxFontSize, step: 1) {
                        Text(style.fontSize.map { "\(Int($0.rounded())) pt" } ?? "Default")
                            .monospacedDigit()
                            .frame(minWidth: 52, alignment: .trailing)
                    }
                    .accessibilityLabel("Text size in points")
                }
            }

            HStack {
                Spacer()
                Button("Reset style") { settings.resetTextStyle() }
                    .buttonStyle(.glass)
                    .disabled(style.isDefault)
            }
        } header: {
            Text("On-screen text")
        } footer: {
            Text("Colours and size for Superdive's replies and on-screen callouts (checked for at least 4.5:1 WCAG AA contrast). You can also ask by voice or typing, e.g. “make the text yellow on black”, “make the text bigger”, or “reset text style”.")
        }
    }

    private var textColorBinding: Binding<Color> {
        Binding(
            get: { settings.app.textStyle.effectiveTextColor.swiftUIColor },
            set: { color in
                if let parsed = StyleColor(swiftUIColor: color) {
                    settings.app.textStyle.textColor = parsed
                }
            }
        )
    }

    private var backgroundColorBinding: Binding<Color> {
        Binding(
            get: { settings.app.textStyle.effectiveBackground.swiftUIColor },
            set: { color in
                if let parsed = StyleColor(swiftUIColor: color) {
                    settings.app.textStyle.backgroundColor = parsed
                }
            }
        )
    }

    private var fontSizeBinding: Binding<Double> {
        Binding(
            get: { settings.app.textStyle.fontSize ?? OnScreenTextStyle.defaultStepBaseFontSize },
            set: { settings.app.textStyle.fontSize = OnScreenTextStyle.clampFontSize($0) }
        )
    }

    private var textSizePresetLabel: String {
        guard let size = settings.app.textStyle.fontSize else { return TextSizePreset.regular.label }
        if let preset = TextSizePreset.allCases.first(where: { $0.points == size }) { return preset.label }
        return "\(Int(size.rounded())) pt"
    }

    private var shortcutsSection: some View {
        Section("Shortcuts") {
            LabeledContent("Talk") {
                ShortcutRecorder(title: "Talk", shortcut: $settings.app.talkShortcut,
                                 problem: { shortcutProblem($0, .talk) }, onRecording: recordingShortcut)
            }
            LabeledContent("Type") {
                ShortcutRecorder(title: "Type", shortcut: $settings.app.typeShortcut,
                                 problem: { shortcutProblem($0, .type) }, onRecording: recordingShortcut)
            }
            LabeledContent("Dictate") {
                ShortcutRecorder(title: "Dictate", shortcut: $settings.app.dictateShortcut,
                                 problem: { shortcutProblem($0, .dictate) }, onRecording: recordingShortcut)
            }
            Text(SetupCopy.shortcutRoles)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var appSection: some View {
        Section {
            Toggle("Show in Dock", isOn: $settings.app.showInDock)
        } header: {
            Text("Dock")
        } footer: {
            Text("Click the Dock icon to start talking. Its menu has Talk, Type, Send Feedback… and Settings. Off, Superdive lives in the menu bar only.")
        }
    }
}

/// Settings › Updates: the version, the two switches and a look right now.
struct UpdatesSection: View {
    @Bindable var updater: Updater

    var body: some View {
        Section {
            LabeledContent("Version") {
                HStack(spacing: 8) {
                    Text("\(Updater.version) (\(Updater.build))").monospacedDigit()
                    if let notes = UpdateCopy.releaseNotes(for: Updater.version) { Link("What's new", destination: notes) }
                }
            }
            Toggle("Look for new versions", isOn: $updater.checksAutomatically)
            Toggle("Install them automatically", isOn: $updater.installsAutomatically)
                .disabled(!updater.checksAutomatically)
            Button(UpdateCopy.menuTitle(ready: updater.ready, available: updater.available)) { updater.checkOrInstall() }
        } header: {
            Text("Updates")
        } footer: {
            Text(UpdateCopy.footer)
        }
    }
}

/// A text field with a menu of suggested values. Free text stays allowed.
struct SuggestedField: View {
    let title: String
    @Binding var text: String
    let suggestions: [String]

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, text: $text, prompt: Text(suggestions.first ?? ""))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 180)
                    .accessibilityLabel(title)
                Menu {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button(suggestion) { text = suggestion }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Suggested \(title.lowercased())s")
            }
        }
    }
}

/// The Pilot's thresholds and limits.
struct ThresholdsView: View {
    @Bindable var settings: SettingsStore
    /// The slow-typing list as typed: written back as bundle IDs on every change, never rewritten while typing.
    @State private var slowTyping = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ThresholdSlider(title: "Act when the target is visible at", value: $settings.pilot.visibleThreshold)
            ThresholdSlider(title: "Act when the box confidence is at", value: $settings.pilot.boxConfidence)
            ThresholdSlider(title: "Act when the screen is ready at", value: $settings.pilot.readyThreshold)
            ThresholdSlider(title: "A step is done at", value: $settings.pilot.doneThreshold)
            ThresholdSlider(title: "A step is clearly not done below", value: $settings.pilot.notDoneThreshold)
            ThresholdSlider(title: "Ask before steps whose risk is at least", value: $settings.pilot.riskThreshold)
            ThresholdSlider(title: "Skip the Brain when the route is at", value: $settings.pilot.routeThreshold)
            ThresholdSlider(title: "… and “one action only” is at", value: $settings.pilot.singleThreshold)
            Stepper(value: $settings.pilot.maxSteps, in: 1...300, step: 5) {
                LabeledContent("Step budget", value: "\(settings.pilot.maxSteps)")
            }
            Stepper(value: timeLimit, in: 30...1800, step: 30) {
                LabeledContent("Time limit", value: "\(timeLimit.wrappedValue) s")
            }
            Stepper(value: $settings.pilot.maxReplans, in: 0...15) {
                LabeledContent("Re-plans", value: "\(settings.pilot.maxReplans)")
            }
            Stepper(value: $settings.pilot.maxTurns, in: 1...50) {
                LabeledContent("Brain turns", value: "\(settings.pilot.maxTurns)")
            }
            .help("Brain turns per task, counting the first plan, re-plans and continuations.")
            LabeledContent("Type slowly in") {
                TextField("Bundle IDs", text: $slowTyping, prompt: Text("com.example.app, …"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Apps to type slowly in")
                    .onAppear { slowTyping = settings.pilot.slowTypingApps.joined(separator: ", ") }
                    .onChange(of: slowTyping) { _, text in settings.pilot.slowTypingApps = Self.bundleIDs(in: text) }
            }
            .help("Apps that drop characters typed at full speed get one character every 20 ms.")
            Button("Reset to defaults") { settings.resetThresholds() }
        }
        .padding(.vertical, 4)
    }

    private var timeLimit: Binding<Int> {
        Binding(get: { Int(settings.pilot.timeLimit.components.seconds) },
                set: { settings.pilot.timeLimit = .seconds($0) })
    }

    /// The bundle IDs in `text`, separated by commas or spaces.
    static func bundleIDs(in text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
}

struct ThresholdSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(value.formatted(.number.precision(.fractionLength(2)))).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            Slider(value: $value, in: 0...1, step: 0.05)
                .accessibilityLabel(title)
                .accessibilityValue(value.formatted(.number.precision(.fractionLength(2))))
        }
    }
}

/// One editable standing sound-trigger rule row in Settings.
private struct StandingRuleRow: View {
    @Binding var rule: StandingRule
    let onDelete: () -> Void

    private static let presetConfidences: [Double] = [0.75, 0.80, 0.85, 0.90, 0.95]

    private var confidenceOptions: [Double] {
        let current = (rule.minConfidence * 100).rounded() / 100
        if Self.presetConfidences.contains(where: { abs($0 - current) < 0.001 }) {
            return Self.presetConfidences
        }
        return (Self.presetConfidences + [current]).sorted()
    }

    private var confidenceBinding: Binding<Double> {
        Binding(
            get: {
                let current = (rule.minConfidence * 100).rounded() / 100
                return Self.presetConfidences.first { abs($0 - current) < 0.001 } ?? current
            },
            set: { rule.minConfidence = StandingRule.clampedConfidence($0) }
        )
    }

    private var appFilterBinding: Binding<String> {
        Binding(
            get: { rule.appFilter ?? "" },
            set: { rule.appFilter = StandingRule.normalizedFilter($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("", isOn: $rule.isEnabled)
                    .labelsHidden()
                    .accessibilityLabel("Enable \(rule.sound.label) rule")

                Picker("Sound", selection: $rule.sound) {
                    ForEach(SoundKind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .frame(width: 120)
                .accessibilityLabel("Trigger sound")

                TextField("App filter", text: appFilterBinding, prompt: Text("Any app"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("App filter for \(rule.sound.label)")

                Picker("Minimum confidence", selection: confidenceBinding) {
                    ForEach(confidenceOptions, id: \.self) { level in
                        Text("\(Int((level * 100).rounded()))%").tag(level)
                    }
                }
                .labelsHidden()
                .frame(width: 68)
                .accessibilityLabel("Minimum confidence for \(rule.sound.label)")
                .help("Minimum on-device classifier confidence required to trigger this rule")

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete \(rule.sound.label) rule")
            }

            HStack(spacing: 8) {
                Text("Run")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .trailing)

                TextField("Command", text: $rule.command, prompt: Text("send the draft"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Command for \(rule.sound.label)")
            }
        }
        .padding(.vertical, 2)
    }
}

/// Live preview of on-screen replies and overlay callouts: renders a genuine atmospheric mesh backdrop behind
/// macOS 26 Liquid Glass pills when Default (glass) is active, or the selected solid background when customized.
private struct OnScreenTextPreview: View {
    let style: OnScreenTextStyle
    let resolved: OnScreenTextStyle.Resolved
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let strong = contrast == .increased
        let outerShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        if style.backgroundColor == nil {
            GlassEffectContainer(spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        Circle()
                            .fill(resolved.textColor.swiftUIColor.opacity(0.85))
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text("Here is the answer shown on screen.")
                            .font(.system(size: CGFloat(resolved.fontSize), weight: .medium))
                            .foregroundStyle(resolved.textColor.swiftUIColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassEffect(
                        .regular.tint(HUDColor.tint.opacity(strong ? 0.90 : 0.58)),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(strong ? 0.65 : 0.24),
                                        Color.white.opacity(strong ? 0.45 : 0.06),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: strong ? 1.25 : 0.75
                            )
                    )

                    Text("Click Export…")
                        .font(.system(size: CGFloat(resolved.fontSize), weight: .medium))
                        .foregroundStyle(resolved.textColor.swiftUIColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .glassEffect(
                            .regular.tint(HUDColor.tint.opacity(strong ? 0.92 : 0.64)),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(HUDColor.warn.opacity(strong ? 1.0 : 0.72), lineWidth: strong ? 1.5 : 1)
                        )
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { atmosphericBackdrop }
            .clipShape(outerShape)
            .overlay(
                outerShape.strokeBorder(
                    Color.white.opacity(strong ? 0.45 : 0.14),
                    lineWidth: strong ? 1 : 0.75
                )
            )
            .environment(\.colorScheme, .dark)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Here is the answer shown on screen.")
                    .font(.system(size: CGFloat(resolved.fontSize)))
                    .foregroundStyle(resolved.textColor.swiftUIColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Click Export…")
                    .font(.system(size: CGFloat(resolved.fontSize), weight: .medium))
                    .foregroundStyle(resolved.textColor.swiftUIColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(resolved.effectiveBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(HUDColor.warn.opacity(strong ? 1.0 : 0.72), lineWidth: strong ? 1.5 : 1)
                    )
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(outerShape.fill(resolved.effectiveBackground.swiftUIColor))
            .overlay(
                outerShape.strokeBorder(
                    Color.secondary.opacity(strong ? 0.5 : 0.25),
                    lineWidth: 1
                )
            )
        }
    }

    private var atmosphericBackdrop: some View {
        MeshGradient(
            width: 3,
            height: 3,
            points: [
                SIMD2<Float>(0.0, 0.0), SIMD2<Float>(0.5, 0.0), SIMD2<Float>(1.0, 0.0),
                SIMD2<Float>(0.0, 0.5), SIMD2<Float>(0.55, 0.45), SIMD2<Float>(1.0, 0.5),
                SIMD2<Float>(0.0, 1.0), SIMD2<Float>(0.5, 1.0), SIMD2<Float>(1.0, 1.0),
            ],
            colors: [
                Color(.sRGB, red: 0.17, green: 0.16, blue: 0.24),
                Color(.sRGB, red: 0.30, green: 0.22, blue: 0.19),
                Color(.sRGB, red: 0.14, green: 0.21, blue: 0.30),
                Color(.sRGB, red: 0.22, green: 0.27, blue: 0.37),
                Color(.sRGB, red: 0.38, green: 0.29, blue: 0.24),
                Color(.sRGB, red: 0.19, green: 0.30, blue: 0.39),
                Color(.sRGB, red: 0.11, green: 0.13, blue: 0.19),
                Color(.sRGB, red: 0.18, green: 0.25, blue: 0.33),
                Color(.sRGB, red: 0.26, green: 0.20, blue: 0.23),
            ]
        )
    }
}

/// User-editable list of bundle IDs or app names that always run in front even when background mode is on.
struct AlwaysInFrontEditor: View {
    @Binding var apps: [String]
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Always in front") {
                HStack(spacing: 6) {
                    TextField("App name or bundle ID", text: $draft, prompt: Text("e.g. Safari or com.example.app"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addDraft)
                        .accessibilityLabel("Always in front app name or bundle ID")
                    Button("Add", action: addDraft)
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .help("Bundle IDs or app names that always run in front, even with background mode enabled.")
            if !apps.isEmpty {
                GlassEffectContainer(spacing: 6) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(apps, id: \.self) { app in
                            HStack(spacing: 8) {
                                Image(systemName: "macwindow")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                Text(app)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Button {
                                    apps = AlwaysInFrontList.removing(app, from: apps)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(app)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .glassEffect(
                                .regular.tint(Color.accentColor.opacity(0.06)),
                                in: .capsule
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(
                                        Color.primary.opacity(contrast == .increased ? 0.34 : 0.08),
                                        lineWidth: contrast == .increased ? 1 : 0.5
                                    )
                            )
                        }
                    }
                }
            }
        }
    }

    private func addDraft() {
        let updated = AlwaysInFrontList.adding(draft, to: apps)
        apps = updated
        draft = ""
    }
}
