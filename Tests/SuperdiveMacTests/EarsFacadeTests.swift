import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

// MARK: Fakes

/// An audio source fed by the test.
private actor FakeAudioSource: AudioCaptureSource {
    private(set) var starts = 0
    private(set) var stops = 0
    private var chunks: AsyncStream<Data>.Continuation?
    private var levels: AsyncStream<Float>.Continuation?
    var failure: SuperdiveError?

    var isOpen: Bool { chunks != nil }

    func start() async throws -> AudioCapture {
        if let failure { throw failure }
        stop()
        starts += 1
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levelStream, levels) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        self.chunks = chunks
        self.levels = levels
        return AudioCapture(chunks: chunkStream, levels: levelStream)
    }

    func stop() {
        guard let chunks else { return }
        stops += 1
        chunks.finish()
        levels?.finish()
        self.chunks = nil
        self.levels = nil
    }

    func setFailure(_ error: SuperdiveError?) { failure = error }

    func feed(_ chunk: Data) {
        chunks?.yield(chunk)
        levels?.yield(AudioLevel.rms(chunk))
    }
}

/// A microphone whose `start()` waits until the test lets it go, like the first-use permission prompt. Like
/// `MicrophoneSource`, a start that the test releases opens the device whatever happened meanwhile, unless `honoursStop`.
private actor GatedAudioSource: AudioCaptureSource {
    private(set) var waiting = 0
    private(set) var opens = 0
    private var chunks: AsyncStream<Data>.Continuation?
    private var gates: [CheckedContinuation<Void, Never>] = []
    private var token = 0
    let honoursStop: Bool

    init(honoursStop: Bool = false) { self.honoursStop = honoursStop }

    var isOpen: Bool { chunks != nil }

    func start() async throws -> AudioCapture {
        stop()
        let token = self.token
        waiting += 1
        await withCheckedContinuation { gates.append($0) }
        if honoursStop, token != self.token { throw CancellationError() }
        opens += 1
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self)
        levelSink.finish()
        self.chunks = chunks
        return AudioCapture(chunks: chunkStream, levels: levels)
    }

    func stop() {
        token += 1
        chunks?.finish()
        chunks = nil
    }

    /// Lets every waiting start go on.
    func release() {
        let pending = gates
        gates = []
        pending.forEach { $0.resume() }
    }
}

/// Holds whoever waits on it until the test opens it.
private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    var isWaiting: Bool { !waiters.isEmpty }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

/// A Scribe session driven by the test.
private actor FakeSession: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    let config: ScribeConfig
    private(set) var sent: [Data] = []
    private(set) var commits = 0
    private(set) var closed = false
    private(set) var connected = false
    var connectError: SuperdiveError?
    /// Text committed in answer to `commit()`.
    var commitAnswer: String?

    init(config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws {
        if let connectError { throw connectError }
        connected = true
        continuation.yield(.started)
    }

    func send(pcm: Data) { if connected && !closed { sent.append(pcm) } }

    func commit() {
        commits += 1
        if let commitAnswer { continuation.yield(.committed(commitAnswer)) }
    }

    func close() {
        closed = true
        continuation.finish()
    }

    func emit(_ event: TranscriptEvent) { continuation.yield(event) }
    /// The server ends the session.
    func end() { continuation.finish() }
    func setCommitAnswer(_ text: String?) { commitAnswer = text }
    func setConnectError(_ error: SuperdiveError?) { connectError = error }
}

/// Hands out sessions and remembers them.
private final class SessionFactory: Sendable {
    private let made = Mutex<[FakeSession]>([])
    private let prepare: @Sendable (FakeSession) async -> Void
    private let failure: SuperdiveError?

    init(failure: SuperdiveError? = nil, prepare: @escaping @Sendable (FakeSession) async -> Void = { _ in }) {
        self.failure = failure
        self.prepare = prepare
    }

    var sessions: [FakeSession] { made.withLock { $0 } }

    func make(_ config: ScribeConfig) async throws -> any SpeechSession {
        if let failure { throw failure }
        let session = FakeSession(config: config)
        await prepare(session)
        made.withLock { $0.append(session) }
        return session
    }
}

private final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

/// Polls `condition` for up to two seconds.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private let loud = Data((0..<640).flatMap { index -> [UInt8] in
    let sample = Int16(index % 2 == 0 ? 8000 : -8000)
    return [UInt8(truncatingIfNeeded: sample), UInt8(truncatingIfNeeded: sample >> 8)]
})
private let silent = Data(count: 1280)

