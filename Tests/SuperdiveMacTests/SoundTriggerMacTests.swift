@preconcurrency import AVFAudio
import Foundation
@preconcurrency import SoundAnalysis
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

// Deterministic macOS & app-layer tests for G33 (SoundAnalysis wrapper, Ears sound-event plumbing,
// Listener integration, SettingsStore persistence, and FeedbackReport privacy).

private actor FakeSoundMic: SoundAnalyzingAudioSource {
    private var chunks: AsyncStream<Data>.Continuation?
    private var voice: AsyncStream<VoiceActivity>.Continuation?
    private var sounds: AsyncStream<SoundDetection>.Continuation?
    private var marks = CaptureMarks()
    private(set) var enabledHistory: [Bool] = []
    private(set) var soundAnalysisEnabled = false

    func setSoundAnalysisEnabled(_ enabled: Bool) {
        soundAnalysisEnabled = enabled
        enabledHistory.append(enabled)
    }

    func start() async throws -> AudioCapture {
        stop()
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levelStream, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        let (voiceStream, voice) = AsyncStream.makeStream(of: VoiceActivity.self)
        let (soundStream, sounds) = AsyncStream.makeStream(of: SoundDetection.self)
        levelSink.finish()
        self.chunks = chunks
        self.voice = voice
        self.sounds = sounds
        marks = CaptureMarks()
        return AudioCapture(chunks: chunkStream, levels: levelStream, voice: voiceStream, marks: marks, sounds: soundStream)
    }

    func stop() {
        chunks?.finish()
        voice?.finish()
        sounds?.finish()
        chunks = nil
        voice = nil
        sounds = nil
    }

    func feedChunk() {
        marks.note(chunks: 1)
        chunks?.yield(Data(repeating: 1, count: 1280))
    }

    func signal(_ activity: VoiceActivity) {
        voice?.yield(activity)
    }

    func emitSound(_ detection: SoundDetection) {
        sounds?.yield(detection)
    }
}

private actor SoundScriptedSocket: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    let config: ScribeConfig

    init(config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws { continuation.yield(.started) }
    func send(pcm: Data) {}
    func commit() {}
    func close() { continuation.finish() }
    func emit(_ event: TranscriptEvent) { continuation.yield(event) }
}

private final class SoundMemorySecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct SoundNoApps: AppCatalog {
    func appNames() async -> [String] { [] }
}

private final class SoundManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

