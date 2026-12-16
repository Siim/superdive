@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore
import Synchronization

/// The default input device through AVAudioEngine, as 16 kHz mono Int16 40 ms chunks. The device is open only between
/// `start()` and `stop()` (macOS shows the orange mic dot for exactly that time). Audio stays in memory.
///
/// - With a gate (the open mic), buffers are judged at the device's own rate and only speech is resampled and sent.
/// - Apple's voice processing (echo cancellation) is on only while the built-in speakers play another app's sound
///   (`VoiceProcessingPolicy`); the route is read once a second. `mainMixerNode` is never touched: with voice processing
///   on and the input and output on different devices, that alone makes the engine fail to start (-10875).
/// - A device change (a headset connecting, a new default input) rebuilds a fresh engine after the burst of changes
///   settles, trying three more times while the new device still reports no format. The capture's streams carry on
///   across the rebuild, so listening doesn't end.
public actor MicrophoneSource: SoundAnalyzingAudioSource {
    private let gate: SpeechGateConfig?
    private let echoCancellation: Bool
    private let soundClassifier = SoundAnalysisClassifier()
    private var engine: AVAudioEngine?
    private var pipeline: AudioPipeline?
    private var configurationObserver: (any NSObjectProtocol)?
    private let restarter = EngineRestarter()
    private var policy = VoiceProcessingPolicy()
    private var voiceProcessing = false
    private var routeWatch: Task<Void, Never>?
    /// When the route check last found the speakers playing another app's sound with nothing cancelling it on the mic.
    private let unprotectedAt = Mutex<ContinuousClock.Instant?>(nil)
    /// Bumped by every start and stop. A start that finds it moved on after the permission prompt was stopped (or
    /// replaced) meanwhile, and leaves the microphone closed.
    private var token = 0

    /// `gate` nil sends everything the mic hears (no voice-activity gate). `echoCancellation` false never turns on voice
    /// processing.
    public init(gate: SpeechGateConfig? = SpeechGateConfig(), echoCancellation: Bool = true) {
        self.gate = gate
        self.echoCancellation = echoCancellation
    }

    /// Whether voice processing is on in the running engine.
    public var isVoiceProcessing: Bool { voiceProcessing }

    /// Whether, within `window`, the speakers played another app's sound with nothing cancelling it on the mic: a
    /// display's or AirPlay's, or the built-in ones before voice processing came on or where it failed to start. What the
    /// mic heard then may be them. Found as the engine starts, and by the route check once a second.
    public nonisolated func speakersUnprotected(within window: Duration) -> Bool {
        unprotectedAt.withLock { $0.map { .now - $0 < window } ?? false }
    }

    /// Whether only speech is sent (the open mic's gate), not everything the mic hears.
    public nonisolated var isGated: Bool { gate != nil }

    /// Whether on-device `SoundAnalysis` classification is opted in on this microphone. Off by default (zero CPU).
    public nonisolated var isSoundAnalysisEnabled: Bool { soundClassifier.isEnabled }

    /// Turns on-device `SoundAnalysis` classification on or off without restarting the audio engine.
    public func setSoundAnalysisEnabled(_ enabled: Bool) {
        soundClassifier.setEnabled(enabled)
    }

    /// Opens the microphone. Throws `CancellationError` when `stop()` or another `start()` came in while the first-use
    /// permission prompt was up, so a stop can never be undone by a start still waiting on that prompt.
    public func start() async throws -> AudioCapture {
        await stop()
        let token = self.token
        try await Self.requireAccess()
        guard token == self.token else { throw CancellationError() }

        let (pipeline, capture) = AudioPipeline.make(gate: gate, soundClassifier: soundClassifier)
        voiceProcessing = wantsVoiceProcessing()
        do {
            try build(into: pipeline)
        } catch {
            pipeline.finish()
            throw error as? SuperdiveError ?? SuperdiveError.permission("Microphone")
        }
        self.pipeline = pipeline
        watchRoute()
        return capture
    }

    public func stop() async {
        token += 1
        routeWatch?.cancel()
        routeWatch = nil
        await restarter.cancel()
        teardownEngine()
        pipeline?.finish()
        pipeline = nil
    }

    // MARK: Engine

    /// A fresh engine tapping into `pipeline`, with voice processing as `voiceProcessing` says. Falls back to the plain
    /// engine when voice processing can't start. Speakers already playing with nothing cancelling them are noted at once,
    /// not only at the next route check.
    private func build(into pipeline: AudioPipeline) throws {
        do {
            try startEngine(into: pipeline, voiceProcessing: voiceProcessing)
        } catch where voiceProcessing {
            // Remembered, so the route check doesn't rebuild the engine every second to try it again.
            policy.failed(on: OutputRouteReader.current(), at: .now)
            voiceProcessing = false
            try startEngine(into: pipeline, voiceProcessing: false)
        }
        noteUnprotected()
    }

    private func startEngine(into pipeline: AudioPipeline, voiceProcessing: Bool) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        // Voice processing leaves its processed signal in the first channel.
        pipeline.useFirstChannelOnly(voiceProcessing)
        do {
            try Self.tap(engine, into: pipeline)
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            Task { await self?.configurationChanged() }
        }
    }

    private func teardownEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    private func configurationChanged() async {
        guard pipeline != nil else { return }
        await restarter.changed(rebuild: { [weak self] in await self?.rebuild() ?? true },
                                gaveUp: { [weak self] in await self?.stop() })
    }

    /// Replaces the engine, keeping the capture. False when the device still isn't ready (0 Hz or no channels).
    private func rebuild() -> Bool {
        guard let pipeline else { return true }
        teardownEngine()
        voiceProcessing = wantsVoiceProcessing()
        do {
            try build(into: pipeline)
            return true
        } catch {
            return false
        }
    }

    // MARK: Echo

    private func wantsVoiceProcessing(route: OutputRoute = OutputRouteReader.current(),
                                      playing: Bool = OutputRouteReader.otherProcessPlaying()) -> Bool {
        guard echoCancellation else { return false }
        return policy.wants(route: route, otherAudioPlaying: playing, at: .now)
    }

    /// Once a second: when voice processing should come on or go off, the engine is rebuilt for it. Speakers playing
    /// with voice processing not (yet) running are noted (`speakersUnprotected`).
    private func watchRoute() {
        routeWatch?.cancel()
        routeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                await self.checkRoute()
            }
        }
    }

    private func checkRoute() async {
        guard pipeline != nil else { return }
        let route = OutputRouteReader.current(), playing = OutputRouteReader.otherProcessPlaying()
        noteUnprotected(route: route, playing: playing)
        guard wantsVoiceProcessing(route: route, playing: playing) != voiceProcessing else { return }
        await configurationChanged()
    }

    /// Notes the speakers playing another app's sound with nothing cancelling it on the mic (`speakersUnprotected`).
    private func noteUnprotected(route: OutputRoute = OutputRouteReader.current(),
                                 playing: Bool = OutputRouteReader.otherProcessPlaying()) {
        if route.isOpenAir, playing, !voiceProcessing { unprotectedAt.withLock { $0 = .now } }
    }

    private static func tap(_ engine: AVAudioEngine, into pipeline: AudioPipeline) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SuperdiveError.refused("No microphone is connected.")
        }
        // Built outside the actor so the audio thread never needs the actor's executor. macOS delivers about 100 ms
        // per callback whatever size is asked for; the gate counts 20 ms frames inside each.
        input.installTap(onBus: 0, bufferSize: 4800, format: format, block: makeTapBlock(pipeline))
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
