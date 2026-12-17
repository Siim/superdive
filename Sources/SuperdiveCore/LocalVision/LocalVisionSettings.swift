import Foundation

/// Execution backend for Superdive's fast reflex checks and visual grounding (Tier 1 / Tier 1.5).
public enum ReflexBackend: String, Sendable, Equatable, Codable, CaseIterable {
    /// On-device Apple Silicon inference via MLX VLM models.
    case localMLX
    /// Local HTTP server compatible with Ollama (or OpenAI-style local VLM endpoint).
    case ollama
    /// Experimental ultra-fast cloud inference via Groq LPUs (e.g. `qwen/qwen3.8-27b`).
    case groq
    /// Cloud Jev service backend.
    case jev

    public var label: String {
        switch self {
        case .localMLX: "Built-in Local (MLX)"
        case .ollama: "Ollama / Local Server"
        case .groq: "Groq (Fast Cloud)"
        case .jev: "Jev (Cloud)"
        }
    }
}

/// Model allocation profile when running with `.localMLX`.
public enum LocalMLXProfile: String, Sendable, Equatable, Codable, CaseIterable {
    /// One VLM handles both fast reflex decisions and UI grounding.
    case unified
    /// Pair a lightweight fast reflex model with a dedicated grounding model.
    case dualTurbo
    /// User-specified reflex and grounding model IDs.
    case custom

    public var label: String {
        switch self {
        case .unified: "Unified"
        case .dualTurbo: "Dual-Model Turbo"
        case .custom: "Custom"
        }
    }
}

/// Coordinate convention emitted by a local VLM when returning bounding boxes or click points.
public enum LocalCoordinateSpace: String, Sendable, Equatable, Codable {
    /// Normalized 0...1000 `[x1, y1, x2, y2]` convention used by Qwen3-VL, Gemma 4, and UI-TARS.
    case normalized1000
    /// Aspect-preserving 0...1000 on the long axis and `0...(1000 * short / long)` on the short axis
    /// (empirically emitted by `qwen/qwen3.8-27b` and `qwen/qwen3.6-27b` on Groq).
    case longSide1000
    /// Normalized 0...1 fractional frame coordinates.
    case unitFraction
    /// Raw pixel coordinates in the input image.
    case pixels
}

