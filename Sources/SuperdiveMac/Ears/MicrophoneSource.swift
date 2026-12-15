@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore

/// The default input device through AVAudioEngine, as 16 kHz mono Int16 40 ms chunks.
/// The device is open only between `start()` and `stop()`. Audio stays in memory.
public actor MicrophoneSource: AudioCaptureSource {
    private var engine: AVAudioEngine?
    private var pipeline: AudioPipeline?
    private var configurationObserver: (any NSObjectProtocol)?
    /// Bumped by every start and stop. A start that finds it moved on after the permission prompt was stopped (or
    /// replaced) meanwhile, and leaves the microphone closed.
    private var token = 0

    public init() {}

    /// Opens the microphone. Throws `CancellationError` when `stop()` or another `start()` came in while the first-use
    /// permission prompt was up, so a stop can never be undone by a start still waiting on that prompt.
    public func start() async throws -> AudioCapture {
        stop()
        let token = self.token
        try await Self.requireAccess()
        guard token == self.token else { throw CancellationError() }

        let engine = AVAudioEngine()
        let (pipeline, capture) = AudioPipeline.make()
        do {
            try Self.tap(engine, into: pipeline)
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            pipeline.finish()
            throw error as? SuperdiveError ?? SuperdiveError.permission("Microphone")
        }
        self.engine = engine
        self.pipeline = pipeline
        // A device change (headphones, a new default input) stops the engine. Tap again with the new format.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            Task { await self?.restartAfterConfigurationChange() }
        }
        return capture
    }

    public func stop() {
        token += 1
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        pipeline?.finish()
        pipeline = nil
    }

    private func restartAfterConfigurationChange() {
        guard let engine, let pipeline else { return }
        engine.inputNode.removeTap(onBus: 0)
        do {
            try Self.tap(engine, into: pipeline)
            engine.prepare()
            try engine.start()
        } catch {
            stop()
        }
    }

    private static func tap(_ engine: AVAudioEngine, into pipeline: AudioPipeline) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SuperdiveError.refused("No microphone is connected.")
        }
        // Built outside the actor so the audio thread never needs the actor's executor.
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: makeTapBlock(pipeline))
    }

    private nonisolated static func makeTapBlock(_ pipeline: AudioPipeline) -> AVAudioNodeTapBlock {
        { buffer, _ in pipeline.process(buffer) }
    }

    /// Asks once; throws `SuperdiveError.permission("Microphone")` when access is denied or restricted.
    public static func requireAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
            throw SuperdiveError.permission("Microphone")
        default:
            throw SuperdiveError.permission("Microphone")
        }
    }
}
