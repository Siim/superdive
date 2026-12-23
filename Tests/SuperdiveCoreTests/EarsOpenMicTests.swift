import Foundation
import Testing
@testable import SuperdiveCore

/// Synthetic microphone signals at 48 kHz mono Float32, like the default input's tap delivers.
enum Signal {
    static let rate = 48_000.0

    static func samples(_ seconds: Double) -> Int { Int(seconds * rate) }

    static func silence(_ seconds: Double) -> [Float] { Array(repeating: 0, count: samples(seconds)) }

    /// Reproducible white noise at `dbfs` RMS.
    static func noise(_ seconds: Double, dbfs: Double, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> [Float] {
        let count = samples(seconds)
        guard count > 0 else { return [] }
        var state = seed
        let amplitude = Float(pow(10, dbfs / 20) * 3.0.squareRoot()) // uniform's RMS is amplitude / √3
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

    private static let humPeriod: [Float] = {
        let period = Int(rate) / 80 // 80 Hz and 160 Hz repeat every 600 samples at 48 kHz
        return (0..<period).map { index in
            let t = Double(index) / rate
            return Float(sin(2 * .pi * 80 * t) + 0.5 * sin(2 * .pi * 160 * t)) / 1.12
        }
    }()

    /// Fan or HVAC hum: 80 and 160 Hz.
    static func hum(_ seconds: Double, dbfs: Double) -> [Float] {
        let count = samples(seconds)
        guard count > 0 else { return [] }
        let amplitude = Float(pow(10, dbfs / 20))
        let period = humPeriod.count
        return humPeriod.withUnsafeBufferPointer { src in
            Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
                var i = 0
                while i < count {
                    buffer[i] = amplitude * src[i % period]
                    i += 1
                }
                initializedCount = count
            }
        }
    }

    /// Mechanical keyboard: 14 ms decaying clicks every 220 ms.
    static func clicks(_ seconds: Double, dbfs: Double) -> [Float] {
        let count = samples(seconds)
        guard count > 0 else { return [] }
        let amplitude = Float(pow(10, dbfs / 20))
        let period = samples(0.22), length = samples(0.014)
        let burst = noise(0.014, dbfs: 0, seed: 7)
        let hit: [Float] = (0..<length).map { phase in
            amplitude * burst[phase] * Float(exp(-Double(phase) / Double(length) * 3))
        }
        var out = [Float](repeating: 0, count: count)
        hit.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            out.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                var start = 0
                while start < count {
                    let n = min(length, count - start)
                    dstBase.advanced(by: start).update(from: srcBase, count: n)
                    start += period
                }
            }
        }
        return out
    }

    /// One 7-cycle period of the 140 Hz 25-harmonic vowel wave (`48_000 / gcd(48_000, 140) = 2400`).
    private static let vowelWave: [Float] = {
        let harmonics = Array(1...25)
        return (0..<2400).map { index in
            let t = Double(index) / rate
            let wave = harmonics.reduce(0.0) { $0 + sin(2 * .pi * 140 * Double($1) * t) / Double($1) }
            return Float(wave / 1.6)
        }
    }()

    /// One 180 ms syllable half-sine envelope (`samples(0.18) = 8640`).
    private static let syllableEnvelope: [Float] = {
        let active = samples(0.18)
        return (0..<active).map { index in
            Float(sin(.pi * Double(index) / Double(active)))
        }
    }()

    /// A voiced vowel train: a 140 Hz harmonic series up to 3.5 kHz, in syllables of 180 ms with 60 ms gaps.
    static func speech(_ seconds: Double, dbfs: Double) -> [Float] {
        let count = samples(seconds)
        guard count > 0 else { return [] }
        let amplitude = Float(pow(10, dbfs / 20))
        let period = samples(0.24)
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

    static func mix(_ a: [Float], _ b: [Float]) -> [Float] {
        let count = max(a.count, b.count)
        guard count > 0 else { return [] }
        let shared = min(a.count, b.count)
        return a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
                    var i = 0
                    while i < shared {
                        buffer[i] = aBuf[i] + bBuf[i]
                        i += 1
                    }
                    while i < a.count {
                        buffer[i] = aBuf[i]
                        i += 1
                    }
                    while i < b.count {
                        buffer[i] = bBuf[i]
                        i += 1
                    }
                    initializedCount = count
                }
            }
        }
    }
}

private let dspQueue = DispatchQueue(label: "superdive.tests.core.dsp", qos: .background)

/// Runs CPU-heavy synchronous DSP off Swift's cooperative thread pool, serialized at background priority so it cannot
/// starve concurrent timing-sensitive tests.
private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        dspQueue.async {
            continuation.resume(returning: work())
        }
    }
}

/// Feeds `signal` through a gate in `buffer`-long tap buffers whose payload is the buffer's index.
struct GateRun: Sendable {
    var passed: [Int] = []
    /// Each event with when it was found: the end of the tap buffer that held it, from the start of the signal.
    var activity: [(found: Duration, event: VoiceActivity)] = []
    var gate: SpeechGate<Int>
    let start = ContinuousClock.now

    init(_ signal: [Float], buffer: Double = 0.1, config: SpeechGateConfig = SpeechGateConfig()) {
        gate = SpeechGate<Int>(config: config)
        let size = Signal.samples(buffer)
        var offset = 0, index = 0
        signal.withUnsafeBufferPointer { buf in
            while offset < signal.count {
                let next = min(offset + size, signal.count)
                let slice = UnsafeBufferPointer(rebasing: buf[offset..<next])
                offset = next
                let end = start + .seconds(Double(offset) / Signal.rate)
                let output = gate.feed(slice, sampleRate: Signal.rate, payload: index, end: end)
                passed += output.pass
                for event in output.activity { activity.append((end - start, event)) }
                index += 1
            }
        }
    }

