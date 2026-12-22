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
    private var voice: AsyncStream<VoiceActivity>.Continuation?
    private var marks = CaptureMarks()
    var failure: SuperdiveError?

    var isOpen: Bool { chunks != nil }

    func start() async throws -> AudioCapture {
        if let failure { throw failure }
        stop()
        starts += 1
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levelStream, levels) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        let (voiceStream, voice) = AsyncStream.makeStream(of: VoiceActivity.self)
        self.chunks = chunks
        self.levels = levels
        self.voice = voice
        marks = CaptureMarks()
        return AudioCapture(chunks: chunkStream, levels: levelStream, voice: voiceStream, marks: marks)
    }

    func stop() {
        guard let chunks else { return }
        stops += 1
        chunks.finish()
        levels?.finish()
        voice?.finish()
        self.chunks = nil
        self.levels = nil
        self.voice = nil
    }

    /// What the gate saw, noted among the chunks as `AudioPipeline` does.
    func signal(_ activity: VoiceActivity) {
        let onset = if case .speechStarted = activity { true } else { false }
        let stop = if case .speechStopped = activity { true } else { false }
        marks.note(onset: onset, stop: stop, opening: activity == .gateOpened)
        voice?.yield(activity)
    }

    /// The source runs out by itself, like an audio file.
    func runOut() { stop() }

    func setFailure(_ error: SuperdiveError?) { failure = error }

    func feed(_ chunk: Data) {
        guard let chunks else { return }
        marks.note(chunks: 1)
        chunks.yield(chunk)
        levels?.yield(AudioLevel.rms(chunk))
    }
}

/// A microphone on headphones, or beside speakers.
private actor RoomAudioSource: SpeakerAwareAudioSource {
    private let mic = FakeAudioSource()
    private let inRoom: Bool

    init(inRoom: Bool) { self.inRoom = inRoom }

    func start() async throws -> AudioCapture { try await mic.start() }
    func stop() async { await mic.stop() }
    func feed(_ chunk: Data) async { await mic.feed(chunk) }
    nonisolated func outputInRoom(within window: Duration) -> Bool { inRoom }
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
    /// Holds `connect()` until opened, like a slow network.
    var connectGate: Gate?
    /// Holds `close()` until opened.
    var closeGate: Gate?
    private(set) var commitTimes: [ContinuousClock.Instant] = []

    init(config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws {
        await connectGate?.wait()
        if let connectError { throw connectError }
        connected = true
        continuation.yield(.started)
    }

    func send(pcm: Data) { if connected && !closed { sent.append(pcm) } }

    func commit() {
        commits += 1
        commitTimes.append(.now)
        if let commitAnswer { continuation.yield(.committed(commitAnswer)) }
    }

    func close() async {
        await closeGate?.wait()
        closed = true
        continuation.finish()
    }

    func emit(_ event: TranscriptEvent) { continuation.yield(event) }
    /// The server ends the session.
    func end() { continuation.finish() }
    func setCommitAnswer(_ text: String?) { commitAnswer = text }
    func setConnectError(_ error: SuperdiveError?) { connectError = error }
    func setConnectGate(_ gate: Gate?) { connectGate = gate }
    func setCloseGate(_ gate: Gate?) { closeGate = gate }
}

/// Hands out sessions and remembers them.
private final class SessionFactory: Sendable {
    private let made = Mutex<[FakeSession]>([])
    private let prepare: @Sendable (FakeSession) async -> Void
    private let failure: SuperdiveError?
    private let laterFailure = Mutex<SuperdiveError?>(nil)

    init(failure: SuperdiveError? = nil, prepare: @escaping @Sendable (FakeSession) async -> Void = { _ in }) {
        self.failure = failure
        self.prepare = prepare
    }

    var sessions: [FakeSession] { made.withLock { $0 } }

    /// Every session made from now on fails to be made, as when the key is removed.
    func failFromNow(_ error: SuperdiveError) { laterFailure.withLock { $0 = error } }

    func make(_ config: ScribeConfig) async throws -> any SpeechSession {
        if let failure = failure ?? laterFailure.withLock({ $0 }) { throw failure }
        let session = FakeSession(config: config)
        await prepare(session)
        made.withLock { $0.append(session) }
        return session
    }
}

/// Set once, read from anywhere.
private final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

/// What a listen stream has yielded so far, readable while it runs.
private final class Recorder: Sendable {
    private let events = Mutex<[TranscriptEvent]>([])
    var all: [TranscriptEvent] { events.withLock { $0 } }
    var starts: Int { all.filter { $0 == .started }.count }
    func append(_ event: TranscriptEvent) { events.withLock { $0.append(event) } }
}

private final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

/// Polls `condition` until it holds, or `Starved.patience` has passed.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    await Starved.eventually(condition)
}

private let loud = Data((0..<640).flatMap { index -> [UInt8] in
    let sample = Int16(index % 2 == 0 ? 8000 : -8000)
    return [UInt8(truncatingIfNeeded: sample), UInt8(truncatingIfNeeded: sample >> 8)]
})
private let silent = Data(count: 1280)

// MARK: Tests

extension Array where Element: Sendable {
    func asyncAllSatisfy(_ predicate: (Element) async -> Bool) async -> Bool {
        for element in self where await !predicate(element) { return false }
        return true
    }
}

@Suite struct EarsFacadeTests {
    private func makeEars(_ factory: SessionFactory, mic: FakeAudioSource = FakeAudioSource(),
                  computer: FakeAudioSource = FakeAudioSource(), clock: ManualClock = ManualClock()) -> Ears {
        Ears(microphone: mic, computer: computer, now: { clock.now }, makeSession: factory.make)
    }

    /// Collects a listen stream's events until it finishes, also into `recorder` as they come.
    private func collect(_ events: AsyncStream<TranscriptEvent>,
                         into recorder: Recorder = Recorder()) -> Task<[TranscriptEvent], Never> {
        Task {
            var all: [TranscriptEvent] = []
            for await event in events {
                all.append(event)
                recorder.append(event)
            }
            return all
        }
    }