// MARK: Tests

@Suite struct EarsFacadeTests {
    private func makeEars(_ factory: SessionFactory, mic: FakeAudioSource = FakeAudioSource(),
                  computer: FakeAudioSource = FakeAudioSource(), clock: ManualClock = ManualClock()) -> Ears {
        Ears(microphone: mic, computer: computer, now: { clock.now }, makeSession: factory.make)
    }

    @Test func listenStreamsEventsAndStopFlushesTheLastWords() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setCommitAnswer("open safari") }
        let ears = makeEars(factory, mic: mic)

        let events = try await ears.listen(keyterms: ["Safari", "Notes"])
        let session = try #require(factory.sessions.first)
        #expect(session.config.keyterms == ["Safari", "Notes"])
        #expect(await mic.isOpen)

        await mic.feed(loud)
        await mic.feed(loud)
        await session.emit(.partial("open saf"))
        #expect(await eventually { await session.sent.count == 2 })

        let collector = Task { var all: [TranscriptEvent] = []; for await event in events { all.append(event) }; return all }
        #expect(await eventually { await ears.isListening })
        try await Task.sleep(for: .milliseconds(20))
        await ears.stopListening()

        let all = await collector.value
        #expect(all == [.started, .partial("open saf"), .committed("open safari")])
        #expect(await session.commits == 1)
        #expect(await session.closed)
        #expect(await !mic.isOpen)
        #expect(await !ears.isListening)
    }

    @Test func stopWithNothingPendingDoesNotCommit() async throws {
        let factory = SessionFactory()
        let ears = makeEars(factory)
        // A stop that waited for words would wait this long: further out than a starved runner can be late.
        await ears.setFlushTimeout(Starved.patience)
        let events = try await ears.listen()
        let session = try #require(factory.sessions.first)
        await session.emit(.partial("hello"))
        await session.emit(.committed("Hello."))
        let heard = Mutex<[TranscriptEvent]>([])
        let collector = Task { for await event in events { heard.withLock { $0.append(event) } } }
        // Stops once Ears has passed the commit on, however long a starved runner takes to get there.
        #expect(await Starved.eventually { heard.withLock { $0.count == 3 } })
        let started = ContinuousClock.now
        await ears.stopListening()
        #expect(ContinuousClock.now - started < Starved.lag)
        await collector.value
        #expect(heard.withLock { $0 } == [.started, .partial("hello"), .committed("Hello.")])
        #expect(await session.commits == 0)
    }

    @Test func flushGivesUpAfterTheTimeout() async throws {
        let factory = SessionFactory()
        let ears = makeEars(factory)
        await ears.setFlushTimeout(.milliseconds(100))
        let events = try await ears.listen() // dropping the stream would stop listening
        let session = try #require(factory.sessions.first)
        await session.emit(.partial("never committed"))
        #expect(await eventually { await ears.hasPendingSpeech })
        await ears.stopListening()
        withExtendedLifetime(events) {}
        #expect(await session.commits == 1)
        #expect(await session.closed)
    }

    /// Talk again right after a short command (or while Scribe was still connecting): no partial has come yet, but
    /// the audio sent is committed and its text waited for.
    @Test func stopCommitsAudioSentBeforeAnyPartial() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setCommitAnswer("open safari") }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let session = try #require(factory.sessions.first)
        await mic.feed(loud)
        await mic.feed(loud)
        let collector = Task { var all: [TranscriptEvent] = []; for await event in events { all.append(event) }; return all }
        await ears.stopListening()
        #expect(await session.sent.count == 2)
        #expect(await session.commits == 1)
        #expect(await collector.value == [.started, .committed("open safari")])
    }

    /// Talk again, then Stop and Talk while the last words are still awaited: the new `listen` ends the old session
    /// at once, so the stop under way returns and its stream finishes, rather than waiting forever.
    @Test func aNewListenEndsAStopStillWaitingForTheLastWords() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await ears.setFlushTimeout(.seconds(30)) // only the new listen can end the wait within the test
        let first = try await ears.listen()
        let old = try #require(factory.sessions.first)
        await old.emit(.partial("open saf"))
        #expect(await eventually { await ears.hasPendingSpeech })
        let stopping = Task { await ears.stopListening() }
        #expect(await eventually { await old.commits == 1 })

        let second = try await ears.listen()
        try #require(await eventually { await old.closed }, "the stop under way finished")
        await stopping.value
        var drained: [TranscriptEvent] = []
        for await event in first { drained.append(event) }
        #expect(drained == [.started, .partial("open saf")])
        #expect(await ears.isListening)
        #expect(await mic.isOpen)
        #expect(await !factory.sessions[1].closed)
        await ears.stopListening(flush: false)
        withExtendedLifetime(second) {}
    }

    @Test func sessionEndingClosesTheMicrophone() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let session = try #require(factory.sessions.first)
        await session.emit(.error(.sessionTimeLimitExceeded, "limit"))
        await session.end()
        var all: [TranscriptEvent] = []
        for await event in events { all.append(event) }
        #expect(all == [.started, .error(.sessionTimeLimitExceeded, "limit")])
        #expect(await !mic.isOpen)
        #expect(await !ears.isListening)
    }

    @Test func failedConnectClosesTheMicrophoneAndThrows() async {
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setConnectError(ScribeErrorKind.auth.userError()) }
        let ears = makeEars(factory, mic: mic)
        await #expect(throws: ScribeErrorKind.auth.userError()) { _ = try await ears.listen() }
        #expect(await !mic.isOpen)
    }

    @Test func deniedMicrophoneThrowsPermission() async {
        let mic = FakeAudioSource()
        await mic.setFailure(.permission("Microphone"))
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await #expect(throws: SuperdiveError.permission("Microphone")) { _ = try await ears.listen() }
        #expect(factory.sessions.isEmpty)
    }

    @Test func listeningAgainReplacesTheFirstSession() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let first = try await ears.listen()
        let second = try await ears.listen()
        var drained: [TranscriptEvent] = []
        for await event in first { drained.append(event) }
        #expect(drained == [.started])
        #expect(await factory.sessions[0].closed)
        #expect(await !factory.sessions[1].closed)
        #expect(await mic.starts == 2)
        await ears.stopListening()
        withExtendedLifetime(second) {}
    }

    @Test func stopWhileTheMicrophoneIsStillOpeningLeavesItClosed() async throws {
        let mic = GatedAudioSource()
        let factory = SessionFactory()
        let ears = Ears(microphone: mic, computer: FakeAudioSource(), makeSession: factory.make)
        let listening = Task { try await ears.listen() }
        #expect(await eventually { await mic.waiting == 1 })
        // Stop while the permission prompt is up, then the user clicks Allow.
        await ears.stopListening(flush: false)
        await mic.release()
        await #expect(throws: CancellationError.self) { _ = try await listening.value }
        #expect(await mic.opens == 1)
        #expect(await !mic.isOpen, "the microphone a stopped listen opened is closed again")
        #expect(await !ears.isListening)
        #expect(factory.sessions.isEmpty, "no Scribe session for a stopped listen")
    }

    @Test func aStaleListenLeavesTheNewerListensMicrophoneOpen() async throws {
        // Like MicrophoneSource: a start that a stop or a newer start overtook doesn't open the device.
        let mic = GatedAudioSource(honoursStop: true)
        let factory = SessionFactory()
        let ears = Ears(microphone: mic, computer: FakeAudioSource(), makeSession: factory.make)
        let first = Task { try await ears.listen() }
        #expect(await eventually { await mic.waiting == 1 })
        // Stop, then Talk again, both while the first start waits.
        await ears.stopListening(flush: false)
        let second = Task { try await ears.listen() }
        #expect(await eventually { await mic.waiting == 2 })
        await mic.release()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        let events = try await second.value
        #expect(await mic.opens == 1)
        #expect(await mic.isOpen, "the newer listen keeps its microphone")
        #expect(await ears.isListening)
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
        #expect(await !mic.isOpen)
    }

    @Test func aConnectThatFailsAfterAStopClosesTheMicrophone() async throws {
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory { session in
            await gate.wait()
            await session.setConnectError(ScribeErrorKind.connection.userError())
        }
        let ears = makeEars(factory, mic: mic)
        let listening = Task { try await ears.listen() }
        #expect(await eventually { await gate.isWaiting })
        #expect(await mic.isOpen)
        // Stop while Scribe connects; then the connection fails.
        await ears.stopListening(flush: false)
        await gate.open()
        await #expect(throws: ScribeErrorKind.connection.userError()) { _ = try await listening.value }
        #expect(await !mic.isOpen)
    }

    @Test func micLevelsReachTheMeter() async throws {
        let mic = FakeAudioSource()
        let ears = makeEars(SessionFactory(), mic: mic)
        let events = try await ears.listen() // dropping the stream would stop listening
        await mic.feed(loud)
        var iterator = ears.levels.makeAsyncIterator()
        let level = await iterator.next()
        #expect(abs((level ?? 0) - Float(8000) / 32768) < 0.001)
        await ears.stopListening()
        withExtendedLifetime(events) {}
    }

    // MARK: Computer audio

    @Test func overhearingKeepsATrimmedTranscript() async throws {
        let computer = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, computer: computer, clock: clock)
        #expect(await ears.recentTranscript() == nil)

        try await ears.overhear(enabled: true)
        // Silence alone never opens a session.
        await computer.feed(silent)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await factory.sessions.first?.connected == false)

        await computer.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.sent.count == 1 })
        #expect(session.config.keyterms.isEmpty)

        await session.emit(.committed("Breaking news from Tallinn."))
        #expect(await eventually { await ears.recentTranscript() != nil })
        clock.advance(.seconds(120))
        await session.emit(.committed("Snow is expected."))
        await session.emit(.partial("More at"))
        #expect(await eventually { await ears.recentTranscript()?.contains("More at") == true })
        #expect(await ears.recentTranscript()
            == "[2m00s ago] Breaking news from Tallinn.\n[0s ago] Snow is expected.\n[now] More at…")

        clock.advance(.seconds(200))
        #expect(await ears.recentTranscript() == "[3m20s ago] Snow is expected.\n[now] More at…")

        try await ears.overhear(enabled: false)
        #expect(await ears.recentTranscript() == nil)
        #expect(await session.closed)
        #expect(await !computer.isOpen)
    }

    @Test func overhearingReconnectsOnTheNextSoundAfterASessionEnds() async throws {
        let computer = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, computer: computer, clock: clock)
        try await ears.overhear(enabled: true)
        await computer.feed(loud)
        let first = try #require(await eventually { factory.sessions.count == 1 } ? factory.sessions[0] : nil)
        #expect(await eventually { await first.sent.count == 1 })
        clock.advance(.seconds(30))
        await first.end()
        try await Task.sleep(for: .milliseconds(30))
        await computer.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        let second = factory.sessions[1]
        #expect(await eventually { await second.sent.count == 1 })
        try await ears.overhear(enabled: false)
    }

    @Test func authErrorTurnsOverhearingOff() async throws {
        let computer = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, computer: computer)
        try await ears.overhear(enabled: true)
        await computer.feed(loud)
        let session = try #require(await eventually { factory.sessions.count == 1 } ? factory.sessions[0] : nil)
        #expect(await eventually { await session.connected })
        await session.emit(.error(.auth, "invalid key"))
        #expect(await eventually { await !ears.isOverhearing })
        #expect(await ears.overhearError == ScribeErrorKind.auth.userError())
        #expect(await !computer.isOpen)
        #expect(await ears.recentTranscript() == nil)
    }

    @Test func missingKeyFailsBeforeCapturing() async {
        let computer = FakeAudioSource()
        let ears = makeEars(SessionFactory(failure: .missingKey("ElevenLabs")), computer: computer)
        await #expect(throws: SuperdiveError.missingKey("ElevenLabs")) { try await ears.overhear(enabled: true) }
        #expect(await computer.starts == 0)
        #expect(await !ears.isOverhearing)
    }

    @Test func overhearingAndListeningRunSideBySide() async throws {
        let mic = FakeAudioSource()
        let computer = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, computer: computer)
        try await ears.overhear(enabled: true)
        let events = try await ears.listen() // dropping the stream would stop listening
        #expect(await ears.isListening)
        #expect(await ears.isOverhearing)
        await ears.stopListening()
        withExtendedLifetime(events) {}
        #expect(await ears.isOverhearing)
        #expect(await computer.isOpen)
        try await ears.overhear(enabled: false)
    }

    @Test func fatalErrorsAreRecognised() {
        #expect(Ears.needsUser(SuperdiveError.missingKey("ElevenLabs")))
        #expect(Ears.needsUser(ScribeErrorKind.quotaExceeded.userError()))
        #expect(!Ears.needsUser(ScribeErrorKind.connection.userError()))
        #expect(!Ears.needsUser(CancellationError()))
    }
}
