@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// MARK: Test doubles

private struct RecordedTTSRequest: Sendable {
    let url: URL?
    let outputFormat: String?
    let modelID: String?
    let languageCode: String?
    let text: String?
    let previousText: String?
    let nextText: String?
    let accept: String?
    let apiKey: String?

    init(from request: URLRequest) {
        self.url = request.url
        self.accept = request.value(forHTTPHeaderField: "Accept")
        self.apiKey = request.value(forHTTPHeaderField: "xi-api-key")
        if let url = request.url,
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            self.outputFormat = components.queryItems?.first(where: { $0.name == "output_format" })?.value
        } else {
            self.outputFormat = nil
        }
        if let body = request.httpBody,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            self.modelID = object["model_id"] as? String
            self.languageCode = object["language_code"] as? String
            self.text = object["text"] as? String
            self.previousText = object["previous_text"] as? String
            self.nextText = object["next_text"] as? String
        } else {
            self.modelID = nil
            self.languageCode = nil
            self.text = nil
            self.previousText = nil
            self.nextText = nil
        }
    }
}

private actor FakeTTSTransport: TTSStreamTransport {
    typealias Handler = @Sendable (RecordedTTSRequest, Int) async throws -> TTSResponseStream

    private let handler: Handler
    private(set) var requests: [RecordedTTSRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func stream(_ request: URLRequest) async throws -> TTSResponseStream {
        let index = requests.count
        let recorded = RecordedTTSRequest(from: request)
        requests.append(recorded)
        return try await handler(recorded, index)
    }

    static func response(statusCode: Int, chunks: [Data] = []) -> TTSResponseStream {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        for chunk in chunks {
            continuation.yield(chunk)
        }
        continuation.finish()
        return TTSResponseStream(statusCode: statusCode, chunks: stream)
    }

    static func error(statusCode: Int, body: String = "") -> TTSResponseStream {
        response(statusCode: statusCode, chunks: body.isEmpty ? [] : [Data(body.utf8)])
    }
}

private actor FakeSpeechAudioSink: SpeechAudioSink {
    private(set) var pcmSampleRates: [Double] = []
    private(set) var pcmChunks: [Data] = []
    private(set) var pcmFinishedCount = 0
    private(set) var mp3Payloads: [Data] = []
    private(set) var stopCount = 0

    var startPCMError: (any Error)?
    var playMP3Error: (any Error)?
    var onEnqueuePCM: (@Sendable (Data) -> Void)?

    private var holdWaiter: CheckedContinuation<Void, Never>?
    var holdFinishPCM = false

    func configure(
        startPCMError: (any Error)? = nil,
        playMP3Error: (any Error)? = nil,
        holdFinishPCM: Bool = false,
        onEnqueuePCM: (@Sendable (Data) -> Void)? = nil
    ) {
        self.startPCMError = startPCMError
        self.playMP3Error = playMP3Error
        self.holdFinishPCM = holdFinishPCM
        self.onEnqueuePCM = onEnqueuePCM
    }

    func startPCMStream(sampleRate: Double) async throws {
        if let startPCMError { throw startPCMError }
        pcmSampleRates.append(sampleRate)
    }

    func enqueuePCM(_ data: Data) async throws {
        pcmChunks.append(data)
        onEnqueuePCM?(data)
    }

    func finishPCMStream() async {
        if holdFinishPCM {
            await withCheckedContinuation { continuation in
                holdWaiter = continuation
            }
        }
        pcmFinishedCount += 1
    }

    func playMP3(_ data: Data) async throws {
        if let playMP3Error { throw playMP3Error }
        mp3Payloads.append(data)
    }

    func stop() async {
        stopCount += 1
        let waiter = holdWaiter
        holdWaiter = nil
        waiter?.resume()
    }
}

private final class FakePCMPlayerSession: PCMPlayerSession, @unchecked Sendable {
    private struct State {
        var prebuffer: LiveSpeechAudioSink.PrebufferState
        var playCalls = 0
        var startPlaybackIfNeededCalls = 0
        var stopCalls = 0
        var queuedCallbacks: [@Sendable () -> Void] = []
        var failStartPlayback = false
    }

    private let format: AVAudioFormat
    private let state: Mutex<State>

    init(
        sampleRate: Double,
        thresholdFrames: AVAudioFrameCount = LiveSpeechAudioSink.prebufferFrames,
        failStartPlayback: Bool = false
    ) {
        self.format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        self.state = Mutex(State(
            prebuffer: LiveSpeechAudioSink.PrebufferState(thresholdFrames: thresholdFrames),
            failStartPlayback: failStartPlayback
        ))
    }

    var playbackStarted: Bool { state.withLock { $0.prebuffer.playbackStarted } }
    var queuedFrames: AVAudioFrameCount { state.withLock { $0.prebuffer.queuedFrames } }
    var playCalls: Int { state.withLock { $0.playCalls } }
    var startPlaybackIfNeededCalls: Int { state.withLock { $0.startPlaybackIfNeededCalls } }
    var stopCalls: Int { state.withLock { $0.stopCalls } }
    var pendingCallbackCount: Int { state.withLock { $0.queuedCallbacks.count } }

    func borrowBuffer(frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frameCount, 2400))
        buffer?.frameLength = frameCount
        return buffer
    }

    func recycleBuffer(_ buffer: AVAudioPCMBuffer) {}

    func enqueue(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) throws {
        let callbacksToRun: [@Sendable () -> Void] = state.withLock { s in
            guard !s.prebuffer.stopped else { return [onPlayed] }
            s.queuedCallbacks.append(onPlayed)
            if s.prebuffer.recordQueued(frames: buffer.frameLength) {
                s.playCalls += 1
                let pending = s.queuedCallbacks
                s.queuedCallbacks.removeAll()
                return pending
            }
            return []
        }
        for cb in callbacksToRun { cb() }
    }

    @discardableResult
    func startPlaybackIfNeeded() -> Bool {
        let (started, callbacksToRun): (Bool, [@Sendable () -> Void]) = state.withLock { s in
            s.startPlaybackIfNeededCalls += 1
            guard !s.prebuffer.stopped else { return (false, []) }
            let shouldPlay = s.prebuffer.flushForPlaybackStart() || s.prebuffer.playbackStarted
            guard shouldPlay, !s.failStartPlayback else { return (false, []) }
            s.playCalls += 1
            let pending = s.queuedCallbacks
            s.queuedCallbacks.removeAll()
            return (true, pending)
        }
        for cb in callbacksToRun { cb() }
        return started
    }

    func stop() {
        let callbacksToRun: [@Sendable () -> Void] = state.withLock { s in
            s.stopCalls += 1
            s.prebuffer.markStopped()
            let pending = s.queuedCallbacks
            s.queuedCallbacks.removeAll()
            return pending
        }
        for cb in callbacksToRun { cb() }
    }
}

