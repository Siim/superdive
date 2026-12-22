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
public actor MicrophoneSource: SoundAnalyzingAudioSource, SelfSpeakingAwareAudioSource, SpeakerAwareAudioSource {
    private let gate: SpeechGateConfig?
    private let echoCancellation: Bool
    private let soundClassifier = SoundAnalysisClassifier()
    private var engine: AVAudioEngine?
    private var pipeline: AudioPipeline?
    private var configurationObserver: (any NSObjectProtocol)?
    private let restarter = EngineRestarter()
    private var policy = VoiceProcessingPolicy()
    private var voiceProcessing = false
    /// Target voice-processing state for an already-scheduled `EngineRestarter` rebuild, preventing the 1 s route
    /// watcher from repeatedly cancelling and resetting the 250 ms debounce timer for the same target state.
    private var pendingVoiceProcessing: Bool?
    private var selfSpeaking = false
    private var routeWatch: Task<Void, Never>?
    /// When the route check last found the speakers playing another app's sound with nothing cancelling it on the mic.
    private let unprotectedAt = Mutex<ContinuousClock.Instant?>(nil)
    /// When the route check last found sound going to speakers in the room, or couldn't tell where it goes.
    private let inRoomAt = Mutex<ContinuousClock.Instant?>(nil)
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

    public nonisolated func outputInRoom(within window: Duration) -> Bool {
        inRoomAt.withLock { $0.map { .now - $0 < window } ?? false }
    }

    /// Whether only speech is sent (the open mic's gate), not everything the mic hears.
    public nonisolated var isGated: Bool { gate != nil }

    /// Whether on-device `SoundAnalysis` classification is opted in on this microphone. Off by default (zero CPU).
    public nonisolated var isSoundAnalysisEnabled: Bool { soundClassifier.isEnabled }

    /// Turns on-device `SoundAnalysis` classification on or off without restarting the audio engine.
    public func setSoundAnalysisEnabled(_ enabled: Bool) {
        soundClassifier.setEnabled(enabled)
    }

    /// Tells the microphone whether Superdive's own TTS speaker is actively talking: tightens the local speech gate
    /// immediately (rejecting background noise & bleed) without toggling hardware Apple Voice Processing mid-playback.
    /// Superdive's own speech is already protected by `SpeechGate.setSelfSpeaking` and `VoiceBargeInPolicy.isSelfEcho`.
    public func setSelfSpeaking(_ active: Bool) async {
        guard selfSpeaking != active else { return }
        selfSpeaking = active
        pipeline?.setSelfSpeaking(active)
    }

    /// Opens the microphone. Throws `CancellationError` when `stop()` or another `start()` came in while the first-use
    /// permission prompt was up, so a stop can never be undone by a start still waiting on that prompt.
    public func start() async throws -> AudioCapture {
        await stop()
        let token = self.token
        try await Self.requireAccess()
        guard token == self.token else { throw CancellationError() }

        let (pipeline, capture) = AudioPipeline.make(gate: gate, soundClassifier: soundClassifier)
        pipeline.setSelfSpeaking(selfSpeaking)
        let (route, otherPlaying) = Self.readRouteState()
        voiceProcessing = wantsVoiceProcessing(route: route, playing: otherPlaying)
        pendingVoiceProcessing = nil
        do {
            try build(into: pipeline, route: route, otherPlaying: otherPlaying)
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
        pendingVoiceProcessing = nil
        await restarter.cancel()
        teardownEngine()
        pipeline?.finish()
        pipeline = nil
    }

    // MARK: Engine

    /// A fresh engine tapping into `pipeline`, with voice processing as `voiceProcessing` says. Falls back to the plain
    /// engine when voice processing can't start. Another app already playing on the speakers with nothing cancelling it
    /// is noted at once, not only at the next route check.
    private func build(into pipeline: AudioPipeline, route: OutputRoute, otherPlaying: Bool) throws {
        do {
            try startEngine(into: pipeline, voiceProcessing: voiceProcessing)
        } catch where voiceProcessing {
            // Remembered, so the route check doesn't rebuild the engine every second to try it again.
            policy.failed(on: route, at: .now)
            voiceProcessing = false
            try startEngine(into: pipeline, voiceProcessing: false)
        }
        noteUnprotected(route: route, otherPlaying: otherPlaying)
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
        pendingVoiceProcessing = nil
        guard let pipeline else { return true }
        teardownEngine()
        let (route, otherPlaying) = Self.readRouteState()
        voiceProcessing = wantsVoiceProcessing(route: route, playing: otherPlaying)
        do {
            try build(into: pipeline, route: route, otherPlaying: otherPlaying)
            return true
        } catch {
            return false
        }
    }

    // MARK: Echo

    /// Reads the current output route and avoids enumerating CoreAudio processes when the route is not open-air
    /// (headphones, Bluetooth, USB headsets never trigger voice processing or `speakersUnprotected`).
    private static func readRouteState() -> (route: OutputRoute, playing: Bool) {
        let route = OutputRouteReader.current()
        let playing = route.isOpenAir ? OutputRouteReader.otherProcessPlaying() : false
        return (route, playing)
    }

    private func wantsVoiceProcessing(route: OutputRoute, playing: Bool) -> Bool {
        guard echoCancellation else { return false }
        return policy.wants(route: route, otherAudioPlaying: playing, at: .now)
    }

    /// Once a second: when voice processing should come on or go off, the engine is rebuilt for it. Speakers playing
    /// with voice processing not (yet) running are noted (`speakersUnprotected`).
    private func watchRoute() {
        routeWatch?.cancel()
        routeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                await self.checkRoute()
            }
        }
    }

    internal var hasPendingVoiceProcessingRebuild: Bool { pendingVoiceProcessing != nil }

    private func checkRoute() async {
        guard pipeline != nil else { return }
        let (route, otherPlaying) = Self.readRouteState()
        guard evaluateRouteCheck(route: route, otherPlaying: otherPlaying) else { return }
        await configurationChanged()
    }

    /// Evaluates one route check against current `voiceProcessing` and `pendingVoiceProcessing`.
    /// Returns `true` only when a fresh `EngineRestarter` rebuild should be scheduled via `configurationChanged()`.
    internal func evaluateRouteCheck(route: OutputRoute, otherPlaying: Bool) -> Bool {
        noteUnprotected(route: route, otherPlaying: otherPlaying)
        let wants = wantsVoiceProcessing(route: route, playing: otherPlaying)
        guard wants != voiceProcessing else { return false }
        guard pendingVoiceProcessing != wants else { return false }
        pendingVoiceProcessing = wants
        return true
    }

    /// Notes the speakers playing another app's sound with nothing cancelling it on the mic (`speakersUnprotected`).
    /// Superdive's own reply is protected by `SpeechGate.setSelfSpeaking` and `VoiceBargeInPolicy.isSelfEcho`, and
    /// never enables hardware voice processing or blocks the open mic (`VoiceProcessingPolicy.speakersUnprotected`).
    private func noteUnprotected(route: OutputRoute, otherPlaying: Bool) {
        if route.isOpenAir || route == .unknown { inRoomAt.withLock { $0 = .now } }
        if VoiceProcessingPolicy.speakersUnprotected(route: route, otherAppPlaying: otherPlaying,
                                                     voiceProcessing: voiceProcessing) {
            unprotectedAt.withLock { $0 = .now }
        }
    }

    private static func tap(_ engine: AVAudioEngine, into pipeline: AudioPipeline) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SuperdiveError.refused("No microphone is connected.")
        }
        // ~100 ms scaled to the device's native sample rate (e.g. 4800 @ 48 kHz, 1600 @ 16 kHz Bluetooth HFP).
        // Pre-warm pipeline buffers off the audio thread so the first tap callback allocates nothing.
        let bufferSize = AVAudioFrameCount(max(512, min(9600, Int((format.sampleRate * 0.1).rounded()))))
        pipeline.prepare(inputFormat: format, maxFrames: bufferSize)
        // Built outside the actor so the audio thread never needs the actor's executor. macOS delivers about 100 ms
        // per callback whatever size is asked for; the gate counts 20 ms frames inside each.
        input.installTap(onBus: 0, bufferSize: bufferSize, format: format, block: makeTapBlock(pipeline))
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
