import Foundation
import SuperdiveMac
import SwiftUI
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import enum SuperdiveCore.LocalSpeechLanguageMap
import struct SuperdiveCore.LocalSpeechModelDescriptor
import enum SuperdiveCore.SpeechEngine

/// On-device streaming speech recognition controls embedded at the top of Settings › Listening.
///
/// Lets the user switch between ElevenLabs Scribe (Cloud) and free, offline on-device streaming
/// models (Kroko ASR, TalTech Estonian & English, Vosk, PengChengStarling via `sherpa-onnx`),
/// download/remove models with live progress, or let Superdive auto-match the active language.
struct LocalSpeechControls: View {
    private enum StatusBadge {
        case onDeviceReady
        case downloading
        case downloadNeeded
        case elevenLabsCloud

        var label: String {
            switch self {
            case .onDeviceReady: "On-Device Ready"
            case .downloading: "Downloading…"
            case .downloadNeeded: "Download Needed"
            case .elevenLabsCloud: "ElevenLabs Cloud"
            }
        }

        var symbol: String {
            switch self {
            case .onDeviceReady: "checkmark.circle.fill"
            case .downloading: "arrow.down.circle.fill"
            case .downloadNeeded: "arrow.down.circle"
            case .elevenLabsCloud: "cloud.fill"
            }
        }

        var color: Color {
            switch self {
            case .onDeviceReady: .green
            case .downloading: .accentColor
            case .downloadNeeded: .orange
            case .elevenLabsCloud: .indigo
            }
        }
    }

    @Bindable var settings: SettingsStore
    let speechState: LocalSpeechUIState

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showOfflineModels = false
    @State private var showAllModels = false

    var body: some View {
        Group {
            statusRow
            enginePicker

            if settings.app.speechEngine == .local {
                offlineModelsContent
            } else {
                DisclosureGroup("Offline speech models", isExpanded: $showOfflineModels) {
                    VStack(alignment: .leading, spacing: 10) {
                        offlineModelsContent
                    }
                    .padding(.top, 6)
                }
            }
        }
        .onAppear {
            speechState.refresh()
        }
        .asksForSpeechModelList(speechState, engine: settings.app.speechEngine, listOpen: showOfflineModels || showAllModels)
    }

    // MARK: - Top Controls

    private var statusRow: some View {
        LabeledContent("Speech status") {
            HStack(spacing: 8) {
                statusBadgeView
                if let detail = statusDetailText {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .monospacedDigit()
                }
            }
        }
    }

