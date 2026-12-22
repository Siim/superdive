import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// What the local voice-activity gate saw. Times are when the audio was captured, not when it was processed.
public enum VoiceActivity: Sendable, Equatable {
    /// Speech-band energy held for the onset time (60 ms): someone started talking at `at` (the onset's first frame).
    case speechStarted(at: ContinuousClock.Instant)
    /// The last frame that sounded like speech ended at `at`. Sent once the silence after it is past the debounce.
    case speechStopped(at: ContinuousClock.Instant)
    /// The gate opened: audio (the pre-roll first) is passed on from now.
    case gateOpened
    /// The hang time ran out after the last speech: nothing is passed on until the next onset.
    case gateClosed
}

/// The gate's tuning. The defaults are the measured open-mic design (open-mic-neon.md, Table 2B).
public struct SpeechGateConfig: Sendable, Equatable {
    /// The speech band, Hz. A band-pass biquad centred on their geometric mean keeps HVAC rumble and hiss out.
    public var bandLow: Double = 350
    public var bandHigh: Double = 3200
    /// Speech-band RMS must be this many times the adaptive noise floor (about 10 dB)...
    public var snrRatio: Float = 3.2
    /// ... and at least this (about -48 dBFS), so a silent room's thermal noise is never amplified into speech.
    public var minSpeechRMS: Float = 0.004
    /// Stricter speech-band RMS floor (~-36 dBFS) applied while Superdive's own TTS speaker is actively talking so
    /// ambient room noise and speaker bleed do not open the mic gate or interrupt voice feedback.
    public var selfSpeakingMinSpeechRMS: Float = 0.016
    /// Stricter SNR multiple (~14 dB) applied while Superdive's own TTS speaker is actively talking.
    public var selfSpeakingSNRRatio: Float = 5.0
    /// Consecutive speech frames (120 ms) required to open the gate while Superdive is actively talking.
    public var selfSpeakingOnsetFrames: Int = 6
    /// Speech-band RMS over full-band RMS. Low-frequency hum and desk thumps fall below it.
    public var minBandRatio: Float = 0.25
    /// Zero crossings of the band-passed signal, per second.
    public var crossingRate: ClosedRange<Double> = 120...4500
    /// The analysis frame. Tap buffers (about 100 ms) are cut into these, so the onset counts time, not callbacks.
    public var frame: Duration = .milliseconds(20)
    /// Consecutive speech frames before the gate opens: a key click (under 25 ms) never gets there.
    public var onsetFrames: Int = 3
    /// Audio kept from before the onset and sent first, so a soft first consonant isn't clipped.
    public var preRoll: Duration = .milliseconds(400)
    /// How long the gate stays open after the last speech frame. Longer than Scribe's silence threshold (1.15 s), so the
    /// server always gets the silence it commits on.
    public var hang: Duration = .seconds(2)
    /// Silence needed after speech before `speechStopped` is reported (its time is still the last speech frame's end).
    /// Longer than the gaps between words, so a sentence is one stretch of speech.
    public var stopDebounce: Duration = .milliseconds(250)
    /// How fast the noise floor follows the background: slow up (outside speech, and much slower in it), fast down.
    public var floorRise: Duration = .seconds(2)
    public var floorRiseInSpeech: Duration = .seconds(20)
    public var floorFall: Duration = .milliseconds(100)

    public init() {}
}

/// The local voice-activity detector for the open mic: a band-pass biquad, an adaptive noise floor and an onset count,
/// evaluated in 20 ms frames at the device's own sample rate. Pure arithmetic; about 0.25% CPU on an M3 at 48 kHz.
public struct SpeechBandVAD: Sendable {
    public let config: SpeechGateConfig
    private var sampleRate: Double = 0
    private var b0: Float = 0, negA1: Float = 0, negA2: Float = 0
    private var z1: Float = 0, z2: Float = 0
    private var previousNonNeg: Int = 1
    private(set) public var noiseFloor: Float = 0
    /// Raised while Superdive itself is speaking TTS out of speakers so background noise and bleed don't trip the gate.
    public var selfSpeakingBoost: Bool = false
    private var hasFloor = false
    private var cachedAlphaRate: Double = 0
    private var cachedAlphaCount: Int = 0
    private var alphaFall: Float = 0
    private var alphaRise: Float = 0
    private var alphaRiseInSpeech: Float = 0

