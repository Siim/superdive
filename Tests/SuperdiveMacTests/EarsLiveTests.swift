@preconcurrency import AVFAudio
@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Live checks against the real ElevenLabs Scribe service. Off unless `SUPERDIVE_LIVE=1`; the key comes from
/// `ELEVENLABS_API_KEY` (e.g. `set -a; source ~/.config/superdive/dev.env; set +a`). Keys are never printed.
/// `SUPERDIVE_LIVE_SYSTEM_AUDIO=1` also plays the phrase out loud and transcribes it from the computer's output.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"), .serialized)
struct EarsLiveTests {
    static let phrase = "open safari and search for weather in Tallinn"
    static let silence = Data(count: PCMChunker.bytesPerChunk)

    private var keys: KeyStore { KeyStore(secrets: NoSecrets(), devFiles: []) }

    private func apiKey() throws -> String { try keys.require(.elevenLabs) }

    /// The phrase from `say`, as 16 kHz mono Int16 40 ms chunks. The temp file is deleted.
    static func speech() throws -> [Data] {
        let url = URL(fileURLWithPath: "/tmp/superdive-say.aiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, phrase]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let file = try AVAudioFile(forReading: url)
        let resampler = PCMResampler()
        var chunker = PCMChunker()
        var chunks: [Data] = []
        while file.framePosition < file.length {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
            try file.read(into: buffer)
            chunks += chunker.append(resampler.convert(buffer))
        }
        if var last = chunker.flush() {
            last.append(Data(count: PCMChunker.bytesPerChunk - last.count))
            chunks.append(last)
        }
        return chunks
    }

    struct Run {
        var events: [(at: Duration, event: TranscriptEvent)] = []
        var connect: Duration = .zero
        var speechEnd: Duration = .zero

        var committed: (at: Duration, text: String)? {
            for (at, event) in events { if case .committed(let text) = event, !text.isEmpty { return (at, text) } }
            return nil
        }

        func report(_ title: String) {
            print("── \(title)")
            print("   connect + session_started: \(ms(connect))")
            print("   speech audio ends at \(ms(speechEnd))")
            for (at, event) in events {
                switch event {
                case .partial(let text): print("   \(ms(at))  partial    \"\(text)\"")
                case .committed(let text): print("   \(ms(at))  COMMITTED  \"\(text)\"")
                case .error(let kind, let message): print("   \(ms(at))  error      \(kind.rawValue): \(message)")
                default: print("   \(ms(at))  \(event)")
                }
            }
            if let committed {
                print("   latency, last speech chunk sent → commit: \(ms(committed.at - speechEnd))")
            } else {
                print("   no commit")
            }
        }
    }

    static func ms(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return String(format: "%6.0f ms", value)
    }

    /// Streams `speech` at real-time pace, then `trailing` silent chunks, and waits for the first commit.
    func stream(_ config: ScribeConfig, speech: [Data], trailing: Int, commitAfterSpeech: Bool = false) async throws -> Run {
        let session = ScribeSession(config: config, apiKey: try apiKey())
        var run = Run()
        let connectStart = ContinuousClock.now
        try await session.connect()
        run.connect = .now - connectStart

        let start = ContinuousClock.now
        let collector = Task {
            var events: [(at: Duration, event: TranscriptEvent)] = []
            for await event in session.events {
                events.append((.now - start, event))
                if case .committed(let text) = event, !text.isEmpty { break }
            }
            return events
        }
        let audio = speech + Array(repeating: Self.silence, count: trailing)
        for (index, chunk) in audio.enumerated() {
            await session.send(pcm: chunk)
            if index == speech.count - 1 {
                run.speechEnd = .now - start
                if commitAfterSpeech { await session.commit() }
            }
            try await Task.sleep(until: start + .milliseconds(40 * (index + 1)), clock: .continuous)
        }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(8))
            await session.close()
        }
        run.events = await collector.value
        watchdog.cancel()
        await session.close()
        return run
    }

    @Test func vadCommitsTheSpokenPhrase() async throws {
        let speech = try Self.speech()
        print("── speech: \(speech.count) chunks = \(speech.count * 40) ms of 16 kHz audio")
        let run = try await stream(ScribeConfig(keyterms: ["Safari", "Tallinn"]), speech: speech, trailing: 50)
        run.report("commit_strategy=vad, vad_silence_threshold_secs=0.5")
        let text = try #require(run.committed?.text).lowercased()
        #expect(text.contains("safari"))
        #expect(text.contains("tallinn"))
        #expect(run.events.contains { if case .partial(let t) = $0.event { !t.isEmpty } else { false } })
    }

    @Test func turnPredictionCommitsTheSpokenPhrase() async throws {
        let run = try await stream(ScribeConfig(commitStrategy: .turnPrediction, keyterms: ["Safari", "Tallinn"]),
                                   speech: try Self.speech(), trailing: 50)
        run.report("commit_strategy=turn_prediction")
        #expect(run.committed?.text.lowercased().contains("tallinn") == true)
    }

    @Test func manualCommitRightAfterSpeech() async throws {
        let run = try await stream(ScribeConfig(keyterms: ["Safari", "Tallinn"]), speech: try Self.speech(), trailing: 25,
                                   commitAfterSpeech: true)
        run.report("commit_strategy=vad plus a manual commit after the last speech chunk")
        #expect(run.committed?.text.lowercased().contains("tallinn") == true)
    }

    /// Listens as push to talk does (turn prediction, 1.5 s of silence, and nothing committed early).
    private func talk(_ ears: Ears, _ keyterms: [String]) async throws -> AsyncStream<TranscriptEvent> {
        await ears.setListenConfig(VoiceRouting.micConfig(staysOpen: false, model: ServiceSettings().scribeModel,
                                                          primarySetting: "en", secondarySetting: ""))
        return try await ears.listen(keyterms: keyterms, purpose: .request)
    }

    @Test func earsListenFlushesOnStop() async throws {
        let speech = try Self.speech()
        let mic = PacedSource(chunks: speech)
        _ = try apiKey()
        // Talk again must still send at once.
        let ears = Ears.live(keys: keys, microphone: mic)
        let start = ContinuousClock.now
        let events = try await talk(ears, ["Safari", "Tallinn"])
        let collector = Task {
            var all: [(Duration, TranscriptEvent)] = []
            for await event in events { all.append((.now - start, event)) }
            return all
        }
        await mic.finished()
        let stopAt = ContinuousClock.now - start
        await ears.stopListening()
        let all = await collector.value
        print("── Ears.listen, stopListening() right after the last chunk at \(Self.ms(stopAt))")
        for (at, event) in all { print("   \(Self.ms(at))  \(event)") }
        let committed = all.compactMap { if case .committed(let t) = $0.1 { t } else { nil } }.joined(separator: " ")
        #expect(committed.lowercased().contains("tallinn"))
    }

    /// The app's `--audio-file`: a `say` file stands in for the mic through `Ears.live`, as the Talk shortcut uses it.
    /// Nothing is played out loud.
    @Test(.timeLimit(.minutes(1))) func aFileStandsInForTheMicrophone() async throws {
        let url = URL(fileURLWithPath: "/tmp/superdive-say-file.aiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, Self.phrase]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)
        _ = try apiKey()

        let ears = Ears.live(keys: keys, microphone: FileAudioSource(url: url))
        let heardSound = Task { for await level in ears.levels where level > 0.01 { return true }; return false }
        let start = ContinuousClock.now
        let events = try await talk(ears, ["Safari", "Tallinn"])
        var committed: String?
        for await event in events {
            if case .committed(let text) = event, !text.isEmpty {
                committed = text
                break
            }
        }
        print("── FileAudioSource through Ears.live: committed after \(Self.ms(.now - start))")
        await ears.stopListening(flush: false)
        heardSound.cancel()
        #expect(committed?.lowercased().contains("tallinn") == true)
        #expect(await heardSound.value, "the meter moves with the file's speech")
        #expect(await !ears.isListening)
    }

    /// A thinking pause mid-request ("open Notes … and make a new note called groceries") stays one request: Talk
    /// used to commit at the first 0.5 s of silence, and later as soon as "Open Notes" sounded finished, which ran that and
    /// dropped the rest.
    @Test(.timeLimit(.minutes(1))) func aThinkingPauseDoesNotSplitTheRequest() async throws {
        let url = URL(fileURLWithPath: "/tmp/superdive-say-pause.aiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, "open Notes [[slnc 1000]] and make a new note called groceries"]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)
        _ = try apiKey()

        let ears = Ears.live(keys: keys, microphone: FileAudioSource(url: url))
        let start = ContinuousClock.now
        let events = try await talk(ears, ["Notes"])
        var committed: String?
        for await event in events {
            if case .committed(let text) = event, !text.isEmpty {
                committed = text
                break
            }
        }
        print("── Pause mid-request: committed \"\(committed ?? "-")\" after \(Self.ms(.now - start))")
        await ears.stopListening(flush: false)
        let sentence = committed?.lowercased() ?? ""
        #expect(sentence.contains("notes") && sentence.contains("groceries"))
    }

    @Test func keytermLimitsAreAccepted() async throws {
        let key = try apiKey()
        // 100 terms within 1000 characters: the documented realtime maximum, after the codec caps them.
        let hundred = (0..<100).map { "Term\($0)" }
        let long = ["Superscribe Recording Studio Pro", String(repeating: "q", count: 50)]
        for (name, terms) in [("100 terms", hundred), ("long terms (32 and 50 characters)", long)] {
            let config = ScribeConfig(keyterms: terms)
            let session = ScribeSession(config: config, apiKey: key)
            do {
                try await session.connect()
                print("── keyterms \(name): accepted (\(ScribeCodec.keyterms(terms).count) sent)")
            } catch {
                Issue.record("keyterms \(name) rejected: \(error)")
            }
            await session.close()
        }
    }

    @Test func badKeyFailsWithAPlainMessage() async throws {
        let session = ScribeSession(config: ScribeConfig(), apiKey: "sk_not_a_real_key_0000000000000000")
        do {
            try await session.connect()
            Issue.record("connected with a bad key")
        } catch {
            print("── bad key: \(error)")
            #expect(error as? SuperdiveError == ScribeErrorKind.auth.userError(detail: "HTTP 401")
                || error as? SuperdiveError == ScribeErrorKind.auth.userError())
        }
    }

    @Test func keysTestAgainstTheRealServices() async throws {
        let elevenLabs = await keys.testElevenLabs(try apiKey())
        print("── ElevenLabs key test: \(elevenLabs.message)")
        #expect(elevenLabs.isValid)
        if let jev = keys.key(.jev) {
            let check = await keys.testJev(jev)
            print("── Jev key test: \(check.message)")
            #expect(check.isValid)
        }
        let bad = await keys.testElevenLabs("sk_not_a_real_key")
        print("── bad ElevenLabs key test: \(bad.message)")
        #expect(bad.status == .rejected)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE_SYSTEM_AUDIO"] == "1"))
    func overhearsTheComputerSayingThePhrase() async throws {
        let key = try apiKey()
        // `say` runs as a child of the test, and ScreenCaptureKit counts a child's audio as the test's own.
        let excludeOwn = ProcessInfo.processInfo.environment["SUPERDIVE_LIVE_EXCLUDE_OWN"] == "1"
        let ears = Ears(microphone: PacedSource(chunks: []), computer: SystemAudioSource(excludesOwnAudio: excludeOwn)) { config in
            ScribeSession(config: config, apiKey: key)
        }
        try await ears.overhear(enabled: true)
        try await Task.sleep(for: .milliseconds(500))
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = [Self.phrase]
        try say.run()
        say.waitUntilExit()
        var transcript: String?
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(250))
            transcript = await ears.recentTranscript()
            if transcript?.contains("[now]") == false, transcript?.lowercased().contains("tallinn") == true { break }
        }
        print("── overheard transcript:\n\(transcript ?? "(nothing)")")
        print("── overhear error: \(String(describing: await ears.overhearError))")
        try await ears.overhear(enabled: false)
        #expect(transcript?.lowercased().contains("tallinn") == true)
    }
}