    var events: [VoiceActivity] { activity.map(\.event) }
    func count(_ event: VoiceActivity) -> Int { events.filter { $0 == event }.count }
    /// When speech started, from the start of the signal.
    var speechStarts: [Duration] {
        events.compactMap { if case .speechStarted(let at) = $0 { at - start } else { nil } }
    }
    /// When the last speech frame before each stop ended.
    var speechStops: [Duration] {
        events.compactMap { if case .speechStopped(let at) = $0 { at - start } else { nil } }
    }
    func found(_ event: VoiceActivity) -> Duration? { activity.first { $0.event == event }?.found }
}

func ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

enum Noise: String, CaseIterable, Sendable {
    case silence, roomNoise, hvacHum, keyboardClicks

    var signal: [Float] {
        switch self {
        case .silence: Signal.silence(5)
        case .roomNoise: Signal.noise(5, dbfs: -45)
        case .hvacHum: Signal.mix(Signal.hum(5, dbfs: -26), Signal.noise(5, dbfs: -60))
        case .keyboardClicks: Signal.mix(Signal.clicks(5, dbfs: -18), Signal.noise(5, dbfs: -60))
        }
    }
}

// CPU-bound DSP over seconds of audio: one test at a time, so the suite never takes every core from the timing-sensitive
// Pilot tests running beside it.
@Suite(.serialized) struct SpeechGateTests {
    @Test(arguments: Noise.allCases)
    func noiseNeverOpensTheGate(noise: Noise) async {
        let run = await offPool { GateRun(noise.signal) }
        #expect(run.passed.isEmpty, "\(noise) sent \(run.passed.count) buffers")
        #expect(run.events.isEmpty, "\(noise)")
        #expect(run.gate.heldBack <= 5, "the pre-roll stays bounded")
    }

    @Test func theSilentStartIsHeldBackAsBoundedPreRoll() async {
        let run = await offPool { GateRun(Signal.noise(10, dbfs: -50)) }
        #expect(run.gate.heldBack == 4, "400 ms of 100 ms tap buffers")
        #expect(run.passed.isEmpty)
    }

    @Test func speechOpensWithinTheOnsetAndSendsThePreRollFirst() async throws {
        let run = await offPool {
            // 1 s of room noise, 1.2 s of speech, then 3 s of room noise.
            let signal = Signal.mix(Signal.noise(5.2, dbfs: -50),
                                    Signal.silence(1) + Signal.speech(1.2, dbfs: -24) + Signal.silence(3))
            return GateRun(signal)
        }
        let onset = try #require(run.speechStarts.first)
        // The onset's first frame is at most one 20 ms frame after the speech begins at 1.0 s.
        #expect(ms(onset) >= 999 && ms(onset) <= 1041, "onset at \(ms(onset)) ms")
        let found = try #require(run.found(.gateOpened))
        #expect(abs(ms(found) - 1100) < 1, "found in the tap buffer that holds it, not 300 ms of callbacks later")
        // The four buffers before the onset's buffer (0.6-1.0 s) go first, then the onset's own (index 10).
        #expect(Array(run.passed.prefix(5)) == [6, 7, 8, 9, 10])
    }

    @Test func theGateHangsTwoSecondsAfterTheLastSpeechThenCloses() async throws {
        let run = await offPool {
            // Four syllables: speech ends 0.9 s after it starts at 1.0 s.
            let signal = Signal.mix(Signal.noise(6, dbfs: -50), Signal.silence(1) + Signal.speech(0.9, dbfs: -24) + Signal.silence(4.1))
            return GateRun(signal)
        }
        #expect(run.speechStops.count == 1, "the gaps between syllables are not stops")
        let lastSpeech = try #require(run.speechStops.last)
        #expect(ms(lastSpeech) >= 1820 && ms(lastSpeech) <= 1901, "last speech frame ends at \(ms(lastSpeech)) ms")
        let closed = try #require(run.found(.gateClosed))
        let hang = ms(closed) - ms(lastSpeech)
        #expect(hang >= 1999 && hang <= 2101, "closes \(hang) ms after the last speech")
        // Everything from the pre-roll to the closing buffer is passed, once and in order; nothing after it.
        let first = try #require(run.passed.first), last = try #require(run.passed.last)
        #expect(run.passed == Array(first...last))
        #expect(abs(Double(100 * (last + 1)) - ms(closed)) < 1)
        #expect(run.count(.gateOpened) == 1, "pauses between syllables don't close it")
        #expect(run.count(.gateClosed) == 1)
    }

    @Test func aPauseShorterThanTheHangKeepsOneOpening() async {
        let run = await offPool {
            let speech = Signal.speech(0.7, dbfs: -24)
            let signal = Signal.mix(Signal.noise(5, dbfs: -50), Signal.silence(0.5) + speech + Signal.silence(1.2) + speech
                                    + Signal.silence(2.6))
            return GateRun(signal)
        }
        #expect(run.count(.gateOpened) == 1)
        #expect(run.count(.gateClosed) == 1)
        #expect(run.speechStarts.count == 2, "the local VAD reports the thinking pause, for the commit guard")
        #expect(run.speechStops.count == 2)
    }

