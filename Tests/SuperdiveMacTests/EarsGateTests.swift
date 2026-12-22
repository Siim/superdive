@preconcurrency import AVFAudio
import Darwin
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Native-rate test buffers, like the default input's tap delivers (about 100 ms of 48 kHz Float32).
enum TapAudio {
    static let rate = 48_000.0

    static func buffer(_ channels: [[Float]], rate: Double = rate) -> AVAudioPCMBuffer {
        let count = AVAudioChannelCount(channels.count)
        // More than two channels need a layout, as a 5-channel built-in mic array has.
        let format = count <= 2
            ? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: count, interleaved: false)!
            : AVAudioFormat(standardFormatWithSampleRate: rate,
                            channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | count)!)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count))!
        buffer.frameLength = AVAudioFrameCount(channels[0].count)
        for (index, samples) in channels.enumerated() {
            samples.withUnsafeBufferPointer { buffer.floatChannelData![index].update(from: $0.baseAddress!, count: samples.count) }
        }
        return buffer
    }

    /// Seeded white noise at `dbfs` RMS.
    static func noise(_ count: Int, dbfs: Double, seed: UInt64 = 0x1234_5678) -> [Float] {
        guard count > 0 else { return [] }
        var state = seed
        let amplitude = Float(pow(10, dbfs / 20) * 3.0.squareRoot())
        let scale = Float(2.0 / Double(1 << 53)) * amplitude
        return Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            var i = 0
            while i < count {
                state ^= state >> 12; state ^= state << 25; state ^= state >> 27
                buffer[i] = Float((state &* 2_685_821_657_736_338_717) >> 11) * scale - amplitude
                i += 1
            }
            initializedCount = count
        }
    }

    private static let vowelWave: [Float] = {
        let harmonics = Array(1...25)
        return (0..<2400).map { index in
            let t = Double(index) / rate
            let wave = harmonics.reduce(0.0) { $0 + sin(2 * .pi * 140 * Double($1) * t) / Double($1) }
            return Float(wave / 1.6)
        }
    }()

    private static let syllableEnvelope: [Float] = {
        let active = Int(0.18 * rate)
        return (0..<active).map { index in
            Float(sin(.pi * Double(index) / Double(active)))
        }
    }()

    /// A 140 Hz harmonic series in 180 ms syllables with 60 ms gaps.
    static func speech(_ count: Int, dbfs: Double) -> [Float] {
        guard count > 0 else { return [] }
        let amplitude = Float(pow(10, dbfs / 20))
        let period = Int(0.24 * rate)
        let active = syllableEnvelope.count
        let wavePeriod = vowelWave.count
        return vowelWave.withUnsafeBufferPointer { waveBuf in
            syllableEnvelope.withUnsafeBufferPointer { envBuf in
                Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
                    var i = 0
                    while i < count {
                        let phase = i % period
                        buffer[i] = phase < active ? amplitude * envBuf[phase] * waveBuf[i % wavePeriod] : 0
                        i += 1
                    }
                    initializedCount = count
                }
            }
        }
    }
}

// Utility QoS (not `.background`): keeps heavy DSP off Swift's cooperative pool without Darwin background throttling
// or QoS priority inversion when Swift Testing tasks await `offPool` under heavy CPU load or idle sleep.
private let dspQueue = DispatchQueue(label: "superdive.tests.mac.dsp", qos: .utility)

/// Runs blocking or CPU-heavy synchronous work off Swift's cooperative thread pool so it cannot starve concurrent tests.
private func offPool<T: Sendable>(on queue: DispatchQueue = dspQueue,
                                  _ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        queue.async {
            continuation.resume(returning: work())
        }
    }
}

private func offPool<T: Sendable>(on queue: DispatchQueue = dspQueue,
                                  _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        queue.async {
            continuation.resume(with: Result { try work() })
        }
    }
}

private func feed(_ pipeline: AudioPipeline, _ pieces: [AVAudioPCMBuffer]) {
    let start = ContinuousClock.now
    var elapsed = 0.0
    for piece in pieces {
        elapsed += Double(piece.frameLength) / piece.format.sampleRate
        pipeline.process(piece, end: start + .seconds(elapsed))
    }
    pipeline.finish()
}

private func drain(_ capture: AudioCapture) async -> (chunks: [Data], voice: [VoiceActivity], levels: Int) {
    var chunks: [Data] = []
    for await chunk in capture.chunks { chunks.append(chunk) }
    var voice: [VoiceActivity] = []
    for await event in capture.voice { voice.append(event) }
    var levels = 0
    for await _ in capture.levels { levels += 1 }
    return (chunks, voice, levels)
}