    public init(config: SpeechGateConfig = SpeechGateConfig()) {
        self.config = config
    }

    /// Whether one frame of mono samples sounds like speech. A new sample rate starts the filter afresh.
    public mutating func isSpeech(_ frame: UnsafeBufferPointer<Float>, sampleRate rate: Double) -> Bool {
        let count = frame.count
        guard count > 0, rate > 0, let base = frame.baseAddress else { return false }
        configure(rate)

        let fullRMS: Float
        #if canImport(Accelerate)
        var rms: Float = 0
        vDSP_rmsqv(base, 1, &rms, vDSP_Length(count))
        fullRMS = rms
        #else
        var fullSum: Float = 0
        var j = 0
        let simdEnd = count & ~7
        if simdEnd > 0 {
            var acc = SIMD8<Float>.zero
            while j < simdEnd {
                let v = SIMD8<Float>(
                    base[j], base[j &+ 1], base[j &+ 2], base[j &+ 3],
                    base[j &+ 4], base[j &+ 5], base[j &+ 6], base[j &+ 7]
                )
                acc.addProduct(v, v)
                j &+= 8
            }
            fullSum = acc.sum()
        }
        while j < count {
            let x = base[j]
            fullSum += x * x
            j &+= 1
        }
        fullRMS = (fullSum / Float(count)).squareRoot()
        #endif

        let b0 = self.b0
        let negA1 = self.negA1
        let negA2 = self.negA2
        var band: Float = 0
        var crossings = 0
        var w1 = z1
        var w2 = z2
        var lastNonNeg = previousNonNeg

        var i = 0
        while i < count {
            let x = base[i]
            // Direct form II transposed; b1 is 0 and b2 == -b0 for a constant-skirt band-pass.
            let b0x = b0 * x
            let y = b0x + w1
            w1 = negA1 * y + w2
            w2 = negA2 * y - b0x
            band += y * y
            let nonNeg: Int = y >= 0 ? 1 : 0
            crossings &+= nonNeg ^ lastNonNeg
            lastNonNeg = nonNeg
            i &+= 1
        }
        z1 = w1
        z2 = w2
        previousNonNeg = lastNonNeg

        let bandRMS = (band / Float(count)).squareRoot()
        let crossingHz = Double(crossings) * rate / (2 * Double(count))
        let ratio = fullRMS > 1e-7 ? bandRMS / fullRMS : 0
        if !hasFloor {
            noiseFloor = min(0.02, max(0.0008, bandRMS))
            hasFloor = true
        }
        let effectiveMinRMS = selfSpeakingBoost ? max(config.minSpeechRMS, config.selfSpeakingMinSpeechRMS) : config.minSpeechRMS
        let effectiveSNR = selfSpeakingBoost ? max(config.snrRatio, config.selfSpeakingSNRRatio) : config.snrRatio
        let threshold = max(effectiveMinRMS, noiseFloor * effectiveSNR)
        let speech = bandRMS >= threshold && ratio >= config.minBandRatio && config.crossingRate.contains(crossingHz)
        adaptFloor(to: bandRMS, speech: speech, frameCount: count, sampleRate: rate)
        return speech
    }

    private mutating func adaptFloor(to level: Float, speech: Bool, frameCount: Int, sampleRate rate: Double) {
        if frameCount != cachedAlphaCount || rate != cachedAlphaRate {
            cachedAlphaCount = frameCount
            cachedAlphaRate = rate
            let frameSeconds = Double(frameCount) / rate
            alphaFall = Self.smoothingAlpha(frameSeconds: frameSeconds, tau: config.floorFall)
            alphaRise = Self.smoothingAlpha(frameSeconds: frameSeconds, tau: config.floorRise)
            alphaRiseInSpeech = Self.smoothingAlpha(frameSeconds: frameSeconds, tau: config.floorRiseInSpeech)
        }
        let alpha = level < noiseFloor ? alphaFall : (speech ? alphaRiseInSpeech : alphaRise)
        noiseFloor = min(0.05, max(0.0005, noiseFloor + (level - noiseFloor) * alpha))
    }

    private static func smoothingAlpha(frameSeconds: Double, tau: Duration) -> Float {
        let seconds = Double(tau.components.seconds) + Double(tau.components.attoseconds) / 1e18
        return Float(1 - exp(-frameSeconds / max(seconds, 1e-3)))
    }