    @Test func theOnsetCountsFramesNotTapCallbacks() async {
        let run = await offPool {
            // 80 ms of speech inside one 100 ms buffer is enough; counting buffers would need 300 ms.
            var config = SpeechGateConfig()
            config.hang = .milliseconds(200)
            let burst = Signal.silence(1) + Signal.speech(0.08, dbfs: -20) + Signal.silence(1)
            return GateRun(Signal.mix(burst, Signal.noise(2.08, dbfs: -55)), config: config)
        }
        #expect(run.events.contains(.gateOpened))
    }

    @Test func aClickShorterThanTheOnsetNeverOpens() async {
        let run = await offPool {
            // A loud 24 ms burst in the speech band, faded in and out, wherever it falls on the 20 ms frame grid.
            let length = Signal.samples(0.024)
            let click = (0..<length).map { index in
                Float(0.25 * sin(2 * Double.pi * 1200 * Double(index) / Signal.rate)
                      * sin(Double.pi * Double(index) / Double(length)))
            }
            let signal = Signal.mix(Signal.noise(3, dbfs: -55), Signal.silence(1.011) + click + Signal.silence(0.5) + click
                                    + Signal.silence(1.441))
            return GateRun(signal)
        }
        #expect(run.passed.isEmpty)
    }

    @Test func tapBuffersOfAnySizeGiveTheSameDecision() async {
        let runs = await offPool {
            let signal = Signal.mix(Signal.noise(4, dbfs: -50), Signal.silence(1) + Signal.speech(0.6, dbfs: -24) + Signal.silence(2.4))
            return [0.01, 0.021, 0.04, 0.1, 0.25].map { ($0, GateRun(signal, buffer: $0)) }
        }
        for (buffer, run) in runs {
            #expect(run.count(.gateOpened) == 1, "\(buffer) s buffers")
            #expect(run.count(.gateClosed) == 1, "\(buffer) s buffers")
        }
    }

    @Test func softSpeechOverRoomNoiseOpensAndLoudNoiseRaisesTheBar() async {
        let (softRun, drownedRun) = await offPool {
            let soft = Signal.mix(Signal.noise(3, dbfs: -55), Signal.silence(1) + Signal.speech(1, dbfs: -30) + Signal.silence(1))
            let drowned = Signal.mix(Signal.noise(3, dbfs: -30), Signal.silence(1) + Signal.speech(1, dbfs: -40) + Signal.silence(1))
            return (GateRun(soft), GateRun(drowned))
        }
        #expect(softRun.events.contains(.gateOpened), "about 10 dB over a quiet room")
        #expect(!drownedRun.events.contains(.gateOpened), "under the noise floor's SNR")
    }

    @Test func resetForgetsThePreRollAndTheOpenGate() async {
        let (activity, pass, isOpen, heldBack) = await offPool {
            var gate = SpeechGate<Int>()
            let quiet = Signal.noise(0.5, dbfs: -55)
            _ = quiet.withUnsafeBufferPointer { gate.feed($0, sampleRate: Signal.rate, payload: 0, end: .now) }
            let speech = Signal.speech(0.5, dbfs: -20)
            let output = speech.withUnsafeBufferPointer { gate.feed($0, sampleRate: Signal.rate, payload: 1, end: .now) }
            gate.reset()
            return (output.activity, output.pass, gate.isOpen, gate.heldBack)
        }
        #expect(activity.contains(.gateOpened))
        #expect(pass == [0, 1])
        #expect(!isOpen)
        #expect(heldBack == 0)
    }

    @Test(arguments: [16_000.0, 44_100.0])
    func theFilterWorksAtOtherSampleRates(rate: Double) async {
        // The 16 kHz files FileAudioSource reads, and a 44.1 kHz Bluetooth input.
        let (inBand, hum) = await offPool {
            let frame = Int(rate * 0.02)
            func run(_ tone: Double) -> Bool {
                var vad = SpeechBandVAD()
                let quiet = (0..<frame).map { Float(0.0005 * sin(Double($0) * 1.7)) }
                for _ in 0..<10 { _ = quiet.withUnsafeBufferPointer { vad.isSpeech($0, sampleRate: rate) } }
                let signal = (0..<frame).map { Float(0.1 * sin(2 * Double.pi * tone * Double($0) / rate)) }
                return signal.withUnsafeBufferPointer { vad.isSpeech($0, sampleRate: rate) }
            }
            return (run(1000), run(60))
        }
        #expect(inBand, "a 1 kHz tone is in the speech band")
        #expect(!hum, "mains hum is not")
    }
}

