import Foundation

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
    /// How long the gate stays open after the last speech frame. Longer than Scribe's 1.5 s silence threshold, so the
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
    private var b0: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var z1: Float = 0, z2: Float = 0
    private var previous: Float = 0
    private(set) public var noiseFloor: Float = 0
    private var hasFloor = false

    public init(config: SpeechGateConfig = SpeechGateConfig()) {
        self.config = config
    }

    /// Whether one frame of mono samples sounds like speech. A new sample rate starts the filter afresh.
    public mutating func isSpeech(_ frame: UnsafeBufferPointer<Float>, sampleRate rate: Double) -> Bool {
        guard frame.count > 0, rate > 0 else { return false }
        configure(rate)
        var full: Float = 0, band: Float = 0
        var crossings = 0
        var w1 = z1, w2 = z2, last = previous
        for x in frame {
            full += x * x
            // Direct form II transposed; b1 is 0 for a constant-skirt band-pass.
            let y = b0 * x + w1
            w1 = -a1 * y + w2
            w2 = b2 * x - a2 * y
            band += y * y
            if (y >= 0) != (last >= 0) { crossings += 1 }
            last = y
        }
        z1 = w1; z2 = w2; previous = last
        let count = Float(frame.count)
        let fullRMS = (full / count).squareRoot()
        let bandRMS = (band / count).squareRoot()
        let crossingHz = Double(crossings) * rate / (2 * Double(frame.count))
        let ratio = fullRMS > 1e-7 ? bandRMS / fullRMS : 0
        if !hasFloor {
            noiseFloor = min(0.02, max(0.0008, bandRMS))
            hasFloor = true
        }
        let threshold = max(config.minSpeechRMS, noiseFloor * config.snrRatio)
        let speech = bandRMS >= threshold && ratio >= config.minBandRatio && config.crossingRate.contains(crossingHz)
        adaptFloor(to: bandRMS, speech: speech, frameSeconds: Double(frame.count) / rate)
        return speech
    }

    private mutating func adaptFloor(to level: Float, speech: Bool, frameSeconds: Double) {
        let tau: Duration = level < noiseFloor ? config.floorFall : (speech ? config.floorRiseInSpeech : config.floorRise)
        let seconds = Double(tau.components.seconds) + Double(tau.components.attoseconds) / 1e18
        let alpha = Float(1 - exp(-frameSeconds / max(seconds, 1e-3)))
        noiseFloor = min(0.05, max(0.0005, noiseFloor + (level - noiseFloor) * alpha))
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
        b2 = Float(-alpha / a0)
        a1 = Float(-2 * cos(w0) / a0)
        a2 = Float((1 - alpha) / a0)
        z1 = 0; z2 = 0; previous = 0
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
    }

    public let config: SpeechGateConfig
    private var vad: SpeechBandVAD
    /// Samples of a frame not yet complete, carried into the next buffer.
    private var partial: [Float] = []
    private var partialRate: Double = 0
    private var ring: [(payload: Payload, duration: Duration)] = []
    private var ringDuration: Duration = .zero
    private var run = 0
    private var runStart: ContinuousClock.Instant?
    private var speaking = false
    private var lastSpeech: ContinuousClock.Instant?
    private var stopReported = true
    public private(set) var isOpen = false

    public init(config: SpeechGateConfig = SpeechGateConfig()) {
        self.config = config
        vad = SpeechBandVAD(config: config)
    }

    /// The buffers held back as pre-roll, for tests: never more than `preRoll` of audio plus one buffer.
    public var heldBack: Int { ring.count }

    /// Feeds one buffer of mono `samples` at `sampleRate`, whose last sample was captured at `end`. `payload` is what
    /// is passed on for it.
    public mutating func feed(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, payload: Payload,
                              end: ContinuousClock.Instant) -> Output {
        var output = Output()
        guard sampleRate > 0 else { return output }
        if sampleRate != partialRate {
            partial.removeAll()
            partialRate = sampleRate
        }
        let frameLength = max(1, Int((seconds(config.frame) * sampleRate).rounded()))
        let frameDuration = Duration.seconds(Double(frameLength) / sampleRate)
        let bufferDuration = Duration.seconds(Double(samples.count) / sampleRate)
        // Where the carried-over samples began, so frame times line up with the audio.
        var frameStart = end - bufferDuration - .seconds(Double(partial.count) / sampleRate)
        let wasOpen = isOpen
        var index = 0
        while partial.count + (samples.count - index) >= frameLength {
            let take = frameLength - partial.count
            partial.append(contentsOf: samples[index..<index + take])
            index += take
            let frameEnd = frameStart + frameDuration
            let speech = partial.withUnsafeBufferPointer { vad.isSpeech($0, sampleRate: sampleRate) }
            step(speech: speech, start: frameStart, end: frameEnd, output: &output)
            partial.removeAll(keepingCapacity: true)
            frameStart = frameEnd
        }
        if index < samples.count { partial.append(contentsOf: samples[index...]) }

        if isOpen || wasOpen {
            if !wasOpen {
                // The onset: the pre-roll goes first, then this buffer (which holds the onset).
                output.pass = ring.map(\.payload)
                ring.removeAll()
                ringDuration = .zero
            }
            output.pass.append(payload)
        } else {
            ring.append((payload, bufferDuration))
            ringDuration += bufferDuration
            // Keep the newest buffers covering `preRoll`: drop the oldest while the rest still cover it.
            while let first = ring.first, ringDuration - first.duration >= config.preRoll {
                ring.removeFirst()
                ringDuration -= first.duration
            }
        }
        return output
    }

    private mutating func step(speech: Bool, start: ContinuousClock.Instant, end: ContinuousClock.Instant,
                               output: inout Output) {
        if speech {
            if run == 0 { runStart = start }
            run += 1
            if run >= config.onsetFrames {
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
        ring.removeAll()
        ringDuration = .zero
        partial.removeAll()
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
