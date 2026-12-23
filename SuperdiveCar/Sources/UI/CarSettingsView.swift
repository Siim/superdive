import SuperdiveCore
import SwiftUI
import UIKit

/// Native grouped Settings form for pairing Mac Superdive and T3 Code, storing the ElevenLabs
/// Keychain API key, choosing multilingual voice & TTS preferences, and customizing subtitles.
struct CarSettingsView: View {
    let controller: CarAppController

    private enum QRScanTarget: String, Identifiable {
        case mac
        case t3Code

        var id: String { rawValue }

        var title: String {
            switch self {
            case .mac: "Scan Mac QR"
            case .t3Code: "Scan T3 Code QR"
            }
        }

        var subtitle: String {
            switch self {
            case .mac: "Point at the QR code in Mac Superdive → Settings → CarPlay & iPhone Remote."
            case .t3Code: "Point at the pairing QR code shown by your T3 Code server."
            }
        }

        var placeholder: String {
            switch self {
            case .mac: "superdive://pair?url=…&token=…"
            case .t3Code: "t3code://pair?url=…&token=…"
            }
        }
    }

    @State private var macPairingInput = ""
    @State private var macBusy = false
    @State private var macFeedback: String?
    @State private var macFeedbackIsError = false

    @State private var t3PairingInput = ""
    @State private var t3Busy = false
    @State private var t3Feedback: String?
    @State private var t3FeedbackIsError = false

    @State private var elevenLabsKeyInput = ""
    @State private var keyFeedback: String?
    @State private var keyRevision = 0

    @State private var activeScanner: QRScanTarget?

    var body: some View {
        NavigationStack {
            Form {
                macRemoteSection
                t3CodeSection
                elevenLabsKeySection
                languageAndVoiceSection
                subtitlesStyleSection
            }
            .navigationTitle("Settings")
            .sheet(item: $activeScanner) { target in
                CameraQRScannerView(
                    title: target.title,
                    subtitle: target.subtitle,
                    placeholder: target.placeholder
                ) { code in
                    handleScannedQR(code, for: target)
                }
            }
        }
    }

    // MARK: - 1. Mac Superdive Remote