@Suite struct TurnCommitTrackerTests {
    let start = ContinuousClock.now
    func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }

    @Test func aConfidentTurnAndLocalSilenceCommitOnce() {
        var tracker = TurnCommitTracker()
        tracker.speechStarted()
        tracker.partial("Open Safari.")
        tracker.turn(0.84, at: at(0))
        #expect(tracker.deadline == nil, "the user is still talking")
        tracker.speechStopped(at: at(100))
        #expect(tracker.deadline == at(460), "360 ms after the last speech frame, past the 220 ms hold")
        let fired1 = tracker.fire(at: at(459))

        #expect(!fired1)
        let fired2 = tracker.fire(at: at(460))

        #expect(fired2)
        let fired3 = tracker.fire(at: at(800))

        #expect(!fired3, "one commit per segment")
        tracker.committed()
        tracker.partial("And Notes")
        tracker.turn(0.9, at: at(900))
        #expect(tracker.deadline == at(1050), "high-confidence >= 0.86 uses 150 ms hold")
    }

    @Test func belowTheThresholdUnfinishedOrLowProbabilityIsNotCommitted() {
        var tracker = TurnCommitTracker()
        tracker.partial("Email John at")
        tracker.turn(0.6, at: at(0))
        tracker.speechStopped(at: at(0))
        #expect(tracker.deadline == nil, "an unfinished clause ending in a preposition does not plateau-commit")
        let fired4 = tracker.fire(at: at(5000))
        #expect(!fired4)

        var low = TurnCommitTracker()
        low.partial("Open Safari")
        low.turn(0.54, at: at(0))
        low.speechStopped(at: at(0))
        #expect(low.deadline == nil, "below plateauThreshold 0.55 waits for Scribe")
    }

    @Test func newWordsRestartTheHold() {
        var tracker = TurnCommitTracker()
        tracker.speechStopped(at: at(0))
        tracker.partial("Open Notes")
        tracker.turn(0.85, at: at(0))
        tracker.partial("Open Notes and")
        tracker.turn(0.82, at: at(300))
        #expect(tracker.deadline == at(520))
        tracker.turn(0.4, at: at(400))
        #expect(tracker.deadline == nil, "a drop below the threshold clears the hold")
    }

    @Test func speechAgainCancelsTheWaitingCommit() {
        var tracker = TurnCommitTracker()
        tracker.partial("Open Notes and make an")
        tracker.turn(0.81, at: at(0))
        tracker.speechStopped(at: at(0))
        tracker.speechStarted()
        #expect(tracker.deadline == nil)
        let fired5 = tracker.fire(at: at(1000))

        #expect(!fired5, "measured: an unguarded commit cut this sentence mid-word")
    }

    @Test func tieredAdaptiveCommitDeadlinesAndCompleteShortCommands() {
        let defaults = TurnCommitTracker()
        #expect(defaults.threshold == 0.80)
        #expect(defaults.hold == .milliseconds(220))
        #expect(defaults.silence == .milliseconds(360))
        #expect(defaults.highConfidenceThreshold == 0.86)
        #expect(defaults.highConfidenceHold == .milliseconds(150))
        #expect(defaults.highConfidenceSilence == .milliseconds(300))
        #expect(defaults.plateauThreshold == 0.55)
        #expect(defaults.plateauSilence == .milliseconds(750))

        // High-confidence fast tier (>= 0.86): 150 ms hold, 300 ms silence.
        var highConf = TurnCommitTracker()
        highConf.partial("Open Safari")
        highConf.turn(0.88, at: at(0))
        highConf.speechStopped(at: at(100))
        #expect(highConf.deadline == at(400), "300 ms silence at >= 0.86")

        // Plateau fallback tier (0.55..<0.80 on a non-dangling clause): 750 ms silence.
        var plateau = TurnCommitTracker()
        plateau.partial("Search YouTube for jazz")
        plateau.turn(0.62, at: at(0))
        plateau.speechStopped(at: at(100))
        #expect(plateau.deadline == at(850), "750 ms plateau fallback instead of waiting for server VAD")

        // Complete short command fast tier: 380 ms once prob >= 0.65, or 520 ms without turn prob.
        #expect(TurnCommitTracker.looksLikeCompleteShortCommand("scroll down"))
        #expect(TurnCommitTracker.looksLikeCompleteShortCommand("copy"))
        #expect(TurnCommitTracker.looksLikeCompleteShortCommand("kopeeri"))
        #expect(TurnCommitTracker.looksLikeCompleteShortCommand("voice off"))
        #expect(TurnCommitTracker.looksLikeCompleteShortCommand("list T3 threads"))
        #expect(!TurnCommitTracker.looksLikeCompleteShortCommand("open Safari"))

        var fastWithProb = TurnCommitTracker()
        fastWithProb.partial("scroll down")
        fastWithProb.turn(0.68, at: at(0))
        fastWithProb.speechStopped(at: at(100))
        #expect(fastWithProb.deadline == at(480), "380 ms for complete short command with prob >= 0.65")

        var fastNoProb = TurnCommitTracker()
        fastNoProb.partial("copy")
        fastNoProb.speechStopped(at: at(100))
        #expect(fastNoProb.deadline == at(620), "520 ms for complete short command without turn prob")

        // Custom caller isCompleteCommand closure works while preserving Equatable.
        var custom = TurnCommitTracker()
        custom.isCompleteCommand = { $0 == "quick custom" }
        custom.partial("quick custom")
        custom.turn(0.70, at: at(0))
        custom.speechStopped(at: at(100))
        #expect(custom.deadline == at(480))
    }

    @Test func withoutTheLocalGateNothingIsCommitted() {
        var tracker = TurnCommitTracker()
        tracker.partial("Open Safari")
        tracker.turn(0.99, at: at(0))
        #expect(tracker.deadline == nil, "Scribe's own VAD commits then")
    }
}

@Suite struct EchoFilterTests {
    let video = ["Welcome back to the channel. Today we're looking at the new MacBook.",
                 "Don't forget to open the link in the description and subscribe."]

    @Test func micTextFromTheSpeakersIsEcho() {
        #expect(EchoFilter.score("open the link in the description", against: video) == 1)
        #expect(EchoFilter.isEcho("Welcome back to the channel", against: video))
        #expect(EchoFilter.isEcho("today we're looking at the new MacBook", against: video))
        #expect(EchoFilter.isEcho("subscribe", against: video), "a short fragment heard exactly")
    }

    @Test func aSlightlyMisheardEchoIsStillEcho() {
        // Speaker bleed scored 0.85–1.00 when measured; the mic's transcript rarely matches word for word.
        let misheard = EchoFilter.score("open a link in the description", against: video)
        #expect(misheard >= 0.7 && misheard < 0.9, "\(misheard)")
        #expect(EchoFilter.isEcho("open a link in the description", against: video))
        #expect(EchoFilter.threshold == 0.65)
        #expect(EchoFilter.window == .seconds(8))
    }