private func eventually(checks: Int = 200, _ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<checks {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

@MainActor
private func eventuallyMain(checks: Int = 200, _ condition: () async -> Bool) async -> Bool {
    for _ in 0..<checks {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private func makeSilenceBuffer(sampleRate: Double = 16_000, frames: AVAudioFrameCount = 4096) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    if let data = buffer.floatChannelData?[0] {
        data.initialize(repeating: 0, count: Int(frames))
    }
    return buffer
}

// MARK: - On-device SoundAnalysis wrapper

@Suite struct SoundAnalysisClassifierTests {
    @Test func everyMonitoredIdentifierExistsInAppleSoundAnalysisVersion1() throws {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        let known = Set(request.knownClassifications)
        for identifier in SoundKind.monitoredSoundAnalysisIdentifiers {
            #expect(known.contains(identifier), "missing SoundAnalysis .version1 identifier: \(identifier)")
        }
    }

    @Test func disabledByDefaultAllocatesNoAnalyzerAndTearsDownWhenDisabled() async {
        let classifier = SoundAnalysisClassifier()
        #expect(!classifier.isEnabled, "opt-in only: off by default")
        #expect(!classifier.hasActiveAnalyzer)

        // Feeding audio while disabled does zero work and creates no analyzer.
        let buffer = makeSilenceBuffer()
        for _ in 0..<5 { classifier.analyze(buffer) }
        await classifier.drain()
        #expect(!classifier.hasActiveAnalyzer, "zero CPU / zero analyzer when disabled")

        // Enabling activates the analyzer once audio arrives.
        let (stream, sink) = AsyncStream.makeStream(of: SoundDetection.self)
        classifier.attach(sink: sink)
        classifier.setEnabled(true)
        #expect(classifier.isEnabled)
        classifier.analyze(buffer)
        await classifier.drain()
        #expect(classifier.hasActiveAnalyzer)

        // Disabling immediately tears down the analyzer back to zero CPU.
        classifier.setEnabled(false)
        await classifier.drain()
        #expect(!classifier.isEnabled)
        #expect(!classifier.hasActiveAnalyzer)
        sink.finish()
        withExtendedLifetime(stream) {}
    }

    @Test func audioPipelineSkipsSoundAnalysisWhenDisabledAndTearsDownOnFinish() async {
        let classifier = SoundAnalysisClassifier()
        let (pipeline, capture) = AudioPipeline.make(gate: SpeechGateConfig(), soundClassifier: classifier)
        let buffer = makeSilenceBuffer()

        pipeline.process(buffer)
        await classifier.drain()
        #expect(!classifier.hasActiveAnalyzer, "off by default inside AudioPipeline")

        classifier.setEnabled(true)
        pipeline.process(buffer)
        await classifier.drain()
        #expect(classifier.hasActiveAnalyzer)

        pipeline.finish()
        await classifier.drain()
        #expect(!classifier.hasActiveAnalyzer, "capture stop releases the analyzer")
        #expect(classifier.isEnabled, "user preference survives session stop")
        withExtendedLifetime(capture) {}
    }
}

// MARK: - Ears sound event plumbing

@Suite struct EarsSoundTriggerPlumbingTests {
    @Test func earsForwardsEnableFlagAndTracksSpeechActivityOnSoundEvents() async throws {
        let mic = FakeSoundMic()
        let clock = SoundManualClock()
        let sockets = Mutex<[SoundScriptedSocket]>([])
        let ears = Ears(microphone: mic, computer: FakeSoundMic(), now: { clock.now }) { config in
            let socket = SoundScriptedSocket(config: config)
            sockets.withLock { $0.append(socket) }
            return socket
        }
        await ears.setSpeechQuietGrace(.milliseconds(500))
        #expect(await !ears.isSoundAnalysisEnabled)

        await ears.setSoundAnalysisEnabled(true)
        #expect(await ears.isSoundAnalysisEnabled)
        #expect(await mic.soundAnalysisEnabled)

        let received = Mutex<[MicSoundEvent]>([])
        let collector = Task {
            for await event in ears.soundEvents {
                received.withLock { $0.append(event) }
            }
        }
        defer { collector.cancel() }

        let transcript = try await ears.listen()

        // 1. Quiet room -> isSpeechActive is false.
        let snap1 = SoundDetection(sound: .fingerSnap, confidence: 0.94, timestamp: .seconds(1))
        await mic.emitSound(snap1)
        #expect(await eventually { received.withLock { $0.count == 1 } })
        #expect(received.withLock { $0[0].isSpeechActive == false })

        // 2. Active speech -> isSpeechActive is true.
        await mic.signal(.speechStarted(at: clock.now))
        try await Task.sleep(for: .milliseconds(20))
        let snap2 = SoundDetection(sound: .fingerSnap, confidence: 0.94, timestamp: .seconds(2))
        await mic.emitSound(snap2)
        #expect(await eventually { received.withLock { $0.count == 2 } })
        #expect(received.withLock { $0[1].isSpeechActive == true })

        // 3. Within speechQuietGrace right after speech stops -> still suppressed.
        await mic.signal(.speechStopped(at: clock.now))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(.milliseconds(200))
        let snap3 = SoundDetection(sound: .fingerSnap, confidence: 0.94, timestamp: .seconds(3))
        await mic.emitSound(snap3)
        #expect(await eventually { received.withLock { $0.count == 3 } })
        #expect(received.withLock { $0[2].isSpeechActive == true })

        // 4. After quiet grace elapses -> clear again.
        clock.advance(.milliseconds(400))
        let snap4 = SoundDetection(sound: .fingerSnap, confidence: 0.94, timestamp: .seconds(4))
        await mic.emitSound(snap4)
        #expect(await eventually { received.withLock { $0.count == 4 } })
        #expect(received.withLock { $0[3].isSpeechActive == false })

        await ears.stopListening(flush: false)
        withExtendedLifetime(transcript) {}
    }
}

// MARK: - SettingsStore, Listener & FeedbackReport

@MainActor
@Suite(.serialized) struct SoundTriggerAppWiringTests {
    @Test func settingsStorePersistsSoundTriggersAndDefaultsOff() {
        let suite = "superdive.tests.soundtriggers.\(UUID().uuidString)"
        let defaults = MemoryDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(!store.soundTriggers.soundTriggersEnabled)
        #expect(store.soundTriggers.standingRules.isEmpty)

        let rule = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail", minConfidence: 0.9)
        store.soundTriggers = SoundTriggerSettings(soundTriggersEnabled: true, standingRules: [rule])

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.soundTriggers.soundTriggersEnabled)
        #expect(reloaded.soundTriggers.standingRules == [rule])
    }

    @Test func listenerKeepsSoundAnalysisOffUntilOptedInWithEnabledRuleAndEnforcesGuards() async {
        let suite = "superdive.tests.soundlistener.\(UUID().uuidString)"
        let defaults = MemoryDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        let mic = FakeSoundMic()
        let clock = SoundManualClock()
        let ears = Ears(microphone: mic, computer: FakeSoundMic(), now: { clock.now }) { config in
            SoundScriptedSocket(config: config)
        }
        let keys = KeyStore(secrets: SoundMemorySecrets(), environment: ["ELEVENLABS_API_KEY": "test-only"], devFiles: [])
        let listener = Listener(ears: ears, keys: keys, settings: store, apps: SoundNoApps(), signals: .quiet)

        var currentApp: (name: String?, bundleID: String?) = ("Mail", "com.apple.mail")
        var busy = false
        var matches: [SoundTriggerMatch] = []
        listener.frontmostApp = { currentApp }
        listener.isBusy = { busy }
        listener.onSoundTrigger = { matches.append($0) }

        #expect(listener.start() == nil)
        #expect(await eventuallyMain { await ears.isListening })
        #expect(await !mic.soundAnalysisEnabled, "off by default")

        // Opted in, but zero rules -> classifier STILL stays off (zero CPU).
        store.soundTriggers.soundTriggersEnabled = true
        listener.syncSoundTriggers()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await !mic.soundAnalysisEnabled, "zero rules keeps SoundAnalysis off")

        // Add enabled Mail rule -> classifier turns on.
        store.soundTriggers.standingRules = [
            StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")
        ]
        listener.syncSoundTriggers()
        #expect(await eventuallyMain { await mic.soundAnalysisEnabled })

        // Wrong frontmost app -> ignored.
        currentApp = ("Safari", "com.apple.Safari")
        await mic.emitSound(SoundDetection(sound: .fingerSnap, confidence: 0.95, timestamp: .seconds(1)))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(matches.isEmpty)

        // Busy (task or review active) -> ignored.
        currentApp = ("Mail", "com.apple.mail")
        busy = true
        await mic.emitSound(SoundDetection(sound: .fingerSnap, confidence: 0.95, timestamp: .seconds(2)))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(matches.isEmpty)

        // Quiet + idle + Mail -> fires!
        busy = false
        await mic.emitSound(SoundDetection(sound: .fingerSnap, confidence: 0.95, timestamp: .seconds(3)))
        #expect(await eventuallyMain { matches.count == 1 })
        #expect(matches[0].command == "send the draft")

        // Immediate overlapping window -> suppressed by cooldown.
        await mic.emitSound(SoundDetection(sound: .fingerSnap, confidence: 0.96, timestamp: .milliseconds(3_375)))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(matches.count == 1)

        // Toggle off -> classifier turns back off immediately.
        store.soundTriggers.soundTriggersEnabled = false
        listener.syncSoundTriggers()
        #expect(await eventuallyMain { await !mic.soundAnalysisEnabled })

        // Detection while disabled never fires even after cooldown.
        await mic.emitSound(SoundDetection(sound: .fingerSnap, confidence: 0.99, timestamp: .seconds(10)))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(matches.count == 1)

        _ = listener.stop()
    }

    @Test func feedbackReportRedactsStandingRuleCommandsAndAppNames() {
        let soundTriggers = SoundTriggerSettings(
            soundTriggersEnabled: true,
            standingRules: [
                StandingRule(sound: .fingerSnap, command: "send secret draft to Anna", appFilter: "SecretMail")
            ]
        )
        let lines = FeedbackReport.settingsLines(
            pilot: PilotSettings(),
            service: ServiceSettings(),
            app: AppPreferences(),
            soundTriggers: soundTriggers
        )
        let joined = lines.joined(separator: "\n")
        #expect(lines.contains("sound triggers: on (1 rules)"))
        #expect(!joined.contains("Anna"))
        #expect(!joined.contains("secret"))
        #expect(!joined.contains("SecretMail"))
    }
}