    private var statusBadgeView: some View {
        let badge = currentStatusBadge
        return Label(badge.label, systemImage: badge.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(badge.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .glassEffect(.regular.tint(badge.color.opacity(0.16)), in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        badge.color.opacity(contrast == .increased ? 0.55 : 0.22),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
            .accessibilityLabel("Speech recognition status: \(badge.label)")
    }

    private var enginePicker: some View {
        Picker("Speech recognition", selection: $settings.app.speechEngine) {
            ForEach(SpeechEngine.allCases, id: \.self) { engine in
                Text(engine.label).tag(engine)
            }
        }
        .help(settings.app.speechEngine.summary)
        .accessibilityLabel("Speech recognition engine")
    }

    // MARK: - Offline Model Catalog

    @ViewBuilder
    private var offlineModelsContent: some View {
        selectionModeRow

        if let recommended = recommendedModel {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recommended for \(languageSummary)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                LocalSpeechModelRow(
                    model: recommended,
                    speechState: speechState,
                    selectedModelID: $settings.app.localSpeechModelID,
                    speechEngine: $settings.app.speechEngine,
                    isRecommended: true,
                    isAutoSelected: isAutoSelected(recommended)
                )
            }
            .padding(.vertical, 2)
        }

        if let pinned = pinnedNonRecommendedModel {
            VStack(alignment: .leading, spacing: 6) {
                Text("Selected model")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                LocalSpeechModelRow(
                    model: pinned,
                    speechState: speechState,
                    selectedModelID: $settings.app.localSpeechModelID,
                    speechEngine: $settings.app.speechEngine,
                    isRecommended: false,
                    isAutoSelected: false
                )
            }
            .padding(.vertical, 2)
        }

        if !otherCatalogModels.isEmpty {
            DisclosureGroup("All offline speech models (\(otherCatalogModels.count))", isExpanded: $showAllModels) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(otherCatalogModels) { model in
                        LocalSpeechModelRow(
                            model: model,
                            speechState: speechState,
                            selectedModelID: $settings.app.localSpeechModelID,
                            speechEngine: $settings.app.speechEngine,
                            isRecommended: false,
                            isAutoSelected: isAutoSelected(model)
                        )
                        if model.id != otherCatalogModels.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(.top, 6)
            }
        }

        if let error = nonEmpty(speechState.lastError) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        VStack(alignment: .leading, spacing: 2) {
            Text("Models that Superscribe Lite downloaded are found by themselves. Choosing On-Device, opening this list or downloading a model asks a download server for the current list; that server sees your IP address.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Powered by sherpa-onnx with streaming models from Kroko ASR, TalTechNLP, Alpha Cephei and PengChengStarling.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var selectionModeRow: some View {
        LabeledContent("Offline model") {
            HStack(spacing: 8) {
                if pinnedModelID.isEmpty {
                    Text(activeInstalledModel.map { "Auto (\($0.name))" } ?? "Auto (matches language)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(pinnedModel?.name ?? pinnedModelID)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Button("Auto") {
                        settings.app.localSpeechModelID = ""
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Automatically match your primary and secondary voice languages.")
                    .accessibilityLabel("Switch offline speech model selection back to Auto")
                }
            }
        }
    }

    // MARK: - Derived State

    private var primaryLanguageCode: String? {
        VoiceRouting.languageCode(setting: settings.app.voiceLanguage)
    }

    private var secondaryLanguageCode: String? {
        VoiceRouting.secondaryLanguages(
            primarySetting: settings.app.voiceLanguage,
            secondarySetting: settings.app.secondaryVoiceLanguage
        ).first
    }

    private var pinnedModelID: String {
        settings.app.localSpeechModelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var pinnedModel: LocalSpeechModelDescriptor? {
        guard !pinnedModelID.isEmpty else { return nil }
        return speechState.catalog.first { $0.id == pinnedModelID }
    }

    private var recommendedModel: LocalSpeechModelDescriptor? {
        LocalSpeechModelDescriptor.preferredModel(
            forLanguage: primaryLanguageCode,
            secondary: secondaryLanguageCode,
            preferredModelID: nil,
            in: speechState.catalog,
            installedIDs: nil
        ) ?? speechState.catalog.first
    }

    private var pinnedNonRecommendedModel: LocalSpeechModelDescriptor? {
        guard let pinned = pinnedModel, pinned.id != recommendedModel?.id else { return nil }
        return pinned
    }

    private var otherCatalogModels: [LocalSpeechModelDescriptor] {
        var excluded = Set<String>()
        if let rec = recommendedModel { excluded.insert(rec.id) }
        if let pinned = pinnedNonRecommendedModel { excluded.insert(pinned.id) }
        return speechState.catalog.filter { !excluded.contains($0.id) }
    }

    private var activeInstalledModel: LocalSpeechModelDescriptor? {
        LocalSpeechModelDescriptor.preferredModel(
            forLanguage: primaryLanguageCode,
            secondary: secondaryLanguageCode,
            preferredModelID: pinnedModelID.isEmpty ? nil : pinnedModelID,
            in: speechState.catalog,
            installedIDs: speechState.installedIDs
        )
    }

    private func isAutoSelected(_ model: LocalSpeechModelDescriptor) -> Bool {
        pinnedModelID.isEmpty && activeInstalledModel?.id == model.id
    }

    private var currentStatusBadge: StatusBadge {
        switch settings.app.speechEngine {
        case .elevenLabs:
            return .elevenLabsCloud
        case .local:
            if activeInstalledModel != nil {
                return .onDeviceReady
            }
            if speechState.isDownloadingAny {
                return .downloading
            }
            return .downloadNeeded
        }
    }

    private var statusDetailText: String? {
        switch settings.app.speechEngine {
        case .elevenLabs:
            if speechState.hasAnyInstalled {
                return "Offline backup ready"
            }
            return nil
        case .local:
            if let active = activeInstalledModel {
                return active.name
            }
            if speechState.isDownloadingAny {
                if let firstPct = speechState.progress.values.first, firstPct.isFinite, firstPct > 0 {
                    return "\(Int((min(max(firstPct, 0), 1) * 100).rounded()))%"
                }
                return nil
            }
            if let recommended = recommendedModel {
                return "\(recommended.name) · \(recommended.sizeLabel)"
            }
            return nil
        }
    }

    private var languageSummary: String {
        let primaryName = primaryLanguageCode.map { LocalSpeechLanguageMap.displayName(for: $0) }
        let secondaryName = secondaryLanguageCode.map { LocalSpeechLanguageMap.displayName(for: $0) }
        switch (primaryName, secondaryName) {
        case let (p?, s?) where p != s:
            return "\(p) + \(s)"
        case let (p?, _):
            return p
        default:
            return "your Mac"
        }
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private extension View {
    /// Asks the download server for the current model list when the user turns to it: they chose On-Device speech or
    /// opened the list. Showing Settings or Setup asks nobody; the built-in list is there from the start.
    func asksForSpeechModelList(_ speechState: LocalSpeechUIState, engine: SpeechEngine, listOpen: Bool = false) -> some View {
        self
            .onChange(of: engine) { _, engine in
                if engine == .local { Task { await speechState.refreshManifest() } }
            }
            .onChange(of: listOpen) { _, open in
                if open { Task { await speechState.refreshManifest() } }
            }
    }
}

/// One streaming Zipformer speech model row with size, license pill, install/progress status, and glass actions.
private struct LocalSpeechModelRow: View {
    let model: LocalSpeechModelDescriptor
    let speechState: LocalSpeechUIState
    @Binding var selectedModelID: String
    @Binding var speechEngine: SpeechEngine
    let isRecommended: Bool
    let isAutoSelected: Bool

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isInstalled: Bool {
        speechState.isInstalled(model.id)
    }

    private var downloadFraction: Double? {
        guard let raw = speechState.progress[model.id] else { return nil }
        return raw.isFinite ? min(max(raw, 0), 1) : 0
    }

    private var isDownloading: Bool {
        speechState.isDownloading(model.id) || downloadFraction != nil
    }

    private var isExplicitlySelected: Bool {
        selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines) == model.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.name)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Text(model.sizeLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        licensePill
                        if isInstalled {
                            installedBadge
                        }
                        if isExplicitlySelected {
                            miniPill("In Use", color: .accentColor)
                        } else if isAutoSelected {
                            miniPill("Auto", color: .accentColor)
                        } else if isRecommended && !isInstalled {
                            miniPill("Recommended", color: .accentColor)
                        }
                        if model.isThirdParty {
                            Text("via \(model.downloadHost)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }

                    if !model.attribution.isEmpty {
                        Text(model.attribution)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(model.attribution)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                actionCluster
                    .fixedSize()
            }

            if let pct = downloadFraction {
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: pct)
                        .progressViewStyle(.linear)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: pct)
                        .accessibilityLabel("Download progress for \(model.name)")
                        .accessibilityValue("\(Int((pct * 100).rounded())) percent")

                    HStack(spacing: 6) {
                        Text(pct > 0 ? "Downloading & verifying SHA-256…" : "Preparing download…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text("\(Int((pct * 100).rounded()))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var licensePill: some View {
        Text(model.license)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .glassEffect(.regular, in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.40 : 0.10),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
            .accessibilityLabel("License: \(model.license)")
    }

    private func miniPill(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .glassEffect(.regular.tint(color.opacity(0.14)), in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        color.opacity(contrast == .increased ? 0.50 : 0.22),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
    }

    private var installedBadge: some View {
        Label("Installed", systemImage: "checkmark.circle.fill")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.green)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .glassEffect(.regular.tint(Color.green.opacity(0.14)), in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        Color.green.opacity(contrast == .increased ? 0.50 : 0.22),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
            .accessibilityLabel("\(model.name) is installed")
    }

    private var actionCluster: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                if isDownloading {
                    Button("Cancel") {
                        speechState.cancelDownload(model.id)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .accessibilityLabel("Cancel downloading \(model.name)")
                } else if isInstalled {
                    if isExplicitlySelected {
                        Button("Auto") {
                            selectedModelID = ""
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .help("Return to automatic language-matched model selection")
                        .accessibilityLabel("Switch from \(model.name) to Auto model selection")
                    } else {
                        Button("Use") {
                            selectedModelID = model.id
                            speechEngine = .local
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .help("Use \(model.name) for on-device speech recognition")
                        .accessibilityLabel("Use \(model.name)")
                    }

                    Button("Remove", role: .destructive) {
                        if isExplicitlySelected {
                            selectedModelID = ""
                        }
                        speechState.remove(model)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Remove local files for \(model.name)")
                    .accessibilityLabel("Remove \(model.name)")
                } else {
                    Button("Download") {
                        speechState.download(model)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .accessibilityLabel("Download \(model.name), \(model.sizeLabel)")
                }
            }
        }
    }
}

/// Crisp Liquid Glass onboarding row placed right above the ElevenLabs API key row in Setup › Voice (optional).
///
/// Lets the user choose On-Device (Offline, Free) and download the language-matched streaming speech model
/// (Kroko English or TalTech Estonian & English) inline — with zero ElevenLabs API key required.
struct SetupLocalSpeechRow: View {
    @Bindable var settings: SettingsStore
    let speechState: LocalSpeechUIState

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("On-Device Speech")
                        .font(.body.weight(.medium))
                    Text("Offline · Free")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .glassEffect(.regular.tint(Color.green.opacity(0.14)), in: .capsule)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    Color.green.opacity(contrast == .increased ? 0.55 : 0.22),
                                    lineWidth: contrast == .increased ? 1 : 0.5
                                )
                        )
                }

                Text("Turns your speech into text on this Mac: no audio leaves it, and no ElevenLabs key is needed. Voice commands still send their text to Jev and your Brain.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Speech recognition", selection: $settings.app.speechEngine) {
                    Text(SpeechEngine.local.shortLabel).tag(SpeechEngine.local)
                    Text(SpeechEngine.elevenLabs.shortLabel).tag(SpeechEngine.elevenLabs)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Speech recognition engine")

                if let recommended = recommendedModel {
                    recommendedModelCard(recommended)
                }

                if let error = nonEmpty(speechState.lastError) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onAppear {
            speechState.refresh()
        }
        .asksForSpeechModelList(speechState, engine: settings.app.speechEngine)
    }

    private func recommendedModelCard(_ model: LocalSpeechModelDescriptor) -> some View {
        let isInstalled = speechState.isInstalled(model.id)
        let pct = downloadFraction(for: model)
        let isDownloading = speechState.isDownloading(model.id) || pct != nil
        let readyModel = activeInstalledModel
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    StatusLabel(
                        granted: readyModel != nil,
                        text: modelStatusText(recommended: model, readyModel: readyModel, pct: pct)
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        if isDownloading {
                            Button("Cancel") {
                                speechState.cancelDownload(model.id)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .accessibilityLabel("Cancel downloading \(model.name)")
                        } else if isInstalled {
                            if settings.app.speechEngine != .local {
                                Button("Use Offline") {
                                    settings.app.speechEngine = .local
                                }
                                .buttonStyle(.glassProminent)
                                .controlSize(.small)
                            } else {
                                Label("Ready", systemImage: "checkmark.circle.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .glassEffect(.regular.tint(Color.green.opacity(0.14)), in: .capsule)
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .strokeBorder(
                                                Color.green.opacity(contrast == .increased ? 0.55 : 0.22),
                                                lineWidth: contrast == .increased ? 1 : 0.5
                                            )
                                    )
                            }
                        } else {
                            Button("Download") {
                                settings.app.speechEngine = .local
                                speechState.download(model)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                            .accessibilityLabel("Download \(model.name) (\(model.sizeLabel)) for offline voice and dictation")
                        }
                    }
                }
                .fixedSize()
            }

            if let pct {
                HStack(spacing: 8) {
                    ProgressView(value: pct)
                        .progressViewStyle(.linear)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: pct)
                        .accessibilityLabel("Download progress for \(model.name)")
                        .accessibilityValue("\(Int((pct * 100).rounded())) percent")
                    Text("\(Int((pct * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .glassEffect(
            .regular.tint(
                readyModel != nil
                    ? Color.green.opacity(0.08)
                    : (settings.app.speechEngine == .local ? Color.accentColor.opacity(0.08) : nil)
            ),
            in: cardShape
        )
        .overlay(
            cardShape.strokeBorder(
                Color.primary.opacity(contrast == .increased ? 0.34 : 0.08),
                lineWidth: contrast == .increased ? 1 : 0.5
            )
        )
    }

    // MARK: - Helpers

    private var primaryLanguageCode: String? {
        VoiceRouting.languageCode(setting: settings.app.voiceLanguage)
    }

    private var secondaryLanguageCode: String? {
        VoiceRouting.secondaryLanguages(
            primarySetting: settings.app.voiceLanguage,
            secondarySetting: settings.app.secondaryVoiceLanguage
        ).first
    }

    private var recommendedModel: LocalSpeechModelDescriptor? {
        LocalSpeechModelDescriptor.preferredModel(
            forLanguage: primaryLanguageCode,
            secondary: secondaryLanguageCode,
            preferredModelID: nil,
            in: speechState.catalog,
            installedIDs: nil
        ) ?? speechState.catalog.first
    }

    private var activeInstalledModel: LocalSpeechModelDescriptor? {
        let pinned = settings.app.localSpeechModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalSpeechModelDescriptor.preferredModel(
            forLanguage: primaryLanguageCode,
            secondary: secondaryLanguageCode,
            preferredModelID: pinned.isEmpty ? nil : pinned,
            in: speechState.catalog,
            installedIDs: speechState.installedIDs
        )
    }

    private func downloadFraction(for model: LocalSpeechModelDescriptor) -> Double? {
        guard let raw = speechState.progress[model.id] else { return nil }
        return raw.isFinite ? min(max(raw, 0), 1) : 0
    }

    private func modelStatusText(
        recommended: LocalSpeechModelDescriptor,
        readyModel: LocalSpeechModelDescriptor?,
        pct: Double?
    ) -> String {
        if let pct {
            let percent = Int((pct * 100).rounded())
            return "Downloading (\(recommended.sizeLabel)) · \(percent)%"
        }
        if let readyModel {
            if readyModel.id == recommended.id {
                return "Ready offline (\(recommended.sizeLabel)) — no ElevenLabs key needed"
            }
            return "Offline ready via \(readyModel.name)"
        }
        return "\(recommended.sizeLabel) · \(recommended.license) · Superscribe Lite models auto-detected"
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