extension EarsLiveTests {
    /// Writes, reads and deletes a dummy secret under a throwaway service, never Superdive's own.
    @Test func keychainRoundTrip() throws {
        let store = KeychainSecretStore(service: "com.haugas.superdive.live-test")
        defer { try? store.delete(account: "probe") }
        try store.write("dummy-one", account: "probe")
        try store.write("dummy-two", account: "probe")
        #expect(try store.read(account: "probe") == "dummy-two")
        try store.delete(account: "probe")
        #expect(try store.read(account: "probe") == nil)
        print("── Keychain round trip: ok")
    }

    /// Opens the real microphone for one second, only when access was already granted (never prompts).
    /// Nothing is sent anywhere; only chunk sizes and levels are checked.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE_MIC"] == "1"))
    func microphoneDeliversChunks() async throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            try skipLive("microphone access isn't granted to this process")
        }
        let mic = MicrophoneSource()
        let capture = try await mic.start()
        let reader = Task {
            var sizes: [Int] = []
            for await chunk in capture.chunks { sizes.append(chunk.count) }
            return sizes
        }
        try await Task.sleep(for: .seconds(1))
        await mic.stop()
        let sizes = await reader.value
        print("── microphone: \(sizes.count) chunks in 1 s, sizes \(Set(sizes))")
        #expect((15...26).contains(sizes.count))
        #expect(sizes.allSatisfy { $0 == PCMChunker.bytesPerChunk })
    }
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

