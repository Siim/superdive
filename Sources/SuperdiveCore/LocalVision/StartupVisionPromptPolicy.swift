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

    /// Whether Dual-Model Turbo is a great fit for a Mac with this much memory.
    public static func fitsDualTurbo(systemRAMGB: Int) -> Bool { systemRAMGB >= dualTurboRecommendedRAMGB }

    /// What the Dual-Model Turbo card says of this Mac.
    public static func dualTurboNote(systemRAMGB: Int) -> String {
        fitsDualTurbo(systemRAMGB: systemRAMGB) ? "Great fit for your \(systemRAMGB) GB Mac" : "Best with \(dualTurboRecommendedRAMGB) GB+ RAM"
    }
}