private final class SpeakingRecorder: Sendable {
    private let storage = Mutex<[Bool]>([])

    func record(_ speaking: Bool) {
        storage.withLock { $0.append(speaking) }
    }

    var events: [Bool] {
        storage.withLock { $0 }
    }
}

private actor TestSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        guard !fired else { return }
        fired = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        guard !fired else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

// MARK: Tests

@Suite struct ElevenLabsSpeakerTests {
    @Test func streamsPCMAndHandlesOddByteChunkBoundaries() async {
        let transport = FakeTTSTransport { _, _ in
            // Deliberately split 4 Int16 samples across 1-byte and 3-byte chunks plus a trailing stray odd byte.
            FakeTTSTransport.response(statusCode: 200, chunks: [
                Data([0x01]),
                Data([0x02, 0x03, 0x04]),
                Data([0x05, 0x06, 0x07]),
                Data([0x08]),
                Data([0xFF]),
            ])
        }
        let sink = FakeSpeechAudioSink()
        let recorder = SpeakingRecorder()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink) { speaking in
            recorder.record(speaking)
        }

        await speaker.speak(
            "**Tere** maailm!",
            settings: VoiceReplySettings(),
            languageCode: "et",
            apiKey: "test-key"
        )

        let requests = await transport.requests
        #expect(requests.count == 1)
        #expect(requests[0].modelID == "eleven_v4_turbo")
        #expect(requests[0].outputFormat == "pcm_24000")
        #expect(requests[0].languageCode == "et")
        #expect(requests[0].text == "Tere maailm!")