    @Test func theUserTalkingOverIsNot() {
        #expect(EchoFilter.score("Pause this video", against: video) < 0.2)
        #expect(EchoFilter.score("Summarize what she just said", against: video) == 0)
        #expect(!EchoFilter.isEcho("Click the description link", against: video))
        #expect(!EchoFilter.isEcho("Open Safari and search for weather in Tallinn", against: video))
        #expect(!EchoFilter.isEcho("open notes", against: video), "two words not heard in that order")
        #expect(!EchoFilter.isEcho("open the link", against: []), "nothing playing")
    }

    @Test func onlyTheLastEightSecondsCount() {
        var log = TranscriptLog()
        let start = ContinuousClock.now
        log.commit("Breaking news from Tallinn", at: start)
        log.commit("Snow is expected tonight", at: start + .seconds(6))
        log.update(partial: "More at eleven")
        let recent = log.recent(within: EchoFilter.window, now: start + .seconds(10))
        #expect(recent == ["Snow is expected tonight", "More at eleven"])
        #expect(!EchoFilter.isEcho("breaking news from Tallinn", against: recent))
        #expect(EchoFilter.isEcho("snow is expected tonight", against: recent))
    }
}

@Suite struct AddressingTests {
    @Test func panicWordsAreTheWholeUtterance() {
        #expect(SpokenControl.parse("Stop.") == .stop)
        #expect(SpokenControl.parse("cancel that!") == .stop)
        #expect(SpokenControl.parse("Never mind") == .stop)
        #expect(SpokenControl.parse("Wait, wait.") == .pause)
        #expect(SpokenControl.parse("hold on") == .pause)
        #expect(SpokenControl.parse("stop the music") == nil, "a request that mentions stopping")
        #expect(SpokenControl.parse("wait for the page to load") == nil)
    }

    @Test func theWakePhraseIsStripped() {
        #expect(WakePhrase.request(in: "Superdive, open Notes.") == "open Notes")
        #expect(WakePhrase.request(in: "Hey Superdive open Safari") == "open Safari")
        #expect(WakePhrase.request(in: "super dive: scroll down") == "scroll down")
        #expect(WakePhrase.request(in: "open Notes") == nil)
        #expect(WakePhrase.request(in: "Superdiver open Notes") == nil)
        #expect(WakePhrase.request(in: "Superdive.") == nil, "nothing after the name")
    }

    @Test func callAppsHaveTheirOwnBar() {
        let zoom = AddressContext(utterance: "can you share the deck", frontmostApp: "zoom.us", frontmostBundleID: "us.zoom.xos")
        let notes = AddressContext(utterance: "open Safari", frontmostApp: "Notes", frontmostBundleID: "com.apple.Notes")
        let slack = AddressContext(utterance: "what did he say", frontmostApp: "Slack", frontmostBundleID: "com.tinyspeck.slackmacgap")
        let telegram = AddressContext(utterance: "summarize this chat", frontmostApp: "Telegram", frontmostBundleID: "ru.keepcoder.Telegram")
        #expect(AddressPolicy.threshold(for: zoom) == AddressPolicy.callThreshold)
        #expect(AddressPolicy.threshold(for: notes) == AddressPolicy.threshold)
        #expect(AddressPolicy.threshold(for: slack) == AddressPolicy.threshold, "reading chat without an active call keeps the standard bar")
        #expect(AddressPolicy.threshold(for: telegram) == AddressPolicy.threshold)
        // Where 1.16 puts commands and side talk (`OpenMicLiveTests`).
        #expect(AddressPolicy.isAddressed(0.78, context: notes) && !AddressPolicy.isAddressed(0.7, context: notes))
        #expect(AddressPolicy.isAddressed(0.78, context: zoom) && !AddressPolicy.isAddressed(0.64, context: zoom))
        #expect(AddressPolicy.isCallApp("com.microsoft.teams2"))
        #expect(!AddressPolicy.isCallApp("com.tinyspeck.slackmacgap"))
        #expect(AddressPolicy.isChatCallApp("com.tinyspeck.slackmacgap"))
        #expect(AddressPolicy.isChatCallApp("com.hnc.Discord"))
        #expect(AddressPolicy.isChatCallApp("net.whatsapp.WhatsApp"))
        #expect(AddressPolicy.isChatCallApp("ru.keepcoder.Telegram"))
        #expect(!AddressPolicy.isCallApp(nil))
    }

    @Test func aCallBehindTheFrontAppCountsToo() {
        // Zoom holds the mic while Keynote is in front for screen sharing.
        let sharing = AddressContext(utterance: "ok, open the budget spreadsheet and scroll to Q3", frontmostApp: "Keynote",
                                     frontmostBundleID: "com.apple.iWork.Keynote",
                                     inCall: AddressPolicy.inCall(micHolders: ["us.zoom.xos"]))
        #expect(AddressPolicy.threshold(for: sharing) == AddressPolicy.callThreshold)
        #expect(AddressPolicy.inCall(micHolders: ["com.google.Chrome.helper"]), "Meet in Chrome")
        #expect(AddressPolicy.inCall(micHolders: ["com.apple.WebKit.GPU"]), "Teams in Safari")
        #expect(AddressPolicy.inCall(micHolders: ["us.zoom.CptHost"]), "any of Zoom's processes")
        #expect(AddressPolicy.inCall(micHolders: ["com.microsoft.teams2"]))
        #expect(AddressPolicy.inCall(micHolders: ["com.tinyspeck.slackmacgap"]), "Slack huddle holding the mic")
        #expect(AddressPolicy.inCall(micHolders: ["com.hnc.Discord"]), "Discord voice channel holding the mic")
        #expect(AddressPolicy.inCall(micHolders: ["ru.keepcoder.Telegram"]), "Telegram call holding the mic")
        #expect(AddressPolicy.inCall(micHolders: ["net.whatsapp.WhatsApp"]), "WhatsApp call holding the mic")
        #expect(!AddressPolicy.inCall(micHolders: []))
        #expect(!AddressPolicy.inCall(micHolders: ["com.apple.VoiceMemos"]), "a recorder isn't a call")
        let alone = AddressContext(utterance: "open Safari", frontmostApp: "Keynote", frontmostBundleID: "com.apple.iWork.Keynote")
        #expect(AddressPolicy.threshold(for: alone) == AddressPolicy.threshold)
    }