/// Curated local MLX vision-language model preset with approximate size, memory guidance, and capabilities.
public struct LocalVisionModelPreset: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let shortName: String
    public let summary: String
    public let approximateBytes: Int64
    public let recommendedRAMGB: Int
    public let coordinateSpace: LocalCoordinateSpace
    public let supportsGrounding: Bool
    public let supportsFastReflex: Bool

    public init(
        id: String,
        name: String,
        shortName: String,
        summary: String,
        approximateBytes: Int64,
        recommendedRAMGB: Int,
        coordinateSpace: LocalCoordinateSpace = .normalized1000,
        supportsGrounding: Bool,
        supportsFastReflex: Bool
    ) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.summary = summary
        self.approximateBytes = approximateBytes
        self.recommendedRAMGB = recommendedRAMGB
        self.coordinateSpace = coordinateSpace
        self.supportsGrounding = supportsGrounding
        self.supportsFastReflex = supportsFastReflex
    }

    public static let qwen3VL4B = LocalVisionModelPreset(
        id: "mlx-community/Qwen3-VL-4B-Instruct-4bit",
        name: "Qwen3-VL 4B (4-bit)",
        shortName: "Qwen3-VL 4B",
        summary: "Balanced default model for both UI grounding and fast reflex checks.",
        approximateBytes: 2_600_000_000,
        recommendedRAMGB: 16,
        coordinateSpace: .normalized1000,
        supportsGrounding: true,
        supportsFastReflex: true
    )

    public static let gemma4E2B = LocalVisionModelPreset(
        id: "mlx-community/gemma-4-e2b-it-4bit",
        name: "Gemma 4 E2B (4-bit)",
        shortName: "Gemma 4 E2B",
        summary: "Ultra-fast lightweight reflex model for readiness, verification, and routing.",
        approximateBytes: 1_900_000_000,
        recommendedRAMGB: 16,
        coordinateSpace: .normalized1000,
        supportsGrounding: false,
        supportsFastReflex: true
    )

    public static let gemma4E4B = LocalVisionModelPreset(
        id: "mlx-community/gemma-4-e4b-it-4bit",
        name: "Gemma 4 E4B (4-bit)",
        shortName: "Gemma 4 E4B",
        summary: "Capable unified vision-language model for grounding and reflex decisions.",
        approximateBytes: 3_600_000_000,
        recommendedRAMGB: 16,
        coordinateSpace: .normalized1000,
        supportsGrounding: true,
        supportsFastReflex: true
    )

    public static let uiTars7B = LocalVisionModelPreset(
        id: "mlx-community/UI-TARS-1.5-7B-4bit",
        name: "UI-TARS 1.5 7B (4-bit)",
        shortName: "UI-TARS 7B",
        summary: "High-precision GUI grounding specialist for dense desktop interfaces.",
        approximateBytes: 4_800_000_000,
        recommendedRAMGB: 24,
        coordinateSpace: .normalized1000,
        supportsGrounding: true,
        supportsFastReflex: false
    )

    public static let gemma426BMoE = LocalVisionModelPreset(
        id: "mlx-community/gemma-4-26b-a4b-it-4bit",
        name: "Gemma 4 26B-A4B MoE (4-bit)",
        shortName: "Gemma 4 26B MoE",
        summary: "High-capacity mixture-of-experts model for maximum grounding and reflex quality.",
        approximateBytes: 15_500_000_000,
        recommendedRAMGB: 32,
        coordinateSpace: .normalized1000,
        supportsGrounding: true,
        supportsFastReflex: true
    )

    public static let all: [LocalVisionModelPreset] = [
        qwen3VL4B,
        gemma4E2B,
        gemma4E4B,
        uiTars7B,
        gemma426BMoE,
    ]

    /// Finds a known preset by Hugging Face repo ID (trimmed, exact match preferred with case-insensitive fallback).
    public static func find(id: String) -> LocalVisionModelPreset? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = all.first(where: { $0.id == trimmed }) {
            return exact
        }
        return all.first { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Human-readable approximate download size, e.g. `"~2.6 GB"`.
    public var formattedSize: String {
        Self.formatApproximateBytes(approximateBytes)
    }

    /// Formats a byte count using decimal GB/MB units (e.g. `2_600_000_000` -> `"~2.6 GB"`).
    public static func formatApproximateBytes(_ bytes: Int64) -> String {
        let clamped = max(Int64(0), bytes)
        let locale = Locale(identifier: "en_US_POSIX")
        if clamped >= 1_000_000_000 {
            let gb = Double(clamped) / 1_000_000_000.0
            return String(format: "~%.1f GB", locale: locale, gb)
        }
        let mb = Double(clamped) / 1_000_000.0
        return String(format: "~%.0f MB", locale: locale, mb)
    }

    /// Converts an arbitrary model ID into a safe single-component filesystem directory name.
    public static func sanitizedModelDirectoryName(for modelID: String) -> String {
        LocalVisionSettings.sanitizedModelDirectoryName(for: modelID)
    }
}

/// Persisted preferences for local vision inference, OCR, fast planning, and Ollama/MLX routing.
public struct LocalVisionSettings: Sendable, Equatable, Codable {
    public static let defaultOllamaBaseURL = "http://127.0.0.1:11434"
    public static let defaultOllamaModel = "qwen3-vl:4b"
    public static let defaultGroqModel = "qwen/qwen3.8-27b"
    public static let groqVisionModels: [String] = [
        "qwen/qwen3.8-27b",
        "qwen/qwen3.6-27b",
    ]
    public static let defaultUnknownModelBytes: Int64 = 3_000_000_000

    public var backend: ReflexBackend = .localMLX
    public var mlxProfile: LocalMLXProfile = .unified
    public var unifiedModelID: String = LocalVisionModelPreset.qwen3VL4B.id
    public var turboReflexModelID: String = LocalVisionModelPreset.gemma4E2B.id
    public var turboGroundingModelID: String = LocalVisionModelPreset.qwen3VL4B.id
    public var fastPlannerEnabled: Bool = true
    public var visionOCREnabled: Bool = true
    public var ollamaBaseURL: String = LocalVisionSettings.defaultOllamaBaseURL
    public var ollamaModel: String = LocalVisionSettings.defaultOllamaModel
    public var groqModel: String = LocalVisionSettings.defaultGroqModel
    public var dismissedStartupDownloadPrompt: Bool = false

