import AppKit
import Foundation
import Observation
import SwiftUI
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import enum SuperdiveCore.LocalMLXProfile
import enum SuperdiveCore.LocalVisionDownloadPhase
import struct SuperdiveCore.LocalVisionModelPreset
import struct SuperdiveCore.LocalVisionModelProgress
import struct SuperdiveCore.LocalVisionSettings
import enum SuperdiveCore.ReflexBackend
import enum SuperdiveCore.StartupVisionPromptPolicy

/// Live observable state for on-device Apple Silicon (MLX) vision models and local Ollama detection.
///
/// Shared between `VisionModelPromptView` and `LocalVisionSettingsSection` so download progress,
/// GPU warm-up state, disk usage, and errors stay synchronized across onboarding and Settings.
@MainActor
@Observable
final class LocalVisionUIState {
    var installedModelIDs: Set<String> = []
    var activeDownloads: [String: LocalVisionModelProgress] = [:]
    /// Models queued in the current batch download, in download order.
    var activeDownloadOrder: [String] = []
    var diskUsageBytes: [String: Int64] = [:]
    var warmedModelIDs: Set<String> = []
    var ollamaModels: [String] = []
    var ollamaStatusText: String?
    var isDetectingOllama = false
    var lastError: String?

    init() {}

    /// Whether `modelID` is cached locally on disk or has finished downloading.
    func isInstalled(_ modelID: String) -> Bool {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if installedModelIDs.contains(trimmed) {
            return true
        }
        if let progress = activeDownloads[trimmed], case .ready = progress.phase {
            return true
        }
        return false
    }

    /// Whether every non-empty model ID in `modelIDs` is installed and not currently downloading, loading, or failed.
    func areReady(_ modelIDs: [String]) -> Bool {
        let uniqueIDs = Self.deduplicated(modelIDs)
        guard !uniqueIDs.isEmpty else { return false }
        return uniqueIDs.allSatisfy { id in
            guard isInstalled(id) else { return false }
            if let progress = activeDownloads[id] {
                switch progress.phase {
                case .downloading, .loadingGPU, .failed:
                    return false
                case .ready, .notDownloaded:
                    return true
                }
            }
            return true
        }
    }

    /// Whether any local model download or GPU load is currently in flight.
    var isDownloadingAny: Bool {
        if activeDownloads.values.contains(where: { Self.isActivePhase($0.phase) }) {
            return true
        }
        let queued = Self.deduplicated(activeDownloadOrder)
        guard !queued.isEmpty else { return false }
        let anyFailed = queued.contains { id in
            guard let progress = activeDownloads[id] else { return false }
            return Self.isFailedPhase(progress.phase)
        }
        if anyFailed {
            return false
        }
        return queued.contains { !isInstalled($0) }
    }

    /// Whether any model in `modelIDs` is currently loading weights onto the Apple Silicon GPU.
    func isLoadingGPU(for modelIDs: [String]) -> Bool {
        Self.deduplicated(modelIDs).contains { id in
            guard let progress = activeDownloads[id] else { return false }
            if case .loadingGPU = progress.phase { return true }
            return false
        }
    }

    /// First relevant failure message for `modelIDs`, falling back to `lastError`.
    func errorMessage(for modelIDs: [String]) -> String? {
        for id in Self.deduplicated(modelIDs) {
            guard let progress = activeDownloads[id], Self.isFailedPhase(progress.phase) else { continue }
            if let message = Self.nonEmpty(progress.errorMessage) {
                return message
            }
            return "Failed to download \(Self.displayName(for: id)). Check your connection and try again."
        }
        return Self.nonEmpty(lastError)
    }

