import CoreImage
import Foundation
import MLXLMCommon
import SuperdiveCore

/// Native Apple Silicon local VLM inference engine backed by `MLXModelManager` and `MLXLMCommon.ChatSession`.
public final class MLXVisionEngine: LocalVisionEngine, Sendable {
    public let manager: MLXModelManager

    public init(manager: MLXModelManager = MLXModelManager()) {
        self.manager = manager
    }

    public func isModelReady(_ modelID: String) async -> Bool {
        manager.isModelDownloaded(modelID)
    }

    public func complete(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) async throws -> LocalVisionOutput {
        let container = try await manager.loadContainer(for: modelID)

        let inputImage: MLXLMCommon.UserInput.Image?
        if let frame = image {
            guard let ciImage = CIImage(data: frame.image) else {
                throw SuperdiveError.invalidOutput(
                    "Unable to decode captured frame image for local vision model \(modelID)."
                )
            }
            inputImage = .ciImage(ciImage)
        } else {
            inputImage = nil
        }

        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions: String? = trimmedSystem.isEmpty ? nil : systemPrompt
        var parameters = GenerateParameters(
            maxTokens: max(1, maxTokens),
            temperature: max(0, temperature)
        )
        // Prefill desktop screenshot vision tokens + prompt in a single GPU forward pass instead of 512-tok chunks.
        parameters.prefill.stepSize = 2048

        // Fresh stateless session per reflex call so KV cache never accumulates across unrelated screenshots.
        // `resize: nil` preserves native desktop UI legibility up to each VLM processor's own vision-token budget.
        // Disable reasoning/thinking tokens for deterministic low-latency reflex and box-grounding calls.
        let session = ChatSession(
            container,
            instructions: instructions,
            generateParameters: parameters,
            processing: MLXLMCommon.UserInput.Processing(resize: nil),
            additionalContext: ["enable_thinking": false]
        )

        let stopOnCompleteJSON = systemPrompt.localizedCaseInsensitiveContains("json")
        let images: [MLXLMCommon.UserInput.Image] = inputImage.map { [$0] } ?? []

        let clock = ContinuousClock()
        let started = clock.now
        var response = ""
        response.reserveCapacity(min(maxTokens * 4, 1024))
        var promptTokens = 0
        var completionTokens = 0
        var jsonTracker = StreamingJSONObjectTracker()

        for try await event in session.streamDetails(to: userPrompt, images: images) {
            switch event {
            case .chunk(let piece):
                response.append(piece)
                if stopOnCompleteJSON && jsonTracker.consume(piece) {
                    break
                }
            case .info(let info):
                promptTokens = info.promptTokenCount
                completionTokens = info.generationTokenCount
            case .reasoning, .toolCall, .rejectedToolCall, .steering:
                break
            }
            if stopOnCompleteJSON && jsonTracker.isComplete {
                break
            }
        }
        let elapsed = clock.now - started

        return LocalVisionOutput(
            text: response,
            latency: elapsed,
            promptTokens: promptTokens,
            completionTokens: completionTokens > 0 ? completionTokens : max(1, response.count / 4)
        )
    }
}

/// Zero-allocation streaming tracker that detects when the outermost JSON `{ ... }` object closes.
private struct StreamingJSONObjectTracker {
    private var sawOpen = false
    private var depth = 0
    private var inString = false
    private var escaped = false
    private(set) var isComplete = false

    mutating func consume(_ chunk: String) -> Bool {
        for byte in chunk.utf8 {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22: // '"'
                if sawOpen { inString = true }
            case 0x7B: // '{'
                sawOpen = true
                depth += 1
            case 0x7D: // '}'
                if sawOpen {
                    depth -= 1
                    if depth == 0 {
                        isComplete = true
                        return true
                    }
                }
            default:
                break
            }
        }
        return false
    }
}