    @Test func listenStreamsEventsAndStopFlushesTheLastWords() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setCommitAnswer("open safari") }
        let ears = makeEars(factory, mic: mic)

        let events = try await ears.listen(keyterms: ["Safari", "Notes"])
        let session = try #require(factory.sessions.first)
        #expect(session.config.keyterms == ["Safari", "Notes"])
        #expect(await mic.isOpen)
        #expect(await !session.connected, "nothing is sent, and no socket opens, before speech")

        await mic.feed(loud)
        await mic.feed(loud)
        #expect(await eventually { await session.sent.count == 2 })
        await session.emit(.partial("open saf"))

        let collector = collect(events)
        #expect(await eventually { await ears.hasPendingSpeech })
        await ears.stopListening()

        let all = await collector.value
        #expect(all == [.started, .partial("open saf"), .committed("open safari")])
        #expect(await session.commits == 1)
        #expect(await session.closed)
        #expect(await !mic.isOpen)
        #expect(await !ears.isListening)
    }

    @Test func stopWithNothingPendingDoesNotCommit() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        // A stop that waited for words would wait this long: further out than a starved runner can be late.
        await ears.setFlushTimeout(Starved.patience)
        let events = try await ears.listen()
        let session = try #require(factory.sessions.first)
        await mic.feed(loud)
        #expect(await eventually { await session.sent.count == 1 })
        try await Task.sleep(for: .milliseconds(20))
        await session.emit(.partial("hello"))
        await session.emit(.committed("Hello."))
        let heard = Mutex<[TranscriptEvent]>([])
        let collector = Task { for await event in events { heard.withLock { $0.append(event) } } }
        // Stops once Ears has passed the commit on, however long a starved runner takes to get there.
        #expect(await Starved.eventually { heard.withLock { $0.count == 3 } })
        let started = ContinuousClock.now
        await ears.stopListening()
        #expect(ContinuousClock.now - started < Starved.hang)
        await collector.value
        #expect(heard.withLock { $0 } == [.started, .partial("hello"), .committed("Hello.")])
        #expect(await session.commits == 0)
    }

    @Test func flushGivesUpAfterTheTimeout() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await ears.setFlushTimeout(.milliseconds(100))
        let events = try await ears.listen() // dropping the stream would stop listening
        let session = try #require(factory.sessions.first)
        await mic.feed(loud)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("never committed"))
        #expect(await eventually { await ears.hasPendingSpeech })
        await ears.stopListening()
        withExtendedLifetime(events) {}
        #expect(await session.commits == 1)
        #expect(await session.closed)
    }

    @Test func theSocketOpensOnSpeechAndTheWordsSaidMeanwhileGoOutInOrder() async throws {
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory { await $0.setConnectGate(gate) }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let session = try #require(factory.sessions.first)
        let words = (0..<5).map { index in Data(repeating: UInt8(index + 1), count: 1280) }
        for chunk in words { await mic.feed(chunk) }
        #expect(await eventually { await gate.isWaiting }, "the first chunk opens the socket")
        #expect(await session.sent.isEmpty)
        await gate.open()
        #expect(await eventually { await session.sent.count == 5 })
        #expect(await session.sent == words, "the pre-roll and what came while connecting, in one burst, in order")
        #expect(await ears.stats.connects == 1)
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func anIdleSocketClosesAndTheNextSpeechOpensAnother() async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        await ears.setIdleSocketTimeout(.milliseconds(150))
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await ears.chunksHandled == 1 })
        #expect(await first.sent.count == 1)
        #expect(await ears.isMicSocketOpen)
        // Sending keeps it open past the timeout.
        for handled in 2...5 {
            clock.advance(.milliseconds(100))
            await mic.feed(loud)
            #expect(await eventually { await ears.chunksHandled == handled })
        }
        try await Task.sleep(for: .milliseconds(200)) // the idle watcher sleeps in real time: let it look at the clock
        #expect(await !first.closed)
        // Nothing sent for the timeout: closed, while the microphone stays open.
        clock.advance(.milliseconds(200))
        #expect(await eventually { await first.closed })
        #expect(await !ears.isMicSocketOpen)
        #expect(await mic.isOpen)
        #expect(await ears.isListening)
        #expect(await ears.stats.idleCloses == 1)
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        let second = try #require(factory.sessions.dropFirst().first)
        #expect(await eventually { await second.sent.count == 1 })
        #expect(await eventually { recorder.starts == 2 })
        await ears.stopListening(flush: false)
        #expect(await collector.value == [.started, .started], "the listener sees each socket open")
    }

    @Test func aSocketThatDropsIsReplacedOnTheNextSpeech() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.connected })
        await first.emit(.partial("open the"))
        await first.emit(.error(.transcriber, "hiccup"))
        await first.end()
        #expect(await eventually { await !ears.isMicSocketOpen })
        #expect(await ears.isListening, "a dropped socket doesn't end the open mic")
        #expect(await !ears.hasPendingSpeech)
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        // The new socket has opened and said so before the stop, so the stream's end can't race its `.started`.
        #expect(await eventually { recorder.starts == 2 })
        await ears.stopListening(flush: false)
        let all = await collector.value
        #expect(all == [.started, .partial("open the"), .error(.transcriber, "hiccup"), .partial(""), .started],
                "the lost words' partial goes")
    }

    @Test func aRejectedKeyEndsListeningAndClosesTheMicrophone() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.error(.quotaExceeded, "no credits"))
        var all: [TranscriptEvent] = []
        for await event in events { all.append(event) }
        #expect(all == [.started, .error(.quotaExceeded, "no credits")])
        #expect(await !mic.isOpen)
        #expect(await !ears.isListening)
    }

    @Test func aFailedConnectEndsListeningOnlyWhenTheUserMustAct() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setConnectError(ScribeErrorKind.auth.userError(detail: "HTTP 401")) }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        var all: [TranscriptEvent] = []
        for await event in events { all.append(event) }
        #expect(all.count == 1)
        if case .error(let kind, _)? = all.first { #expect(kind == .auth) } else { Issue.record("no error") }
        #expect(await !mic.isOpen)

        // No network: reported, and the microphone stays open for the next try after a pause.
        let offline = FakeAudioSource()
        let clock = ManualClock()
        let failing = SessionFactory { await $0.setConnectError(ScribeErrorKind.connection.userError()) }
        let ears2 = makeEars(failing, mic: offline, clock: clock)
        let stream = try await ears2.listen()
        let collector = collect(stream)
        await offline.feed(loud)
        // Done with once the failure is reported and the back-off set: only then does the clock move.
        #expect(await eventually { await ears2.chunksHandled == 1 })
        await offline.feed(loud)
        #expect(await eventually { await ears2.chunksHandled == 2 })
        #expect(failing.sessions.count == 1, "backing off: no new socket for every chunk")
        clock.advance(.seconds(2))
        await offline.feed(loud)
        #expect(await eventually { failing.sessions.count == 2 })
        // The socket is counted before it connects: stopping waits until its failure too is reported.
        #expect(await eventually { await ears2.chunksHandled == 3 })
        #expect(await offline.isOpen)
        await ears2.stopListening(flush: false)
        let errors = await collector.value
        #expect(errors == [.error(.connection, "\(ScribeErrorKind.connection.userError())"),
                           .error(.connection, "\(ScribeErrorKind.connection.userError())")])
    }

    @Test func aConfidentTurnIsCommittedAfterLocalSilence() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("Open Safari."))
        await session.emit(.turn(0.84))
        try await Task.sleep(for: .milliseconds(500))
        #expect(await session.commits == 0, "the user is still talking")
        let stopped = ContinuousClock.now
        await mic.signal(.speechStopped(at: stopped))
        #expect(await eventually { await session.commits == 1 })
        let at = try #require(await session.commitTimes.first)
        #expect(at - stopped >= .milliseconds(350) && at - stopped < Starved.hang,
                "360 ms of local silence")
        #expect(await ears.stats.clientCommits == 1)
        // Scribe answers; the next segment starts afresh.
        await session.emit(.committed("Open Safari."))
        try await Task.sleep(for: .milliseconds(600))
        #expect(await session.commits == 1)
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    /// "Open Notes … and make a new note": what sounds finished may only be a pause to think, and push to talk's first
    /// commit is the whole request. Scribe's own end of turn, or its silence, ends it. The others commit early as before.
    @Test func onlyPushToTalkLeavesTheEndToScribe() async throws {
        for purpose in [ListenPurpose.request, .openMic, .dictation] {
            let mic = FakeAudioSource()
            let factory = SessionFactory()
            let ears = makeEars(factory, mic: mic)
            let events = try await ears.listen(purpose: purpose)
            await mic.signal(.gateOpened)
            await mic.signal(.speechStarted(at: .now))
            await mic.feed(loud)
            let session = try #require(factory.sessions.first)
            #expect(await eventually { await session.connected })
            await session.emit(.partial("Open Notes."))
            await session.emit(.turn(0.97))
            #expect(await eventually { await ears.hasPendingSpeech })
            await mic.signal(.speechStopped(at: .now))
            if purpose == .request {
                try await Task.sleep(for: .milliseconds(1500))
                #expect(await session.commits == 0)
            } else {
                #expect(await eventually { await session.commits == 1 }, "\(purpose)")
            }
            await ears.stopListening(flush: false)
            withExtendedLifetime(events) {}
        }
    }

    @Test func speechAgainOrAnUnfinishedClauseIsNotCommitted() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await mic.signal(.speechStopped(at: .now))
        await session.emit(.partial("Email John at"))
        await session.emit(.turn(0.6))
        try await Task.sleep(for: .milliseconds(600))
        #expect(await session.commits == 0, "an unfinished clause stays below 0.8")
        // Give the runner `Starved.lag` of headroom before the commit deadline so `.speechStarted` beats it under load,
        // then wait past that deadline to prove speech-start (not the extended deadline) prevented the commit.
        #expect(await eventually { await ears.chunksHandled == 1 })
        let later = ContinuousClock.now + Starved.lag
        await mic.signal(.speechStopped(at: later))
        await mic.signal(.gateOpened)
        #expect(await eventually { await ears.micActivity == .streaming })
        await session.emit(.partial("Open Notes and make an"))
        await session.emit(.turn(0.81))
        try await Task.sleep(for: .milliseconds(100))
        await mic.signal(.speechStarted(at: .now))
        try await Task.sleep(until: later + .milliseconds(600), clock: .continuous)
        #expect(await session.commits == 0, "the user carried on: no cut mid-sentence")
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func theComputersOwnWordsOnTheMicAreDropped() async throws {
        let mic = FakeAudioSource()
        let computer = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, computer: computer)
        try await ears.overhear(enabled: true)
        await computer.feed(loud)
        let heard = try #require(await eventually { factory.sessions.count == 1 } ? factory.sessions[0] : nil)
        #expect(await eventually { await heard.connected })
        await heard.emit(.committed("Welcome back to the channel. Don't forget to subscribe and stop by the shop."))
        #expect(await eventually { await ears.recentTranscript() != nil })

        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.feed(loud)
        let spoken = try #require(await eventually { factory.sessions.count == 2 } ? factory.sessions[1] : nil)
        #expect(await eventually { await spoken.connected })
        await spoken.emit(.partial("welcome back to the channel"))
        await spoken.emit(.committed("Welcome back to the channel."))
        await spoken.emit(.committed("Stop."))
        await spoken.emit(.committed("Pause this video."))
        #expect(await eventually { await ears.stats.echoesDropped == 1 })
        #expect(await eventually { recorder.all.last == .committed("Pause this video.") })
        await ears.stopListening(flush: false)
        try await ears.overhear(enabled: false)
        #expect(await collector.value == [.started, .partial("welcome back to the channel"), .partial(""),
                                          .committed("Stop."), .committed("Pause this video.")],
                "a stop is never taken for echo, and talking over the video gets through")
    }

    /// What the microphone hears of a sentence the computer has just said, `inRoom` or on headphones.
    private func echo(_ purpose: ListenPurpose, inRoom: Bool) async throws -> [TranscriptEvent] {
        let mic = RoomAudioSource(inRoom: inRoom)
        let computer = FakeAudioSource()
        let factory = SessionFactory()
        let ears = Ears(microphone: mic, computer: computer, makeSession: factory.make)
        try await ears.overhear(enabled: true)
        await computer.feed(loud)
        #expect(await eventually { factory.sessions.count == 1 })
        let heard = try #require(factory.sessions.first)
        #expect(await eventually { await heard.connected })
        await heard.emit(.committed("Can we meet on Thursday at three?"))
        #expect(await eventually { await ears.recentTranscript() != nil })
        let recorder = Recorder()
        let collector = collect(try await ears.listen(purpose: purpose), into: recorder)
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        let spoken = try #require(factory.sessions.last)
        #expect(await eventually { await spoken.connected })
        await spoken.emit(.partial("can we meet"))
        await spoken.emit(.committed("Can we meet on Thursday at three?"))
        await spoken.emit(.committed("Yes, that works."))
        await spoken.emit(.partial("last"))
        #expect(await eventually { recorder.all.last == .partial("last") })
        await ears.stopListening(flush: false)
        try await ears.overhear(enabled: false)
        return await collector.value.filter { $0 != .started && $0 != .partial("can we meet") && $0 != .partial("last") }
    }

    /// Repeating to a text field what was just said in a call, on headphones: the microphone can't have heard the computer.
    @Test func onHeadphonesWhatTheUserPressedAKeyToSayIsNeverAnEcho() async throws {
        let question = TranscriptEvent.committed("Can we meet on Thursday at three?")
        let answer = TranscriptEvent.committed("Yes, that works.")
        for purpose in [ListenPurpose.dictation, .request] {
            #expect(try await echo(purpose, inRoom: false) == [question, answer])
            #expect(try await echo(purpose, inRoom: true) == [.echo("Can we meet on Thursday at three?"), answer], "and it is said")
        }
        // The open mic hears whatever is in the room, and a USB or Bluetooth output may be a speaker in it.
        #expect(try await echo(.openMic, inRoom: false) == [.partial(""), answer])
    }

    /// Words said with a key pressed that the socket took with it: push to talk and Dictate hear that some are missing.
    @Test func wordsLostWithTheSocketAreSaidWhenTheyWereAskedFor() async throws {
        for purpose in [ListenPurpose.request, .dictation, .openMic] {
            let mic = FakeAudioSource()
            let factory = SessionFactory()
            let ears = makeEars(factory, mic: mic)
            let collector = collect(try await ears.listen(purpose: purpose))
            await mic.feed(loud)
            let session = try #require(factory.sessions.first)
            #expect(await eventually { await session.connected })
            await session.emit(.partial("but keep"))
            #expect(await eventually { await ears.hasPendingSpeech })
            await session.end()
            #expect(await eventually { await !ears.hasPendingSpeech })
            await ears.stopListening(flush: false)
            let lost: TranscriptEvent = purpose.isAsked ? .missed(.connection) : .partial("")
            #expect(await collector.value == [.started, .partial("but keep"), lost], "\(purpose)")
        }
    }

    /// The same for speech of which no word had shown. The open mic hears the room, and says nothing of it.
    @Test func speechThatShowedNothingIsMissedWhenItWasAskedFor() async throws {
        for purpose in [ListenPurpose.request, .dictation, .openMic] {
            for loss in ["dropped", "refused by an error", "never answered", "silence"] {
                let mic = FakeAudioSource()
                let factory = SessionFactory()
                let ears = makeEars(factory, mic: mic)
                await ears.setFlushTimeout(.milliseconds(100))
                let collector = collect(try await ears.listen(purpose: purpose))
                await mic.signal(.gateOpened)
                if loss != "silence" { await mic.signal(.speechStarted(at: .now)) }
                await mic.feed(loud)
                let session = try #require(factory.sessions.first)
                #expect(await eventually { await session.sent.count == 1 })
                // The voice comes by a stream of its own.
                if loss != "silence" { #expect(await eventually { await ears.hearsVoice }) }
                if loss == "dropped" { await session.end() }
                if loss == "refused by an error" { await session.emit(.error(.queueOverflow, "")) }
                if loss == "dropped" || (loss == "refused by an error" && purpose.isAsked) {
                    #expect(await eventually { await !ears.isMicSocketOpen })
                }
                await ears.stopListening()
                let missed = await collector.value.filter { if case .missed = $0 { true } else { false } }
                let kinds: [String: ScribeErrorKind] = ["dropped": .connection, "refused by an error": .queueOverflow]
                #expect(missed == (purpose.isAsked && loss != "silence" ? [.missed(kinds[loss])] : []), "\(purpose), \(loss)")
            }
        }
    }

    /// The key is refused, or the quota is used up, in the middle of what is said: that ends listening, and takes it along.
    @Test(arguments: [ListenPurpose.request, .dictation, .openMic]) func whatAFinalErrorTakesIsMissedToo(_ purpose: ListenPurpose) async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let collector = collect(try await ears.listen(purpose: purpose))
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.sent.count == 1 })
        #expect(await eventually { await ears.hearsVoice })
        await session.emit(.error(.quotaExceeded, ""))
        #expect(await collector.value == [.started, .error(.quotaExceeded, "")] + (purpose.isAsked ? [.missed(.quotaExceeded)] : []))
    }

    /// The first of two answers comes, and with it the connection goes: nobody waits for the second.
    @Test func aConnectionThatGoesBetweenTwoAnswersIsNotWaitedFor() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await ears.setFlushTimeout(Starved.patience)
        let collector = collect(try await ears.listen(purpose: .request))
        let start = ContinuousClock.now - .seconds(4)
        await mic.signal(.speechStarted(at: start))
        await mic.signal(.speechStopped(at: start + .seconds(1)))
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.sent.count == 1 })
        await session.emit(.partial("delete the old drafts"))
        #expect(await eventually { await ears.hasPendingSpeech })
        await mic.signal(.speechStarted(at: start + .seconds(3)))
        try await Task.sleep(for: .milliseconds(20))
        let stopping = Task { await ears.stopListening() }
        #expect(await eventually { await session.commits == 1 })
        let asked = ContinuousClock.now
        await session.emit(.committed("Delete the old drafts."))
        await session.end()
        await stopping.value
        #expect(ContinuousClock.now - asked < Starved.hang)
        #expect(await collector.value.suffix(2) == [.committedPart("Delete the old drafts."), .missed(.connection)])
    }

    /// A chair creaks while the user thinks with the key held. Scribe is asked before the socket idles out: it heard no
    /// words, so none are missing.
    @Test(arguments: [true, false]) func anIdleSocketIsAskedAboutSpeechThatShowedNothing(_ answers: Bool) async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        await ears.setIdleSocketTimeout(.milliseconds(100))
        let collector = collect(try await ears.listen(purpose: .request))
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.sent.count == 1 })
        #expect(await eventually { await ears.hearsVoice })
        await mic.signal(.speechStopped(at: .now))
        #expect(await eventually { await !ears.hearsVoice })
        clock.advance(.milliseconds(200))
        #expect(await eventually { await session.commits == 1 })
        if answers { await session.emit(.error(.insufficientAudioActivity, "")) }
        #expect(await eventually { await session.closed })
        await ears.stopListening(flush: false)
        #expect(await collector.value.last == (answers ? .error(.insufficientAudioActivity, "") : .missed(nil)))
    }

    /// The connection goes in the pause after a text, and the user goes on at once: nothing was cut, so a request or a
    /// dictation hears them. The open mic waits for the next utterance, as ever.
    @Test func whatIsSaidAfterASocketThatWentInSilenceIsHeard() async throws {
        for purpose in [ListenPurpose.request, .dictation, .openMic] {
            let mic = FakeAudioSource()
            let factory = SessionFactory()
            let ears = makeEars(factory, mic: mic)
            let collector = collect(try await ears.listen(purpose: purpose))
            await mic.signal(.gateOpened)
            await mic.signal(.speechStarted(at: .now))
            await mic.feed(loud)
            let first = try #require(factory.sessions.first)
            #expect(await eventually { await first.sent.count == 1 })
            #expect(await eventually { await ears.hearsVoice })
            await mic.signal(.speechStopped(at: .now))
            #expect(await eventually { await !ears.hearsVoice })
            await first.emit(.committed("Open Notes."))
            #expect(await eventually { await ears.stats.connects == 1 })
            await first.end()
            #expect(await eventually { await !ears.isMicSocketOpen })
            for _ in 0..<10 { await mic.feed(silent) }
            await mic.signal(.speechStarted(at: .now))
            let word = Data(repeating: 7, count: 1280)
            await mic.feed(word)
            #expect(await eventually { await ears.chunksHandled == 12 })
            #expect(factory.sessions.count == (purpose.isAsked ? 2 : 1), "\(purpose)")
            if purpose.isAsked { #expect(await factory.sessions[1].sent.contains(word)) }
            await ears.stopListening(flush: false)
            #expect(await !collector.value.contains { if case .missed = $0 { true } else { false } })
        }
    }

    /// Talk let go after a pause: audio went out since the last commit, but no speech was in it, or too little for a commit.
    /// Scribe says so, and nothing more is waited for.
    @Test(arguments: [ScribeErrorKind.insufficientAudioActivity, .commitThrottled])
    func lettingGoAfterSilenceDoesNotWaitForWords(_ answer: ScribeErrorKind) async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await ears.setFlushTimeout(Starved.patience)
        let collector = collect(try await ears.listen(purpose: .request))
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.committed("Open Notes."))
        #expect(await eventually { await session.sent.count == 1 })
        await mic.feed(silent)
        #expect(await eventually { await session.sent.count == 2 })
        let stopping = Task { await ears.stopListening() }
        #expect(await eventually { await session.commits == 1 })
        let asked = ContinuousClock.now
        await session.emit(.error(answer, ""))
        await stopping.value
        #expect(ContinuousClock.now - asked < Starved.hang)
        #expect(await collector.value == [.started, .committed("Open Notes."), .error(answer, "")])
    }

    @Test func aSourceThatRunsOutCommitsItsLastWordsAndEnds() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setCommitAnswer("open notes") }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("open no"))
        #expect(await eventually { await ears.hasPendingSpeech })
        await mic.runOut()
        var all: [TranscriptEvent] = []
        for await event in events { all.append(event) }
        #expect(all == [.started, .partial("open no"), .committed("open notes")])
        #expect(await !ears.isListening)
    }

    @Test func activityFollowsTheGate() async throws {
        let mic = FakeAudioSource()
        let ears = makeEars(SessionFactory(), mic: mic)
        var states = ears.activity.makeAsyncIterator()
        let events = try await ears.listen()
        #expect(await states.next() == .armed)
        await mic.signal(.gateOpened)
        #expect(await states.next() == .streaming)
        await mic.signal(.gateClosed)
        #expect(await states.next() == .armed)
        await ears.stopListening(flush: false)
        #expect(await states.next() == .off)
        withExtendedLifetime(events) {}
    }

    @Test func deniedMicrophoneThrowsPermission() async {
        let mic = FakeAudioSource()
        await mic.setFailure(.permission("Microphone"))
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await #expect(throws: SuperdiveError.permission("Microphone")) { _ = try await ears.listen() }
        #expect(await factory.sessions.asyncAllSatisfy { session in let connected = await session.connected; let closed = await session.closed; return !connected && closed })
    }

    @Test func aMissingKeyFailsBeforeTheMicrophoneOpens() async {
        let mic = FakeAudioSource()
        let ears = makeEars(SessionFactory(failure: .missingKey("ElevenLabs")), mic: mic)
        await #expect(throws: SuperdiveError.missingKey("ElevenLabs")) { _ = try await ears.listen() }
        #expect(await mic.starts == 0)
    }

    @Test func listeningAgainReplacesTheFirstSession() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let first = try await ears.listen()
        let second = try await ears.listen()
        var drained: [TranscriptEvent] = []
        for await event in first { drained.append(event) }
        #expect(drained.isEmpty)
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
        #expect(await factory.sessions.asyncAllSatisfy { session in let connected = await session.connected; let closed = await session.closed; return !connected && closed }, "no socket for a stopped listen")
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

    @Test func aStopWhileListenClosesTheSessionItReplacesCancelsThatListen() async throws {
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let first = try await ears.listen()
        let old = try #require(factory.sessions.first)
        await old.setCloseGate(gate)
        // Talk again replaces the session; mute (or the screen locking) comes while its socket is still closing.
        let second = Task { try await ears.listen() }
        #expect(await eventually { await gate.isWaiting })
        await ears.stopListening(flush: false)
        await gate.open()
        await #expect(throws: CancellationError.self) { _ = try await second.value }
        #expect(await !mic.isOpen, "the stopped listen leaves the microphone closed")
        #expect(await !ears.isListening)
        #expect(factory.sessions.count == 1, "and makes no socket")
        withExtendedLifetime(first) {}
    }

    @Test func aConnectThatFinishesAfterAStopIsClosed() async throws {
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory { await $0.setConnectGate(gate) }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        #expect(await eventually { await gate.isWaiting })
        // Stop while Scribe connects; then the connection opens.
        await ears.stopListening(flush: false)
        #expect(await !mic.isOpen)
        await gate.open()
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.closed })
        withExtendedLifetime(events) {}
    }

    @Test func stopAndSendCommitsAudioSentBeforeAnyPartial() async throws {
        // "Open Safari", then Talk again (or the meter) before Scribe has shown a word: the audio is committed anyway.
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory {
            await $0.setConnectGate(gate)
            await $0.setCommitAnswer("open safari")
        }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let collector = collect(events)
        for _ in 0..<10 { await mic.feed(loud) }
        #expect(await eventually { await gate.isWaiting })
        let stopping = Task { await ears.stopListening(flush: true) }
        #expect(await eventually { await !ears.isListening })
        await gate.open()
        await stopping.value
        let session = try #require(factory.sessions.first)
        #expect(await session.sent.count == 10)
        #expect(await session.commits == 1, "no partial yet, but audio no commit answered")
        #expect(await collector.value == [.started, .committed("open safari")])
    }

    @Test func aFlushingStopOvertakenByANewListenLeavesTheNewSessionAlone() async throws {
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let first = try await ears.listen()
        let old = try #require(factory.sessions.first)
        await old.setConnectGate(gate)
        await mic.feed(loud)
        #expect(await eventually { await gate.isWaiting })
        // Talk again while Scribe still connects, then Talk once more before that stop is done.
        let flushing = Task { await ears.stopListening(flush: true) }
        #expect(await eventually { await !ears.isListening })
        let second = try await ears.listen()
        #expect(factory.sessions.count == 2)
        let fresh = factory.sessions[1]
        await gate.open()
        await flushing.value
        #expect(await old.closed, "the old socket is closed by whoever ended its session")
        #expect(await !fresh.closed, "the newer listen's socket is left alone")
        #expect(await ears.isListening)
        await mic.feed(loud)
        #expect(await eventually { await fresh.sent.count == 1 }, "and its first words go out")
        await ears.stopListening(flush: false)
        withExtendedLifetime((first, second)) {}
    }

    @Test func aStopWaitingForItsFlushEndsWhenANewListenReplacesIt() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        await ears.setFlushTimeout(.seconds(30))
        let first = try await ears.listen()
        await mic.feed(loud)
        let old = try #require(factory.sessions.first)
        #expect(await eventually { await old.connected })
        await old.emit(.partial("never committed"))
        #expect(await eventually { await ears.hasPendingSpeech })
        let returned = Flag()
        Task {
            await ears.stopListening(flush: true)
            returned.set()
        }
        #expect(await eventually { await old.commits == 1 })
        let second = try await ears.listen()
        #expect(await eventually { returned.isSet }, "the old stop returns, not after its flush timeout (or never)")
        #expect(await old.closed)
        #expect(await !factory.sessions[1].closed)
        #expect(await ears.isListening)
        await ears.stopListening(flush: false)
        withExtendedLifetime((first, second)) {}
    }

    @Test func discardDropsTheWordsInFlightAndKeepsListening() async throws {
        // Stop during a task with the open mic: what is being said never runs, and the mic stays open.
        let mic = FakeAudioSource()
        let factory = SessionFactory { await $0.setCommitAnswer("and delete the originals") }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.sent.count == 1 })
        await first.emit(.partial("and delete the"))
        #expect(await eventually { await ears.hasPendingSpeech })
        await ears.discardPending()
        #expect(await first.closed)
        #expect(await first.commits == 0, "closed without a commit")
        #expect(await ears.isListening)
        #expect(await mic.isOpen)
        // The rest of that stretch is dropped too, its end and the gate's hang included.
        await mic.feed(loud)
        await mic.signal(.speechStopped(at: .now))
        await mic.feed(silent)
        try await Task.sleep(for: .milliseconds(30))
        #expect(factory.sessions.count == 1)
        // New speech opens another socket.
        #expect(await eventually { await !ears.hearsVoice })
        await mic.signal(.speechStarted(at: .now))
        #expect(await eventually { await ears.hearsVoice })
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        #expect(await eventually { await factory.sessions[1].sent.count == 1 })
        #expect(await eventually { recorder.starts == 2 })
        await ears.stopListening(flush: false)
        #expect(await collector.value == [.started, .partial("and delete the"), .partial(""), .started])
    }

    @Test func discardWithNothingInFlightKeepsTheSocket() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.sent.count == 1 })
        await session.emit(.committed("Stop."))
        #expect(await eventually { await !ears.hasPendingSpeech })
        try await Task.sleep(for: .milliseconds(20))
        await ears.discardPending()
        #expect(await !session.closed, "a spoken stop's socket stays ready for the next words")
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func discardWhileTheSocketOpensDropsTheChunkWaitingOnIt() async throws {
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory { await $0.setConnectGate(gate) }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.feed(loud)
        #expect(await eventually { await gate.isWaiting })
        await ears.discardPending()
        await gate.open()
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        try await Task.sleep(for: .milliseconds(30))
        #expect(await session.sent.isEmpty, "the words said before Stop never go out")
        await mic.feed(loud)
        #expect(await eventually { await session.sent.count == 1 }, "the socket stays for what comes next")
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func discardDropsWordsQueuedBehindAConnectingSocketWhateverTheGateDidSince() async throws {
        // Stop pressed while a slow connect holds the words said before it, then the gate closes (or speech stops) on
        // the separate voice stream before the connect finishes: none of those words may go out after Stop.
        for stopWhileOpen in [false, true] {
            let mic = FakeAudioSource()
            let gate = Gate()
            let factory = SessionFactory { await $0.setConnectGate(gate) }
            let ears = makeEars(factory, mic: mic)
            let events = try await ears.listen()
            await mic.signal(.gateOpened)
            await mic.signal(.speechStarted(at: .now))
            for _ in 0..<3 { await mic.feed(loud) }
            #expect(await eventually { await gate.isWaiting })
            if stopWhileOpen {
                await ears.discardPending()
                await mic.signal(.speechStopped(at: .now))
                await mic.signal(.gateClosed)
            } else {
                await mic.signal(.speechStopped(at: .now))
                await mic.signal(.gateClosed)
                try await Task.sleep(for: .milliseconds(20)) // the voice stream is ahead of the chunks
                await ears.discardPending()
            }
            try await Task.sleep(for: .milliseconds(20))
            await gate.open()
            let session = try #require(factory.sessions.first)
            #expect(await eventually { await session.connected })
            try await Task.sleep(for: .milliseconds(50))
            #expect(await session.sent.isEmpty, "\(stopWhileOpen): the words said before Stop never go out")
            // The next utterance is the user's again.
            await mic.signal(.gateOpened)
            await mic.signal(.speechStarted(at: .now))
            await mic.feed(loud)
            #expect(await eventually { await session.sent.count == 1 })
            await ears.stopListening(flush: false)
            withExtendedLifetime(events) {}
        }
    }

    @Test func aSocketLostMidUtteranceDropsTheRestOfThatUtterance() async throws {
        // "Don't send it": the socket drops after "Don't". The rest of the stretch must not commit as "send it".
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.sent.count == 1 })
        await first.emit(.partial("Don't"))
        await first.end()
        #expect(await eventually { await !ears.isMicSocketOpen })
        await mic.feed(loud)
        await mic.feed(loud)
        await mic.signal(.speechStopped(at: .now))
        for _ in 0..<10 { await mic.feed(silent) } // a short pause (0.4 s) inside the same utterance
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await eventually { await ears.chunksHandled == 14 })
        #expect(factory.sessions.count == 1, "no new socket for the rest of the utterance")
        // After the gate's hang the next utterance is whole: it opens a new socket.
        await mic.signal(.speechStopped(at: .now))
        await mic.signal(.gateClosed)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        #expect(await eventually { await factory.sessions[1].sent.count == 1 })
        #expect(await eventually { recorder.starts == 2 })
        await ears.stopListening(flush: false)
        #expect(await collector.value == [.started, .partial("Don't"), .partial(""), .started])
    }

    @Test func aChunkLostToAFailedConnectDropsTheRestOfItsUtterance() async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        // The spare fails to connect: the utterance's first chunk is lost.
        let spare = try #require(factory.sessions.first)
        await spare.setConnectError(ScribeErrorKind.connection.userError())
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        // The chunk is done with once the failure is reported and the back-off set: only then does the clock move.
        #expect(await eventually { await ears.chunksHandled == 1 })
        #expect(await eventually { recorder.all.first == .error(.connection, "\(ScribeErrorKind.connection.userError())") })
        #expect(await ears.stats.connects == 0 && factory.sessions.count == 1)
        clock.advance(.milliseconds(1100)) // past the back-off
        await mic.feed(loud)
        await mic.feed(loud)
        #expect(await eventually { await ears.chunksHandled == 3 })
        #expect(factory.sessions.count == 1, "the rest of the utterance doesn't open a socket of its own")
        // The next utterance starts while still backing off: its first chunk is lost, so all of it is.
        clock.advance(.milliseconds(-1000))
        await mic.signal(.speechStopped(at: .now))
        await mic.signal(.gateClosed)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await eventually { await ears.chunksHandled == 4 })
        clock.advance(.milliseconds(1000))
        await mic.feed(loud)
        #expect(await eventually { await ears.chunksHandled == 5 })
        #expect(factory.sessions.count == 1, "an utterance begun while backing off doesn't connect halfway through")
        await mic.signal(.speechStopped(at: .now))
        await mic.signal(.gateClosed)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        try #require(await eventually { factory.sessions.count == 2 })
        let second = factory.sessions[1]
        #expect(await eventually { await second.sent.count == 1 }, "the next utterance goes out whole")
        #expect(await eventually { recorder.starts == 1 })
        await ears.stopListening(flush: false)
        let all = await collector.value
        #expect(all.first == .error(.connection, "\(ScribeErrorKind.connection.userError())"))
        #expect(all.last == .started)
    }

    @Test func aSocketThatReconnectsByItselfIsTreatedAsLost() async throws {
        // "Don't send it": a blip after "Don't", and `ScribeSession` reconnects in place (another `.started`). The new
        // connection must not hear "send it" on its own.
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.sent.count == 1 })
        await first.emit(.partial("Don't"))
        #expect(await eventually { await ears.hasPendingSpeech })
        await first.emit(.started)
        #expect(await eventually { await first.closed }, "the reconnected socket goes")
        #expect(await !ears.hasPendingSpeech, "the words it showed are lost with it")
        await mic.feed(loud)
        await mic.feed(loud)
        #expect(await eventually { await ears.chunksHandled == 3 })
        #expect(await first.sent.count == 1)
        #expect(factory.sessions.count == 1, "the rest of the utterance goes nowhere")
        // The next utterance opens a fresh socket.
        await mic.signal(.speechStopped(at: .now))
        await mic.signal(.gateClosed)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        #expect(await eventually { await factory.sessions[1].sent.count == 1 })
        #expect(await eventually { recorder.starts == 2 })
        await ears.stopListening(flush: false)
        #expect(await collector.value == [.started, .partial("Don't"), .partial(""), .started],
                "the in-place reconnect's own `.started` isn't passed on")
    }

    @Test func speechHoldingTheGateOpenCantKeepTheMicDeafAfterALostSocket() async throws {
        // A podcast keeps the gate open with short pauses, and the socket couldn't open. Its talk is dropped for a
        // while, but not for good: a "stop" said later still goes out.
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        let spare = try #require(factory.sessions.first)
        await spare.setConnectError(ScribeErrorKind.connection.userError())
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await eventually { recorder.all.count == 1 }, "the failed connect is reported")
        clock.advance(.seconds(120)) // long past the back-off
        func talk(_ chunks: Int, _ chunk: Data = loud) async { for _ in 0..<chunks { await mic.feed(chunk) } }
        // 1 s of talk after each 0.4 s pause: one utterance as far as the pauses go.
        for _ in 0..<3 {
            await mic.signal(.speechStopped(at: .now))
            await talk(10, silent)
            await mic.signal(.speechStarted(at: .now))
            await talk(25)
        }
        #expect(await eventually { await ears.chunksHandled == 106 })
        #expect(factory.sessions.count == 1, "what was being said when the socket was lost is dropped")
        // On past 5 s: what comes now is no longer that utterance.
        await mic.signal(.speechStopped(at: .now))
        await talk(10, silent)
        await mic.signal(.speechStarted(at: .now))
        await talk(25)
        #expect(await eventually { factory.sessions.count == 2 }, "a socket opens again with the gate still open")
        let second = factory.sessions[1]
        #expect(await eventually { await second.connected })
        let stop = Data(repeating: 7, count: 1280)
        await mic.signal(.speechStopped(at: .now))
        await talk(8, silent)
        await mic.signal(.speechStarted(at: .now))
        await talk(1, stop)
        #expect(await eventually { await second.sent.contains(stop) }, "the user's \"stop\" goes out")
        await ears.stopListening(flush: false)
        withExtendedLifetime(collector) {}
    }

    @Test func aLongPauseEndsWhatTheLostSocketWasHearing() async throws {
        // The gate stays open through a 1.4 s pause (its hang is 2 s), but Scribe would have ended the turn there: the
        // speech after it is a new utterance, and goes out on a new socket.
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.sent.count == 1 })
        await first.end()
        #expect(await eventually { await !ears.isMicSocketOpen })
        await mic.signal(.speechStopped(at: .now))
        for _ in 0..<35 { await mic.feed(silent) }
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        #expect(await eventually { await factory.sessions[1].sent.count == 1 }, "only the new utterance")
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func aKeyRemovedWhileListeningEndsItWithoutANetworkNotice() async throws {
        // The open mic runs on; the key is deleted in Setup, then the user speaks: the next socket can't be made.
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        let collector = collect(events)
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.connected })
        await first.end()
        #expect(await eventually { await !ears.isMicSocketOpen })
        factory.failFromNow(.missingKey("ElevenLabs"))
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        #expect(await collector.value == [.started], "no \"Can't reach ElevenLabs\" for a missing key")
        #expect(await ears.listenFailure == .missingKey("ElevenLabs"), "the app is told why")
        #expect(await !ears.isListening)
        #expect(await !mic.isOpen)
        // A new session starts clean.
        _ = try? await ears.listen()
        #expect(await ears.listenFailure == nil)
    }

    @Test func theIndicatorSaysStreamingUntilQueuedSpeechHasGoneOut() async throws {
        // A slow network: the gate closes while what it passed still waits for the socket.
        let mic = FakeAudioSource()
        let gate = Gate()
        let factory = SessionFactory { await $0.setConnectGate(gate) }
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        #expect(await ears.micActivity == .armed)
        await mic.signal(.gateOpened)
        await mic.signal(.speechStarted(at: .now))
        for _ in 0..<5 { await mic.feed(loud) }
        #expect(await eventually { await gate.isWaiting })
        await mic.signal(.speechStopped(at: .now))
        await mic.signal(.gateClosed)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await ears.micActivity == .streaming, "the speech waiting to go out is still to be sent")
        await gate.open()
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.sent.count == 5 })
        #expect(await eventually { await ears.micActivity == .armed }, "nothing left to send")
        await ears.stopListening(flush: false)
        #expect(await ears.micActivity == .off)
        withExtendedLifetime(events) {}
    }

    @Test func theRealMicrophoneIsGated() {
        #expect(MicrophoneSource().isGated, "the open mic sends only speech")
        #expect(!MicrophoneSource(gate: nil).isGated)
        let ears = Ears.live()
        #expect((ears.microphoneSource as? MicrophoneSource)?.isGated == true)
    }

    @Test func theSocketIsHeldTwelveSecondsAfterTheLastChunk() async {
        let ears = makeEars(SessionFactory())
        #expect(await ears.idleSocketTimeout == .seconds(12), "under Scribe's 15 s cut-off")
    }

    @Test func anIdleCloseCommitsWordsStillShowingFirst() async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        await ears.setIdleSocketTimeout(.milliseconds(100))
        let events = try await ears.listen()
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("open the"))
        // The socket idles out only once the words are showing.
        #expect(await eventually { await ears.hasPendingSpeech })
        clock.advance(.milliseconds(200))
        #expect(await eventually { await session.commits == 1 }, "the words showing are committed before the close")
        #expect(await !session.closed)
        await session.emit(.committed("Open the."))
        // The next look comes 1.5 s after the commit.
        #expect(await eventually { await session.closed })
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func anIdleCommitScribeNeverAnswersTakesTheWordsShowingWithTheSocket() async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        await ears.setIdleSocketTimeout(.milliseconds(100))
        let events = try await ears.listen()
        let collector = collect(events)
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("open the"))
        #expect(await eventually { await ears.hasPendingSpeech })
        clock.advance(.milliseconds(200))
        #expect(await eventually { await session.commits == 1 })
        // No answer: the socket closes, and the words showing go with it (push to talk's silence check waits for them).
        #expect(await eventually { await session.closed })
        #expect(await !ears.hasPendingSpeech)
        await ears.stopListening(flush: false)
        #expect(await collector.value == [.started, .partial("open the"), .partial("")])
    }

    @Test func anEmptyCommitLeavesTheWordsShowingForTheIdleCloseToTake() async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic, clock: clock)
        await ears.setIdleSocketTimeout(.milliseconds(100))
        let events = try await ears.listen()
        let recorder = Recorder()
        let collector = collect(events, into: recorder)
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("open the"))
        await session.emit(.committed(""))
        #expect(await eventually { recorder.all.contains(.committed("")) })
        #expect(await ears.hasPendingSpeech, "the listener still shows the words")
        clock.advance(.milliseconds(200))
        #expect(await eventually { await session.closed })
        await ears.stopListening(flush: false)
        // Push to talk's silence check waits for words showing: left showing, it would keep the mic open for good.
        #expect(await collector.value == [.started, .partial("open the"), .committed(""), .partial("")])
    }

    @Test func aFailingConnectWaitsLongerEachTime() async throws {
        let mic = FakeAudioSource()
        let clock = ManualClock()
        let factory = SessionFactory { await $0.setConnectError(ScribeErrorKind.connection.userError()) }
        let ears = makeEars(factory, mic: mic, clock: clock)
        let events = try await ears.listen()
        var errors = events.makeAsyncIterator()
        await mic.feed(loud)
        _ = await errors.next() // the first try failed
        // The clock moves only once the back-off is set: the chunk is done with after that.
        #expect(await eventually { await ears.chunksHandled == 1 })
        clock.advance(.milliseconds(1100))
        await mic.feed(loud)
        _ = await errors.next()
        #expect(factory.sessions.count == 2, "tried again 1 s after the first failure")
        #expect(await eventually { await ears.chunksHandled == 2 })
        clock.advance(.milliseconds(1100))
        await mic.feed(loud)
        #expect(await eventually { await ears.chunksHandled == 3 })
        #expect(factory.sessions.count == 2, "the second failure waits 2 s")
        clock.advance(.milliseconds(1000))
        await mic.feed(loud)
        _ = await errors.next()
        #expect(factory.sessions.count == 3)
        await ears.stopListening(flush: false)
    }

    @Test func scribesOwnCommitCancelsTheClientCommit() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected })
        await session.emit(.partial("Open Safari."))
        await session.emit(.turn(0.84))
        // Scribe commits on its own before the client would, a while after the voice stopped: here `Starved.lag` later, so
        // that a starved runner is in time too.
        let stopped = ContinuousClock.now + Starved.lag
        await mic.signal(.speechStopped(at: stopped))
        await session.emit(.committed("Open Safari."))
        try await Task.sleep(until: stopped + .milliseconds(700), clock: .continuous)
        #expect(await session.commits == 0, "nothing left to commit")
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
    }

    @Test func aDroppedSocketCancelsTheClientCommit() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen()
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(loud)
        let first = try #require(factory.sessions.first)
        #expect(await eventually { await first.connected })
        await first.emit(.partial("Open Safari."))
        await first.emit(.turn(0.84))
        // As above: the commit is due only once the socket is long gone.
        let stopped = ContinuousClock.now + Starved.lag
        await mic.signal(.speechStopped(at: stopped))
        try await Task.sleep(for: .milliseconds(50))
        await first.end()
        #expect(await eventually { await !ears.isMicSocketOpen })
        // A new socket opens on the next chunk before the old commit would have fired.
        await mic.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        let second = factory.sessions[1]
        #expect(await eventually { await second.connected })
        try await Task.sleep(until: stopped + .milliseconds(700), clock: .continuous)
        #expect(await second.commits == 0, "the lost words' commit isn't sent on the new socket")
        await ears.stopListening(flush: false)
        withExtendedLifetime(events) {}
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

    /// The user hides an app that may have been the one talking.
    @Test func whatWasOverheardIsForgottenAndListeningGoesOn() async throws {
        let computer = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, computer: computer)
        try await ears.overhear(enabled: true)
        await computer.feed(loud)
        let first = try #require(await eventually { factory.sessions.count == 1 } ? factory.sessions[0] : nil)
        #expect(await eventually { await first.sent.count == 1 })
        await first.emit(.committed("The code is zebra."))
        await first.emit(.partial("and the other"))
        #expect(await eventually { await ears.recentTranscript()?.contains("zebra") == true })

        await ears.forgetOverheard()
        #expect(await ears.recentTranscript()?.contains("zebra") != true)
        #expect(await first.closed)
        #expect(await ears.isOverhearing)
        // What the closed session still says isn't taken; the next sound opens a new one.
        await first.emit(.committed("and the other one is lion."))
        await computer.feed(loud)
        #expect(await eventually { factory.sessions.count == 2 })
        let second = factory.sessions[1]
        #expect(await eventually { await second.sent.count >= 1 })
        await second.emit(.committed("Snow is expected."))
        #expect(await eventually { await ears.recentTranscript()?.contains("Snow") == true })
        #expect(await ears.recentTranscript()?.contains("lion") != true)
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

    @Test func preconnectOpensScribeBeforeSpeechAndCleansUpOnStop() async throws {
        let mic = FakeAudioSource()
        let factory = SessionFactory()
        let ears = makeEars(factory, mic: mic)
        let events = try await ears.listen(keyterms: ["Safari"], preconnect: true)
        let session = try #require(factory.sessions.first)
        #expect(await eventually { await session.connected }, "preconnect opens the socket before any audio chunk")
        #expect(await eventually { await ears.isMicSocketOpen })
        #expect(await ears.stats.connects == 1)

        await mic.feed(loud)
        #expect(await eventually { await session.sent.count == 1 })
        await ears.stopListening(flush: false)
        #expect(await session.closed)
        withExtendedLifetime(events) {}
    }

    @Test func fatalErrorsAreRecognised() {
        #expect(Ears.needsUser(SuperdiveError.missingKey("ElevenLabs")))
        #expect(Ears.needsUser(ScribeErrorKind.quotaExceeded.userError()))
        #expect(!Ears.needsUser(ScribeErrorKind.connection.userError()))
        #expect(!Ears.needsUser(CancellationError()))
    }
}
