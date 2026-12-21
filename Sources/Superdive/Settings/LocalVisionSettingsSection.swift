import Foundation
import SuperdiveCore
import SwiftUI

/// Settings section for Vision & Reflexes: local Apple Silicon MLX models, Ollama servers, Jev Cloud,
/// Tier 0 Apple Vision OCR grounding, Tier 1.5 instant local fast planner, and screen capture FPS.
struct LocalVisionSettingsSection: View {
    private enum StatusBadge {
        case ready
        case downloading
        case downloadNeeded
        case ollama
        case groqCloud
        case jevCloud

        var label: String {
            switch self {
            case .ready: "Ready"
            case .downloading: "Downloading…"
            case .downloadNeeded: "Download Needed"
            case .ollama: "Ollama"
            case .groqCloud: "Groq Cloud"
            case .jevCloud: "Jev Cloud"
            }
        }

        var symbol: String {
            switch self {
            case .ready: "checkmark.circle.fill"
            case .downloading: "arrow.down.circle.fill"
            case .downloadNeeded: "arrow.down.circle"
            case .ollama: "server.rack"
            case .groqCloud: "bolt.horizontal.fill"
            case .jevCloud: "cloud.fill"
            }
        }

        var color: Color {
            switch self {
            case .ready: .green
            case .downloading: .accentColor
            case .downloadNeeded: .orange
            case .ollama: .blue
            case .groqCloud: .orange
            case .jevCloud: .indigo
            }
        }
    }

    private enum ModelRowBadge {
        case warmOnGPU
        case downloaded
        case downloading
        case loadingGPU
        case failed
        case notDownloaded

        var label: String {
            switch self {
            case .warmOnGPU: "Warm on GPU"
            case .downloaded: "Downloaded"
            case .downloading: "Downloading…"
            case .loadingGPU: "Loading GPU…"
            case .failed: "Failed"
            case .notDownloaded: "Not downloaded"
            }
        }

        var symbol: String {
            switch self {
            case .warmOnGPU: "bolt.fill"
            case .downloaded: "checkmark.circle.fill"
            case .downloading: "arrow.down.circle.fill"
            case .loadingGPU: "cpu"
            case .failed: "exclamationmark.triangle.fill"
            case .notDownloaded: "arrow.down.circle"
            }
        }

        var color: Color {
            switch self {
            case .warmOnGPU: .green
            case .downloaded: .green
            case .downloading: .accentColor
            case .loadingGPU: .orange
            case .failed: .red
            case .notDownloaded: .secondary
            }
        }
    }

    private static let defaultOllamaSuggestions: [String] = [
        "qwen3-vl:4b",
        "gemma4:e4b",
        "gemma4:e2b",
    ]

    @Binding var localVision: LocalVisionSettings
    @Binding var jevModel: String
    @Binding var framesPerSecond: Int
    let visionState: LocalVisionUIState
    let keys: KeyCenter?
    let onDownloadModel: @MainActor (String) -> Void
    let onDownloadActiveProfile: @MainActor () -> Void
    let onCancelDownloads: @MainActor () -> Void
    let onDeleteModel: @MainActor (String) -> Void
    let onWarmUp: @MainActor () -> Void
    let onDetectOllama: @MainActor () -> Void
    let onOpenDownloadAssistant: @MainActor () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showCustomModelIDs = false

    init(
        localVision: Binding<LocalVisionSettings>,
        jevModel: Binding<String>,
        framesPerSecond: Binding<Int>,
        visionState: LocalVisionUIState,
        keys: KeyCenter? = nil,
        onDownloadModel: @escaping @MainActor (String) -> Void = { _ in },
        onDownloadActiveProfile: @escaping @MainActor () -> Void = {},
        onCancelDownloads: @escaping @MainActor () -> Void = {},
        onDeleteModel: @escaping @MainActor (String) -> Void = { _ in },
        onWarmUp: @escaping @MainActor () -> Void = {},
        onDetectOllama: @escaping @MainActor () -> Void = {},
        onOpenDownloadAssistant: @escaping @MainActor () -> Void = {}
    ) {
        _localVision = localVision
        _jevModel = jevModel
        _framesPerSecond = framesPerSecond
        self.visionState = visionState
        self.keys = keys
        self.onDownloadModel = onDownloadModel
        self.onDownloadActiveProfile = onDownloadActiveProfile
        self.onCancelDownloads = onCancelDownloads
        self.onDeleteModel = onDeleteModel
        self.onWarmUp = onWarmUp
        self.onDetectOllama = onDetectOllama
        self.onOpenDownloadAssistant = onOpenDownloadAssistant
    }

