import Foundation
import Testing
import SuperdiveCore

@Suite struct LocalVisionSettingsTests {
    // MARK: - Enums & Presets

    @Test func backendAndProfileLabelsMatchExpectedCopy() {
        #expect(ReflexBackend.allCases == [.localMLX, .ollama, .groq, .jev])
        #expect(ReflexBackend.localMLX.label == "Built-in Local (MLX)")
        #expect(ReflexBackend.ollama.label == "Ollama / Local Server")
        #expect(ReflexBackend.groq.label == "Groq (Fast Cloud)")
        #expect(ReflexBackend.jev.label == "Jev (Cloud)")

        #expect(LocalMLXProfile.allCases == [.unified, .dualTurbo, .custom])
        #expect(LocalMLXProfile.unified.label == "Unified")
        #expect(LocalMLXProfile.dualTurbo.label == "Dual-Model Turbo")
        #expect(LocalMLXProfile.custom.label == "Custom")
    }

    @Test func coordinateSpaceRoundTripsThroughJSON() throws {
        for space in [LocalCoordinateSpace.normalized1000, .longSide1000, .unitFraction, .pixels] {
            let data = try JSONEncoder().encode(space)
            let decoded = try JSONDecoder().decode(LocalCoordinateSpace.self, from: data)
            #expect(decoded == space)
        }
    }

