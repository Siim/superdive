import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Regression tests for open-mic reliability fixes: gate-closed fallback commit so transcribed speech never hangs
/// for 12 s when turn_probability plateaus below 0.80, wake-phrase fast path in open-mic mode, and borderline notices.
@Suite(.serialized) struct VoiceReliabilityTests {
    private actor GatedFakeMic: AudioCaptureSource {
        private var chunks: AsyncStream<Data>.Continuation?
        private var voice: AsyncStream<VoiceActivity>.Continuation?

        func start() async throws -> AudioCapture {
            let (chunkStream, chunkSink) = AsyncStream.makeStream(of: Data.self)
            let (levelStream, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
            let (voiceStream, voiceSink) = AsyncStream.makeStream(of: VoiceActivity.self)
            levelSink.finish()
            chunks = chunkSink
            voice = voiceSink
            return AudioCapture(chunks: chunkStream, levels: levelStream, voice: voiceStream)
        }

        func stop() async {
            chunks?.finish()
            voice?.finish()
            chunks = nil
            voice = nil
        }

        func sendChunk() { chunks?.yield(Data(repeating: 1, count: 1280)) }
        func emit(_ event: VoiceActivity) { voice?.yield(event) }
    }

    private actor CommitTrackingSocket: SpeechSession {
        nonisolated let events: AsyncStream<TranscriptEvent>
        private let sink: AsyncStream<TranscriptEvent>.Continuation
        private(set) var commits = 0
        private var pending = ""

        init() {
            (events, sink) = AsyncStream.makeStream(of: TranscriptEvent.self)
        }

        func connect() async throws { sink.yield(.started) }
        func send(pcm: Data) async {}
        func commit() async {
            commits += 1
            if !pending.isEmpty {
                let text = pending
                pending = ""
                sink.yield(.committed(text))
            }
        }
        func close() async { sink.finish() }

        func emitPartial(_ text: String, turnProbability: Double?) {
            pending = text
            sink.yield(.partial(text))
            if let turnProbability { sink.yield(.turn(turnProbability)) }
        }
    }

    private func waitUntil(within timeout: Duration = Starved.patience, _ check: @Sendable () async -> Bool) async -> Bool {
        await Starved.eventually(within: timeout, check)
    }

    @Test func gateClosedCommitsPendingTranscriptWhenTurnProbabilityStaysBelowThreshold() async throws {
        let mic = GatedFakeMic()
        let computer = GatedFakeMic()
        let socket = CommitTrackingSocket()
        let ears = Ears(microphone: mic, computer: computer) { _ in socket }
        await ears.setGateClosedCommitGrace(.milliseconds(40))
        await ears.setIdleSocketTimeout(Starved.never)

        let stream = try await ears.listen()
        let committed = Mutex<[String]>([])
        let reader = Task {
            for await event in stream {
                if case .committed(let text) = event { committed.withLock { $0.append(text) } }
            }
        }
        defer { reader.cancel() }

        // User speaks, Scribe transcribes perfectly, but turn_probability plateaus at 0.62 (< 0.80).
        await mic.emit(.gateOpened)
        await mic.emit(.speechStarted(at: .now))
        await mic.sendChunk()
        #expect(await waitUntil { await ears.isMicSocketOpen })

        await socket.emitPartial("open YouTube and play lofi", turnProbability: 0.62)
        await mic.emit(.speechStopped(at: .now))
        // After 2 s of silence, SpeechGate closes and stops sending audio to Scribe.
        await mic.emit(.gateClosed)

        // Ears must commit by itself after ~40 ms, not when the idle socket closes.
        let gotCommit = await waitUntil(within: Starved.hang) {
            committed.withLock { $0 == ["open YouTube and play lofi"] }
        }
        #expect(gotCommit, "pending transcript should commit promptly when speech gate closes")
        // On a starved Mac the turn's own commit can be due at the same time. Scribe answers the second with "nothing to
        // commit", which Ears takes for what it is.
        #expect((1...2).contains(await socket.commits))
        await ears.stopListening(flush: false)
    }

    @Test func resumingSpeechCancelsPendingGateClosedCommit() async throws {
        let mic = GatedFakeMic()
        let computer = GatedFakeMic()
        let socket = CommitTrackingSocket()
        let ears = Ears(microphone: mic, computer: computer) { _ in socket }
        await ears.setGateClosedCommitGrace(.milliseconds(180))

        let stream = try await ears.listen()
        let reader = Task { for await _ in stream {} }
        defer { reader.cancel() }

        await mic.emit(.gateOpened)
        await mic.emit(.speechStarted(at: .now))
        await mic.sendChunk()
        #expect(await waitUntil { await ears.isMicSocketOpen })

        await socket.emitPartial("open Notes and", turnProbability: 0.50)
        await mic.emit(.speechStopped(at: .now))
        await mic.emit(.gateClosed)
        try await Task.sleep(for: .milliseconds(30))
        // User resumes speaking before grace elapses: fallback commit must cancel cleanly.
        await mic.emit(.gateOpened)
        await mic.emit(.speechStarted(at: .now))
        try await Task.sleep(for: .milliseconds(240))

        #expect(await socket.commits == 0, "resuming speech must cancel gate-closed fallback commit")
        await ears.stopListening(flush: false)
    }

    @Test func openMicWakePhraseBypassesAddresseeCheckAndPlansAheadImmediately() {
        #expect(VoiceRouting.route("Superdive, open Chrome", mode: .openMic, busy: false) == .run("open Chrome"))
        #expect(VoiceRouting.route("Hey Superdive, scroll down", mode: .openMic, busy: false) == .run("scroll down"))
        #expect(VoiceRouting.route("Superdive stop", mode: .openMic, busy: true) == .control(.stop))
        #expect(VoiceRouting.planAhead("Superdive, open Chrome and search", mode: .openMic) == .plan("open Chrome and search"))
        #expect(VoiceRouting.planAhead("open Chrome and search", mode: .openMic) == .afterCheck("open Chrome and search"))
    }
}