    var body: some View {
        Section {
            statusRow
            enginePicker
            tierZeroOCRToggle

            switch localVision.backend {
            case .localMLX:
                localMLXContent
            case .ollama:
                ollamaContent
            case .groq:
                groqContent
            case .jev:
                jevContent
            }

            fpsStepper
        } header: {
            Text("Vision & Reflexes")
        } footer: {
            Text(footerText)
        }
    }

    // MARK: - Top Controls

    private var statusRow: some View {
        LabeledContent("Status") {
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
            .accessibilityLabel("Vision and reflexes status: \(badge.label)")
    }

    private var enginePicker: some View {
        Picker("Engine", selection: $localVision.backend) {
            ForEach(availableBackends, id: \.self) { backend in
                Text(backend.label).tag(backend)
            }
        }
        .accessibilityLabel("Vision and reflexes engine")
    }

    private var tierZeroOCRToggle: some View {
        Toggle("Fast Apple Vision OCR clicks (Tier 0)", isOn: $localVision.visionOCREnabled)
            .help("Uses on-device Apple Vision on the Neural Engine (~25 ms) to ground and click visible text labels in web pages, Electron apps, and custom buttons before invoking a vision model.")
    }

    private var fastPlannerToggle: some View {
        Toggle("Instant Local Fast Planner (1–3 step commands)", isOn: $localVision.fastPlannerEnabled)
            .help("Executes everyday 1–3 step commands locally in ~300–500 ms on Turn 1 while automatically escalating complex or multi-step tasks to your Brain (Codex or Claude).")
    }

    private var fpsStepper: some View {
        Stepper(value: $framesPerSecond, in: 5...60, step: 1) {
            LabeledContent("Screen frames per second", value: "\(framesPerSecond)")
        }
        .help("Capture rate used for screen-change detection and reflex checks.")
    }

    // MARK: - Local MLX Backend

    @ViewBuilder
    private var localMLXContent: some View {
        Picker("Profile", selection: $localVision.mlxProfile) {
            ForEach(availableMLXProfiles, id: \.self) { profile in
                Text(profile.label).tag(profile)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Local MLX profile")
        .help("Unified uses one local vision model for both reflexes and click grounding. Dual-Model Turbo pairs a fast reflex model with a precision grounding model.")

        mlxModelPickers

        fastPlannerToggle

        ForEach(requiredModelIDs, id: \.self) { modelID in
            modelStatusRow(for: modelID)
        }

        if let error = unshownLastError {
            errorBanner(error)
        }

        mlxActionBar
    }

    @ViewBuilder
    private var mlxModelPickers: some View {
        switch localVision.mlxProfile {
        case .unified:
            VStack(alignment: .leading, spacing: 4) {
                Picker("Vision model", selection: $localVision.unifiedModelID) {
                    ForEach(unifiedPresets, id: \.id) { preset in
                        Text(presetOptionLabel(preset)).tag(preset.id)
                    }
                    if !unifiedPresets.contains(where: { $0.id == localVision.unifiedModelID }),
                       let customID = Self.nonEmpty(localVision.unifiedModelID) {
                        Text(customOptionLabel(for: customID)).tag(localVision.unifiedModelID)
                    }
                }
                .accessibilityLabel("Unified local vision model")

                if let caption = unifiedModelCaption {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        case .dualTurbo, .custom:
            let reflexChoices = localVision.mlxProfile == .custom ? allPresetOptions : turboReflexPresets
            let groundingChoices = localVision.mlxProfile == .custom ? allPresetOptions : turboGroundingPresets

            Picker("Fast Reflex Model", selection: $localVision.turboReflexModelID) {
                ForEach(reflexChoices, id: \.id) { preset in
                    Text(presetOptionLabel(preset)).tag(preset.id)
                }
                if !reflexChoices.contains(where: { $0.id == localVision.turboReflexModelID }),
                   let customID = Self.nonEmpty(localVision.turboReflexModelID) {
                    Text(customOptionLabel(for: customID)).tag(localVision.turboReflexModelID)
                }
            }
            .accessibilityLabel("Fast reflex model")
            .help("Handles quick screen-readiness, progress, and simple reflex checks.")

            Picker("Precision Grounding Model", selection: $localVision.turboGroundingModelID) {
                ForEach(groundingChoices, id: \.id) { preset in
                    Text(presetOptionLabel(preset)).tag(preset.id)
                }
                if !groundingChoices.contains(where: { $0.id == localVision.turboGroundingModelID }),
                   let customID = Self.nonEmpty(localVision.turboGroundingModelID) {
                    Text(customOptionLabel(for: customID)).tag(localVision.turboGroundingModelID)
                }
            }
            .accessibilityLabel("Precision grounding model")
            .help("Locates exact visual targets and click coordinates when high precision is required.")

            if localVision.mlxProfile == .custom {
                DisclosureGroup("Custom HuggingFace model IDs", isExpanded: $showCustomModelIDs) {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Fast reflex ID") {
                            TextField(
                                "Fast reflex ID",
                                text: $localVision.turboReflexModelID,
                                prompt: Text("mlx-community/…")
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Custom fast reflex HuggingFace model ID")
                        }
                        LabeledContent("Grounding ID") {
                            TextField(
                                "Grounding ID",
                                text: $localVision.turboGroundingModelID,
                                prompt: Text("mlx-community/…")
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Custom precision grounding HuggingFace model ID")
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private func modelStatusRow(for modelID: String) -> some View {
        let preset = LocalVisionModelPreset.find(id: modelID)
        let displayName = preset?.shortName ?? Self.shortDisplayName(for: modelID)
        let progress = visionState.activeDownloads[modelID]
        let isInstalled = visionState.isInstalled(modelID)
        let isWarmed = visionState.warmedModelIDs.contains(modelID)
        let isDownloading = progress.map { Self.isDownloadingPhase($0.phase) } ?? false
        let isLoadingGPU = progress.map { Self.isLoadingGPUPhase($0.phase) } ?? false
        let isFailed = progress.map { Self.isFailedPhase($0.phase) } ?? false
        let rowBadge = modelRowBadge(
            isDownloading: isDownloading,
            isLoadingGPU: isLoadingGPU,
            isWarmed: isWarmed,
            isInstalled: isInstalled,
            isFailed: isFailed
        )

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(modelSubtitle(for: modelID, preset: preset, isInstalled: isInstalled))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                modelStatusPill(rowBadge, modelName: displayName)
                    .fixedSize()

                modelActionButton(
                    modelID: modelID,
                    displayName: displayName,
                    isDownloading: isDownloading,
                    isLoadingGPU: isLoadingGPU,
                    isInstalled: isInstalled
                )
                .fixedSize()
            }

            if let progress, isDownloading {
                downloadProgressView(for: progress, displayName: displayName)
            } else if let progress, isLoadingGPU {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(Self.nonEmpty(progress.statusText) ?? "Loading onto Apple Silicon GPU…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let progress, isFailed, let errorText = Self.nonEmpty(progress.errorMessage) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func modelStatusPill(_ badge: ModelRowBadge, modelName: String) -> some View {
        Label(badge.label, systemImage: badge.symbol)
            .font(.caption2.weight(.medium))
            .foregroundStyle(badge.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .glassEffect(.regular.tint(badge.color.opacity(0.14)), in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        badge.color.opacity(contrast == .increased ? 0.50 : 0.20),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
            .accessibilityLabel("\(modelName) status: \(badge.label)")
    }

    @ViewBuilder
    private func modelActionButton(
        modelID: String,
        displayName: String,
        isDownloading: Bool,
        isLoadingGPU: Bool,
        isInstalled: Bool
    ) -> some View {
        if isDownloading || isLoadingGPU {
            Button("Cancel") {
                onCancelDownloads()
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel("Cancel \(displayName)")
        } else if isInstalled {
            Button(role: .destructive) {
                onDeleteModel(modelID)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete cached files for \(displayName)")
            .accessibilityLabel("Delete \(displayName)")
        } else {
            Button("Download") {
                onDownloadModel(modelID)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .accessibilityLabel("Download \(displayName)")
        }
    }

    private func downloadProgressView(for progress: LocalVisionModelProgress, displayName: String) -> some View {
        let fraction = Self.progressFraction(progress.fractionCompleted)
        let total = Self.positiveBytes(progress.totalBytes)
        let isDeterminate = (fraction ?? 0) > 0 || total != nil

        return VStack(alignment: .leading, spacing: 3) {
            if isDeterminate, let fraction {
                ProgressView(value: fraction, total: 1.0)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Download progress for \(displayName)")
                    .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Downloading \(displayName)")
            }

            HStack(spacing: 6) {
                Text(downloadStatusLine(for: progress))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .monospacedDigit()
                Spacer(minLength: 4)
                if isDeterminate, let fraction {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var mlxActionBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if visionState.isDownloadingAny {
                    Button("Cancel Downloads", role: .destructive) {
                        onCancelDownloads()
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Cancel active model downloads")
                } else if !areActiveModelsReady {
                    Button {
                        onDownloadActiveProfile()
                    } label: {
                        Label("Download Needed", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(requiredModelIDs.isEmpty)
                    .accessibilityLabel("Download needed local vision models")
                } else {
                    Button {
                        onWarmUp()
                    } label: {
                        Label("Warm Up GPU", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.glass)
                    .disabled(requiredModelIDs.isEmpty || isAnyActiveModelLoadingGPU)
                    .help("Preload the active local vision models onto the Apple Silicon GPU so your next command starts immediately.")
                    .accessibilityLabel("Warm up local vision models on GPU")
                }

                Spacer()

                Button("Setup Assistant…") {
                    onOpenDownloadAssistant()
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Open local vision setup assistant")
            }
        }
    }

    // MARK: - Ollama Backend

    @ViewBuilder
    private var ollamaContent: some View {
        LabeledContent("Server URL") {
            TextField(
                "Server URL",
                text: $localVision.ollamaBaseURL,
                prompt: Text("http://127.0.0.1:11434")
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .accessibilityLabel("Ollama server base URL")
        }

        ollamaModelRow

        HStack(spacing: 8) {
            Button {
                onDetectOllama()
            } label: {
                Label("Detect Local Models", systemImage: "magnifyingglass")
            }
            .buttonStyle(.glass)
            .disabled(visionState.isDetectingOllama)
            .accessibilityLabel("Detect local Ollama models")

            Spacer()

            if visionState.isDetectingOllama {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking server…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let status = Self.nonEmpty(visionState.ollamaStatusText) {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
        }

        if let error = Self.nonEmpty(visionState.lastError) {
            errorBanner(error)
        }

        fastPlannerToggle
    }

    private var ollamaModelRow: some View {
        LabeledContent("Model") {
            HStack(spacing: 4) {
                TextField(
                    "Model",
                    text: $localVision.ollamaModel,
                    prompt: Text("qwen3-vl:4b")
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .frame(minWidth: 180)
                .accessibilityLabel("Ollama vision model")

                Menu {
                    if !detectedOllamaModels.isEmpty {
                        Section("Detected Models") {
                            ForEach(detectedOllamaModels, id: \.self) { model in
                                ollamaModelMenuItem(model)
                            }
                        }
                    }

                    let suggested = Self.defaultOllamaSuggestions.filter { !detectedOllamaModels.contains($0) }
                    if !suggested.isEmpty {
                        Section("Suggested") {
                            ForEach(suggested, id: \.self) { model in
                                ollamaModelMenuItem(model)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Select detected or suggested Ollama model")
            }
        }
    }

    private func ollamaModelMenuItem(_ model: String) -> some View {
        Button {
            localVision.ollamaModel = model
        } label: {
            if localVision.ollamaModel == model {
                Label(model, systemImage: "checkmark")
            } else {
                Text(model)
            }
        }
    }

    // MARK: - Groq Backend

    @ViewBuilder
    private var groqContent: some View {
        SuggestedField(
            title: "Model",
            text: $localVision.groqModel,
            suggestions: LocalVisionSettings.groqVisionModels
        )
        .help("Groq vision model used for ultra-fast reflexes, box grounding, and Turn-1 fast planning (e.g. qwen/qwen3.8-27b).")

        if let keys {
            KeyRow(kind: .groq, entry: keys.entry(.groq), keys: keys)
                .padding(.vertical, 2)
        }

        fastPlannerToggle
    }

    // MARK: - Jev Backend

    private var jevContent: some View {
        SuggestedField(title: "Model", text: $jevModel, suggestions: ["jev-1.14.0"])
            .help("Pinned, so an alias update can't change behaviour silently")
    }

    // MARK: - Shared Helpers

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Derived State & Formatting

    private var availableBackends: [ReflexBackend] {
        [.jev, .groq, .localMLX, .ollama]
    }

    private var availableMLXProfiles: [LocalMLXProfile] {
        [.unified, .dualTurbo, .custom]
    }

    private var unifiedPresets: [LocalVisionModelPreset] {
        [.qwen3VL4B, .gemma4E4B, .uiTars7B, .gemma426BMoE]
    }

    private var turboReflexPresets: [LocalVisionModelPreset] {
        [.gemma4E2B, .gemma4E4B, .qwen3VL4B]
    }

    private var turboGroundingPresets: [LocalVisionModelPreset] {
        [.qwen3VL4B, .uiTars7B, .gemma4E4B, .gemma426BMoE]
    }

    private var allPresetOptions: [LocalVisionModelPreset] {
        let presets = LocalVisionModelPreset.all
        if !presets.isEmpty {
            return presets
        }
        return [.gemma4E2B, .qwen3VL4B, .gemma4E4B, .uiTars7B, .gemma426BMoE]
    }

    private var requiredModelIDs: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for id in localVision.requiredMLXModelIDs {
            guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if seen.insert(id).inserted {
                ordered.append(id)
            }
        }
        return ordered
    }

    private var detectedOllamaModels: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for model in visionState.ollamaModels {
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            ordered.append(trimmed)
        }
        return ordered
    }

    private var areActiveModelsReady: Bool {
        !requiredModelIDs.isEmpty && visionState.areReady(requiredModelIDs)
    }

    private var allActiveModelsWarmed: Bool {
        !requiredModelIDs.isEmpty && requiredModelIDs.allSatisfy { visionState.warmedModelIDs.contains($0) }
    }

    private var isAnyActiveModelInFlight: Bool {
        requiredModelIDs.contains { id in
            guard let progress = visionState.activeDownloads[id] else { return false }
            return Self.isDownloadingPhase(progress.phase) || Self.isLoadingGPUPhase(progress.phase)
        }
    }

    private var isAnyActiveModelLoadingGPU: Bool {
        requiredModelIDs.contains { id in
            guard let progress = visionState.activeDownloads[id] else { return false }
            return Self.isLoadingGPUPhase(progress.phase)
        }
    }

    private var currentStatusBadge: StatusBadge {
        switch localVision.backend {
        case .localMLX:
            if visionState.isDownloadingAny || isAnyActiveModelInFlight {
                return .downloading
            }
            if areActiveModelsReady {
                return .ready
            }
            return .downloadNeeded
        case .ollama:
            return .ollama
        case .groq:
            return .groqCloud
        case .jev:
            return .jevCloud
        }
    }

    private var statusDetailText: String? {
        switch localVision.backend {
        case .localMLX:
            if currentStatusBadge == .downloading {
                if let activeProgress = requiredModelIDs.compactMap({ visionState.activeDownloads[$0] }).first(where: { Self.isDownloadingPhase($0.phase) }),
                   let fraction = Self.progressFraction(activeProgress.fractionCompleted),
                   fraction > 0 {
                    return "\(Int((fraction * 100).rounded()))%"
                }
                if isAnyActiveModelLoadingGPU {
                    return "Loading GPU…"
                }
                return nil
            }
            if currentStatusBadge == .ready {
                if allActiveModelsWarmed {
                    return "Warm on GPU"
                }
                let totalBytes = requiredModelIDs.reduce(Int64(0)) { partial, id in
                    partial + max(0, visionState.diskUsageBytes[id] ?? 0)
                }
                if totalBytes > 0 {
                    return LocalVisionUIState.formatBytes(totalBytes)
                }
                return nil
            }
            let missingCount = requiredModelIDs.filter { !visionState.isInstalled($0) }.count
            if missingCount > 0 {
                return missingCount == 1 ? "1 model missing" : "\(missingCount) models missing"
            }
            return nil

        case .ollama:
            return Self.nonEmpty(localVision.ollamaModel)

        case .groq:
            return Self.nonEmpty(localVision.groqModel)

        case .jev:
            return Self.nonEmpty(jevModel)
        }
    }

    private var unifiedModelCaption: String? {
        if let preset = LocalVisionModelPreset.find(id: localVision.unifiedModelID) {
            return "\(preset.summary) · \(preset.recommendedRAMGB) GB+ RAM recommended"
        }
        if let customID = Self.nonEmpty(localVision.unifiedModelID) {
            return "Custom model: \(customID)"
        }
        return nil
    }

    private var unshownLastError: String? {
        guard let lastError = Self.nonEmpty(visionState.lastError) else { return nil }
        let shownInRow = requiredModelIDs.contains { id in
            guard let progress = visionState.activeDownloads[id],
                  Self.isFailedPhase(progress.phase),
                  let rowError = Self.nonEmpty(progress.errorMessage) else {
                return false
            }
            return rowError == lastError
        }
        return shownInRow ? nil : lastError
    }

    private var footerText: String {
        switch localVision.backend {
        case .localMLX:
            switch localVision.mlxProfile {
            case .unified:
                return "Runs visual grounding and reflexes locally on Apple Silicon with MLX — no cloud vision API key needed and screenshots stay on this Mac. Unified mode uses one model for both speed and precision."
            case .dualTurbo:
                return "Runs visual grounding and reflexes locally on Apple Silicon with MLX — screenshots stay on this Mac. Dual-Model Turbo pairs a lightweight reflex model with a precision grounding model."
            case .custom:
                return "Runs visual grounding and reflexes locally on Apple Silicon with MLX. Custom mode lets you combine any presets or compatible HuggingFace MLX vision-language model IDs."
            }
        case .ollama:
            return "Uses a local Ollama server for visual grounding and reflexes. Keep a vision-capable model pulled locally (such as qwen3-vl:4b) and click Detect Local Models to refresh."
        case .groq:
            return "Experimental ultra-fast cloud vision & Turn-1 fast planner on Groq LPUs (e.g. qwen/qwen3.8-27b). Requires a Groq API key (saved in your Keychain or GROQ_API_KEY). Local MLX, Ollama, and Jev remain available anytime."
        case .jev:
            return "Uses Jev Cloud for visual grounding and screen-change reflexes. Multi-step planning still runs through the Brain CLI you’re signed in to."
        }
    }

    private func presetOptionLabel(_ preset: LocalVisionModelPreset) -> String {
        "\(preset.shortName) (\(preset.formattedSize))"
    }

    private func customOptionLabel(for modelID: String) -> String {
        if let preset = LocalVisionModelPreset.find(id: modelID) {
            return presetOptionLabel(preset)
        }
        return "Custom: \(modelID)"
    }

    private func modelRolePrefix(for modelID: String) -> String? {
        switch localVision.mlxProfile {
        case .unified:
            return nil
        case .dualTurbo, .custom:
            let isReflex = modelID == localVision.turboReflexModelID
            let isGrounding = modelID == localVision.turboGroundingModelID
            if isReflex && isGrounding {
                return "Reflex & Grounding"
            }
            if isReflex {
                return "Fast Reflex"
            }
            if isGrounding {
                return "Grounding"
            }
            return nil
        }
    }

    private func modelSubtitle(
        for modelID: String,
        preset: LocalVisionModelPreset?,
        isInstalled: Bool
    ) -> String {
        var parts: [String] = []
        if let role = modelRolePrefix(for: modelID) {
            parts.append(role)
        }
        if isInstalled, let bytes = visionState.diskUsageBytes[modelID], bytes > 0 {
            parts.append("\(LocalVisionUIState.formatBytes(bytes)) on disk")
        } else if let preset {
            parts.append("Est. \(preset.formattedSize)")
            parts.append("\(preset.recommendedRAMGB) GB+ RAM")
        } else {
            parts.append(modelID)
        }
        return parts.joined(separator: " · ")
    }

    private func modelRowBadge(
        isDownloading: Bool,
        isLoadingGPU: Bool,
        isWarmed: Bool,
        isInstalled: Bool,
        isFailed: Bool
    ) -> ModelRowBadge {
        if isDownloading { return .downloading }
        if isLoadingGPU { return .loadingGPU }
        if isWarmed { return .warmOnGPU }
        if isInstalled { return .downloaded }
        if isFailed { return .failed }
        return .notDownloaded
    }

    private func downloadStatusLine(for progress: LocalVisionModelProgress) -> String {
        let status = Self.nonEmpty(progress.statusText)
        if let status, status.contains("/") {
            return status
        }
        if let total = Self.positiveBytes(progress.totalBytes) {
            let completed = Self.nonNegativeBytes(progress.completedBytes)
            let bytesText = "\(LocalVisionUIState.formatBytes(completed)) / \(LocalVisionUIState.formatBytes(total))"
            if let status {
                return "\(status) · \(bytesText)"
            }
            return bytesText
        }
        return status ?? "Downloading model files…"
    }

    private static func shortDisplayName(for modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = trimmed.split(separator: "/").last, !last.isEmpty {
            return String(last)
        }
        return trimmed
    }

    private static func isDownloadingPhase(_ phase: LocalVisionDownloadPhase) -> Bool {
        switch phase {
        case .downloading: true
        case .notDownloaded, .loadingGPU, .ready, .failed: false
        }
    }

    private static func isLoadingGPUPhase(_ phase: LocalVisionDownloadPhase) -> Bool {
        switch phase {
        case .loadingGPU: true
        case .notDownloaded, .downloading, .ready, .failed: false
        }
    }

    private static func isFailedPhase(_ phase: LocalVisionDownloadPhase) -> Bool {
        switch phase {
        case .failed: true
        case .notDownloaded, .downloading, .loadingGPU, .ready: false
        }
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        return nonEmpty(text)
    }

    private static func positiveBytes(_ value: Int64) -> Int64? {
        value > 0 ? value : nil
    }

    private static func positiveBytes(_ value: Int64?) -> Int64? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static func nonNegativeBytes(_ value: Int64) -> Int64 {
        max(0, value)
    }

    private static func nonNegativeBytes(_ value: Int64?) -> Int64 {
        max(0, value ?? 0)
    }

    private static func progressFraction(_ value: Double) -> Double? {
        value.isFinite ? min(max(value, 0), 1) : nil
    }

    private static func progressFraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }
}
