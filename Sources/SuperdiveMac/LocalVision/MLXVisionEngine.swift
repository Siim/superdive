import CoreImage
import Foundation
import MLXLMCommon
import SuperdiveCore
import Synchronization

/// Native Apple Silicon local VLM inference engine backed by `MLXModelManager` and `MLXLMCommon.ChatSession`.
public final class MLXVisionEngine: LocalVisionEngine, Sendable {
    /// Process-wide FIFO gate serializing MLX Metal GPU passes so concurrent router/reflex/warm-up tasks never
    /// thrash unified GPU memory or Metal command buffers.
    static let gpuGate = MLXInferenceGate()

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
        try Task.checkCancellation()
        let container = try await manager.loadContainer(for: modelID)
        try Task.checkCancellation()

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

        try await Self.gpuGate.acquire()
        defer { Self.gpuGate.release() }
        try Task.checkCancellation()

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
            try Task.checkCancellation()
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
        try Task.checkCancellation()
        let elapsed = clock.now - started

        return LocalVisionOutput(
            text: response,
            latency: elapsed,
            promptTokens: promptTokens,
            completionTokens: completionTokens > 0 ? completionTokens : max(1, response.count / 4)
        )
    }
}

/// Cancellation-aware FIFO async mutex that serializes Metal GPU inference passes.
final class MLXInferenceGate: Sendable {
    private struct Waiter: Sendable {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State: Sendable {
        var locked = false
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    func acquire() async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action {
                    case acquired
                    case cancelled
                    case queued
                }
                let action: Action = state.withLock { s in
                    if Task.isCancelled { return .cancelled }
                    if !s.locked {
                        s.locked = true
                        return .acquired
                    }
                    s.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return .queued
                }
                switch action {
                case .acquired:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .queued:
                    break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = state.withLock { s in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return s.waiters.remove(at: idx).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let next: CheckedContinuation<Void, any Error>? = state.withLock { s in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst().continuation
            }
            s.locked = false
            return nil
        }
        next?.resume()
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