    /// Combines per-model progress snapshots across `modelIDs` into one smooth, monotonic batch summary.
    func aggregateProgress(
        for modelIDs: [String]
    ) -> (fraction: Double, completedBytes: Int64, totalBytes: Int64, statusText: String) {
        let ids = Self.deduplicated(modelIDs)
        guard !ids.isEmpty else {
            return (fraction: 0, completedBytes: 0, totalBytes: 0, statusText: "")
        }

        var totalWeightBytes: Int64 = 0
        var weightedProgressSum: Double = 0
        var simpleProgressSum: Double = 0
        var completedBytesSum: Int64 = 0
        var hasRealByteCounts = false

        for id in ids {
            let progress = activeDownloads[id]
            let installed = isInstalled(id)
            let diskBytes = max(Int64(0), diskUsageBytes[id] ?? 0)
            let estimatedBytes = LocalVisionModelPreset.find(id: id)?.approximateBytes
                ?? LocalVisionSettings.defaultUnknownModelBytes

            let weightBytes: Int64
            if let progress, progress.totalBytes > 0 {
                weightBytes = progress.totalBytes
                hasRealByteCounts = true
            } else if diskBytes > 0 {
                weightBytes = diskBytes
                hasRealByteCounts = true
            } else {
                weightBytes = estimatedBytes
            }

            let modelFraction: Double
            let modelCompletedBytes: Int64

            if let progress {
                switch progress.phase {
                case .ready:
                    modelFraction = 1.0
                    modelCompletedBytes = weightBytes
                case .loadingGPU:
                    let raw = Self.sanitizedFraction(progress.fractionCompleted)
                    modelFraction = raw > 0 ? max(raw, 0.96) : 0.98
                    modelCompletedBytes = weightBytes
                case .downloading:
                    modelFraction = Self.effectiveFraction(
                        progress.fractionCompleted,
                        completed: progress.completedBytes,
                        total: progress.totalBytes
                    )
                    if progress.totalBytes > 0 {
                        modelCompletedBytes = min(max(Int64(0), progress.completedBytes), progress.totalBytes)
                    } else {
                        modelCompletedBytes = 0
                    }
                case .notDownloaded:
                    if installed {
                        modelFraction = 1.0
                        modelCompletedBytes = weightBytes
                    } else {
                        modelFraction = 0.0
                        modelCompletedBytes = 0
                    }
                case .failed:
                    if installed {
                        modelFraction = 1.0
                        modelCompletedBytes = weightBytes
                    } else {
                        modelFraction = Self.effectiveFraction(
                            progress.fractionCompleted,
                            completed: progress.completedBytes,
                            total: progress.totalBytes
                        )
                        if progress.totalBytes > 0 {
                            modelCompletedBytes = min(max(Int64(0), progress.completedBytes), progress.totalBytes)
                        } else {
                            modelCompletedBytes = 0
                        }
                    }
                }
            } else if installed {
                modelFraction = 1.0
                modelCompletedBytes = weightBytes
            } else {
                modelFraction = 0.0
                modelCompletedBytes = 0
            }

            totalWeightBytes += weightBytes
            weightedProgressSum += Double(weightBytes) * modelFraction
            simpleProgressSum += modelFraction
            completedBytesSum += modelCompletedBytes
        }

        let rawFraction = totalWeightBytes > 0
            ? weightedProgressSum / Double(totalWeightBytes)
            : simpleProgressSum / Double(ids.count)
        let fraction = Self.sanitizedFraction(rawFraction)
        let reportedTotalBytes = hasRealByteCounts ? totalWeightBytes : 0
        let reportedCompletedBytes = hasRealByteCounts ? min(completedBytesSum, totalWeightBytes) : 0
        let statusText = aggregateStatusText(for: ids)

        return (
            fraction: fraction,
            completedBytes: reportedCompletedBytes,
            totalBytes: reportedTotalBytes,
            statusText: statusText
        )
    }

    /// Formats a byte count cleanly using decimal units (`"1.42 GB"`, `"512 MB"`, `"0 B"`).
    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(Int64(0), bytes)
        if clamped == 0 {
            return "0 B"
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = clamped >= 1_000_000_000 ? [.useGB] : [.useMB, .useKB, .useBytes]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        formatter.zeroPadsFractionDigits = clamped >= 1_000_000_000
        return formatter.string(fromByteCount: clamped)
    }