/// Runs `pieces` through a pipeline at the audio's own times off the cooperative pool and collects what comes out.
private func drive(_ pipeline: AudioPipeline, _ capture: AudioCapture,
                   _ makePieces: @escaping @Sendable () -> [AVAudioPCMBuffer])
    async -> (chunks: [Data], voice: [VoiceActivity], levels: Int) {
    await offPool { feed(pipeline, makePieces()) }
    return await drain(capture)
}

/// A spoken phrase from `say`, written to a file and never played.
func sayFile(_ phrase: String, name: String) async throws -> URL {
    let (url, status) = try await offPool(on: .global(qos: .utility)) {
        let url = FileManager.default.temporaryDirectory.appending(path: "superdive-\(name)-\(UUID().uuidString).aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, phrase]
        try say.run()
        say.waitUntilExit()
        return (url, say.terminationStatus)
    }
    try #require(status == 0)
    return url
}

private func countChunks(_ chunks: AsyncStream<Data>) async -> Int {
    var count = 0
    for await _ in chunks { count += 1 }
    return count
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct AudioPipelineGateTests {
    @Test func onlySpeechWithItsPreRollAndHangIsResampledAndSent() async {
        // 2 s of room noise, 1 s of speech, 3 s of room noise, in 100 ms stereo tap buffers.
        let (pipeline, capture) = AudioPipeline.make(gate: SpeechGateConfig())
        let out = await drive(pipeline, capture) {
            let size = 4800
            let noise = TapAudio.noise(size * 60, dbfs: -50)
            let speech = TapAudio.speech(size * 10, dbfs: -24)
            var left = noise
            for index in speech.indices { left[size * 20 + index] += speech[index] }
            return (0..<60).map { index in
                let slice = Array(left[index * size..<(index + 1) * size])
                return TapAudio.buffer([slice, slice])
            }
        }
        // 400 ms of pre-roll, the onset's buffer, the speech, and the 2 s hang: about 3.4-3.6 s of 40 ms chunks.
        #expect((80...92).contains(out.chunks.count), "\(out.chunks.count) chunks")
        #expect(out.chunks.allSatisfy { $0.count == PCMChunker.bytesPerChunk })
        #expect(out.voice.first.map { if case .speechStarted = $0 { true } else { false } } == true)
        #expect(out.voice.contains(.gateOpened) && out.voice.contains(.gateClosed))
        #expect(out.levels > 0, "the meter moves while nothing is sent")
        // The first chunk is pre-roll (room noise), well under the speech's level.
        #expect(AudioLevel.rms(out.chunks[0]) < 0.01)
        #expect(out.chunks.map(AudioLevel.rms).max()! > 0.03)
    }

    @Test func theMarksPlaceEachUtteranceAmongTheChunks() async {
        // Two utterances 4 s apart: each gate opening and onset is noted at the number of the first chunk it passes,
        // so a reader behind on the chunks can still tell which utterance a chunk belongs to.
        let (pipeline, capture) = AudioPipeline.make(gate: SpeechGateConfig())
        let ungated = AudioPipeline.make()
        await offPool {
            let size = 4800
            var signal = TapAudio.noise(size * 90, dbfs: -50)
            let speech = TapAudio.speech(size * 10, dbfs: -24)
            for start in [20, 60] {
                for index in speech.indices { signal[size * start + index] += speech[index] }
            }
            let pieces = (0..<90).map { TapAudio.buffer([Array(signal[$0 * size..<($0 + 1) * size])]) }
            feed(pipeline, pieces)
            feed(ungated.0, Array(pieces.prefix(10)))
        }
        let out = await drain(capture)
        let marks = capture.marks
        #expect(marks.yielded == out.chunks.count, "the reader's count is the marks' count")
        #expect(out.voice.filter { $0 == .gateOpened }.count == 2)
        #expect(marks.openings(through: 0) == 1, "the first chunk, the pre-roll, belongs to the first opening")
        #expect(marks.onsets(through: 0) == 1)
        let last = out.chunks.count - 1
        #expect(marks.openings(through: last) == 2)
        // The second utterance's first chunk is the first one counted under the second opening.
        let second = (0...last).first { marks.openings(through: $0) == 2 }!
        #expect(AudioLevel.rms(out.chunks[second]) < 0.01, "its pre-roll, room noise, comes first")
        #expect(marks.openings(through: second - 1) == 1)
        let plain = await drain(ungated.1)
        #expect(ungated.1.marks.yielded == plain.chunks.count)
        #expect(ungated.1.marks.onsetCount == 0 && ungated.1.marks.openings(through: 5) == 0, "no gate, no marks")
    }

    @Test func roomNoiseSendsNothing() async {
        let (pipeline, capture) = AudioPipeline.make(gate: SpeechGateConfig())
        let out = await drive(pipeline, capture) {
            (0..<50).map { index in TapAudio.buffer([TapAudio.noise(4800, dbfs: -45, seed: UInt64(index + 1))]) }
        }
        #expect(out.chunks.isEmpty)
        #expect(out.voice.isEmpty)
    }

    @Test func withoutAGateEverythingIsSent() async {
        let (pipeline, capture) = AudioPipeline.make()
        let out = await drive(pipeline, capture) {
            (0..<10).map { _ in TapAudio.buffer([TapAudio.noise(4800, dbfs: -45)]) }
        }
        #expect((23...25).contains(out.chunks.count), "1 s of audio: \(out.chunks.count) chunks")
        #expect(out.voice.isEmpty)
    }

    @Test func voiceProcessingUsesTheFirstChannelOnly() {
        let speech = TapAudio.speech(4800, dbfs: -20)
        let silent = [Float](repeating: 0, count: 4800)
        let buffer = TapAudio.buffer([speech, silent, silent])
        let averaged = AudioPipeline.mono(buffer)!
        let first = AudioPipeline.mono(buffer, firstChannelOnly: true)!
        #expect(first.samples == speech)
        #expect(abs(AudioLevel.rms(averaged.samples) * 3 - AudioLevel.rms(speech)) < 0.001,
                "averaging the zero reference channels would cut the level by two thirds")
    }

    /// The gate on a real `say` recording over room noise: how long after the speech starts it opens, and that the
    /// pre-roll reaches back before the first word. Offline, at the audio's own times; nothing is played.
    @Test func theGateOnSpokenWords() async throws {
        let url = try await sayFile("Safari", name: "gate")
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await offPool {
            let audio = try FileAudioSource.read(url)
            let pieces = FileAudioSource.pieces(audio, leadIn: .seconds(1), trailing: .seconds(3), every: .milliseconds(100))
            // Room noise under it, at -50 dBFS.
            for (index, piece) in pieces.enumerated() {
                let noise = TapAudio.noise(Int(piece.frameLength), dbfs: -50, seed: UInt64(index + 7))
                for sample in 0..<Int(piece.frameLength) { piece.floatChannelData![0][sample] += noise[sample] }
            }
            let rate = audio.format.sampleRate
            let samples = Array(UnsafeBufferPointer(start: audio.floatChannelData![0], count: Int(audio.frameLength)))
            let firstSound = Double(samples.firstIndex { abs($0) > 0.01 } ?? 0) / rate
            let lastSound = Double(samples.lastIndex { abs($0) > 0.01 } ?? 0) / rate

            let start = ContinuousClock.now
            var gate = SpeechGate<Int>()
            var opened: Duration?, onset: Duration?, closed: Duration?
            var passed: [Int] = []
            var elapsed = 0.0
            for (index, piece) in pieces.enumerated() {
                elapsed += Double(piece.frameLength) / rate
                let mono = AudioPipeline.mono(piece)!
                let output = mono.samples.withUnsafeBufferPointer {
                    gate.feed($0, sampleRate: rate, payload: index, end: start + .seconds(elapsed))
                }
                passed += output.pass
                for event in output.activity {
                    switch event {
                    case .gateOpened: opened = .seconds(elapsed)
                    case .speechStarted(let at): onset = at - start
                    case .gateClosed: closed = .seconds(elapsed)
                    default: break
                    }
                }
            }
            return (rate: rate, firstSound: firstSound, lastSound: lastSound,
                    opened: opened, onset: onset, closed: closed, passed: passed)
        }
        let speechAt = 1 + result.firstSound
        let onsetAt = try #require(result.onset).seconds
        let openAt = try #require(result.opened).seconds
        let firstPassed = Double(try #require(result.passed.first)) * 0.1
        print(String(format: "── gate on say \"Safari\" (%.0f Hz): speech %.3f s, onset frame %+.0f ms, gate open when its buffer arrives %+.0f ms, pre-roll from %+.0f ms, closed %.0f ms after the last sound",
                     result.rate, speechAt, (onsetAt - speechAt) * 1000, (openAt - speechAt) * 1000, (firstPassed - speechAt) * 1000,
                     (try #require(result.closed).seconds - 1 - result.lastSound) * 1000))
        #expect(onsetAt - speechAt < 0.12, "the onset is found within the first 120 ms of speech")
        #expect(firstPassed <= speechAt - 0.3, "the pre-roll reaches at least 300 ms before the first word")
    }

    @Test func aFileStandsInForTheMicrophoneThroughTheGate() async throws {
        let url = try await sayFile("open Notes", name: "file")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = FileAudioSource(url: url, leadIn: .seconds(1), trailing: .seconds(3), pace: 25)
        let capture = try await source.start()
        var voice: [VoiceActivity] = []
        async let chunkCount = countChunks(capture.chunks)
        for await event in capture.voice { voice.append(event) }
        let chunks = await chunkCount
        await source.stop()
        #expect(voice.contains(.gateOpened) && voice.contains(.gateClosed))
        // The speech (about 0.7 s), 0.4 s of pre-roll and the 2 s hang; not the leading second of silence.
        #expect((60...100).contains(chunks), "\(chunks) chunks")
    }
}

@Suite(.timeLimit(.minutes(1))) struct EngineRestarterTests {
    private final class Counter: Sendable {
        let rebuilds = Mutex(0)
        let gaveUp = Mutex(0)
        let succeedOn: Int
        init(succeedOn: Int) { self.succeedOn = succeedOn }
        func rebuild() -> Bool { rebuilds.withLock { $0 += 1; return $0 >= succeedOn } }
    }

    private let fast = EngineRestarter(debounce: .milliseconds(40),
                                       retries: [.milliseconds(10), .milliseconds(20), .milliseconds(30)])

    @Test func aBurstOfChangesRebuildsOnce() async throws {
        // A debounce long against the burst's gaps. A starved runner can still be so late between two changes that they are
        // two bursts: that round says nothing, and the next one is tried.
        let debounce = Duration.milliseconds(400)
        for _ in 0..<20 {
            let restarter = EngineRestarter(debounce: debounce, retries: [.milliseconds(10)])
            let counter = Counter(succeedOn: 1)
            let start = ContinuousClock.now
            var lastChange = start, widestGap = Duration.zero
            for _ in 0..<4 {
                let before = lastChange
                lastChange = .now
                await restarter.changed(rebuild: { counter.rebuild() }, gaveUp: { counter.gaveUp.withLock { $0 += 1 } })
                widestGap = max(widestGap, before.duration(to: .now))
                try await Task.sleep(for: .milliseconds(5))
            }
            guard widestGap < debounce else { continue }
            try await Task.sleep(for: .milliseconds(50))
            let settling = counter.rebuilds.withLock { $0 }
            if start.duration(to: .now) < .milliseconds(350) { #expect(settling == 0, "still settling") }
            #expect(await Starved.eventually { counter.rebuilds.withLock { $0 } > 0 })
            #expect(ContinuousClock.now - lastChange >= debounce, "the debounce runs from the last change")
            try await Task.sleep(for: .milliseconds(100))
            #expect(counter.rebuilds.withLock { $0 } == 1, "once for the whole burst")
            #expect(counter.gaveUp.withLock { $0 } == 0)
            return
        }
        Issue.record("No burst came through whole in 20 rounds")
    }

    @Test func aDeviceThatIsntReadyIsTriedThreeMoreTimes() async throws {
        let late = Counter(succeedOn: 3)
        await fast.changed(rebuild: { late.rebuild() }, gaveUp: { late.gaveUp.withLock { $0 += 1 } })
        #expect(await Starved.eventually { late.rebuilds.withLock { $0 } >= 3 })
        #expect(late.rebuilds.withLock { $0 } == 3)
        #expect(late.gaveUp.withLock { $0 } == 0)

        let gone = Counter(succeedOn: .max)
        await fast.changed(rebuild: { gone.rebuild() }, gaveUp: { gone.gaveUp.withLock { $0 += 1 } })
        #expect(await Starved.eventually { gone.gaveUp.withLock { $0 } >= 1 })
        #expect(gone.rebuilds.withLock { $0 } == 4, "once after the debounce and after each of 3 retries")
        #expect(gone.gaveUp.withLock { $0 } == 1)
    }

    @Test func stoppingCancelsAPendingRebuild() async throws {
        let counter = Counter(succeedOn: 1)
        await fast.changed(rebuild: { counter.rebuild() }, gaveUp: {})
        await fast.cancel()
        try await Task.sleep(for: .milliseconds(120))
        #expect(counter.rebuilds.withLock { $0 } == 0)
    }

    @Test func theDefaultsAreTheMeasuredOnes() async {
        let restarter = EngineRestarter()
        #expect(restarter.debounce == .milliseconds(250))
        #expect(restarter.retries == [.milliseconds(250), .milliseconds(500), .seconds(1)])
    }
}

@Suite(.timeLimit(.minutes(1))) struct OutputRouteTests {
    @Test func routesFromTransportAndDataSource() {
        let builtIn = UInt32(kAudioDeviceTransportTypeBuiltIn)
        #expect(OutputRouteReader.route(transport: builtIn, dataSource: OutputRouteReader.fourCC("ispk")) == .builtInSpeakers)
        #expect(OutputRouteReader.route(transport: builtIn, dataSource: nil) == .builtInSpeakers)
        #expect(OutputRouteReader.route(transport: builtIn, dataSource: OutputRouteReader.fourCC("hdpn")) == .headphones)
        #expect(OutputRouteReader.route(transport: UInt32(kAudioDeviceTransportTypeBluetooth), dataSource: nil) == .bluetooth)
        for speakers in [kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAirPlay] {
            #expect(OutputRouteReader.route(transport: UInt32(speakers), dataSource: nil) == .externalSpeakers,
                    "a display's or AirPlay speakers are in the room")
        }
        #expect(OutputRouteReader.route(transport: UInt32(kAudioDeviceTransportTypeUSB), dataSource: nil) == .external,
                "USB is taken as a headset")
        #expect(OutputRouteReader.fourCC("ispk") == 0x6973_706B)
    }

    /// Reads this Mac's route (CoreAudio properties only; nothing is played).
    @Test func readsThisMacsRoute() async {
        let (route, playing) = await offPool(on: .global(qos: .utility)) {
            (OutputRouteReader.current(), OutputRouteReader.otherProcessPlaying())
        }
        print("── output route: \(route.rawValue), another app playing: \(playing)")
        #expect(route != .unknown || ProcessInfo.processInfo.environment["CI"] != nil)
    }

    /// Reads which other apps record from a microphone now (CoreAudio properties only; nothing is recorded).
    @Test func readsTheAppsHoldingTheMicrophone() async {
        let holders = await offPool(on: .global(qos: .utility)) {
            OutputRouteReader.micHolders()
        }
        print("── apps recording: \(holders.count), a call on: \(AddressPolicy.inCall(micHolders: holders))")
        #expect(holders.allSatisfy { !$0.isEmpty })
        #expect(!holders.contains(Bundle.main.bundleIdentifier ?? "-"), "this process is left out")
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

@Suite(.timeLimit(.minutes(1))) struct GateCostTests {
    /// What the closed gate costs on the audio thread: one minute of 48 kHz room noise in 100 ms tap buffers, folded to
    /// mono and judged, with nothing resampled or sent. Printed as a share of one core (debug builds are slower).
    @Test func aMinuteOfRoomNoiseCostsAFractionOfACore() async {
        let (pipeline, capture) = AudioPipeline.make(gate: SpeechGateConfig())
        async let drain = countChunks(capture.chunks)
        let cpuNanos = await offPool {
            let buffers = (0..<10).map { index in TapAudio.buffer([TapAudio.noise(4800, dbfs: -50, seed: UInt64(index + 1))]) }
            let start = ContinuousClock.now
            // Thread CPU time, not wall clock: `offPool` runs at utility QoS and can be preempted while other tests run.
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            for index in 0..<600 {
                pipeline.process(buffers[index % buffers.count], end: start + .milliseconds(100 * (index + 1)))
            }
            let cpuElapsed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpuStart
            pipeline.finish()
            return cpuElapsed
        }
        let sent = await drain
        let share = Double(cpuNanos) / 1e9
        print(String(format: "── closed gate: %.1f ms of CPU for 60 s of audio = %.3f%% of a core, %d chunks sent", share * 1000,
                     share / 60 * 100, sent))
        #expect(cpuNanos > 0)
        #expect(sent == 0)
        // Debug builds under concurrent/E-core load can run well above 2%, while still a small fraction of a core.
        #expect(share / 60 < 0.10, "under 10% of a core even in a debug build under load")
    }
}
