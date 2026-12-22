import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct CodexModelCatalogTests {
    private static let sampleCacheJSON = #"""
    {
      "client_version": "0.178.0",
      "models": [
        {
          "slug": "gpt-reserve",
          "visibility": "hide",
          "default_reasoning_level": "medium",
          "service_tiers": [{"id": "priority", "name": "Fast", "description": "1.5x speed"}]
        },
        {
          "slug": "gpt-6.3-astra",
          "visibility": "list",
          "default_reasoning_level": "medium",
          "supported_reasoning_levels": [
            {"effort": "low"},
            {"effort": "medium"},
            {"effort": "high"},
            {"effort": "xhigh"},
            {"effort": "max"},
            {"effort": "ultra"}
          ],
          "service_tiers": [{"id": "priority", "name": "Fast", "description": "2x speed"}]
        },
        {
          "slug": "gpt-6.2-sol",
          "visibility": "list",
          "default_reasoning_level": "low",
          "supported_reasoning_levels": [{"effort": "low"}, {"effort": "ultra"}],
          "service_tiers": [
            {"id": "priority", "name": "Fast", "description": "2x speed"},
            {"id": "ultrafast", "name": "Ultrafast", "description": "4x speed"}
          ]
        },
        {
          "slug": "gpt-6.1-terra",
          "visibility": "list",
          "default_reasoning_level": "low",
          "service_tiers": [{"id": "priority", "name": "Fast"}]
        },
        {
          "slug": "gpt-6-astra",
          "visibility": "list"
        },
        {
          "slug": "gpt-6-luna"
        },
        {
          "slug": "gpt-5.6-sol",
          "visibility": "hide"
        },
        {
          "slug": "gpt-5.6-luna",
          "visibility": "list"
        }
      ]
    }
    """#

    @Test func visibleModelsKeepTheirOrderAndHiddenOnesGo() {
        #expect(CodexModelCatalog.visibleModels(from: Data(Self.sampleCacheJSON.utf8)) == [
            "gpt-6.3-astra",
            "gpt-6.2-sol",
            "gpt-6.1-terra",
            "gpt-6-astra",
            "gpt-6-luna",
            "gpt-5.6-luna",
        ])
    }

    @Test func visibleModelsReadAppServerModelListShapesAndEachOnce() {
        let payload = #"""
        {
          "data": [
            {
              "model": "gpt-6.2-sol",
              "defaultReasoningEffort": "low",
              "supportedReasoningEfforts": ["low", "medium", "ultra"],
              "supported_service_tiers": ["priority", "ultrafast"]
            },
            {
              "id": "GPT-6.2-SOL",
              "supported_service_tiers": ["priority"]
            },
            {
              "slug": "hidden-model",
              "hidden": true
            },
            "not-an-object",
            {
              "slug": "   ",
              "visibility": "list"
            },
            {
              "slug": "gpt-6.3-astra",
              "visibility": "LIST",
              "supportedServiceTiers": [{"id": "priority"}]
            }
          ]
        }
        """#
        #expect(CodexModelCatalog.visibleModels(from: Data(payload.utf8)) == ["gpt-6.2-sol", "gpt-6.3-astra"])

        // Empty or malformed payloads never crash and return [].
        #expect(CodexModelCatalog.visibleModels(from: Data()).isEmpty)
        #expect(CodexModelCatalog.visibleModels(from: Data("not json".utf8)).isEmpty)
        #expect(CodexModelCatalog.visibleModels(from: Data(#"{"models":"oops"}"#.utf8)).isEmpty)
    }

    @Test func availableModelsReadsFromHomeCacheAndReturnsEmptyWhenMissing() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-codex-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        #expect(CodexModelCatalog.availableModels(home: tempHome).isEmpty)

        let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        let cacheFile = codexDir.appendingPathComponent("models_cache.json", isDirectory: false)
        try Data(Self.sampleCacheJSON.utf8).write(to: cacheFile)

        #expect(CodexModelCatalog.availableModels(home: tempHome) == [
            "gpt-6.3-astra",
            "gpt-6.2-sol",
            "gpt-6.1-terra",
            "gpt-6-astra",
            "gpt-6-luna",
            "gpt-5.6-luna",
        ])

        // Corrupt JSON safely returns empty without throwing or crashing.
        try Data("{broken".utf8).write(to: cacheFile)
        #expect(CodexModelCatalog.availableModels(home: tempHome).isEmpty)
    }

    @Test func liveSuggestedModelsMergesStaticFirstThenAdditionalCachedModels() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-codex-live-suggest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Without cache, returns static suggestions verbatim.
        #expect(BrainFactory.liveSuggestedModels(for: .codex, home: tempHome) == BrainFactory.suggestedModels(for: .codex))

        // With cache containing overlapping models (in different case) and extra models:
        // static suggestions stay first, additional cached models are appended without duplicates.
        let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        let cache = #"""
        {
          "models": [
            {"slug": "GPT-6.1-TERRA", "visibility": "list"},
            {"slug": "gpt-5.6-luna", "visibility": "list"},
            {"slug": "gpt-6.4-nova", "visibility": "list"},
            {"slug": "gpt-reserve", "visibility": "hide"}
          ]
        }
        """#
        try Data(cache.utf8).write(to: codexDir.appendingPathComponent("models_cache.json"))

        let merged = BrainFactory.liveSuggestedModels(for: .codex, home: tempHome)
        #expect(merged == BrainFactory.suggestedModels(for: .codex) + ["gpt-5.6-luna", "gpt-6.4-nova"])

        // Other harnesses ignore the Codex cache.
        #expect(BrainFactory.liveSuggestedModels(for: .claudeCode, home: tempHome) == BrainFactory.suggestedModels(for: .claudeCode))
        #expect(BrainFactory.liveSuggestedModels(for: .antigravity, home: tempHome) == BrainFactory.suggestedModels(for: .antigravity))
    }
}

@Suite struct NonRetryableBrainErrorTests {
    @Test func classifiesPermanentAndTransientSuperdiveErrors() {
        let nonRetryable: [SuperdiveError] = [
            .harnessMissing("Codex"),
            .harnessSignedOut("Codex"),
            .permission("Accessibility"),
            .refused("Refused"),
            .missingKey("Jev"),
            .brain("Codex can't use the model gpt-6.3-astra. Pick another in Settings."),
            .brain("The Brain model name isn't valid. Pick one in Settings."),
            .brain("Codex hit its usage limit. Try again later or switch the Brain."),
            .brain("Invalid API key provided."),
            .brain("User is not signed in."),
            .brain("Account logged out."),
            .brain("Please sign in from Terminal."),
            .brain("Error: model_not_found"),
            .brain("Codex is signed out. Sign in from Terminal."),
            .brain("Codex isn't installed."),
        ]
        for error in nonRetryable {
            #expect(error.isNonRetryableBrainError, "expected non-retryable: \(error)")
        }

        let retryable: [SuperdiveError] = [
            .timeout("Codex"),
            .invalidOutput("Codex answered without a plan."),
            .jev(status: 503, message: "service unavailable"),
            .scribe("socket closed"),
            .brain("Codex is overloaded. Try again in a moment."),
            .brain("Codex can't reach the network."),
            .brain("Codex stopped without a plan."),
            .brain("Codex isn't running."),
            .brain("Antigravity session closed."),
            .brain("Failed while editing a design in Figma."),
        ]
        for error in retryable {
            #expect(!error.isNonRetryableBrainError, "expected retryable: \(error)")
        }

        #expect(SuperdiveError.isNonRetryableBrainMessage("The Brain stopped mid-plan (Brain error: Codex can't use the model gpt-6.3-astra. Pick another in Settings.)."))
        #expect(!SuperdiveError.isNonRetryableBrainMessage("The Brain stopped mid-plan (Codex took too long.)."))
        #expect(!SuperdiveError.isNonRetryableBrainMessage("Opened design in Sketch."))
    }

    private static func failingStream(_ error: (any Error)?) -> AsyncThrowingStream<PlanEvent, any Error> {
        AsyncThrowingStream { continuation in
            if let error {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
    }

    @Test func turnFeedFlagsFatalFailuresOnlyForNonRetryableBrainErrors() async throws {
        // Non-retryable model error -> fatal.
        let modelError = SuperdiveError.brain("Codex can't use the model gpt-6.3-astra. Pick another in Settings.")
        let fatalFeed = TurnFeed.streaming(Self.failingStream(modelError), live: false, maxSteps: 25, emit: { _ in })
        let fatalEnd = try await fatalFeed.awaitEnd()
        if case .failed(let reason) = fatalEnd {
            #expect(reason.contains("gpt-6.3-astra"))
        } else {
            Issue.record("expected .failed, got \(String(describing: fatalEnd))")
        }
        #expect(fatalFeed.isFatalFailure)

        // Signed-out harness -> fatal.
        let signedOutFeed = TurnFeed.streaming(Self.failingStream(SuperdiveError.harnessSignedOut("Codex")), live: false, maxSteps: 25, emit: { _ in })
        _ = try await signedOutFeed.awaitEnd()
        #expect(signedOutFeed.isFatalFailure)

        // Transient overload -> not fatal.
        let overloadError = SuperdiveError.brain("Codex is overloaded. Try again in a moment.")
        let transientFeed = TurnFeed.streaming(Self.failingStream(overloadError), live: false, maxSteps: 25, emit: { _ in })
        _ = try await transientFeed.awaitEnd()
        #expect(transientFeed.failure != nil)
        #expect(!transientFeed.isFatalFailure)

        // Timeout -> not fatal.
        let timeoutFeed = TurnFeed.streaming(Self.failingStream(SuperdiveError.timeout("Codex")), live: false, maxSteps: 25, emit: { _ in })
        _ = try await timeoutFeed.awaitEnd()
        #expect(timeoutFeed.failure != nil)
        #expect(!timeoutFeed.isFatalFailure)

        // Cut-off stream without error -> not fatal.
        let cutoffFeed = TurnFeed.streaming(Self.failingStream(nil), live: false, maxSteps: 25, emit: { _ in })
        _ = try await cutoffFeed.awaitEnd()
        #expect(cutoffFeed.failure != nil)
        #expect(!cutoffFeed.isFatalFailure)

        // Clean turn end -> not fatal.
        let cleanStream = AsyncThrowingStream<PlanEvent, any Error> { continuation in
            continuation.yield(.end(reply: "Done", more: false))
            continuation.finish()
        }
        let cleanFeed = TurnFeed.streaming(cleanStream, live: false, maxSteps: 25, emit: { _ in })
        #expect(try await cleanFeed.awaitEnd() == .end(reply: "Done", more: false))
        #expect(!cleanFeed.isFatalFailure)
    }
}
