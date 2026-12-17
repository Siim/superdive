import Foundation
import SuperdiveCore
import Testing

@Suite struct StartupVisionPromptPolicyTests {
    // MARK: - shouldShowPrompt

    @Test func shouldShowPromptForLocalMLXWhenModelsMissingAndSuppressesForDefaultJev() {
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: LocalVisionSettings(),
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
        let settings = LocalVisionSettings(backend: .localMLX)
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )
    }

    @Test func shouldShowPromptSuppressesForDemoCLIRunAndExplicitWindow() {
        let settings = LocalVisionSettings(backend: .localMLX)

        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: true,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: true,
                explicitWindow: nil
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: "settings"
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: "setup"
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: ""
            ) == false
        )
    }

    @Test func shouldShowPromptSuppressesForNonMLXBackends() {
        let ollama = LocalVisionSettings(backend: .ollama)
        let jev = LocalVisionSettings(backend: .jev)

        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: ollama,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: jev,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
    }

    @Test func shouldShowPromptSuppressesWhenDismissed() {
        let settings = LocalVisionSettings(backend: .localMLX, dismissedStartupDownloadPrompt: true)
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
    }

    @Test func shouldShowPromptChecksRequiredModelsForUnifiedProfile() {
        let settings = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .unified,
            unifiedModelID: LocalVisionModelPreset.qwen3VL4B.id
        )

        // Unrelated installed model still triggers prompt.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [LocalVisionModelPreset.gemma4E2B.id],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )

        // Exact required model suppresses prompt.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [LocalVisionModelPreset.qwen3VL4B.id],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )

        // Superset of installed models suppresses prompt.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [
                    LocalVisionModelPreset.qwen3VL4B.id,
                    LocalVisionModelPreset.gemma4E2B.id,
                ],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
    }

    @Test func shouldShowPromptRequiresBothModelsForDualTurbo() {
        let settings = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .dualTurbo,
            turboReflexModelID: LocalVisionModelPreset.gemma4E2B.id,
            turboGroundingModelID: LocalVisionModelPreset.uiTars7B.id
        )

        // Missing both.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )

        // Only reflex installed -> grounding still missing -> show prompt.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [LocalVisionModelPreset.gemma4E2B.id],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )

        // Only grounding installed -> reflex still missing -> show prompt.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [LocalVisionModelPreset.uiTars7B.id],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )

        // Both installed -> suppress prompt.
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings,
                installedModelIDs: [
                    LocalVisionModelPreset.gemma4E2B.id,
                    LocalVisionModelPreset.uiTars7B.id,
                ],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
    }

    @Test func shouldShowPromptHandlesCustomProfileAndBlankFallbackIDs() {
        let customDistinct = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: "org/custom-reflex-4bit",
            turboGroundingModelID: "org/custom-grounding-4bit"
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: customDistinct,
                installedModelIDs: ["org/custom-reflex-4bit"],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: customDistinct,
                installedModelIDs: ["org/custom-reflex-4bit", "org/custom-grounding-4bit"],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )

        // Same custom model for both slots deduplicates to a single required ID.
        let customShared = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: "org/custom-shared-4bit",
            turboGroundingModelID: "org/custom-shared-4bit"
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: customShared,
                installedModelIDs: ["org/custom-shared-4bit"],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )

        // Whitespace unifiedModelID falls back to default qwen3VL4B.
        let blankUnified = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .unified,
            unifiedModelID: "   "
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: blankUnified,
                installedModelIDs: [],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == true
        )
        #expect(
            StartupVisionPromptPolicy.shouldShowPrompt(
                settings: blankUnified,
                installedModelIDs: [LocalVisionModelPreset.qwen3VL4B.id],
                isDemo: false,
                hasCLIRun: false,
                explicitWindow: nil
            ) == false
        )
    }

    // MARK: - isVisionReady

    @Test func isVisionReadyForLocalMLXUnifiedAndJevFallback() {
        let settings = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .unified,
            unifiedModelID: LocalVisionModelPreset.qwen3VL4B.id
        )

        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: settings,
                installedModelIDs: [],
                hasJevKey: false
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: settings,
                installedModelIDs: [LocalVisionModelPreset.qwen3VL4B.id],
                hasJevKey: false
            ) == true
        )
        // Jev key acts as fallback when local MLX models are not yet downloaded.
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: settings,
                installedModelIDs: [],
                hasJevKey: true
            ) == true
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: settings,
                installedModelIDs: [LocalVisionModelPreset.qwen3VL4B.id],
                hasJevKey: true
            ) == true
        )
    }

    @Test func isVisionReadyForLocalMLXDualTurboAndCustom() {
        let dual = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .dualTurbo,
            turboReflexModelID: LocalVisionModelPreset.gemma4E2B.id,
            turboGroundingModelID: LocalVisionModelPreset.qwen3VL4B.id
        )

        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: dual,
                installedModelIDs: [LocalVisionModelPreset.gemma4E2B.id],
                hasJevKey: false
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: dual,
                installedModelIDs: [LocalVisionModelPreset.qwen3VL4B.id],
                hasJevKey: false
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: dual,
                installedModelIDs: [
                    LocalVisionModelPreset.gemma4E2B.id,
                    LocalVisionModelPreset.qwen3VL4B.id,
                ],
                hasJevKey: false
            ) == true
        )
        // Partial local install still falls back cleanly when Jev key is present.
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: dual,
                installedModelIDs: [LocalVisionModelPreset.gemma4E2B.id],
                hasJevKey: true
            ) == true
        )

        let custom = LocalVisionSettings(
            backend: .localMLX,
            mlxProfile: .custom,
            turboReflexModelID: "org/fast-vlm",
            turboGroundingModelID: "org/ground-vlm"
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: custom,
                installedModelIDs: ["org/fast-vlm"],
                hasJevKey: false
            ) == false
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: custom,
                installedModelIDs: ["org/fast-vlm", "org/ground-vlm"],
                hasJevKey: false
            ) == true
        )
    }

    @Test func isVisionReadyForOllamaValidatesModelAndNormalizedURL() {
        // Default Ollama model and URL are valid.
        let validDefault = LocalVisionSettings(backend: .ollama)
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: validDefault,
                installedModelIDs: [],
                hasJevKey: false
            ) == true
        )

        // Blank URL falls back to defaultOllamaBaseURL; host without scheme normalizes to http://; https works.
        let blankURL = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "   ", ollamaModel: "gemma4:e4b")
        let hostOnly = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "127.0.0.1:11434", ollamaModel: "qwen3-vl:4b")
        let httpsURL = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "https://ollama.local:8443/", ollamaModel: "qwen3-vl:4b")
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: blankURL, installedModelIDs: [], hasJevKey: false) == true)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: hostOnly, installedModelIDs: [], hasJevKey: false) == true)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: httpsURL, installedModelIDs: [], hasJevKey: false) == true)

        // Empty or whitespace-only model name is not ready (even if Jev key exists).
        let emptyModel = LocalVisionSettings(backend: .ollama, ollamaModel: "")
        let whitespaceModel = LocalVisionSettings(backend: .ollama, ollamaModel: "  \t\n ")
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: emptyModel, installedModelIDs: [], hasJevKey: true) == false)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: whitespaceModel, installedModelIDs: [], hasJevKey: true) == false)

        // Malformed or non-HTTP(S) URLs are not ready (even if Jev key exists).
        let ftpURL = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "ftp://127.0.0.1:11434", ollamaModel: "qwen3-vl:4b")
        let missingHost = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "http://", ollamaModel: "qwen3-vl:4b")
        let pathOnly = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "/var/run/ollama.sock", ollamaModel: "qwen3-vl:4b")
        let spacedURL = LocalVisionSettings(backend: .ollama, ollamaBaseURL: "local host:11434", ollamaModel: "qwen3-vl:4b")
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: ftpURL, installedModelIDs: [], hasJevKey: true) == false)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: missingHost, installedModelIDs: [], hasJevKey: true) == false)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: pathOnly, installedModelIDs: [], hasJevKey: true) == false)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: spacedURL, installedModelIDs: [], hasJevKey: true) == false)
    }

    @Test func isVisionReadyForJevDependsStrictlyOnJevKey() {
        let jev = LocalVisionSettings(backend: .jev)
        let allPresets = Set(LocalVisionModelPreset.all.map(\.id))

        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: jev,
                installedModelIDs: [],
                hasJevKey: true
            ) == true
        )
        #expect(
            StartupVisionPromptPolicy.isVisionReady(
                settings: jev,
                installedModelIDs: allPresets,
                hasJevKey: false
            ) == false
        )
    }

    // MARK: - recommendedProfile & ramRecommendationNote

    @Test func recommendedProfileAlwaysReturnsUnifiedDefault() {
        for ramGB in [-8, 0, 8, 16, 24, 36, 48, 64, 128, 512] {
            #expect(StartupVisionPromptPolicy.recommendedProfile(forSystemRAMGB: ramGB) == .unified)
        }
    }

    @Test func ramRecommendationNoteCoversUnifiedDualTurboAndCustomBranches() {
        // Unified: consistent recommended default copy regardless of RAM.
        for ramGB in [0, 8, 16, 24, 36, 64] {
            #expect(
                StartupVisionPromptPolicy.ramRecommendationNote(for: .unified, systemRAMGB: ramGB)
                    == "Recommended default — fast and light on memory"
            )
        }

        // Dual-Model Turbo at and above the 24 GB threshold.
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 24)
                == "Great fit for your 24 GB Mac"
        )
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 36)
                == "Great fit for your 36 GB Mac"
        )
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 128)
                == "Great fit for your 128 GB Mac"
        )

        // Dual-Model Turbo below 24 GB with positive RAM (including 23 GB boundary).
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 23)
                == "Best on Macs with 24 GB+ memory (this Mac has 23 GB)"
        )
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 16)
                == "Best on Macs with 24 GB+ memory (this Mac has 16 GB)"
        )
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 8)
                == "Best on Macs with 24 GB+ memory (this Mac has 8 GB)"
        )

        // Dual-Model Turbo with unknown / non-positive RAM omits nonsensical "0 GB" text.
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: 0)
                == "Best on Macs with 24 GB+ memory"
        )
        #expect(
            StartupVisionPromptPolicy.ramRecommendationNote(for: .dualTurbo, systemRAMGB: -16)
                == "Best on Macs with 24 GB+ memory"
        )

        // Custom profile note.
        for ramGB in [0, 16, 36] {
            #expect(
                StartupVisionPromptPolicy.ramRecommendationNote(for: .custom, systemRAMGB: ramGB)
                    == "Uses your chosen reflex and grounding models"
            )
        }
    }
}
