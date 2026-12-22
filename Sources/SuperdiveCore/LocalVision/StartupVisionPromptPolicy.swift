import Foundation

/// Pure policy decisions for the first-launch Local Vision download prompt,
/// overall vision-backend readiness, and Apple Silicon RAM guidance.
public enum StartupVisionPromptPolicy: Sendable {
    /// Minimum unified memory (in GB) where Dual-Model Turbo is called out as a great fit.
    public static let dualTurboRecommendedRAMGB = 24

    /// Whether the app should present the startup Local Vision download assistant on launch.
    public static func shouldShowPrompt(
        settings: LocalVisionSettings,
        installedModelIDs: Set<String>,
        isDemo: Bool,
        hasCLIRun: Bool,
        explicitWindow: String?
    ) -> Bool {
        if isDemo || hasCLIRun || explicitWindow != nil {
            return false
        }
        guard settings.backend == .localMLX else {
            return false
        }
        guard !settings.dismissedStartupDownloadPrompt else {
            return false
        }
        let required = settings.requiredMLXModelIDs
        if required.allSatisfy({ installedModelIDs.contains($0) }) {
            return false
        }
        return true
    }

    /// Whether the currently configured vision/reflex backend is set up to serve requests. Whether an Ollama server runs
    /// is asked before a task (`OllamaVisionEngine.problem`). Jev never stands in for it: a user who keeps the screenshots
    /// on a server of their own didn't choose to send them to Jev when that server stops.
    public static func isVisionReady(
        settings: LocalVisionSettings,
        installedModelIDs: Set<String>,
        hasJevKey: Bool,
        hasGroqKey: Bool = false
    ) -> Bool {
        switch settings.backend {
        case .localMLX:
            let required = settings.requiredMLXModelIDs
            let allInstalled = !required.isEmpty && required.allSatisfy { installedModelIDs.contains($0) }
            return allInstalled || hasJevKey
        case .ollama:
            let hasModel = !settings.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasModel && settings.normalizedOllamaURL != nil
        case .groq:
            let hasModel = !settings.groqModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return (hasGroqKey && hasModel) || hasJevKey
        case .jev:
            return hasJevKey
        }
    }

    /// Sane default local MLX profile for a Mac with `ramGB` GB of unified memory.
    /// Always defaults to `.unified` (a single lightweight ~2.6 GB download) so onboarding stays fast.
    public static func recommendedProfile(forSystemRAMGB ramGB: Int) -> LocalMLXProfile {
        _ = ramGB
        return .unified
    }

    /// Human-readable RAM suitability note shown alongside a local MLX profile option.
    public static func ramRecommendationNote(for profile: LocalMLXProfile, systemRAMGB: Int) -> String {
        switch profile {
        case .unified:
            return "Recommended default — fast and light on memory"
        case .dualTurbo:
            if systemRAMGB >= dualTurboRecommendedRAMGB {
                return "Great fit for your \(systemRAMGB) GB Mac"
            }
            if systemRAMGB > 0 {
                return "Best on Macs with \(dualTurboRecommendedRAMGB) GB+ memory (this Mac has \(systemRAMGB) GB)"
            }
            return "Best on Macs with \(dualTurboRecommendedRAMGB) GB+ memory"
        case .custom:
            return "Uses your chosen reflex and grounding models"
        }
    }
}
