import Foundation

/// Builds the Brain for the chosen harness, and lists the models Settings suggests for each.
public enum BrainFactory {
    /// Suggested models per harness, default first. Users may type any other model id.
    public static let suggestedModels: [HarnessKind: [String]] = [
        .claudeCode: ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"],
        .codex: ["gpt-6-sol", "gpt-6-astra", "gpt-6-luna"],
        .antigravity: ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "claude-sonnet-5-5", "claude-opus-5-5"],
    ]

    /// Faster model defaults per harness for `SpeedPreset.fastest`.
    public static let fastestModels: [HarnessKind: String] = [
        .claudeCode: "claude-haiku-5-5",
        .codex: "gpt-6-astra",
        .antigravity: "gemini-4-hydrogen",
    ]

    /// Effort levels each harness accepts.
    public static let efforts: [HarnessKind: [String]] = [
        .claudeCode: ["low", "medium", "high", "xhigh", "max"],
        // From `codex app-server` model/list on 0.164.0: every listed model takes these; some also take "ultra".
        .codex: ["low", "medium", "high", "xhigh", "max"],
        .antigravity: ["low", "medium", "high", "xhigh"],
    ]

    public static func suggestedModels(for kind: HarnessKind) -> [String] { suggestedModels[kind] ?? [] }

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

    /// The Brain for `kind`. An empty model or effort falls back to the harness default. Share one runner across
    /// Brains so the login-shell PATH resolves once.
    public static func make(kind: HarnessKind, model: String, effort: String,
                            runner: any ProcessRunner = FoundationProcessRunner()) -> any HarnessBrain {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultModel(for: kind) : model
        let effort = effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "low" : effort
        switch kind {
        case .claudeCode: return ClaudeCodeBrain(model: model, effort: effort, runner: runner)
        case .codex: return CodexBrain(model: model, effort: effort, runner: runner)
        case .antigravity: return AntigravityBrain(model: model, effort: effort, runner: runner)
        }
    }

    public static func make(settings: ServiceSettings, runner: any ProcessRunner = FoundationProcessRunner()) -> any HarnessBrain {
        let resolved = settings.resolvedSpeed
        return make(kind: settings.brain, model: resolved.model, effort: resolved.effort, runner: runner)
    }
}