    public init(
        backend: ReflexBackend = .localMLX,
        mlxProfile: LocalMLXProfile = .unified,
        unifiedModelID: String = LocalVisionModelPreset.qwen3VL4B.id,
        turboReflexModelID: String = LocalVisionModelPreset.gemma4E2B.id,
        turboGroundingModelID: String = LocalVisionModelPreset.qwen3VL4B.id,
        fastPlannerEnabled: Bool = true,
        visionOCREnabled: Bool = true,
        ollamaBaseURL: String = LocalVisionSettings.defaultOllamaBaseURL,
        ollamaModel: String = LocalVisionSettings.defaultOllamaModel,
        groqModel: String = LocalVisionSettings.defaultGroqModel,
        dismissedStartupDownloadPrompt: Bool = false
    ) {
        self.backend = backend
        self.mlxProfile = mlxProfile
        self.unifiedModelID = unifiedModelID
        self.turboReflexModelID = turboReflexModelID
        self.turboGroundingModelID = turboGroundingModelID
        self.fastPlannerEnabled = fastPlannerEnabled
        self.visionOCREnabled = visionOCREnabled
        self.ollamaBaseURL = ollamaBaseURL
        self.ollamaModel = ollamaModel
        self.groqModel = groqModel
        self.dismissedStartupDownloadPrompt = dismissedStartupDownloadPrompt
    }

    private enum CodingKeys: String, CodingKey {
        case backend
        case mlxProfile
        case unifiedModelID
        case turboReflexModelID
        case turboGroundingModelID
        case fastPlannerEnabled
        case visionOCREnabled
        case ollamaBaseURL
        case ollamaModel
        case groqModel
        case dismissedStartupDownloadPrompt
    }

    /// Reads saved local vision settings tolerantly: missing, unknown, or corrupt fields fall back to sane defaults.
    public init(from decoder: any Decoder) throws {
        self.init()
        guard let saved = try? decoder.container(keyedBy: CodingKeys.self) else {
            return
        }
        func read<Value: Decodable>(_ key: CodingKeys, _ target: inout Value) {
            if let found = (try? saved.decodeIfPresent(Value.self, forKey: key)) ?? nil {
                target = found
            }
        }
        read(.backend, &backend)
        read(.mlxProfile, &mlxProfile)
        read(.unifiedModelID, &unifiedModelID)
        read(.turboReflexModelID, &turboReflexModelID)
        read(.turboGroundingModelID, &turboGroundingModelID)
        read(.fastPlannerEnabled, &fastPlannerEnabled)
        read(.visionOCREnabled, &visionOCREnabled)
        read(.ollamaBaseURL, &ollamaBaseURL)
        read(.ollamaModel, &ollamaModel)
        read(.groqModel, &groqModel)
        read(.dismissedStartupDownloadPrompt, &dismissedStartupDownloadPrompt)
    }

    /// Effective model ID for fast reflex tasks (readiness, verification, routing).
    public var activeReflexModelID: String {
        if backend == .ollama {
            return Self.trimmed(ollamaModel, fallback: Self.defaultOllamaModel)
        }
        if backend == .groq {
            return Self.trimmed(groqModel, fallback: Self.defaultGroqModel)
        }
        switch mlxProfile {
        case .unified:
            return Self.trimmed(unifiedModelID, fallback: LocalVisionModelPreset.qwen3VL4B.id)
        case .dualTurbo, .custom:
            return Self.trimmed(turboReflexModelID, fallback: LocalVisionModelPreset.gemma4E2B.id)
        }
    }

    /// Effective model ID for UI element grounding / bounding-box localization.
    public var activeGroundingModelID: String {
        if backend == .ollama {
            return Self.trimmed(ollamaModel, fallback: Self.defaultOllamaModel)
        }
        if backend == .groq {
            return Self.trimmed(groqModel, fallback: Self.defaultGroqModel)
        }
        switch mlxProfile {
        case .unified:
            return Self.trimmed(unifiedModelID, fallback: LocalVisionModelPreset.qwen3VL4B.id)
        case .dualTurbo, .custom:
            return Self.trimmed(turboGroundingModelID, fallback: LocalVisionModelPreset.qwen3VL4B.id)
        }
    }

    /// Deduplicated ordered list of MLX model IDs required by the current configuration; empty when `backend != .localMLX`.
    public var requiredMLXModelIDs: [String] {
        guard backend == .localMLX else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for modelID in [activeReflexModelID, activeGroundingModelID] {
            if seen.insert(modelID).inserted {
                result.append(modelID)
            }
        }
        return result
    }

    /// Estimated total download size in bytes for `requiredMLXModelIDs` (unknown custom IDs default to 3 GB).
    public var estimatedDownloadBytes: Int64 {
        requiredMLXModelIDs.reduce(into: Int64(0)) { total, modelID in
            total += LocalVisionModelPreset.find(id: modelID)?.approximateBytes ?? Self.defaultUnknownModelBytes
        }
    }