    /// Friendly display name for a Hugging Face or preset model identifier.
    nonisolated static func displayName(for modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preset = LocalVisionModelPreset.find(id: trimmed) {
            return preset.shortName
        }
        if let basename = trimmed.split(separator: "/").last, !basename.isEmpty {
            return String(basename)
        }
        return trimmed.isEmpty ? "Local Vision Model" : trimmed
    }

    // MARK: - Private Helpers

    private func aggregateStatusText(for ids: [String]) -> String {
        if let activeID = ids.first(where: { id in
            guard let progress = activeDownloads[id] else { return false }
            if case .downloading = progress.phase { return true }
            return false
        }), let progress = activeDownloads[activeID] {
            if let explicit = Self.nonEmpty(progress.statusText) {
                return explicit
            }
            return "Downloading \(Self.displayName(for: activeID))…"
        }

        if let warmingID = ids.first(where: { id in
            guard let progress = activeDownloads[id] else { return false }
            if case .loadingGPU = progress.phase { return true }
            return false
        }), let progress = activeDownloads[warmingID] {
            if let explicit = Self.nonEmpty(progress.statusText) {
                return explicit
            }
            return ids.count > 1
                ? "Warming Metal GPU for \(Self.displayName(for: warmingID))…"
                : "Warming Metal GPU…"
        }

        if let failedID = ids.first(where: { id in
            guard let progress = activeDownloads[id] else { return false }
            return Self.isFailedPhase(progress.phase)
        }), let progress = activeDownloads[failedID] {
            return Self.nonEmpty(progress.errorMessage) ?? "Download failed"
        }

        if areReady(ids) {
            return "Local Vision Ready"
        }

        if let queuedID = ids.first(where: { !isInstalled($0) && activeDownloadOrder.contains($0) }) {
            return "Preparing \(Self.displayName(for: queuedID))…"
        }

        return ""
    }

    private nonisolated static func deduplicated(_ modelIDs: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for raw in modelIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            ordered.append(trimmed)
        }
        return ordered
    }

    private nonisolated static func isActivePhase(_ phase: LocalVisionDownloadPhase) -> Bool {
        switch phase {
        case .downloading, .loadingGPU:
            true
        case .notDownloaded, .ready, .failed:
            false
        }
    }

    private nonisolated static func isFailedPhase(_ phase: LocalVisionDownloadPhase) -> Bool {
        switch phase {
        case .failed:
            true
        case .notDownloaded, .downloading, .loadingGPU, .ready:
            false
        }
    }

    private nonisolated static func sanitizedFraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    private nonisolated static func effectiveFraction(
        _ reportedFraction: Double,
        completed: Int64,
        total: Int64
    ) -> Double {
        let clamped = sanitizedFraction(reportedFraction)
        if clamped > 0 {
            return clamped
        }
        if total > 0, completed > 0 {
            return sanitizedFraction(Double(completed) / Double(total))
        }
        return 0
    }

    private nonisolated static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Native macOS onboarding window/view for choosing and downloading Superdive's on-device Apple Silicon vision model.
struct VisionModelPromptView: View {
    nonisolated static var detectedSystemRAMGB: Int {
        Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
    }

    @MainActor
    private static let headerIcon: NSImage = BrandMark.appIcon(size: 56)