    @Test func followUpsWhileATaskRunsClearALowerBar() {
        // A correction that is ignored has to be said again while the task goes the wrong way.
        let midTask = AddressContext(utterance: "click the second one", frontmostApp: "Safari",
                                     frontmostBundleID: "com.apple.Safari", activeTask: "find flights to Rome",
                                     secondsSinceLastCommand: 7)
        // Just after a task the standard bar is back.
        let justAfter = AddressContext(utterance: "did you feed the cat this morning", frontmostApp: "Notes",
                                       frontmostBundleID: "com.apple.Notes", secondsSinceLastCommand: 12)
        let fresh = AddressContext(utterance: "open Safari", frontmostApp: "Notes", frontmostBundleID: "com.apple.Notes")
        #expect(AddressPolicy.threshold(for: midTask) == AddressPolicy.taskUnderWayThreshold)
        #expect(AddressPolicy.threshold(for: justAfter) == AddressPolicy.threshold)
        #expect(AddressPolicy.threshold(for: fresh) == AddressPolicy.threshold)
        #expect(AddressPolicy.isAddressed(0.65, context: midTask))
        #expect(!AddressPolicy.isAddressed(0.65, context: justAfter))
        #expect(!AddressPolicy.isAddressed(0.30, context: midTask), "clear side talk mid-task still drops")

        // A call keeps its bar even mid-task.
        let midCall = AddressContext(utterance: "click the second one", frontmostApp: "Safari",
                                     frontmostBundleID: "com.apple.Safari", activeTask: "find flights to Rome",
                                     inCall: true)
        let zoomMidTask = AddressContext(utterance: "can you share the deck", frontmostApp: "zoom.us",
                                         frontmostBundleID: "us.zoom.xos", activeTask: "open the deck")
        #expect(AddressPolicy.threshold(for: midCall) == AddressPolicy.callThreshold)
        #expect(AddressPolicy.threshold(for: zoomMidTask) == AddressPolicy.callThreshold)
    }

    @Test func voiceModes() {
        #expect(VoiceMode.openMic.staysOpen)
        #expect(VoiceMode.wakePhrase.staysOpen)
        #expect(!VoiceMode.pushToTalk.staysOpen)
        #expect(VoiceMode(rawValue: "open-mic") == .openMic)
    }

    @Test func theAddressedRequestIsOneTextNoul() async throws {
        let transport = FakeTransport(body: #"{"answers":{"addressed":{"type":"noul","noul":0.91}},"usage":{"input_tokens":354,"output_tokens":21}}"#)
        let reflexes = JevReflexes(client: makeClient(transport))
        let context = AddressContext(utterance: "actually make it about snow", frontmostApp: "Notes",
                                     activeTask: "write a poem about rain", secondsSinceLastCommand: 4)
        let answer = try await reflexes.addressed(context)
        #expect(answer.probability == 0.91)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil, "no image")
        let json = try #require(requestJSON(request))
        #expect(json.hasPrefix(#"{"model":"jev-1.14.0","state":{"utterance":"actually make it about snow","frontmost_app":"Notes","active_task":"write a poem about rain","last_request":"write a poem about rain","seconds_since_last_command":4,"in_call":false},"questions":{"addressed":{"type":"noul","instructions":"The user talks to"#))
        let idle = JevReflexes.addressedRequest(AddressContext(utterance: "open Notes")).0
        #expect(idle["active_task"] == .string("none"))
        #expect(idle["seconds_since_last_command"] == nil)
        #expect(idle["last_request"] == nil)
        let after = JevReflexes.addressedRequest(AddressContext(utterance: "the other one", lastRequest: "click the menu")).0
        #expect(after["active_task"] == .string("none") && after["last_request"] == .string("click the menu"),
                "once a task has ended, Jev still knows what a follow-up is about")
        let call = JevReflexes.addressedRequest(AddressContext(utterance: "open Notes", inCall: true)).0
        #expect(call["in_call"] == .bool(true), "Jev is told a call is on")
    }