        let chunks = await sink.pcmChunks
        #expect(chunks.allSatisfy { !$0.isEmpty && $0.count % 2 == 0 })
        #expect(chunks == [
            Data([0x01, 0x02, 0x03, 0x04]),
            Data([0x05, 0x06]),
            Data([0x07, 0x08]),
        ])
        #expect(await sink.pcmSampleRates == [24_000])
        #expect(await sink.pcmFinishedCount == 1)
        #expect(await speaker.isSpeaking == false)
        #expect(await speaker.usesMP3Fallback == false)
        #expect(recorder.events == [true, false])
    }

    @Test func convertsLittleEndianInt16PCMToFloat32Buffer() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        ))

        // Samples: 0, -32768, 32767, 16384, -16384, plus 1 stray trailing odd byte.
        let bytes = Data([
            0x00, 0x00,
            0x00, 0x80,
            0xFF, 0x7F,
            0x00, 0x40,
            0x00, 0xC0,
            0xAA,
        ])
        let buffer = try #require(LiveSpeechAudioSink.makeFloat32Buffer(fromInt16PCM: bytes, format: format))
        #expect(buffer.frameLength == 5)
        let samples = try #require(buffer.floatChannelData?[0])
        #expect(samples[0] == 0.0)
        #expect(samples[1] == -1.0)
        #expect(abs(samples[2] - (32767.0 / 32768.0)) < 1e-6)
        #expect(samples[3] == 0.5)
        #expect(samples[4] == -0.5)

        #expect(LiveSpeechAudioSink.makeFloat32Buffer(fromInt16PCM: Data([0x01]), format: format) == nil)
    }

    @Test func fallsBackToMP3On403AndCachesForSubsequentReplies() async {
        let mp3First = Data("ID3-mp3-audio-1".utf8)
        let mp3Second = Data("ID3-mp3-audio-2".utf8)
        let transport = FakeTTSTransport { req, index in
            if req.outputFormat == "pcm_24000" {
                return FakeTTSTransport.error(statusCode: 403)
            }
            return FakeTTSTransport.response(statusCode: 200, chunks: [index == 1 ? mp3First : mp3Second])
        }
        let sink = FakeSpeechAudioSink()
        let recorder = SpeakingRecorder()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink) { recorder.record($0) }

        await speaker.speak("First reply", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        #expect(await speaker.usesMP3Fallback == true)
        #expect(await sink.mp3Payloads == [mp3First])
        #expect(recorder.events == [true, false])

        // Second reply goes straight to MP3 without wasting a PCM round-trip.
        await speaker.speak("Second reply", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        let requests = await transport.requests
        #expect(requests.count == 3)
        #expect(requests.map(\.outputFormat) == ["pcm_24000", "mp3_44100_128", "mp3_44100_128"])
        #expect(requests.map(\.modelID) == ["eleven_v4_turbo", "eleven_v4_turbo", "eleven_v4_turbo"])
        #expect(await sink.mp3Payloads == [mp3First, mp3Second])
        #expect(recorder.events == [true, false, true, false])
    }

    @Test func fallsBackToMP3On422AndCachesForSession() async {
        let mp3Bytes = Data("ID3-mp3-422".utf8)
        let transport = FakeTTSTransport { req, _ in
            if req.outputFormat == "pcm_24000" {
                return FakeTTSTransport.error(statusCode: 422, body: #"{"detail":"output_format pcm_24000 not allowed"}"#)
            }
            return FakeTTSTransport.response(statusCode: 200, chunks: [mp3Bytes])
        }
        let sink = FakeSpeechAudioSink()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink)

        await speaker.speak("Hello", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        await speaker.speak("Again", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")

        let requests = await transport.requests
        #expect(requests.map(\.outputFormat) == ["pcm_24000", "mp3_44100_128", "mp3_44100_128"])
        #expect(await speaker.usesMP3Fallback == true)
        #expect(await sink.mp3Payloads == [mp3Bytes, mp3Bytes])
    }

    @Test func fallsBackFromV4TurboToV3WhenModelUnavailableAndCachesModel() async {
        let pcmBytes = Data([0x10, 0x20, 0x30, 0x40])
        let transport = FakeTTSTransport { req, _ in
            if req.modelID == "eleven_v4_turbo" {
                return FakeTTSTransport.error(
                    statusCode: 403,
                    body: #"{"detail":{"status":"model_not_found","message":"Model eleven_v4_turbo is not enabled on this workspace"}}"#
                )
            }
            return FakeTTSTransport.response(statusCode: 200, chunks: [pcmBytes])
        }
        let sink = FakeSpeechAudioSink()
        let recorder = SpeakingRecorder()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink) { recorder.record($0) }

        await speaker.speak("Tere!", settings: VoiceReplySettings(), languageCode: "et", apiKey: "k")
        await speaker.speak("Kuidas läheb?", settings: VoiceReplySettings(), languageCode: "et", apiKey: "k")

        let requests = await transport.requests
        #expect(requests.count == 3)
        #expect(requests.map(\.modelID) == ["eleven_v4_turbo", "eleven_v3", "eleven_v3"])
        // Keeps low-latency PCM and Estonian language_code on eleven_v3!
        #expect(requests.map(\.outputFormat) == ["pcm_24000", "pcm_24000", "pcm_24000"])
        #expect(requests.map(\.languageCode) == ["et", "et", "et"])
        #expect(await speaker.usesMP3Fallback == false)
        #expect(await speaker.effectiveModelID(for: "eleven_v4_turbo") == "eleven_v3")
        #expect(await sink.pcmChunks == [pcmBytes, pcmBytes])
        #expect(recorder.events == [true, false, true, false])
    }

    @Test func fallsBackThroughV3ToMultilingualV2AndOmitsLanguageCode() async {
        let pcmBytes = Data([0x01, 0x02])
        let transport = FakeTTSTransport { req, _ in
            switch req.modelID {
            case "eleven_v4_turbo":
                return FakeTTSTransport.error(statusCode: 404, body: #"{"detail":"model_not_found"}"#)
            case "eleven_v3":
                return FakeTTSTransport.error(statusCode: 400, body: #"{"detail":"invalid model_id eleven_v3"}"#)
            default:
                return FakeTTSTransport.response(statusCode: 200, chunks: [pcmBytes])
            }
        }
        let sink = FakeSpeechAudioSink()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink)

        await speaker.speak("Fallback test", settings: VoiceReplySettings(), languageCode: "et", apiKey: "k")
        await speaker.speak("Cached fallback", settings: VoiceReplySettings(), languageCode: "et", apiKey: "k")

        let requests = await transport.requests
        #expect(requests.map(\.modelID) == [
            "eleven_v4_turbo",
            "eleven_v3",
            "eleven_multilingual_v2",
            "eleven_multilingual_v2",
        ])
        #expect(requests[0].languageCode == "et")
        #expect(requests[1].languageCode == "et")
        #expect(requests[2].languageCode == nil)
        #expect(requests[3].languageCode == nil)
        #expect(await speaker.effectiveModelID(for: "eleven_v4_turbo") == "eleven_multilingual_v2")
    }

    @Test func combinesModelFallbackWithPCMToMP3Fallback() async {
        let mp3Bytes = Data("ID3-combined".utf8)
        let transport = FakeTTSTransport { req, _ in
            if req.modelID == "eleven_v4_turbo" {
                return FakeTTSTransport.error(statusCode: 422, body: #"{"detail":"model eleven_v4_turbo not available"}"#)
            }
            if req.outputFormat == "pcm_24000" {
                return FakeTTSTransport.error(statusCode: 403, body: #"{"detail":"pcm_24000 requires higher tier"}"#)
            }
            return FakeTTSTransport.response(statusCode: 200, chunks: [mp3Bytes])
        }
        let sink = FakeSpeechAudioSink()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink)

        await speaker.speak("First", settings: VoiceReplySettings(), languageCode: "et", apiKey: "k")
        await speaker.speak("Second", settings: VoiceReplySettings(), languageCode: "et", apiKey: "k")

        let requests = await transport.requests
        #expect(requests.map(\.modelID) == ["eleven_v4_turbo", "eleven_v3", "eleven_v3", "eleven_v3"])
        #expect(requests.map(\.outputFormat) == ["pcm_24000", "pcm_24000", "mp3_44100_128", "mp3_44100_128"])
        #expect(await speaker.usesMP3Fallback == true)
        #expect(await speaker.effectiveModelID(for: "eleven_v4_turbo") == "eleven_v3")
        #expect(await sink.mp3Payloads == [mp3Bytes, mp3Bytes])
    }

    @Test func fatalAuthErrorsDoNotRetryFallbacks() async {
        let transport401 = FakeTTSTransport { _, _ in
            FakeTTSTransport.error(statusCode: 401)
        }
        let sink401 = FakeSpeechAudioSink()
        let recorder401 = SpeakingRecorder()
        let speaker401 = ElevenLabsSpeaker(transport: transport401, sink: sink401) { recorder401.record($0) }

        await speaker401.speak("Hello", settings: VoiceReplySettings(), languageCode: "en", apiKey: "bad")
        #expect(await transport401.requests.count == 1)
        #expect(await speaker401.isSpeaking == false)
        #expect(await speaker401.usesMP3Fallback == false)
        #expect(recorder401.events.isEmpty)

        let transportBadKey = FakeTTSTransport { _, _ in
            FakeTTSTransport.error(statusCode: 403, body: #"{"detail":{"status":"invalid_api_key"}}"#)
        }
        let speakerBadKey = ElevenLabsSpeaker(transport: transportBadKey, sink: FakeSpeechAudioSink())
        await speakerBadKey.speak("Hello", settings: VoiceReplySettings(), languageCode: "en", apiKey: "bad")
        #expect(await transportBadKey.requests.count == 1)
        #expect(await speakerBadKey.usesMP3Fallback == false)
    }

    @Test func stopImmediatelyCancelsInFlightStreamAndPlayback() async {
        let firstChunkEnqueued = TestSignal()
        let streamTerminated = TestSignal()
        let retainedContinuations = Mutex<[AsyncThrowingStream<Data, any Error>.Continuation]>([])

        let transport = FakeTTSTransport { _, _ in
            let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            continuation.onTermination = { _ in
                Task { await streamTerminated.fire() }
            }
            continuation.yield(Data([0x10, 0x20, 0x30, 0x40]))
            retainedContinuations.withLock { $0.append(continuation) }
            return TTSResponseStream(statusCode: 200, chunks: stream)
        }
        let sink = FakeSpeechAudioSink()
        await sink.configure(onEnqueuePCM: { _ in
            Task { await firstChunkEnqueued.fire() }
        })
        let recorder = SpeakingRecorder()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink) { recorder.record($0) }

        let speakTask = Task {
            await speaker.speak("Long spoken answer", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        }

        await firstChunkEnqueued.wait()
        #expect(await speaker.isSpeaking == true)

        await speaker.stop()
        await streamTerminated.wait()
        await speakTask.value
        retainedContinuations.withLock { $0.removeAll() }

        #expect(await speaker.isSpeaking == false)
        #expect(await sink.stopCount >= 1)
        #expect(recorder.events == [true, false])
    }

    @Test func newSpeakPreemptsInFlightUtteranceCleanly() async {
        let firstEnqueued = TestSignal()
        let firstTerminated = TestSignal()
        let secondPCM = Data([0x44, 0x55, 0x66, 0x77])
        let retainedContinuations = Mutex<[AsyncThrowingStream<Data, any Error>.Continuation]>([])

        let transport = FakeTTSTransport { req, _ in
            if req.text == "First utterance" {
                let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
                continuation.onTermination = { _ in
                    Task { await firstTerminated.fire() }
                }
                continuation.yield(Data([0x11, 0x22]))
                retainedContinuations.withLock { $0.append(continuation) }
                return TTSResponseStream(statusCode: 200, chunks: stream)
            }
            return FakeTTSTransport.response(statusCode: 200, chunks: [secondPCM])
        }
        let sink = FakeSpeechAudioSink()
        await sink.configure(onEnqueuePCM: { chunk in
            if chunk == Data([0x11, 0x22]) {
                Task { await firstEnqueued.fire() }
            }
        })
        let recorder = SpeakingRecorder()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink) { recorder.record($0) }

        let firstTask = Task {
            await speaker.speak("First utterance", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        }

        await firstEnqueued.wait()
        #expect(await speaker.isSpeaking == true)

        // Instant barge-in with a new utterance cancels the first stream and plays the second cleanly.
        await speaker.speak("Second utterance", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        await firstTerminated.wait()
        await firstTask.value
        retainedContinuations.withLock { $0.removeAll() }

        #expect(await speaker.isSpeaking == false)
        #expect(await sink.stopCount >= 1)
        #expect(await sink.pcmChunks.last == secondPCM)
        #expect(recorder.events == [true, false, true, false])
    }

    @Test func audioEngineErrorsAndUnspeakableInputDegradeGracefully() async {
        let transport = FakeTTSTransport { _, _ in
            FakeTTSTransport.response(statusCode: 200, chunks: [Data([0x01, 0x02])])
        }
        let sink = FakeSpeechAudioSink()
        await sink.configure(startPCMError: SuperdiveError.scribe("No audio output device available."))
        let recorder = SpeakingRecorder()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink) { recorder.record($0) }

        await speaker.speak("Hello", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        #expect(await speaker.isSpeaking == false)
        #expect(recorder.events.isEmpty)

        // MP3 playback error also resets isSpeaking to false cleanly.
        let mp3Transport = FakeTTSTransport { req, _ in
            if req.outputFormat == "pcm_24000" {
                return FakeTTSTransport.error(statusCode: 403, body: #"{"detail":"pcm_24000 not allowed for this model on your tier"}"#)
            }
            return FakeTTSTransport.response(statusCode: 200, chunks: [Data("corrupt-mp3".utf8)])
        }
        let mp3Sink = FakeSpeechAudioSink()
        await mp3Sink.configure(playMP3Error: SuperdiveError.scribe("Corrupt MP3"))
        let mp3Recorder = SpeakingRecorder()
        let mp3Speaker = ElevenLabsSpeaker(transport: mp3Transport, sink: mp3Sink) { mp3Recorder.record($0) }
        await mp3Speaker.speak("Hello", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        #expect(await mp3Speaker.isSpeaking == false)
        #expect(await mp3Speaker.usesMP3Fallback == true)
        #expect(mp3Recorder.events == [true, false])

        // Unspeakable text and empty API keys make zero network requests.
        let idleTransport = FakeTTSTransport { _, _ in
            FakeTTSTransport.response(statusCode: 200, chunks: [Data([0x01, 0x02])])
        }
        let idleSpeaker = ElevenLabsSpeaker(transport: idleTransport, sink: FakeSpeechAudioSink())
        await idleSpeaker.speak("***  ```  ", settings: VoiceReplySettings(), languageCode: "en", apiKey: "k")
        await idleSpeaker.speak("Valid text", settings: VoiceReplySettings(), languageCode: "en", apiKey: "   ")
        #expect(await idleTransport.requests.isEmpty)
        #expect(await idleSpeaker.isSpeaking == false)
    }

    @Test func prebufferFlushesShortReplyAtEOFWithoutHanging() async throws {
        let transport = URLSessionTTSStreamTransport()
        #expect(transport.firstChunkBytes == 2400)
        #expect(transport.chunkBytes == 4800)
        #expect(LiveSpeechAudioSink.prebufferFrames == 4320)

        let session = FakePCMPlayerSession(sampleRate: 24_000)
        let sink = LiveSpeechAudioSink { _ in session }

        try await sink.startPCMStream(sampleRate: 24_000)
        // One short 50 ms chunk (2400 bytes = 1200 frames < 4320 frame pre-buffer cushion).
        try await sink.enqueuePCM(Data(repeating: 0x01, count: 2400))

        #expect(session.queuedFrames == 1200)
        #expect(session.playbackStarted == false)
        #expect(session.playCalls == 0)
        #expect(session.pendingCallbackCount == 1)

        // EOF must invoke startPlaybackIfNeeded() BEFORE waiting, flushing the short reply so it never hangs.
        await sink.finishPCMStream()
        #expect(session.startPlaybackIfNeededCalls == 1)
        #expect(session.playbackStarted == true)
        #expect(session.playCalls == 1)
        #expect(session.pendingCallbackCount == 0)
        #expect(session.stopCalls >= 1)
    }

    @Test func prebufferStartsOnceThresholdReachedAndFailsClosedIfEngineCannotStart() async throws {
        // 1. Multi-chunk stream starts automatically once >= 4320 frames (180 ms @ 24 kHz) are buffered.
        let session = FakePCMPlayerSession(sampleRate: 24_000)
        let sink = LiveSpeechAudioSink { _ in session }
        try await sink.startPCMStream(sampleRate: 24_000)

        try await sink.enqueuePCM(Data(repeating: 0x02, count: 2400)) // 1200 frames (50 ms)
        #expect(session.playbackStarted == false)
        try await sink.enqueuePCM(Data(repeating: 0x02, count: 4800)) // 3600 frames (150 ms)
        #expect(session.playbackStarted == false)
        try await sink.enqueuePCM(Data(repeating: 0x02, count: 4800)) // 6000 frames (250 ms >= 180 ms)
        #expect(session.playbackStarted == true)
        #expect(session.playCalls == 1)
        #expect(session.pendingCallbackCount == 0)
        await sink.finishPCMStream()

        // 2. Configuration-change recovery predicate tracks playbackStarted && !stopped.
        var prebuffer = LiveSpeechAudioSink.PrebufferState(thresholdFrames: 4320)
        #expect(!prebuffer.shouldRecoverOnConfigurationChange)
        let startedAfterFirstChunk = prebuffer.recordQueued(frames: 1200)
        #expect(!startedAfterFirstChunk)
        #expect(!prebuffer.shouldRecoverOnConfigurationChange)
        let flushedFirst = prebuffer.flushForPlaybackStart()
        #expect(flushedFirst)
        #expect(prebuffer.shouldRecoverOnConfigurationChange)
        let flushedSecond = prebuffer.flushForPlaybackStart()
        #expect(!flushedSecond)
        prebuffer.markStopped()
        #expect(!prebuffer.shouldRecoverOnConfigurationChange)

        // 3. If startPlaybackIfNeeded() fails at EOF (e.g. device disappeared), finishPCMStream() stops cleanly.
        let failingSession = FakePCMPlayerSession(sampleRate: 24_000, failStartPlayback: true)
        let failingSink = LiveSpeechAudioSink { _ in failingSession }
        try await failingSink.startPCMStream(sampleRate: 24_000)
        try await failingSink.enqueuePCM(Data(repeating: 0x03, count: 2400))
        await failingSink.finishPCMStream()
        #expect(failingSession.startPlaybackIfNeededCalls == 1)
        #expect(failingSession.stopCalls >= 1)
    }

    @Test func microphoneSourceDoesNotEnableVoiceProcessingForSelfSpeakingAndDedupesPendingRebuild() async {
        let mic = MicrophoneSource()
        await mic.setSelfSpeaking(true)
        #expect(await mic.isVoiceProcessing == false)
        #expect(await mic.hasPendingVoiceProcessingRebuild == false)

        // Superdive's own TTS on built-in speakers must NOT trigger hardware VPIO or mark speakers unprotected.
        let wantsRebuildForSelf = await mic.evaluateRouteCheck(route: .builtInSpeakers, otherPlaying: false)
        #expect(!wantsRebuildForSelf)
        #expect(await mic.isVoiceProcessing == false)
        #expect(await mic.hasPendingVoiceProcessingRebuild == false)
        #expect(!mic.speakersUnprotected(within: .seconds(5)))

        // Another app playing on built-in speakers DOES schedule one VPIO rebuild, and repeated route polls
        // for the same pending target must NOT re-trigger configurationChanged() and reset the 250 ms debounce.
        let wantsRebuildForOther = await mic.evaluateRouteCheck(route: .builtInSpeakers, otherPlaying: true)
        #expect(wantsRebuildForOther)
        #expect(await mic.hasPendingVoiceProcessingRebuild == true)
        #expect(mic.speakersUnprotected(within: .seconds(5)))

        let duplicatePoll = await mic.evaluateRouteCheck(route: .builtInSpeakers, otherPlaying: true)
        #expect(!duplicatePoll)

        // Stopping clears pendingVoiceProcessing so a future session can schedule rebuilds normally.
        await mic.stop()
        #expect(await mic.hasPendingVoiceProcessingRebuild == false)
        let afterStop = await mic.evaluateRouteCheck(route: .builtInSpeakers, otherPlaying: true)
        #expect(afterStop)
        await mic.stop()
    }

    @Test func multiSentenceReplyStreamsPipelinedIntoSinglePCMSessionWithContextAndEstonianNumbers() async {
        let sentence1ChunkGate = AsyncGate()
        let secondRequestStarted = AsyncGate()

        let transport = FakeTTSTransport { req, index in
            if index == 0 {
                let (stream, cont) = AsyncThrowingStream<Data, any Error>.makeStream()
                Task {
                    cont.yield(Data([1, 2, 3, 4]))
                    // Wait until sentence 2's prefetch request has ALREADY started before finishing sentence 1!
                    await secondRequestStarted.wait()
                    cont.yield(Data([5, 6]))
                    cont.finish()
                    await sentence1ChunkGate.open()
                }
                return TTSResponseStream(statusCode: 200, chunks: stream)
            } else {
                await secondRequestStarted.open()
                return FakeTTSTransport.response(statusCode: 200, chunks: [Data([7, 8, 9, 10])])
            }
        }
        let sink = FakeSpeechAudioSink()
        let speaker = ElevenLabsSpeaker(transport: transport, sink: sink)

        await speaker.speak(
            "Koosolek on kell 3:00 PM. Kokku on 18% valmis.",
            settings: VoiceReplySettings(),
            languageCode: "et",
            apiKey: "k"
        )

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests[0].text == "Koosolek on kell viisteist.")
        #expect(requests[0].previousText == nil)
        #expect(requests[0].nextText == "Kokku on kaheksateist protsenti valmis.")
        #expect(requests[0].languageCode == "et")

        #expect(requests[1].text == "Kokku on kaheksateist protsenti valmis.")
        #expect(requests[1].previousText == "Koosolek on kell viisteist.")
        #expect(requests[1].nextText == nil)
        #expect(requests[1].languageCode == "et")

        // Single continuous gapless PCM playback session across all sentences.
        let starts = await sink.pcmSampleRates
        let finishes = await sink.pcmFinishedCount
        let enqueued = await sink.pcmChunks
        #expect(starts == [24_000])
        #expect(finishes == 1)
        #expect(enqueued.reduce(Data(), +) == Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]))
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume() }
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