    @Binding var localVision: LocalVisionSettings
    let visionState: LocalVisionUIState
    let systemRAMGB: Int
    let onStartDownload: @MainActor (LocalMLXProfile) -> Void
    let onCancelDownload: @MainActor () -> Void
    let onChooseOllama: @MainActor () -> Void
    let onChooseJev: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        localVision: Binding<LocalVisionSettings>,
        visionState: LocalVisionUIState,
        systemRAMGB: Int = Self.detectedSystemRAMGB,
        onStartDownload: @escaping @MainActor (LocalMLXProfile) -> Void,
        onCancelDownload: @escaping @MainActor () -> Void,
        onChooseOllama: @escaping @MainActor () -> Void,
        onChooseJev: @escaping @MainActor () -> Void,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        _localVision = localVision
        self.visionState = visionState
        self.systemRAMGB = systemRAMGB
        self.onStartDownload = onStartDownload
        self.onCancelDownload = onCancelDownload
        self.onChooseOllama = onChooseOllama
        self.onChooseJev = onChooseJev
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            headerSection
            profileCardsSection
            actionAreaSection
            Spacer(minLength: 0)
            footerSection
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 20)
        .frame(width: 520)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: Self.headerIcon)
                .frame(width: 56, height: 56)
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Local Vision on This Mac")
                    .font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                Text("Finding controls and checking steps happens on this Mac, with no Jev key. When your Brain (Claude Code, Codex or Antigravity) plans a task, it still gets a screenshot.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if systemRAMGB > 0 {
                    hardwarePill
                        .padding(.top, 2)
                }
            }
        }
    }

    private var hardwarePill: some View {
        HStack(spacing: 5) {
            Image(systemName: "cpu")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Apple Silicon · \(systemRAMGB) GB RAM")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.35 : 0), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Apple Silicon with \(systemRAMGB) gigabytes of memory")
    }

    // MARK: - Profile Cards

    private var profileCardsSection: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                ProfileOptionCard(
                    title: "Unified",
                    badgeText: "Recommended",
                    badgeTone: .accent,
                    specText: "\(LocalVisionModelPreset.qwen3VL4B.shortName) · \(unifiedSizeLabel)",
                    description: "One compact model for finding controls, checking steps and planning 1–3 step commands. Lighter on memory.",
                    isSelected: selectedProfile == .unified,
                    isInstalled: visionState.areReady(modelIDs(for: .unified)),
                    isDownloadingThisCard: isDownloading && activeProfileForDownload == .unified,
                    isDisabled: isDownloading,
                    onSelect: { selectProfile(.unified) }
                )

                ProfileOptionCard(
                    title: "Dual-Model Turbo",
                    badgeText: StartupVisionPromptPolicy.dualTurboNote(systemRAMGB: systemRAMGB),
                    badgeTone: StartupVisionPromptPolicy.fitsDualTurbo(systemRAMGB: systemRAMGB) ? .positive : .neutral,
                    specText: "\(LocalVisionModelPreset.gemma4E2B.shortName) + \(LocalVisionModelPreset.qwen3VL4B.shortName) · \(dualTurboSizeLabel)",
                    description: "A small model for quick screen checks plus a larger one for finding controls.",
                    isSelected: selectedProfile == .dualTurbo,
                    isInstalled: visionState.areReady(modelIDs(for: .dualTurbo)),
                    isDownloadingThisCard: isDownloading && activeProfileForDownload == .dualTurbo,
                    isDisabled: isDownloading,
                    onSelect: { selectProfile(.dualTurbo) }
                )
            }
        }
    }

    // MARK: - Action & Live Progress Area

    @ViewBuilder
    private var actionAreaSection: some View {
        if !isDownloading && isSelectedProfileReady {
            readyBanner
        } else if isDownloading {
            liveProgressCard
        } else if let error = visionState.errorMessage(for: selectedModelIDs) {
            errorCard(message: error)
        } else {
            downloadPromptCard
        }
    }

    private var readyBanner: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.green)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Local Vision Ready")
                    .font(.headline)
                Text(readySubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospacedDigit()
            }

            Spacer(minLength: 8)

            Button("Start using Superdive") {
                finishReady()
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .fixedSize()
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassEffect(
            .regular.tint(Color.green.opacity(colorScheme == .dark ? 0.18 : 0.12)),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                Color.green.opacity(contrast == .increased ? 0.75 : 0.30),
                lineWidth: contrast == .increased ? 1.25 : 0.75
            )
        )
        .accessibilityElement(children: .contain)
    }

    private var liveProgressCard: some View {
        let trackingIDs = activeTrackingModelIDs
        let progress = visionState.aggregateProgress(for: trackingIDs)
        let warmingGPU = visionState.isLoadingGPU(for: trackingIDs)
        let percent = Int((progress.fraction * 100).rounded())
        let statusLine = progress.statusText.isEmpty
            ? (warmingGPU ? "Warming Metal GPU…" : "Preparing download…")
            : progress.statusText
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)

                Text(statusLine)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: statusLine)

                Spacer(minLength: 8)

                if let stepLabel = batchStepLabel(for: trackingIDs) {
                    Text(stepLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(Capsule(style: .continuous).fill(.quaternary.opacity(0.5)))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.32 : 0.10), lineWidth: 0.5)
                        )
                }
            }

            ProgressView(value: progress.fraction, total: 1.0)
                .progressViewStyle(.linear)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: progress.fraction)
                .accessibilityLabel(statusLine)
                .accessibilityValue("\(percent) percent")

            HStack(alignment: .center, spacing: 10) {
                Text(byteProgressText(progress: progress, percent: percent))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(reduceMotion ? .identity : .numericText())

                Spacer(minLength: 8)

                Button("Cancel", role: .cancel, action: onCancelDownload)
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .accessibilityHint("Cancels the local vision model download")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassEffect(
            .regular.tint(Color.accentColor.opacity(0.10)),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                Color.accentColor.opacity(contrast == .increased ? 0.65 : 0.18),
                lineWidth: contrast == .increased ? 1.25 : 0.75
            )
        )
        .accessibilityElement(children: .contain)
    }

    private func errorCard(message: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.red)
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("Download didn’t complete")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("Retry") {
                startSelectedDownload()
            }
            .buttonStyle(.glassProminent)
            .controlSize(.regular)
            .keyboardShortcut(.defaultAction)
            .accessibilityHint("Retries downloading the selected local vision profile")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassEffect(
            .regular.tint(Color.red.opacity(colorScheme == .dark ? 0.18 : 0.12)),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                Color.red.opacity(contrast == .increased ? 0.75 : 0.32),
                lineWidth: contrast == .increased ? 1.25 : 0.75
            )
        )
        .accessibilityElement(children: .contain)
    }

    private var downloadPromptCard: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(selectedProfile == .dualTurbo ? "Dual-Model Turbo" : "Unified Profile")
                    .font(.subheadline.weight(.semibold))
                Text(downloadCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                startSelectedDownload()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .accessibilityHidden(true)
                    Text("Download & Enable")
                    Text("(\(selectedSizeLabel))")
                        .monospacedDigit()
                        .opacity(0.88)
                }
                .padding(.horizontal, 4)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .fixedSize()
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel("Download and enable \(selectedProfile.label), approximately \(selectedSizeLabel)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassEffect(
            .regular.tint(Color.accentColor.opacity(0.08)),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                Color.primary.opacity(contrast == .increased ? 0.45 : 0.08),
                lineWidth: contrast == .increased ? 1 : 0.5
            )
        )
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 12) {
            Divider()

            HStack(spacing: 10) {
                Button("Use Ollama instead") {
                    localVision.backend = .ollama
                    localVision.dismissedStartupDownloadPrompt = true
                    onChooseOllama()
                }
                .buttonStyle(.link)
                .font(.callout)
                .disabled(isDownloading)
                .accessibilityHint("Switches Superdive to a local Ollama server instead of MLX")

                Text("·")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)

                Button("Use Jev Cloud Key") {
                    localVision.backend = .jev
                    localVision.dismissedStartupDownloadPrompt = true
                    onChooseJev()
                }
                .buttonStyle(.link)
                .font(.callout)
                .disabled(isDownloading)
                .accessibilityHint("Switches Superdive to Jev Cloud with an API key")

                Spacer(minLength: 8)

                Button("Not now") {
                    localVision.dismissedStartupDownloadPrompt = true
                    onDismiss()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(isDownloading)
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("Dismisses this window without downloading a local vision model")
            }
        }
    }

    // MARK: - State & Actions

    private var selectedProfile: LocalMLXProfile {
        switch localVision.mlxProfile {
        case .dualTurbo:
            .dualTurbo
        case .unified, .custom:
            .unified
        }
    }

    private var isDownloading: Bool {
        visionState.isDownloadingAny
    }

    private var selectedModelIDs: [String] {
        modelIDs(for: selectedProfile)
    }

    private var isSelectedProfileReady: Bool {
        visionState.areReady(selectedModelIDs)
    }

    private var activeTrackingModelIDs: [String] {
        if !visionState.activeDownloadOrder.isEmpty {
            return visionState.activeDownloadOrder
        }
        return selectedModelIDs
    }

    private var activeProfileForDownload: LocalMLXProfile {
        let activeIDs = Set(activeTrackingModelIDs)
        let dualIDs = Set(modelIDs(for: .dualTurbo))
        if activeIDs.count > 1 || (dualIDs.count > 1 && activeIDs == dualIDs) {
            return .dualTurbo
        }
        return selectedProfile
    }

    private var unifiedSizeLabel: String {
        LocalVisionModelPreset.qwen3VL4B.formattedSize
    }

    private var dualTurboSizeLabel: String {
        LocalVisionModelPreset.formatApproximateBytes(
            LocalVisionModelPreset.gemma4E2B.approximateBytes + LocalVisionModelPreset.qwen3VL4B.approximateBytes
        )
    }

    private var selectedSizeLabel: String {
        selectedProfile == .dualTurbo ? dualTurboSizeLabel : unifiedSizeLabel
    }

    private var downloadCaption: String {
        let ids = selectedModelIDs
        let installedCount = ids.filter { visionState.isInstalled($0) }.count
        if ids.count > 1 && installedCount > 0 && installedCount < ids.count {
            return "\(installedCount) of \(ids.count) models already cached — only the missing model downloads."
        }
        return "Downloads once from Hugging Face and stays on your Mac."
    }

    private var readySubtitle: String {
        let ids = selectedModelIDs
        let diskBytes = ids.reduce(Int64(0)) { partial, id in
            partial + max(Int64(0), visionState.diskUsageBytes[id] ?? 0)
        }
        let profileSummary = selectedProfile == .dualTurbo
            ? "Dual-Model Turbo is ready on Apple Silicon."
            : "\(LocalVisionModelPreset.qwen3VL4B.shortName) is ready on Apple Silicon."
        if diskBytes > 0 {
            return "\(profileSummary) (\(LocalVisionUIState.formatBytes(diskBytes)) cached)"
        }
        return profileSummary
    }

    private func modelIDs(for profile: LocalMLXProfile) -> [String] {
        var probe = localVision
        probe.backend = .localMLX
        probe.mlxProfile = profile
        let required = probe.requiredMLXModelIDs
        if !required.isEmpty {
            return required
        }
        switch profile {
        case .unified, .custom:
            return [LocalVisionModelPreset.qwen3VL4B.id]
        case .dualTurbo:
            return [LocalVisionModelPreset.gemma4E2B.id, LocalVisionModelPreset.qwen3VL4B.id]
        }
    }

    private func selectProfile(_ profile: LocalMLXProfile) {
        guard !isDownloading else { return }
        if reduceMotion {
            localVision.mlxProfile = profile
        } else {
            withAnimation(.snappy(duration: 0.18)) {
                localVision.mlxProfile = profile
            }
        }
    }

    private func startSelectedDownload() {
        let profile = selectedProfile
        localVision.backend = .localMLX
        localVision.mlxProfile = profile
        onStartDownload(profile)
    }

    private func finishReady() {
        localVision.backend = .localMLX
        localVision.mlxProfile = selectedProfile
        localVision.dismissedStartupDownloadPrompt = true
        onDismiss()
    }

    private func batchStepLabel(for modelIDs: [String]) -> String? {
        guard modelIDs.count > 1 else { return nil }
        if let activeIndex = modelIDs.firstIndex(where: { id in
            guard let progress = visionState.activeDownloads[id] else { return false }
            switch progress.phase {
            case .downloading, .loadingGPU:
                return true
            case .notDownloaded, .ready, .failed:
                return false
            }
        }) {
            return "Model \(activeIndex + 1) of \(modelIDs.count)"
        }
        let completed = modelIDs.filter { visionState.isInstalled($0) }.count
        let current = min(completed + 1, modelIDs.count)
        return "Model \(current) of \(modelIDs.count)"
    }

    private func byteProgressText(
        progress: (fraction: Double, completedBytes: Int64, totalBytes: Int64, statusText: String),
        percent: Int
    ) -> String {
        if progress.totalBytes > 0 {
            let completed = LocalVisionUIState.formatBytes(progress.completedBytes)
            let total = LocalVisionUIState.formatBytes(progress.totalBytes)
            return "\(completed) of \(total) · \(percent)%"
        }
        return "\(percent)%"
    }
}