    private mutating func configure(_ rate: Double) {
        guard rate != sampleRate else { return }
        sampleRate = rate
        let high = min(config.bandHigh, rate * 0.45)
        let center = (config.bandLow * high).squareRoot()
        let q = center / max(high - config.bandLow, 1)
        let w0 = 2 * Double.pi * center / rate
        let alpha = sin(w0) / (2 * q)
        let a0 = 1 + alpha
        b0 = Float(alpha / a0)
        negA1 = Float(2 * cos(w0) / a0)
        negA2 = Float(-(1 - alpha) / a0)
        z1 = 0
        z2 = 0
        previousNonNeg = 1
    }
}

/// The open mic's gate: runs `SpeechBandVAD` over every buffer and decides which buffers go on to Scribe. While it is
/// closed nothing is passed and the newest `preRoll` of buffers wait in a bounded ring; at an onset the ring and the
/// current buffer go out, and everything after it until `hang` after the last speech frame. Generic over what a buffer
/// carries, so the microphone gates native-rate buffers before any resampling.
public struct SpeechGate<Payload: Sendable>: Sendable {
    public struct Output: Sendable {
        /// Buffers to send now, oldest first.
        public var pass: [Payload] = []
        public var activity: [VoiceActivity] = []
        public init() {}
    }

    public let config: SpeechGateConfig
    private var vad: SpeechBandVAD
    /// Samples of a frame not yet complete, carried into the next buffer.
    private var partial: [Float] = []
    private var partialRate: Double = 0
    private var cachedFrameLength = 1
    private var cachedFrameDuration: Duration = .zero
    /// Circular pre-roll ring: O(1) push/pop with zero array shifting and immediate payload release on eviction.
    private var ring: [(payload: Payload, duration: Duration)?] = []
    private var ringHead = 0
    private var ringCount = 0
    private var ringDuration: Duration = .zero
    private var run = 0
    private var runStart: ContinuousClock.Instant?
    private var speaking = false
    private var lastSpeech: ContinuousClock.Instant?
    private var stopReported = true
    public private(set) var isOpen = false
    public private(set) var isSelfSpeaking = false

    public init(config: SpeechGateConfig = SpeechGateConfig()) {
        self.config = config
        vad = SpeechBandVAD(config: config)
    }

    /// Tightens the gate's RMS, SNR, and onset thresholds while Superdive is actively speaking voice feedback so
    /// background noise and speaker reverb don't falsely open the mic or cut off TTS playback.
    public mutating func setSelfSpeaking(_ active: Bool) {
        isSelfSpeaking = active
        vad.selfSpeakingBoost = active
    }

    /// The buffers held back as pre-roll, for tests: never more than `preRoll` of audio plus one buffer.
    public var heldBack: Int { ringCount }