/// Plays fixed chunks at real-time pace, like a microphone would.
private actor PacedSource: AudioCaptureSource {
    let chunks: [Data]
    private var feeder: Task<Void, Never>?
    private var continuation: AsyncStream<Data>.Continuation?
    private var done: [CheckedContinuation<Void, Never>] = []
    private var isDone = false

    init(chunks: [Data]) { self.chunks = chunks }

    func start() async throws -> AudioCapture {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        let (levels, _) = AsyncStream.makeStream(of: Float.self)
        self.continuation = continuation
        isDone = false
        let chunks = self.chunks
        feeder = Task {
            let start = ContinuousClock.now
            for (index, chunk) in chunks.enumerated() {
                continuation.yield(chunk)
                try? await Task.sleep(until: start + .milliseconds(40 * (index + 1)), clock: .continuous)
            }
            self.markDone()
        }
        return AudioCapture(chunks: stream, levels: levels)
    }

    func stop() {
        guard let continuation else { return }
        feeder?.cancel()
        continuation.finish()
        self.continuation = nil
        markDone()
    }

    /// Returns once every chunk has been played.
    func finished() async {
        if isDone { return }
        await withCheckedContinuation { done.append($0) }
    }

    private func markDone() {
        isDone = true
        done.forEach { $0.resume() }
        done.removeAll()
    }
}