    private var macRemoteSection: some View {
        Section {
            LabeledContent("Status") {
                connectionBadge(
                    connected: controller.macConnected,
                    paired: controller.isMacPaired
                )
            }

            if controller.isMacPaired {
                let serverLabel = controller.macStatus?.machineName.isEmpty == false
                    ? (controller.macStatus?.machineName ?? "")
                    : controller.settings.macRemote.label
                if !serverLabel.isEmpty {
                    LabeledContent("Mac", value: serverLabel)
                }
                if !controller.settings.macRemote.serverURL.isEmpty {
                    LabeledContent("Endpoint") {
                        Text(controller.settings.macRemote.serverURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            TextField("superdive://pair?url=…&token=…", text: $macPairingInput)
                .font(.callout.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit { pairMacFromInput() }

            HStack(spacing: 12) {
                Button {
                    pairMacFromInput()
                } label: {
                    if macBusy {
                        ProgressView()
                    } else {
                        Text("Pair")
                            .fontWeight(.semibold)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(macBusy || macPairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    activeScanner = .mac
                } label: {
                    Label("Scan Mac QR", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.bordered)
                .disabled(macBusy)
            }

            if let message = macFeedback ?? controller.macError, !message.isEmpty {
                feedbackRow(
                    text: message,
                    isError: macFeedback != nil ? macFeedbackIsError : true
                )
            }

            if controller.isMacPaired {
                HStack {
                    Button {
                        testAndRefreshMac()
                    } label: {
                        Label("Test & Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(macBusy)

                    Spacer()

                    Button("Disconnect", role: .destructive) {
                        macFeedback = nil
                        controller.disconnectMacRemote()
                    }
                    .disabled(macBusy)
                }
            }
        } header: {
            Text("Mac Superdive Remote")
        } footer: {
            Text("Scan the QR code from Mac Superdive Settings over local Wi-Fi or Tailscale. Bearer tokens are stored strictly in iOS Keychain.")
        }
    }

    // MARK: - 2. T3 Code

    private var t3CodeSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 8) {
                    connectionBadge(
                        connected: controller.t3Connected,
                        paired: controller.isT3Paired
                    )
                    if controller.isT3Paired {
                        Text("\(controller.t3Snapshot.threads.count) threads")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if controller.isT3Paired, !controller.settings.t3Code.serverURL.isEmpty {
                LabeledContent("Server") {
                    Text(controller.settings.t3Code.serverURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            TextField("t3code://pair?… or http://…/pair#token=…", text: $t3PairingInput)
                .font(.callout.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit { pairT3FromInput() }

            HStack(spacing: 12) {
                Button {
                    pairT3FromInput()
                } label: {
                    if t3Busy {
                        ProgressView()
                    } else {
                        Text("Pair")
                            .fontWeight(.semibold)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(t3Busy || t3PairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    activeScanner = .t3Code
                } label: {
                    Label("Scan T3 Code QR", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.bordered)
                .disabled(t3Busy)
            }

            if let message = t3Feedback ?? controller.t3Error, !message.isEmpty {
                feedbackRow(
                    text: message,
                    isError: t3Feedback != nil ? t3FeedbackIsError : true
                )
            }

            if controller.isT3Paired {
                Picker("Default Project", selection: defaultProjectBinding) {
                    Text("Automatic").tag("")
                    ForEach(controller.t3Snapshot.projects) { project in
                        Text(project.name).tag(project.id)
                    }
                    if let saved = controller.settings.t3Code.defaultProjectID,
                       !saved.isEmpty,
                       !controller.t3Snapshot.projects.contains(where: { $0.id == saved }) {
                        Text(saved).tag(saved)
                    }
                }

                Picker("Default Thread", selection: defaultThreadBinding) {
                    Text("Most Recent").tag("")
                    ForEach(filteredT3Threads) { thread in
                        Text(thread.title).tag(thread.id)
                    }
                    if let saved = controller.settings.t3Code.defaultThreadID,
                       !saved.isEmpty,
                       !filteredT3Threads.contains(where: { $0.id == saved }) {
                        Text(saved).tag(saved)
                    }
                }

                HStack {
                    Button {
                        refreshT3()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(t3Busy)

                    Spacer()

                    Button("Disconnect", role: .destructive) {
                        t3Feedback = nil
                        controller.disconnectT3Code()
                    }
                    .disabled(t3Busy)
                }
            }
        } header: {
            Text("T3 Code")
        } footer: {
            Text("Pair directly with your T3 Code server to check threads, send voice prompts, and interrupt runs straight from your car.")
        }
    }

    // MARK: - 3. ElevenLabs API Key

    private var elevenLabsKeySection: some View {
        Section {
            LabeledContent("API Key Status") {
                HStack(spacing: 5) {
                    Image(systemName: hasElevenLabsKey ? "checkmark.seal.fill" : "exclamationmark.circle.fill")
                    Text(hasElevenLabsKey ? "Saved" : "Missing")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(hasElevenLabsKey ? Color.green : Color.orange)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill((hasElevenLabsKey ? Color.green : Color.orange).opacity(0.14))
                )
                .fixedSize()
            }

            SecureField("Paste ElevenLabs API key (sk_…)", text: $elevenLabsKeyInput)
                .font(.callout.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { saveElevenLabsKey() }

            HStack {
                Button("Save Key") {
                    saveElevenLabsKey()
                }
                .buttonStyle(.borderedProminent)
                .disabled(elevenLabsKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()

                Button("Clear", role: .destructive) {
                    clearElevenLabsKey()
                }
                .disabled(!hasElevenLabsKey)
            }

            if let keyFeedback {
                feedbackRow(text: keyFeedback, isError: false)
            }
        } header: {
            Text("ElevenLabs API Key")
        } footer: {
            Text("Saved strictly in iOS Keychain. Powers both ElevenLabs Scribe v3 Live multilingual speech-to-text and Eleven v4 Turbo spoken replies.")
        }
    }

    // MARK: - 4. Language & Spoken Replies

    private var languageAndVoiceSection: some View {
        Section {
            Picker("Primary Language", selection: settingBinding(\.voiceLanguage)) {
                Text("Detect automatically (Multilingual)").tag(CarLanguageOption.auto)
                ForEach(CarLanguageOption.all) { option in
                    Text(option.name).tag(option.code)
                }
            }

            Picker("Secondary Language", selection: settingBinding(\.secondaryVoiceLanguage)) {
                Text("None").tag("")
                ForEach(CarLanguageOption.all) { option in
                    Text(option.name).tag(option.code)
                }
            }

            Toggle("Speak answers aloud", isOn: settingBinding(\.voiceReply.enabled))

            Picker("Speech Model", selection: settingBinding(\.voiceReply.modelID)) {
                ForEach(VoiceModelPreset.all) { preset in
                    Text(preset.name).tag(preset.id)
                }
                if VoiceModelPreset.find(id: controller.settings.voiceReply.modelID) == nil {
                    Text("Custom (\(controller.settings.voiceReply.effectiveModelID))")
                        .tag(controller.settings.voiceReply.modelID)
                }
            }

            Picker("Voice", selection: settingBinding(\.voiceReply.voiceID)) {
                ForEach(VoicePreset.curated) { preset in
                    Text("\(preset.name) — \(preset.note)").tag(preset.id)
                }
                if VoicePreset.find(id: controller.settings.voiceReply.voiceID) == nil {
                    Text("Custom Voice").tag(controller.settings.voiceReply.voiceID)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Speech Speed")
                    Spacer()
                    Text(formattedSpeechSpeed)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: settingBinding(\.voiceReply.speed),
                    in: VoiceReplySettings.speedRange,
                    step: 0.05
                )
                .accessibilityLabel("Speech speed")
                .accessibilityValue(formattedSpeechSpeed)
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await controller.testVoice() }
            } label: {
                Label("Test Voice", systemImage: "waveform.and.mic")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .disabled(!hasElevenLabsKey)
        } header: {
            Text("Language & Spoken Replies")
        } footer: {
            Text("Choose “Detect automatically (Multilingual)” for seamless Estonian, English, and multi-language voice switching, or pin a primary and secondary language. Eleven v4 Turbo supports 90+ languages including Estonian.")
        }
    }

    // MARK: - 5. Subtitles Style

    private var subtitlesStyleSection: some View {
        let style = controller.settings.textStyle
        let resolved = style.resolved(
            defaultBackground: OnScreenTextStyle.defaultOverlayBackground,
            defaultFontSize: OnScreenTextStyle.defaultSubtitleFontSize
        )
        let rawRatio = style.contrastRatio
        let meetsAA = style.meetsContrastRequirement

        return Section {
            Toggle("Show subtitles", isOn: settingBinding(\.subtitlesEnabled))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Live Preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Label(
                        meetsAA
                            ? "\(WCAGContrast.formatted(rawRatio)) · AA"
                            : "\(WCAGContrast.formatted(rawRatio)) (auto-adjusted)",
                        systemImage: meetsAA ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(meetsAA ? Color.green : Color.orange)
                }

                Text("Yellow on black, ready for the road.")
                    .font(.system(size: min(CGFloat(style.subtitleFontSize), 30), weight: .medium))
                    .foregroundStyle(resolved.textColor.swiftUIColor)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(resolved.effectiveBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(resolved.textColor.swiftUIColor.opacity(0.22), lineWidth: 1)
                    )

                if !meetsAA {
                    Button("Fix Contrast Automatically") {
                        controller.settings.textStyle = controller.settings.textStyle.ensuringReadableContrast()
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            .padding(.vertical, 4)

            LabeledContent("Text Color") {
                HStack(spacing: 10) {
                    Menu(style.textColor?.displayName.capitalized ?? "Default") {
                        Button("Default") {
                            controller.settings.textStyle.textColor = nil
                        }
                        Divider()
                        ForEach(StyleColor.textPresets, id: \.self) { preset in
                            Button(preset.displayName.capitalized) {
                                controller.settings.textStyle.textColor = preset
                            }
                        }
                    }

                    ColorPicker("Custom text color", selection: textColorBinding, supportsOpacity: false)
                        .labelsHidden()
                }
            }

            LabeledContent("Background") {
                HStack(spacing: 10) {
                    Menu(style.backgroundColor?.displayName.capitalized ?? "Default (Glass)") {
                        Button("Default (Glass)") {
                            controller.settings.textStyle.backgroundColor = nil
                        }
                        Divider()
                        ForEach(StyleColor.backgroundPresets, id: \.self) { preset in
                            Button(preset.displayName.capitalized) {
                                controller.settings.textStyle.backgroundColor = preset
                            }
                        }
                    }

                    ColorPicker("Custom background color", selection: backgroundColorBinding, supportsOpacity: false)
                        .labelsHidden()
                }
            }

            Stepper(
                value: fontSizeBinding,
                in: OnScreenTextStyle.minFontSize...OnScreenTextStyle.maxFontSize,
                step: 1
            ) {
                HStack {
                    Text("Font Size")
                    Spacer()
                    Text("\(Int(style.subtitleFontSize.rounded())) pt")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Button("Reset Subtitle Style", role: .destructive) {
                controller.settings.resetTextStyle()
            }
            .disabled(style.isDefault)
        } header: {
            Text("Subtitles Style")
        } footer: {
            Text("Voice restyling like “yellow subtitles on black”, “bigger subtitles”, or “suuremad subtiitrid” updates these colors and size live.")
        }
    }

    // MARK: - Shared Subviews

    private func connectionBadge(connected: Bool, paired: Bool) -> some View {
        let label: String
        let symbol: String
        let color: Color
        if connected {
            label = "Connected"
            symbol = "checkmark.circle.fill"
            color = .green
        } else if paired {
            label = "Paired"
            symbol = "link.circle.fill"
            color = .orange
        } else {
            label = "Not Connected"
            symbol = "circle"
            color = .secondary
        }

        return HStack(spacing: 5) {
            Image(systemName: symbol)
            Text(label)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
        .fixedSize()
    }

    private func feedbackRow(text: String, isError: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? Color.red : Color.green)
            Text(text)
                .font(.footnote)
                .foregroundStyle(isError ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Bindings & Formatting

    private func settingBinding<T>(_ keyPath: ReferenceWritableKeyPath<CarSettingsStore, T>) -> Binding<T> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { controller.settings[keyPath: keyPath] = $0 }
        )
    }

    private var filteredT3Threads: [T3CodeThread] {
        let all = controller.t3Snapshot.threads
        guard let projectID = controller.settings.t3Code.defaultProjectID, !projectID.isEmpty else {
            return all
        }
        let matching = all.filter { $0.projectId == projectID }
        return matching.isEmpty ? all : matching
    }

    private var defaultProjectBinding: Binding<String> {
        Binding(
            get: { controller.settings.t3Code.defaultProjectID ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                controller.settings.t3Code.defaultProjectID = trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    private var defaultThreadBinding: Binding<String> {
        Binding(
            get: { controller.settings.t3Code.defaultThreadID ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                controller.settings.t3Code.defaultThreadID = trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    private var textColorBinding: Binding<Color> {
        Binding(
            get: { controller.settings.textStyle.effectiveTextColor.swiftUIColor },
            set: { color in
                if let parsed = StyleColor(swiftUIColor: color) {
                    controller.settings.textStyle.textColor = parsed
                }
            }
        )
    }

    private var backgroundColorBinding: Binding<Color> {
        Binding(
            get: { controller.settings.textStyle.effectiveBackground.swiftUIColor },
            set: { color in
                if let parsed = StyleColor(swiftUIColor: color) {
                    controller.settings.textStyle.backgroundColor = parsed
                }
            }
        )
    }

    private var fontSizeBinding: Binding<Double> {
        Binding(
            get: { controller.settings.textStyle.fontSize ?? OnScreenTextStyle.defaultStepBaseFontSize },
            set: { controller.settings.textStyle.fontSize = OnScreenTextStyle.clampFontSize($0) }
        )
    }

    private var formattedSpeechSpeed: String {
        let speed = controller.settings.voiceReply.clampedSpeed
        let hundredths = Int((speed * 100).rounded())
        if hundredths % 10 == 0 {
            return String(format: "%.1f×", Double(hundredths) / 100)
        }
        return String(format: "%.2f×", Double(hundredths) / 100)
    }

    // MARK: - Actions

    private func handleScannedQR(_ code: String, for target: QRScanTarget) {
        switch target {
        case .mac:
            macPairingInput = code
            pairMac(raw: code)
        case .t3Code:
            t3PairingInput = code
            pairT3(raw: code)
        }
    }

    private func pairMacFromInput() {
        pairMac(raw: macPairingInput)
    }

    private func pairMac(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !macBusy else { return }
        macBusy = true
        macFeedback = nil
        Task {
            await controller.pairMacRemote(raw: trimmed)
            macBusy = false
            if controller.isMacPaired && controller.macError == nil {
                macPairingInput = ""
                macFeedback = "Paired with \(controller.macStatus?.machineName ?? "Mac")."
                macFeedbackIsError = false
            } else {
                macFeedback = controller.macError ?? "Could not pair with Mac."
                macFeedbackIsError = true
            }
        }
    }

    private func testAndRefreshMac() {
        guard !macBusy else { return }
        macBusy = true
        macFeedback = nil
        Task {
            await controller.refreshMacStatus()
            macBusy = false
            if controller.macConnected {
                macFeedback = "Connected to \(controller.macStatus?.machineName ?? "Mac")."
                macFeedbackIsError = false
            } else if let error = controller.macError {
                macFeedback = error
                macFeedbackIsError = true
            }
        }
    }

    private func pairT3FromInput() {
        pairT3(raw: t3PairingInput)
    }

    private func pairT3(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !t3Busy else { return }
        t3Busy = true
        t3Feedback = nil
        Task {
            await controller.pairT3Code(raw: trimmed)
            t3Busy = false
            if controller.isT3Paired && controller.t3Error == nil {
                t3PairingInput = ""
                t3Feedback = "Paired (\(controller.t3Snapshot.threads.count) threads loaded)."
                t3FeedbackIsError = false
            } else {
                t3Feedback = controller.t3Error ?? "Could not pair with T3 Code."
                t3FeedbackIsError = true
            }
        }
    }

    private func refreshT3() {
        guard !t3Busy else { return }
        t3Busy = true
        t3Feedback = nil
        Task {
            await controller.refreshT3Code()
            t3Busy = false
            if controller.t3Connected {
                t3Feedback = "Updated: \(controller.t3Snapshot.projects.count) projects, \(controller.t3Snapshot.threads.count) threads."
                t3FeedbackIsError = false
            } else if let error = controller.t3Error {
                t3Feedback = error
                t3FeedbackIsError = true
            }
        }
    }

    private var hasElevenLabsKey: Bool {
        _ = keyRevision
        _ = controller.hasElevenLabsKey
        return controller.keychain.hasKey(.elevenLabs)
    }

    private func saveElevenLabsKey() {
        let trimmed = elevenLabsKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try controller.keychain.save(trimmed, for: .elevenLabs)
            elevenLabsKeyInput = ""
            keyRevision += 1
            keyFeedback = "ElevenLabs API key saved to Keychain."
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            keyFeedback = error.localizedDescription
        }
    }

    private func clearElevenLabsKey() {
        controller.keychain.delete(.elevenLabs)
        elevenLabsKeyInput = ""
        keyRevision += 1
        keyFeedback = "ElevenLabs API key removed."
    }
}