    /// Feeds one buffer of mono `samples` at `sampleRate`, whose last sample was captured at `end`. `payload` is what
    /// is passed on for it.
    public mutating func feed(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, payload: Payload,
                              end: ContinuousClock.Instant) -> Output {
        var output = Output()
        guard sampleRate > 0 else { return output }
        if sampleRate != partialRate {
            partial.removeAll(keepingCapacity: true)
            partialRate = sampleRate
            cachedFrameLength = max(1, Int((seconds(config.frame) * sampleRate).rounded()))
            cachedFrameDuration = Duration.seconds(Double(cachedFrameLength) / sampleRate)
        }
        let frameLength = cachedFrameLength
        let frameDuration = cachedFrameDuration
        let bufferDuration = Duration.seconds(Double(samples.count) / sampleRate)
        // Where the carried-over samples began, so frame times line up with the audio.
        var frameStart = partial.isEmpty
            ? end - bufferDuration
            : end - bufferDuration - .seconds(Double(partial.count) / sampleRate)
        let wasOpen = isOpen

        if let base = samples.baseAddress, samples.count > 0 {
            let sampleCount = samples.count
            var index = 0
            if !partial.isEmpty {
                let needed = frameLength - partial.count
                if sampleCount >= needed {
                    partial.append(contentsOf: UnsafeBufferPointer(start: base, count: needed))
                    index = needed
                    let frameEnd = frameStart + frameDuration
                    let speech = partial.withUnsafeBufferPointer { vad.isSpeech($0, sampleRate: sampleRate) }
                    step(speech: speech, start: frameStart, end: frameEnd, output: &output)
                    partial.removeAll(keepingCapacity: true)
                    frameStart = frameEnd
                } else {
                    partial.append(contentsOf: samples)
                    index = sampleCount
                }
            }
            while sampleCount - index >= frameLength {
                let slice = UnsafeBufferPointer(start: base.advanced(by: index), count: frameLength)
                index += frameLength
                let frameEnd = frameStart + frameDuration
                let speech = vad.isSpeech(slice, sampleRate: sampleRate)
                step(speech: speech, start: frameStart, end: frameEnd, output: &output)
                frameStart = frameEnd
            }
            if index < sampleCount {
                if partial.capacity < frameLength {
                    partial.reserveCapacity(frameLength)
                }
                partial.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: index), count: sampleCount - index))
            }
        }

        if isOpen || wasOpen {
            if !wasOpen {
                // The onset: the pre-roll goes first, then this buffer (which holds the onset).
                output.pass.reserveCapacity(ringCount + 1)
                let capacity = ring.count
                var idx = ringHead
                for _ in 0..<ringCount {
                    if let entry = ring[idx] {
                        output.pass.append(entry.payload)
                        ring[idx] = nil
                    }
                    idx += 1
                    if idx == capacity { idx = 0 }
                }
                ringHead = 0
                ringCount = 0
                ringDuration = .zero
            }
            output.pass.append(payload)
        } else {
            pushPreRoll(payload, duration: bufferDuration)
        }
        return output
    }

    private mutating func pushPreRoll(_ payload: Payload, duration: Duration) {
        if ringCount == ring.count {
            let newCapacity = max(8, ring.count * 2)
            var grown: [(payload: Payload, duration: Duration)?] = Array(repeating: nil, count: newCapacity)
            if ringCount > 0 {
                let oldCapacity = ring.count
                for i in 0..<ringCount {
                    var idx = ringHead + i
                    if idx >= oldCapacity { idx -= oldCapacity }
                    grown[i] = ring[idx]
                }
            }
            ring = grown
            ringHead = 0
        }
        var tail = ringHead + ringCount
        if tail >= ring.count { tail -= ring.count }
        ring[tail] = (payload, duration)
        ringCount += 1
        ringDuration += duration

        // Keep the newest buffers covering `preRoll`: drop the oldest while the rest still cover it.
        while ringCount > 0, let first = ring[ringHead], ringDuration - first.duration >= config.preRoll {
            ring[ringHead] = nil
            ringHead += 1
            if ringHead == ring.count { ringHead = 0 }
            ringCount -= 1
            ringDuration -= first.duration
        }
        if ringCount == 0 {
            ringHead = 0
        }
    }

    private mutating func step(speech: Bool, start: ContinuousClock.Instant, end: ContinuousClock.Instant,
                               output: inout Output) {
        if speech {
            if run == 0 { runStart = start }
            run += 1
            let requiredOnset = isSelfSpeaking ? max(config.onsetFrames, config.selfSpeakingOnsetFrames) : config.onsetFrames
            if run >= requiredOnset {
                lastSpeech = end
                if !speaking {
                    speaking = true
                    stopReported = false
                    output.activity.append(.speechStarted(at: runStart ?? start))
                }
                if !isOpen {
                    isOpen = true
                    output.activity.append(.gateOpened)
                }
            } else if speaking {
                // A speech frame inside ongoing speech counts at once; only a fresh onset needs the run.
                lastSpeech = end
            }
        } else {
            run = 0
            runStart = nil
        }
        guard let lastSpeech else { return }
        let silence = end - lastSpeech
        if speaking, !speech, silence >= config.stopDebounce {
            speaking = false
        }
        if !speaking, !stopReported {
            stopReported = true
            output.activity.append(.speechStopped(at: lastSpeech))
        }
        if isOpen, !speaking, silence >= config.hang {
            isOpen = false
            output.activity.append(.gateClosed)
        }
    }

    /// Forgets the pre-roll and the speech state, e.g. when the microphone stops. The noise floor is kept.
    public mutating func reset() {
        ring.removeAll(keepingCapacity: false)
        ringHead = 0
        ringCount = 0
        ringDuration = .zero
        partial.removeAll(keepingCapacity: false)
        run = 0
        runStart = nil
        speaking = false
        lastSpeech = nil
        stopReported = true
        isOpen = false
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