    /// Only this question goes to the open mic's Jev.
    @Test func theOpenMicMayAskAnotherJevThanTheScreen() async throws {
        let transport = FakeTransport(body: #"{"answers":{"addressed":{"type":"noul","noul":0.91}},"usage":{}}"#)
        let listener = JevClient(apiKey: "k", model: "jev-ears", transport: transport)
        let reflexes = JevReflexes(client: makeClient(transport), listener: listener)
        _ = try await reflexes.addressed(AddressContext(utterance: "open Notes"))
        _ = try? await reflexes.route("open Notes", apps: ["Notes"])
        let models = try transport.requests.map { try #require(requestJSON($0)).prefix(24) }
        #expect(models.first == #"{"model":"jev-ears","sta"#)
        #expect(models.count == 2 && models.last?.hasPrefix(#"{"model":"jev-1.14.0""#) == true)
    }

    /// A bare "resume" to a paused task: Jev hears that the task waits for it. Every other question stays word for word as
    /// it was measured.
    @Test func jevHearsThatThePausedTaskWaitsToBeToldToGoOn() throws {
        let plain = JevReflexes.addressedRequest(AddressContext(utterance: "keep going", activeTask: "reply to Anna"))
        #expect(plain.0["active_task_paused"] == nil)
        #expect(plain.1 == [JevNamedQuestion("addressed", .noul(instructions: JevReflexes.addressedInstructions))])
        let paused = JevReflexes.addressedRequest(AddressContext(utterance: "keep going", activeTask: "reply to Anna",
                                                                 resumesTask: true))
        #expect(paused.0["active_task"] == .string("reply to Anna"))
        #expect(paused.0["active_task_paused"] == .bool(true))
        #expect(paused.1 == [JevNamedQuestion("addressed", .noul(
            instructions: JevReflexes.addressedInstructions + JevReflexes.resumeInstructions))])
        #expect(JevReflexes.resumeInstructions.hasPrefix(" `active_task` is paused"))
        #expect(!JevReflexes.resumeInstructions.contains("\n"))
    }

    @Test func aBareResumeHasBarsOfItsOwnAndNeedsMoreAmidSideTalk() async throws {
        var context = AddressContext(utterance: "go ahead", frontmostApp: "Notes", activeTask: "write a poem")
        #expect(AddressPolicy.threshold(for: context) == AddressPolicy.taskUnderWayThreshold)
        context.resumesTask = true
        #expect(AddressPolicy.threshold(for: context) == AddressPolicy.resumeThreshold)
        context.amidSideTalk = true
        #expect(AddressPolicy.threshold(for: context) == AddressPolicy.resumeAmidTalkThreshold)
        #expect(!AddressPolicy.isAddressed(0.84, context: context), "a colleague's \"go ahead\"")
        context.resumesTask = false
        #expect(AddressPolicy.threshold(for: context) == AddressPolicy.taskUnderWayThreshold, "corrections as before")
        context.resumesTask = true
        context.amidSideTalk = false
        context.inCall = true
        #expect(AddressPolicy.threshold(for: context) == AddressPolicy.resumeAmidTalkThreshold)

        // Those bars are for the Jev that looks at the screen: the open mic's own is as sure of a "go ahead" to anybody.
        let transport = FakeTransport(body: #"{"answers":{"addressed":{"type":"noul","noul":0.9}},"usage":{}}"#)
        let listener = JevClient(apiKey: "k", model: "jev-ears", transport: transport)
        _ = try await JevReflexes(client: makeClient(transport), listener: listener).addressed(context)
        let request = try #require(transport.requests.first)
        #expect(requestJSON(request)?.hasPrefix(#"{"model":"jev-1.14.0""#) == true)
    }

    @Test func theNameIsFoundAnywhereInASentence() {
        for named in ["Superdive, continue", "Hey Superdive, carry on", "Keep going, Superdive.", "Super dive, jätka",
                      "okay superdrive go ahead"] { #expect(WakePhrase.isNamed(in: named), "\(named)") }
        for other in ["continue", "go ahead", "jätka", "", "the superdiver goes on", "super", "drive on"] {
            #expect(!WakePhrase.isNamed(in: other), "\(other)")
        }
    }

    @Test func aMissingAnswerIsAnError() async {
        let transport = FakeTransport(body: #"{"answers":{},"usage":{}}"#)
        let reflexes = JevReflexes(client: makeClient(transport))
        await #expect(throws: SuperdiveError.self) { _ = try await reflexes.addressed(AddressContext(utterance: "x")) }
    }
}

@Suite struct OpenMicScribeTests {
    @Test func partialsCarryTheirTurnProbability() {
        let message = #"{"message_type":"partial_transcript","text":"Open Safari","turn_probability":0.84}"#
        #expect(ScribeCodec.decodeAll(message) == [.partial("Open Safari"), .turn(0.84)])
        #expect(ScribeCodec.decode(message) == .partial("Open Safari"), "the first event, as before")
        #expect(ScribeCodec.decodeAll(#"{"message_type":"partial_transcript","text":"x"}"#) == [.partial("x")])
        #expect(ScribeCodec.decodeAll(#"{"message_type":"partial_transcript","text":"x","turn_probability":1.7}"#)
            == [.partial("x"), .turn(1)])
        #expect(ScribeCodec.decodeAll("not json").isEmpty)
    }

    @Test func theOpenMicChannelUsesTurnPredictionAndALanguage() {
        let url = ScribeCodec.url(for: .openMic(languageCode: "en")).absoluteString
        #expect(url.contains("commit_strategy=turn_prediction"))
        #expect(url.contains("vad_silence_threshold_secs=1.15"))
        #expect(url.contains("language_code=en"))
        #expect(!ScribeCodec.url(for: .openMic(languageCode: nil)).absoluteString.contains("language_code"))
    }
}


@Suite(.serialized) struct SpeechGateGuardTests {
    static func tone(_ seconds: Double, hz: Double, amplitude: Float) -> [Float] {
        let count = Signal.samples(seconds)
        guard count > 0 else { return [] }
        let intHz = Int(hz)
        if Double(intHz) == hz, intHz > 0, Int(Signal.rate) % intHz == 0 {
            let period = Int(Signal.rate) / intHz
            let oneCycle: [Float] = (0..<period).map {
                amplitude * Float(sin(2 * .pi * hz * Double($0) / Signal.rate))
            }
            return oneCycle.withUnsafeBufferPointer { src in
                Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
                    if let base = buffer.baseAddress, let srcBase = src.baseAddress {
                        var i = 0
                        while i < count {
                            let n = min(period, count - i)
                            base.advanced(by: i).initialize(from: srcBase, count: n)
                            i += n
                        }
                    }
                    initializedCount = count
                }
            }
        }
        return Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            var i = 0
            while i < count {
                buffer[i] = amplitude * Float(sin(2 * .pi * hz * Double(i) / Signal.rate))
                i += 1
            }
            initializedCount = count
        }
    }

    /// Each guard on its own: a signal that only it keeps out.
    @Test func lowFrequencyHeavySoundIsNotSpeech() async {
        // A loud 40 Hz rumble with a little 1 kHz in it: the band's crossings look like speech, its share of the energy
        // doesn't.
        let run = await offPool {
            let rumble = Signal.silence(1) + Signal.mix(Self.tone(2, hz: 40, amplitude: 0.3), Self.tone(2, hz: 1000, amplitude: 0.05))
            return GateRun(rumble)
        }
        #expect(run.events.isEmpty)
    }

    @Test func hissAboveTheBandIsNotSpeech() async {
        // An 8 kHz whine leaks enough into the band, but crosses zero far too often.
        let run = await offPool {
            let hiss = Signal.silence(1) + Self.tone(2, hz: 8000, amplitude: 0.1)
            return GateRun(hiss)
        }
        #expect(run.events.isEmpty)
    }

    @Test func aSilentRoomsFaintestSoundStaysUnderTheFloor() async {
        // About -52 dBFS in the band, over digital silence: ten times the noise floor, under -48 dBFS.
        let run = await offPool {
            let faint = Signal.silence(1) + Self.tone(2, hz: 1000, amplitude: 0.004)
            return GateRun(faint)
        }
        #expect(run.events.isEmpty)
    }

    @Test func theDefaultsAreTheMeasuredDesign() {
        let config = SpeechGateConfig()
        #expect(config.bandLow == 350)
        #expect(config.bandHigh == 3200)
        #expect(config.snrRatio == 3.2)
        #expect(config.frame == .milliseconds(20))
        #expect(config.onsetFrames == 3, "60 ms of 20 ms frames")
        #expect(config.preRoll == .milliseconds(400))
        #expect(config.hang == .seconds(2))
    }

    @Test func inBandSoundMustRiseAboutTenDecibelsOverTheFloor() async {
        // A steady 1 kHz tone sets the floor; the same tone stepping up 2.5 times stays under 3.2 times the floor,
        // 4 times goes over it.
        let (under, over) = await offPool {
            let floor = Self.tone(2, hz: 1000, amplitude: 0.01)
            let under = GateRun(floor + Self.tone(1, hz: 1000, amplitude: 0.025))
            let over = GateRun(floor + Self.tone(1, hz: 1000, amplitude: 0.04))
            return (under, over)
        }
        #expect(under.events.isEmpty, "2.5 times the floor is not speech")
        #expect(over.count(.gateOpened) == 1)
    }

    @Test func aSteadySoundInTheBandCantHoldTheGateOpen() async {
        // A fan or a hum that switches on and never stops: the floor creeps up even while it sounds like speech.
        let run = await offPool {
            let fan = Signal.silence(1) + Self.tone(30, hz: 600, amplitude: 0.05)
            return GateRun(fan)
        }
        #expect(run.count(.gateOpened) == 1)
        #expect(run.count(.gateClosed) == 1, "closed after \(run.found(.gateClosed).map(ms) ?? -1) ms")
        #expect((run.found(.gateClosed).map(ms) ?? .infinity) < 20_000)
    }
}