// MARK: - Profile Option Card

private struct ProfileOptionCard: View {
    enum BadgeTone {
        case accent
        case positive
        case neutral
    }

    let title: String
    let badgeText: String
    let badgeTone: BadgeTone
    let specText: String
    let description: String
    let isSelected: Bool
    let isInstalled: Bool
    let isDownloadingThisCard: Bool
    let isDisabled: Bool
    let onSelect: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .center, spacing: 6) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)

                        badgePill(text: badgeText, tone: badgeTone)

                        if isInstalled {
                            installedPill
                        }
                    }

                    Text(specText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                    Text(description)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                selectionIndicator
                    .padding(.top, 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .glassEffect(
                .regular
                    .tint(isSelected ? Color.accentColor.opacity(0.18) : nil)
                    .interactive(!isDisabled),
                in: shape
            )
            .overlay(cardBorder(shape: shape))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled && !isSelected ? 0.55 : 1.0)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.14)) {
                    isHovered = hovering
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Selects the \(title) local vision profile")
    }

    @ViewBuilder
    private var selectionIndicator: some View {
        if isDownloadingThisCard {
            ProgressView()
                .controlSize(.small)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
        } else {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 18, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                .accessibilityHidden(true)
        }
    }

    private func badgePill(text: String, tone: BadgeTone) -> some View {
        let foreground: Color
        let fill: Color
        switch tone {
        case .accent:
            foreground = .accentColor
            fill = Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.13)
        case .positive:
            foreground = .green
            fill = Color.green.opacity(colorScheme == .dark ? 0.22 : 0.13)
        case .neutral:
            foreground = .secondary
            fill = Color.secondary.opacity(colorScheme == .dark ? 0.18 : 0.11)
        }

        return Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(foreground)
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(fill))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(foreground.opacity(contrast == .increased ? 0.45 : 0.18), lineWidth: 0.5)
            )
            .fixedSize()
    }

    private var installedPill: some View {
        Label("Installed", systemImage: "checkmark.circle.fill")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.green)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.green.opacity(colorScheme == .dark ? 0.20 : 0.12))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.green.opacity(contrast == .increased ? 0.48 : 0.20), lineWidth: 0.5)
            )
            .fixedSize()
    }

    private func cardBorder(shape: RoundedRectangle) -> some View {
        let strokeColor: Color
        let lineWidth: CGFloat
        if isSelected {
            strokeColor = Color.accentColor.opacity(contrast == .increased ? 0.95 : 0.62)
            lineWidth = contrast == .increased ? 1.5 : 1.0
        } else if contrast == .increased {
            strokeColor = Color.secondary.opacity(0.55)
            lineWidth = 1.0
        } else {
            strokeColor = Color.primary.opacity((isHovered && !isDisabled) ? 0.14 : 0.0)
            lineWidth = 0.75
        }
        return shape.strokeBorder(strokeColor, lineWidth: lineWidth)
    }

    private var accessibilitySummary: String {
        var parts = [title, badgeText, specText, description]
        if isInstalled {
            parts.append("Installed")
        }
        return parts.joined(separator: ". ")
    }
}