    @Test func presetsCatalogContainsVerifiedMLXReposAndMetadata() throws {
        let all = LocalVisionModelPreset.all
        #expect(all == [
            .qwen3VL4B,
            .gemma4E2B,
            .gemma4E4B,
            .uiTars7B,
            .gemma426BMoE,
        ])

        #expect(LocalVisionModelPreset.qwen3VL4B.id == "mlx-community/Qwen3-VL-4B-Instruct-4bit")
        #expect(LocalVisionModelPreset.qwen3VL4B.name == "Qwen3-VL 4B (4-bit)")
        #expect(LocalVisionModelPreset.qwen3VL4B.shortName == "Qwen3-VL 4B")
        #expect(LocalVisionModelPreset.qwen3VL4B.approximateBytes == 2_600_000_000)
        #expect(LocalVisionModelPreset.qwen3VL4B.recommendedRAMGB == 16)
        #expect(LocalVisionModelPreset.qwen3VL4B.coordinateSpace == .normalized1000)
        #expect(LocalVisionModelPreset.qwen3VL4B.supportsGrounding == true)
        #expect(LocalVisionModelPreset.qwen3VL4B.supportsFastReflex == true)
        #expect(LocalVisionModelPreset.qwen3VL4B.formattedSize == "~2.6 GB")

        #expect(LocalVisionModelPreset.gemma4E2B.id == "mlx-community/gemma-4-e2b-it-4bit")
        #expect(LocalVisionModelPreset.gemma4E2B.approximateBytes == 1_900_000_000)
        #expect(LocalVisionModelPreset.gemma4E2B.recommendedRAMGB == 16)
        #expect(LocalVisionModelPreset.gemma4E2B.supportsGrounding == false)
        #expect(LocalVisionModelPreset.gemma4E2B.supportsFastReflex == true)
        #expect(LocalVisionModelPreset.gemma4E2B.formattedSize == "~1.9 GB")

        #expect(LocalVisionModelPreset.gemma4E4B.id == "mlx-community/gemma-4-e4b-it-4bit")
        #expect(LocalVisionModelPreset.gemma4E4B.approximateBytes == 3_600_000_000)
        #expect(LocalVisionModelPreset.gemma4E4B.recommendedRAMGB == 16)
        #expect(LocalVisionModelPreset.gemma4E4B.supportsGrounding == true)
        #expect(LocalVisionModelPreset.gemma4E4B.supportsFastReflex == true)
        #expect(LocalVisionModelPreset.gemma4E4B.formattedSize == "~3.6 GB")

        #expect(LocalVisionModelPreset.uiTars7B.id == "mlx-community/UI-TARS-1.5-7B-4bit")
        #expect(LocalVisionModelPreset.uiTars7B.approximateBytes == 4_800_000_000)
        #expect(LocalVisionModelPreset.uiTars7B.recommendedRAMGB == 24)
        #expect(LocalVisionModelPreset.uiTars7B.supportsGrounding == true)
        #expect(LocalVisionModelPreset.uiTars7B.supportsFastReflex == false)
        #expect(LocalVisionModelPreset.uiTars7B.formattedSize == "~4.8 GB")

        #expect(LocalVisionModelPreset.gemma426BMoE.id == "mlx-community/gemma-4-26b-a4b-it-4bit")
        #expect(LocalVisionModelPreset.gemma426BMoE.approximateBytes == 15_500_000_000)
        #expect(LocalVisionModelPreset.gemma426BMoE.recommendedRAMGB == 32)
        #expect(LocalVisionModelPreset.gemma426BMoE.supportsGrounding == true)
        #expect(LocalVisionModelPreset.gemma426BMoE.supportsFastReflex == true)
        #expect(LocalVisionModelPreset.gemma426BMoE.formattedSize == "~15.5 GB")

        #expect(LocalVisionModelPreset.find(id: "mlx-community/Qwen3-VL-4B-Instruct-4bit") == .qwen3VL4B)
        #expect(LocalVisionModelPreset.find(id: "  mlx-community/qwen3-vl-4b-instruct-4bit  ") == .qwen3VL4B)
        #expect(LocalVisionModelPreset.find(id: "unknown/model") == nil)
        #expect(LocalVisionModelPreset.find(id: "   ") == nil)

        let encoded = try JSONEncoder().encode(LocalVisionModelPreset.qwen3VL4B)
        let decoded = try JSONDecoder().decode(LocalVisionModelPreset.self, from: encoded)
        #expect(decoded == .qwen3VL4B)
    }

    // MARK: - Defaults & Codable

    @Test func defaultsMatchRecommendedJevCloudPlusOCRSetup() {
        let settings = LocalVisionSettings()
        #expect(settings.backend == .jev)
        #expect(settings.mlxProfile == .unified)
        #expect(settings.unifiedModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(settings.turboReflexModelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(settings.turboGroundingModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(settings.fastPlannerEnabled == true)
        #expect(settings.visionOCREnabled == true)
        #expect(settings.ollamaBaseURL == "http://127.0.0.1:11434")
        #expect(settings.ollamaModel == "qwen3-vl:4b")
        #expect(settings.groqModel == LocalVisionSettings.defaultGroqModel)
        #expect(settings.dismissedStartupDownloadPrompt == false)

        #expect(settings.activeReflexModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(settings.activeGroundingModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(settings.requiredMLXModelIDs.isEmpty)
        #expect(settings.estimatedDownloadBytes == 0)
        #expect(settings.normalizedOllamaURL?.absoluteString == "http://127.0.0.1:11434")

        let localMLX = LocalVisionSettings(backend: .localMLX)
        #expect(localMLX.requiredMLXModelIDs == [LocalVisionModelPreset.qwen3VL4B.id])
        #expect(localMLX.estimatedDownloadBytes == 2_600_000_000)
    }

    @Test func codableRoundTripPreservesAllFields() throws {
        let original = LocalVisionSettings(
            backend: .ollama,
            mlxProfile: .dualTurbo,
            unifiedModelID: LocalVisionModelPreset.gemma4E4B.id,
            turboReflexModelID: LocalVisionModelPreset.gemma4E2B.id,
            turboGroundingModelID: LocalVisionModelPreset.uiTars7B.id,
            fastPlannerEnabled: false,
            visionOCREnabled: false,
            ollamaBaseURL: "https://ollama.local:8443/v1",
            ollamaModel: "gemma4:e4b",
            dismissedStartupDownloadPrompt: true
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(LocalVisionSettings.self, from: data)
        #expect(decoded == original)
    }

    @Test func backwardCompatibleDecodingHandlesEmptyPartialUnknownAndCorruptPayloads() throws {
        // Empty object predating all keys.
        let fromEmpty = try JSONDecoder().decode(LocalVisionSettings.self, from: Data("{}".utf8))
        #expect(fromEmpty == LocalVisionSettings())

        // Partial object preserves present fields and fills missing keys with defaults.
        let partialJSON = """
        {
          "backend": "jev",
          "visionOCREnabled": false,
          "dismissedStartupDownloadPrompt": true
        }
        """
        let fromPartial = try JSONDecoder().decode(LocalVisionSettings.self, from: Data(partialJSON.utf8))
        #expect(fromPartial.backend == .jev)
        #expect(fromPartial.mlxProfile == .unified)
        #expect(fromPartial.unifiedModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(fromPartial.fastPlannerEnabled == true)
        #expect(fromPartial.visionOCREnabled == false)
        #expect(fromPartial.dismissedStartupDownloadPrompt == true)

        // Unknown enum cases, unknown future keys, and corrupt field types fall back per-field without throwing.
        let corruptJSON = """
        {
          "backend": "quantumCloudV9",
          "mlxProfile": "quadTurbo",
          "unifiedModelID": 12345,
          "turboReflexModelID": null,
          "turboGroundingModelID": "mlx-community/UI-TARS-1.5-7B-4bit",
          "fastPlannerEnabled": "not-a-bool",
          "visionOCREnabled": [true],
          "ollamaBaseURL": { "nested": true },
          "ollamaModel": "llava:13b",
          "dismissedStartupDownloadPrompt": "yes",
          "futureUnknownField": "ignored"
        }
        """
        let fromCorrupt = try JSONDecoder().decode(LocalVisionSettings.self, from: Data(corruptJSON.utf8))
        #expect(fromCorrupt.backend == .jev)
        #expect(fromCorrupt.mlxProfile == .unified)
        #expect(fromCorrupt.unifiedModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(fromCorrupt.turboReflexModelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(fromCorrupt.turboGroundingModelID == LocalVisionModelPreset.uiTars7B.id)
        #expect(fromCorrupt.fastPlannerEnabled == true)
        #expect(fromCorrupt.visionOCREnabled == true)
        #expect(fromCorrupt.ollamaBaseURL == LocalVisionSettings.defaultOllamaBaseURL)
        #expect(fromCorrupt.ollamaModel == "llava:13b")
        #expect(fromCorrupt.dismissedStartupDownloadPrompt == false)

        // Non-object JSON value (e.g. corrupt string or array) still falls back safely.
        let fromWrongRoot = try JSONDecoder().decode(LocalVisionSettings.self, from: Data("\"corrupt\"".utf8))
        #expect(fromWrongRoot == LocalVisionSettings())
        let fromArrayRoot = try JSONDecoder().decode(LocalVisionSettings.self, from: Data("[]".utf8))
        #expect(fromArrayRoot == LocalVisionSettings())
    }

    // MARK: - Profile Routing, Deduplication & Download Estimation

    @Test func profileRoutingResolvesActiveModelsAcrossUnifiedDualTurboCustomAndOllama() {
        // Unified profile routes both reflex and grounding to unifiedModelID (with whitespace trim & blank fallback).
        var unified = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .unified,
            unifiedModelID: "  mlx-community/gemma-4-e4b-it-4bit \n"
        )
        #expect(unified.activeReflexModelID == LocalVisionModelPreset.gemma4E4B.id)
        #expect(unified.activeGroundingModelID == LocalVisionModelPreset.gemma4E4B.id)
        unified.unifiedModelID = "   "
        #expect(unified.activeReflexModelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(unified.activeGroundingModelID == LocalVisionModelPreset.qwen3VL4B.id)

        // Dual-Model Turbo splits reflex and grounding.
        var turbo = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .dualTurbo,
            turboReflexModelID: "  mlx-community/gemma-4-e2b-it-4bit ",
            turboGroundingModelID: " mlx-community/UI-TARS-1.5-7B-4bit  "
        )
        #expect(turbo.activeReflexModelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(turbo.activeGroundingModelID == LocalVisionModelPreset.uiTars7B.id)
        turbo.turboReflexModelID = ""
        turbo.turboGroundingModelID = "\t\n"
        #expect(turbo.activeReflexModelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(turbo.activeGroundingModelID == LocalVisionModelPreset.qwen3VL4B.id)

        // Custom profile also reads turboReflexModelID and turboGroundingModelID.
        let custom = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: "my-org/custom-fast-vlm",
            turboGroundingModelID: "my-org/custom-grounder"
        )
        #expect(custom.activeReflexModelID == "my-org/custom-fast-vlm")
        #expect(custom.activeGroundingModelID == "my-org/custom-grounder")

        // Ollama backend always routes both reflex and grounding to ollamaModel (or default if blank).
        var ollama = LocalVisionSettings(
            backend: .ollama,
            mlxProfile: .dualTurbo,
            ollamaModel: "  qwen2.5vl:7b  "
        )
        #expect(ollama.activeReflexModelID == "qwen2.5vl:7b")
        #expect(ollama.activeGroundingModelID == "qwen2.5vl:7b")
        ollama.ollamaModel = "   "
        #expect(ollama.activeReflexModelID == LocalVisionSettings.defaultOllamaModel)
        #expect(ollama.activeGroundingModelID == LocalVisionSettings.defaultOllamaModel)
    }

    @Test func requiredMLXModelIDsDeduplicatesAndRespectsBackend() {
        // Unified: single model.
        let unified = LocalVisionSettings(backend: .localMLX, mlxProfile: .unified)
        #expect(unified.requiredMLXModelIDs == [LocalVisionModelPreset.qwen3VL4B.id])

        // Dual-Turbo with distinct models: ordered [reflex, grounding].
        let turboDistinct = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo)
        #expect(turboDistinct.requiredMLXModelIDs == [
            LocalVisionModelPreset.gemma4E2B.id,
            LocalVisionModelPreset.qwen3VL4B.id,
        ])

        // Custom where both roles point to the same model (even with whitespace): deduplicated to one entry.
        let customSame = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: " mlx-community/gemma-4-e4b-it-4bit ",
            turboGroundingModelID: "mlx-community/gemma-4-e4b-it-4bit"
        )
        #expect(customSame.requiredMLXModelIDs == [LocalVisionModelPreset.gemma4E4B.id])

        // Non-MLX backends require zero local MLX models.
        #expect(LocalVisionSettings(backend: .ollama, mlxProfile: .dualTurbo).requiredMLXModelIDs == [])
        #expect(LocalVisionSettings(backend: .jev, mlxProfile: .dualTurbo).requiredMLXModelIDs == [])
    }

    @Test func estimatedDownloadBytesSumsRequiredModelsWithUnknownFallback() {
        // Unified default (Qwen3-VL 4B = 2.6 GB).
        let unified = LocalVisionSettings(backend: .localMLX, mlxProfile: .unified)
        #expect(unified.estimatedDownloadBytes == 2_600_000_000)

        // Dual-Turbo default (Gemma 4 E2B 1.9 GB + Qwen3-VL 4B 2.6 GB = 4.5 GB).
        let turbo = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo)
        #expect(turbo.estimatedDownloadBytes == 4_500_000_000)

        // Deduplicated known model is counted once.
        let sameKnown = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: LocalVisionModelPreset.uiTars7B.id,
            turboGroundingModelID: LocalVisionModelPreset.uiTars7B.id
        )
        #expect(sameKnown.estimatedDownloadBytes == 4_800_000_000)

        // Mix of known (UI-TARS 7B = 4.8 GB) and unknown custom model (default 3.0 GB).
        let mixed = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: "acme/custom-reflex-4bit",
            turboGroundingModelID: LocalVisionModelPreset.uiTars7B.id
        )
        #expect(mixed.estimatedDownloadBytes == 7_800_000_000)

        // Identical unknown custom ID is deduplicated and counted once (3.0 GB).
        let sameUnknown = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: "acme/custom-only",
            turboGroundingModelID: "acme/custom-only"
        )
        #expect(sameUnknown.estimatedDownloadBytes == 3_000_000_000)

        // Non-MLX backends estimate 0 download bytes.
        #expect(LocalVisionSettings(backend: .ollama).estimatedDownloadBytes == 0)
        #expect(LocalVisionSettings(backend: .jev).estimatedDownloadBytes == 0)
    }

    // MARK: - Ollama URL Normalization

    @Test func normalizedOllamaURLHandlesValidDefaultsTrailingSlashesAndInvalidInputs() {
        var settings = LocalVisionSettings()
        #expect(settings.normalizedOllamaURL?.absoluteString == "http://127.0.0.1:11434")

        settings.ollamaBaseURL = "   http://127.0.0.1:11434///  "
        #expect(settings.normalizedOllamaURL?.absoluteString == "http://127.0.0.1:11434")

        settings.ollamaBaseURL = "localhost:11434/"
        #expect(settings.normalizedOllamaURL?.absoluteString == "http://localhost:11434")

        settings.ollamaBaseURL = "HTTPS://ollama.internal:8443/proxy/?foo=bar#frag"
        #expect(settings.normalizedOllamaURL?.absoluteString == "https://ollama.internal:8443/proxy")

        // Blank falls back to default Ollama URL.
        settings.ollamaBaseURL = "   \n "
        #expect(settings.normalizedOllamaURL?.absoluteString == LocalVisionSettings.defaultOllamaBaseURL)

        // Malformed or non-HTTP(S) URLs return nil.
        for bad in [
            "ftp://127.0.0.1:11434",
            "file:///etc/passwd",
            "mailto:user@example.com",
            "not a url",
            "/etc/passwd",
            "http://",
            "://broken",
        ] {
            settings.ollamaBaseURL = bad
            #expect(settings.normalizedOllamaURL == nil, "Expected nil for invalid URL: \(bad)")
        }
    }

    // MARK: - Path-Traversal Safe Model Directory Naming

    @Test func sanitizedModelDirectoryNamePreservesDistinctPresetsAndBlocksTraversal() {
        // Every preset maps to a readable, distinct single directory component.
        let presetDirs = LocalVisionModelPreset.all.map { LocalVisionSettings.sanitizedModelDirectoryName(for: $0.id) }
        #expect(Set(presetDirs).count == LocalVisionModelPreset.all.count)
        #expect(LocalVisionSettings.sanitizedModelDirectoryName(for: LocalVisionModelPreset.qwen3VL4B.id) == "mlx-community--Qwen3-VL-4B-Instruct-4bit")
        #expect(LocalVisionSettings.sanitizedModelDirectoryName(for: LocalVisionModelPreset.uiTars7B.id) == "mlx-community--UI-TARS-1.5-7B-4bit")

        // Forwarding statics on preset & progress return identical results.
        let sampleID = LocalVisionModelPreset.gemma4E2B.id
        #expect(LocalVisionModelPreset.sanitizedModelDirectoryName(for: sampleID) == LocalVisionSettings.sanitizedModelDirectoryName(for: sampleID))
        #expect(LocalVisionModelProgress.sanitizedModelDirectoryName(for: sampleID) == LocalVisionSettings.sanitizedModelDirectoryName(for: sampleID))

        let baseDir = URL(fileURLWithPath: "/tmp/superdive-models", isDirectory: true).standardizedFileURL
        let adversarialInputs = [
            "",
            "   ",
            ".",
            "..",
            "...",
            "....",
            "../etc/passwd",
            "../../secret",
            "foo/../bar",
            "foo\\..\\bar",
            "/etc/passwd",
            "///",
            ".hidden",
            "..hidden",
            "--leading-dash",
            "trailing-dot.",
            "null\u{0000}byte",
            "qwen3-vl:4b",
            String(repeating: "a", count: 400),
            String(repeating: "a", count: 179) + ".b",
        ]

        for input in adversarialInputs {
            let safe = LocalVisionSettings.sanitizedModelDirectoryName(for: input)
            #expect(!safe.isEmpty, "Empty result for input: \(input)")
            #expect(safe != "." && safe != "..", "Dot segment for input: \(input)")
            #expect(!safe.contains(".."), "Contained '..' for input: \(input) -> \(safe)")
            #expect(!safe.contains("/"), "Contained '/' for input: \(input) -> \(safe)")
            #expect(!safe.contains("\\"), "Contained '\\\\' for input: \(input) -> \(safe)")
            #expect(!safe.contains("\0"), "Contained NUL for input: \(input) -> \(safe)")
            #expect(!safe.hasPrefix("."), "Leading '.' for input: \(input) -> \(safe)")
            #expect(!safe.hasPrefix("-"), "Leading '-' for input: \(input) -> \(safe)")
            #expect(!safe.hasSuffix("."), "Trailing '.' for input: \(input) -> \(safe)")
            #expect(safe.utf8.count <= 180, "Exceeded 180 bytes for input: \(input)")

            let resolved = baseDir.appendingPathComponent(safe, isDirectory: true).standardizedFileURL
            #expect(resolved.deletingLastPathComponent() == baseDir, "Escaped baseDir for input: \(input) -> \(resolved.path)")
        }
    }

    // MARK: - Inference & Download Progress Contracts

    @Test func inferenceOutputProgressAndEngineProtocolWorkUnderStrictConcurrency() async throws {
        let defaultOutput = LocalVisionOutput()
        #expect(defaultOutput.text == "")
        #expect(defaultOutput.latency == .zero)
        #expect(defaultOutput.promptTokens == 0)
        #expect(defaultOutput.completionTokens == 0)

        let progress = LocalVisionModelProgress(
            modelID: LocalVisionModelPreset.qwen3VL4B.id,
            phase: .downloading,
            fractionCompleted: 0.42,
            completedBytes: 1_092_000_000,
            totalBytes: 2_600_000_000,
            statusText: "Downloading weights…",
            errorMessage: nil
        )
        #expect(progress.id == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(progress.phase == .downloading)
        #expect(progress.fractionCompleted == 0.42)

        for phase in [
            LocalVisionDownloadPhase.notDownloaded,
            .downloading,
            .loadingGPU,
            .ready,
            .failed,
        ] {
            let data = try JSONEncoder().encode(phase)
            let decoded = try JSONDecoder().decode(LocalVisionDownloadPhase.self, from: data)
            #expect(decoded == phase)
        }

        let engine: any LocalVisionEngine = StubLocalVisionEngine(
            readyModels: [LocalVisionModelPreset.qwen3VL4B.id],
            cannedOutput: LocalVisionOutput(
                text: "YES",
                latency: .milliseconds(35),
                promptTokens: 64,
                completionTokens: 1
            )
        )
        #expect(await engine.isModelReady(LocalVisionModelPreset.qwen3VL4B.id) == true)
        #expect(await engine.isModelReady(LocalVisionModelPreset.uiTars7B.id) == false)

        let reply = try await engine.complete(
            modelID: LocalVisionModelPreset.qwen3VL4B.id,
            systemPrompt: "Answer YES or NO.",
            userPrompt: "Is the screen ready?",
            image: nil,
            maxTokens: 4,
            temperature: 0.0
        )
        #expect(reply.text == "YES")
        #expect(reply.latency == .milliseconds(35))
        #expect(reply.promptTokens == 64)
        #expect(reply.completionTokens == 1)
    }
}

private struct StubLocalVisionEngine: LocalVisionEngine {
    let readyModels: Set<String>
    let cannedOutput: LocalVisionOutput

    func complete(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) async throws -> LocalVisionOutput {
        cannedOutput
    }

    func isModelReady(_ modelID: String) async -> Bool {
        readyModels.contains(modelID)
    }
}