@Suite struct SpokenControlTests {
    @Test func panicComesOutInManyWays() {
        for stop in ["stop stop stop", "No, stop!", "okay stop", "please stop", "Stop it now", "cancel, cancel",
                     "Superdive, stop.", "no no stop", "stop that please"] {
            #expect(SpokenControl.parse(stop) == .stop, "\(stop)")
        }
        for wait in ["wait a second", "hold on a sec", "just a moment", "hang on please", "wait wait wait", "pause"] {
            #expect(SpokenControl.parse(wait) == .pause, "\(wait)")
        }
        #expect(SpokenControl.parse("wait, stop") == .stop, "stopping wins")
    }

    @Test func aRequestThatMentionsStoppingIsARequest() {
        for request in ["stop the music", "cancel my 3pm meeting", "wait for the page to load", "no", "okay",
                        "hold the shift key", "pause the video", "please open Safari"] {
            #expect(SpokenControl.parse(request) == nil, "\(request)")
        }
    }

    @Test func aSpokenStopIsCommittedOnLocalSilenceAlone() {
        // "Stop." peaks near 0.6 turn probability, so it would wait out Scribe's silence threshold.
        var tracker = TurnCommitTracker()
        let start = ContinuousClock.now
        tracker.speechStarted()
        tracker.partial("Stop.")
        tracker.turn(0.6, at: start)
        tracker.speechStopped(at: start + .milliseconds(50))
        #expect(tracker.deadline == start + .milliseconds(410))
        var request = TurnCommitTracker()
        request.speechStarted()
        request.partial("Stop the")
        request.turn(0.6, at: start)
        request.speechStopped(at: start + .milliseconds(50))
        #expect(request.deadline == nil, "an unfinished request still waits for a confident turn")
    }
}