    /// `ollamaBaseURL` normalized as an HTTP(S) base URL without trailing slashes, query, or fragment.
    /// Blank values fall back to `defaultOllamaBaseURL`; malformed or non-HTTP(S) values return `nil`.
    public var normalizedOllamaURL: URL? {
        let raw = ollamaBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = raw.isEmpty ? Self.defaultOllamaBaseURL : raw
        let addedScheme: Bool
        if !candidate.contains("://") {
            guard !candidate.contains(where: \.isWhitespace),
                  !candidate.hasPrefix("/"),
                  !candidate.contains(":/"),
                  !candidate.hasSuffix(":") else {
                return nil
            }
            candidate = "http://" + candidate
            addedScheme = true
        } else {
            addedScheme = false
        }

        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }

        if addedScheme, components.user != nil || components.password != nil {
            return nil
        }

        components.scheme = scheme
        components.query = nil
        components.fragment = nil

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path

        return components.url
    }

    /// Produces a safe single-component filesystem directory name for `modelID` with no `..`, `/`, or `\` traversal.
    public static func sanitizedModelDirectoryName(for modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown-model" }

        var buffer = ""
        buffer.reserveCapacity(min(trimmed.utf8.count, 180))
        for scalar in trimmed.unicodeScalars {
            if scalar == "/" || scalar == "\\" {
                buffer.append("--")
            } else if scalar.isASCII && (
                (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
                (scalar.value >= 0x41 && scalar.value <= 0x5A) || // A-Z
                (scalar.value >= 0x61 && scalar.value <= 0x7A) || // a-z
                scalar == "-" || scalar == "_" || scalar == "."
            ) {
                buffer.unicodeScalars.append(scalar)
            } else {
                buffer.append("_")
            }
        }

        while buffer.contains("..") {
            buffer = buffer.replacingOccurrences(of: "..", with: "_")
        }

        while let first = buffer.first, first == "." || first == "-" {
            buffer.removeFirst()
        }
        while let last = buffer.last, last == "." {
            buffer.removeLast()
        }

        if buffer.count > 180 {
            buffer = String(buffer.prefix(180))
            while let last = buffer.last, last == "." {
                buffer.removeLast()
            }
        }

        let hasAlphanumeric = buffer.unicodeScalars.contains { scalar in
            scalar.isASCII && (
                (scalar.value >= 0x30 && scalar.value <= 0x39) ||
                (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
                (scalar.value >= 0x61 && scalar.value <= 0x7A)
            )
        }
        guard hasAlphanumeric, !buffer.isEmpty, buffer != ".", buffer != ".." else {
            return "unknown-model"
        }
        return buffer
    }

    private static func trimmed(_ value: String, fallback: String) -> String {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? fallback : clean
    }
}

// MARK: - Inference & Download Progress Contracts

/// Raw completion output returned by a `LocalVisionEngine`.
public struct LocalVisionOutput: Sendable, Equatable {
    public var text: String
    public var latency: Duration
    public var promptTokens: Int
    public var completionTokens: Int

    public init(
        text: String = "",
        latency: Duration = .zero,
        promptTokens: Int = 0,
        completionTokens: Int = 0
    ) {
        self.text = text
        self.latency = latency
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

/// Abstract local VLM inference engine implemented by MLX (in `SuperdiveMac`) or Ollama HTTP adapters.
public protocol LocalVisionEngine: Sendable {
    func complete(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) async throws -> LocalVisionOutput

    func isModelReady(_ modelID: String) async -> Bool
}

/// Lifecycle phase of a local MLX model download and GPU load.
public enum LocalVisionDownloadPhase: String, Sendable, Equatable, Codable {
    case notDownloaded
    case downloading
    case loadingGPU
    case ready
    case failed
}

/// Snapshot of download/load progress for a single local model.
public struct LocalVisionModelProgress: Sendable, Equatable, Identifiable {
    public var id: String { modelID }
    public var modelID: String
    public var phase: LocalVisionDownloadPhase
    public var fractionCompleted: Double
    public var completedBytes: Int64
    public var totalBytes: Int64
    public var statusText: String
    public var errorMessage: String?

    public init(
        modelID: String,
        phase: LocalVisionDownloadPhase = .notDownloaded,
        fractionCompleted: Double = 0,
        completedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        statusText: String = "",
        errorMessage: String? = nil
    ) {
        self.modelID = modelID
        self.phase = phase
        self.fractionCompleted = fractionCompleted
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.statusText = statusText
        self.errorMessage = errorMessage
    }

    /// Converts an arbitrary model ID into a safe single-component filesystem directory name.
    public static func sanitizedModelDirectoryName(for modelID: String) -> String {
        LocalVisionSettings.sanitizedModelDirectoryName(for: modelID)
    }
}
