import Foundation

/// Builds the Brain for the chosen harness, and lists the models Settings suggests for each.
public enum BrainFactory {
    /// Suggested models per harness, default first. Users may type any other model id.
    public static let suggestedModels: [HarnessKind: [String]] = [
        .claudeCode: ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"],
        .codex: ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-astra", "gpt-6-luna"],
        .antigravity: ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "claude-sonnet-5-5", "claude-opus-5-5"],
    ]

    /// Faster model defaults per harness for `SpeedPreset.fastest`.
    public static let fastestModels: [HarnessKind: String] = [
        .claudeCode: "claude-haiku-5-5",
        .codex: "gpt-6.2-sol",
        .antigravity: "gemini-4-hydrogen",
    ]

    /// Effort levels each harness accepts.
    public static let efforts: [HarnessKind: [String]] = [
        .claudeCode: ["low", "medium", "high", "xhigh", "max"],
        // From `codex app-server` model/list on 0.178.0.
        .codex: ["low", "medium", "high", "xhigh", "max", "ultra"],
        .antigravity: ["low", "medium", "high", "xhigh"],
    ]

    public static func suggestedModels(for kind: HarnessKind) -> [String] { suggestedModels[kind] ?? [] }

    /// Suggested models for `kind`, appending any additional visible models found in the local catalog (for Codex,
    /// `~/.codex/models_cache.json`) after the static suggestions, deduplicated case-insensitively.
    public static func liveSuggestedModels(
        for kind: HarnessKind,
        home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> [String] {
        let base = suggestedModels(for: kind)
        guard kind == .codex else { return base }
        let live = CodexModelCatalog.availableModels(home: home)
        guard !live.isEmpty else { return base }
        var seen: Set<String> = []
        var merged: [String] = []
        for model in base + live {
            if seen.insert(model.lowercased()).inserted {
                merged.append(model)
            }
        }
        return merged
    }

    public static func defaultModel(for kind: HarnessKind) -> String { suggestedModels(for: kind).first ?? "" }

    public static func fastestModel(for kind: HarnessKind) -> String { fastestModels[kind] ?? defaultModel(for: kind) }

    /// Standard effort for `kind` under `SpeedPreset.default` (empty when the harness doesn't take an effort).
    public static func defaultEffort(for kind: HarnessKind) -> String {
        (efforts[kind]?.isEmpty == false) ? "low" : ""
    }

    /// Low effort for `kind` under `SpeedPreset.fastest` (empty when the harness doesn't take an effort).
    public static func fastestEffort(for kind: HarnessKind) -> String {
        (efforts[kind]?.isEmpty == false) ? "low" : ""
    }

    /// Fast-mode tier for `kind` under `SpeedPreset.fastest`.
    public static func fastestSpeedTier(for kind: HarnessKind) -> BrainSpeedTier {
        switch kind {
        case .claudeCode, .codex: .fast
        case .antigravity: .standard
        }
    }

    /// The Brain for `kind`. An empty model or effort falls back to the harness default. Share one runner across
    /// Brains so the login-shell PATH resolves once.
    public static func make(kind: HarnessKind, model: String, effort: String,
                            speedTier: BrainSpeedTier = .standard,
                            runner: any ProcessRunner = FoundationProcessRunner()) -> any HarnessBrain {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultModel(for: kind) : model
        let effort = effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "low" : effort
        let effectiveTier = speedTier.effective(for: kind)
        switch kind {
        case .claudeCode: return ClaudeCodeBrain(model: model, effort: effort, speedTier: effectiveTier, runner: runner)
        case .codex: return CodexBrain(model: model, effort: effort, speedTier: effectiveTier, runner: runner)
        case .antigravity: return AntigravityBrain(model: model, effort: effort, runner: runner)
        }
    }

    public static func make(settings: ServiceSettings, runner: any ProcessRunner = FoundationProcessRunner()) -> any HarnessBrain {
        let resolved = settings.resolvedSpeed
        return make(kind: settings.brain, model: resolved.model, effort: resolved.effort,
                    speedTier: resolved.speedTier, runner: runner)
    }
}
