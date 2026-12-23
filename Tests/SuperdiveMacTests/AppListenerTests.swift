import AppKit
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

// The open mic's session (G7) over a real `Ears`, with a fed microphone and a scripted Scribe socket. `Listener` is
// compiled in through AppUISharedListener.swift.

/// A microphone the test feeds; nothing is captured.
private actor FedMicrophone: AudioCaptureSource {
    private var chunks: AsyncStream<Data>.Continuation?
    private var voice: AsyncStream<VoiceActivity>.Continuation?
    private var marks = CaptureMarks()

    func start() async throws -> AudioCapture {
        stop()
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        let (voiceStream, voice) = AsyncStream.makeStream(of: VoiceActivity.self)
        levelSink.finish()
        self.chunks = chunks
        self.voice = voice
        marks = CaptureMarks()
        return AudioCapture(chunks: chunkStream, levels: levels, voice: voiceStream, marks: marks)
    }

    func stop() {
        chunks?.finish()
        chunks = nil
        voice?.finish()
        voice = nil
    }

    /// What the gate saw, noted among the chunks as `AudioPipeline` does.
    func signal(_ event: VoiceActivity) {
        let onset = if case .speechStarted = event { true } else { false }
        let stop = if case .speechStopped = event { true } else { false }
        marks.note(onset: onset, stop: stop, opening: event == .gateOpened)
        voice?.yield(event)
    }

    func feed(_ count: Int = 1, _ byte: UInt8 = 1) {
        guard let chunks else { return }
        for _ in 0..<count {
            marks.note(chunks: 1)
            chunks.yield(Data(repeating: byte, count: 1280))
        }
    }
}

/// A Scribe socket that says what the test tells it to.
private actor ScriptedSocket: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    let config: ScribeConfig
    private(set) var connected = false
    /// The first byte of each chunk that came.
    private(set) var sent: [UInt8] = []
    private(set) var commits = 0
    private var commitAnswer: String?
    private var refusesCommits = false

    init(config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws {
        connected = true
        continuation.yield(.started)
    }

    func send(pcm: Data) { sent.append(pcm.first ?? 0) }

    func commit() {
        commits += 1
        if let commitAnswer { continuation.yield(.committed(commitAnswer)) }
        if refusesCommits {
            continuation.yield(.error(.commitThrottled, "only 0.12s of uncommitted audio"))
            continuation.finish()
        }
    }

    func close() { continuation.finish() }

    func say(_ event: TranscriptEvent) { continuation.yield(event) }
    /// The server drops the socket.
    func drop() { continuation.finish() }
    func answerCommits(with text: String) { commitAnswer = text }
    /// As Scribe does with less than 0.3 s of sound since its last commit, closing the socket.
    func refuseCommits() { refusesCommits = true }
}

private final class ScriptedSockets: Sendable {
    private let made = Mutex<[ScriptedSocket]>([])
    private let failure = Mutex<SuperdiveError?>(nil)
    var all: [ScriptedSocket] { made.withLock { $0 } }

    /// Sockets can't be made from now on, as when the key is removed.
    func failFromNow(_ error: SuperdiveError) { failure.withLock { $0 = error } }

    func make(_ config: ScribeConfig) async throws -> any SpeechSession {
        if let error = failure.withLock({ $0 }) { throw error }
        let socket = ScriptedSocket(config: config)
        made.withLock { $0.append(socket) }
        return socket
    }
}

private final class MemorySecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct NoApps: AppCatalog {
    func appNames() async -> [String] { [] }
}

/// What the listener told the session.
@MainActor
private final class Heard {
    var sentences: [(String, Bool)] = []
    var modes: [VoiceMode] = []
    var problems: [VoiceProblem?] = []
    var ends = 0
    var systemStops = 0
    var wordsLost = 0
    var said: [SentenceClock.Said] = []
    var lost: [String] = []
    /// What came back with each end.
    var unsent: [String] = []
    var echoes: [(String, Bool)] = []
    var dictated: [(String, Bool)] = []
    /// Parts of a dictation no text comes for.
    var missed: [String] = []
}

@MainActor
private func soon(_ condition: () async -> Bool) async -> Bool {
    await Starved.eventually(condition)
}

@MainActor
@Suite(.serialized) struct OpenMicListenerTests {
    private let mic = FedMicrophone()
    private let sockets = ScriptedSockets()
    private let store: SettingsStore
    private let ears: Ears
    private let listener: Listener
    private let heard = Heard()
    /// Where this test's Mac tells of sleep and the lock.
    private let signals = MacSignals.quiet

    init() {
        store = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.listener.\(UUID().uuidString)")!)
        store.app.voiceMode = .openMic
        store.app.voiceLanguage = "et"
        ears = Ears(microphone: mic, computer: FedMicrophone(), makeSession: sockets.make)
        // A made-up key from the environment the store is given; nothing reaches ElevenLabs.
        let keys = KeyStore(secrets: MemorySecrets(), environment: ["ELEVENLABS_API_KEY": "test-only"], devFiles: [])
        listener = Listener(ears: ears, keys: keys, settings: store, apps: NoApps(), signals: signals)
        listener.onSentence = { [heard, listener] in
            heard.said.append(listener.said)
            heard.sentences.append(($0, $1))
            heard.modes.append($2)
        }
        listener.onEnd = { [heard, listener] in
            heard.ends += 1
            heard.problems.append($0)
            heard.unsent.append(listener.unsentWords)
        }
        listener.onEcho = { [heard] in heard.echoes.append(($0, $1)) }
        listener.onDictation = { [heard] in heard.dictated.append(($0, $1)) }
        listener.onDictationMissed = { [heard] words, _ in heard.missed.append(words) }
        listener.onSystemStop = { [heard] in heard.systemStops += 1 }
        listener.onWordsLost = { [heard, listener] in
            heard.lost.append(listener.lostWords)
            heard.wordsLost += 1
        }
    }

    /// Talk, then the first speech opens the socket. `held`: the Talk key stays down.
    private func openAndConnect(held: Bool = false) async throws -> ScriptedSocket {
        #expect(listener.start() == nil)
        if held { listener.holdTalk(true) }
        #expect(await soon { await ears.isListening })
        await mic.feed()
        let socket = try #require(sockets.all.first)
        #expect(await soon { await socket.connected })
        // Connected, and in use: dropped before that, it takes the next sound with it.
        #expect(await soon { await ears.isMicSocketOpen })
        return socket
    }

    @Test func everySentenceRunsAndTheOpenMicStaysOpen() async throws {
        let socket = try await openAndConnect()
        await socket.say(.partial("open notes"))
        await socket.say(.committed("Open Notes."))
        #expect(await soon { heard.sentences.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(listener.micLive, "the open mic doesn't close with a sentence")
        #expect(await ears.isListening)
        await socket.say(.committed("And make a new note called groceries."))
        #expect(await soon { heard.sentences.count == 2 }, "a follow-up is heard, not dropped")
        #expect(heard.sentences.map(\.1) == [false, false], "heard on its own: checked before it runs")
        #expect(heard.ends == 0)
        _ = listener.stop()
    }

    @Test func aSentenceComesWithWhenItWasBegun() async throws {
        // What makes a sentence an answer to the review card on screen, and not to one before it.
        let socket = try await openAndConnect()
        let first = ContinuousClock.now
        await mic.signal(.speechStarted(at: first))
        await mic.signal(.speechStopped(at: first + .milliseconds(600)))
        // The voice and the words come by different ways: the voice is long there when the words are.
        try await Task.sleep(for: Starved.lag)
        await socket.say(.committed("Send it."))
        #expect(await soon { heard.said.count == 1 })
        #expect(heard.said == [.init(began: first, alone: true)])
        // Words with no voice heard for them: nobody knows when they were said, so they answer no card.
        await socket.say(.committed("Send it."))
        #expect(await soon { heard.said.count == 2 })
        #expect(heard.said.last?.began == nil)
        _ = listener.stop()
    }

    @Test func wordsThatAreLostAreStillReadForANo() async throws {
        let socket = try await openAndConnect()
        await socket.say(.partial("no don't"))
        #expect(await soon { listener.partialTranscript == "no don't" })
        await socket.drop()
        #expect(await soon { heard.wordsLost > 0 })
        #expect(heard.lost.first == "no don't")
        _ = listener.stop()
    }

    @Test func pushToTalkClosesAfterItsSentence() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect()
        await socket.say(.committed("Open Safari."))
        #expect(await soon { heard.sentences.count == 1 })
        #expect(await soon { await !ears.isListening })
        #expect(!listener.micLive)
    }

    /// Two pauses to think, each long enough for Scribe to end the turn: one request, once the key comes up.
    @Test func whileTalkIsHeldEverythingSaidIsOneRequest() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        #expect(socket.config.vadSilenceThresholdSecs == ScribeConfig.pushToTalkSilence)
        #expect(socket.config.commitStrategy == .turnPrediction)
        await socket.say(.partial("open notes"))
        await socket.say(.committed("Open Notes."))
        await socket.say(.partial("and make a new note"))
        await socket.say(.committed("And make a new note."))
        await socket.say(.partial("called groceries"))
        #expect(await soon { listener.partialTranscript == "Open Notes. And make a new note. called groceries" })
        #expect(heard.sentences.isEmpty && listener.micLive, "nothing ends it while the key is down")
        await socket.answerCommits(with: "Called groceries.")
        #expect(await soon { await ears.hasPendingSpeech })
        listener.finish()
        #expect(await soon { heard.sentences.count == 1 })
        #expect(heard.sentences.first?.0 == "Open Notes. And make a new note. Called groceries.")
        #expect(heard.sentences.first?.1 == true && heard.modes == [.pushToTalk])
        #expect(await soon { await !ears.isListening })
        #expect(heard.ends == 0 && !listener.micLive)
    }

    /// Let go in the silence after the last pause: nothing is left to commit, and what was said runs all the same.
    @Test func lettingGoAfterAPauseSendsWhatWasSaid() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        await socket.say(.committed("Open Notes."))
        #expect(await soon { listener.partialTranscript == "Open Notes." })
        listener.finish()
        #expect(await soon { heard.sentences.count == 1 })
        #expect(heard.sentences.first?.0 == "Open Notes.")
        #expect(heard.ends == 0)
    }

    /// Let go the moment Scribe took the pause for the end: it refuses another commit so soon. All of it was heard.
    @Test func lettingGoRightAfterScribesCommitSendsWhatWasSaid() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        await socket.refuseCommits()
        await socket.say(.committed("Open Notes."))
        #expect(await soon { listener.partialTranscript == "Open Notes." })
        // Sound goes on after it, too little for a commit.
        let handled = await ears.chunksHandled
        await mic.feed()
        #expect(await soon { await ears.chunksHandled > handled })
        listener.finish()
        #expect(await soon { heard.sentences.count == 1 })
        #expect(heard.sentences.first?.0 == "Open Notes." && heard.ends == 0)
    }

    /// The same for Dictate, where it is nothing to report either.
    @Test func lettingDictateGoRightAfterASentenceIsNoProblem() async throws {
        var problems = 0
        listener.onProblem = { _ in problems += 1 }
        #expect(listener.startDictation() == nil)
        #expect(await soon { await ears.isListening })
        await mic.feed()
        let socket = try #require(sockets.all.first)
        #expect(await soon { await socket.connected })
        await socket.refuseCommits()
        await socket.say(.committed("Hello there."))
        #expect(await soon { heard.dictated.count == 1 })
        let handled = await ears.chunksHandled
        await mic.feed()
        #expect(await soon { await ears.chunksHandled > handled })
        listener.finishDictation()
        #expect(await soon { heard.ends == 1 })
        #expect(problems == 0 && heard.problems == [nil] && heard.unsent == [""])
    }

    @Test func aTapLeavesTheEndToScribe() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        listener.holdTalk(false)
        await socket.say(.committed("Open Safari."))
        #expect(await soon { heard.sentences.count == 1 })
        #expect(!listener.micLive)
        #expect(await soon { await !ears.isListening })
    }

    /// The key is held to think for longer than push to talk waits for words. A release that never came (the shortcut was
    /// changed meanwhile) doesn't leave the mic open for good.
    @Test func aHeldKeyKeepsTheMicOpenOnlyWhileItIsDown() async throws {
        store.app.voiceMode = .pushToTalk
        listener.talkIdle = .milliseconds(150)
        listener.talkKeyIsDown = { true }
        let socket = try await openAndConnect(held: true)
        await socket.say(.committed("Open Notes."))
        #expect(await soon { !listener.partialTranscript.isEmpty })
        try await Task.sleep(for: .milliseconds(700))
        #expect(listener.micLive && heard.sentences.isEmpty)
        listener.talkKeyIsDown = { false }
        #expect(await soon { heard.sentences.count == 1 })
        #expect(await soon { await !ears.isListening })
    }

    /// The network goes in the middle: the half that was heard isn't what was asked. All of it is there to send.
    @Test func aHeldRequestWithAHoleInItComesBackInsteadOfRunning() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        await socket.say(.committed("Delete the old drafts."))
        await socket.say(.partial("but keep"))
        #expect(await soon { await ears.hasPendingSpeech })
        await socket.drop()
        #expect(await soon { await !ears.hasPendingSpeech })
        listener.finish()
        #expect(await soon { heard.ends == 1 })
        #expect(heard.sentences.isEmpty && heard.unsent == ["Delete the old drafts. but keep"])
        #expect(heard.problems.first??.message.contains("ElevenLabs") == true)
        // The next request starts clean.
        let next = try await openAndConnectAgain()
        await next.say(.committed("Open Safari."))
        #expect(await soon { heard.sentences.map(\.0) == ["Open Safari."] })
    }

    // MARK: Nothing said on purpose goes without a word

    /// The user speaks, and nothing of it shows yet.
    private func speak(_ chunks: Int = 20, stops: Bool = true) async {
        let handled = await ears.chunksHandled
        await mic.signal(.speechStarted(at: .now))
        // The voice comes by a stream of its own, and goes on to the listener by another.
        #expect(await soon { await ears.hearsVoice })
        await mic.feed(chunks)
        if stops { await mic.signal(.speechStopped(at: .now)) }
        #expect(await soon { await ears.chunksHandled >= handled + chunks })
        #expect(await soon { await ears.hearsVoice != stops })
        try? await Task.sleep(for: .milliseconds(30))
    }

    private enum Loss: CaseIterable { case noAnswer, dropped, reconnected, failed }

    private func lose(_ socket: ScriptedSocket, _ loss: Loss) async {
        switch loss {
        case .noAnswer: return
        case .dropped: await socket.drop()
        case .reconnected: await socket.say(.started) // `ScribeSession` did, after a blip
        case .failed:
            await socket.say(.error(.transcriber, "hiccup"))
            await socket.drop()
        }
        #expect(await soon { await !ears.isMicSocketOpen })
    }

    /// "Delete the old drafts … but keep the one about the budget": of the second part not even a word showed.
    @Test func aPartThatNeverShowedIsMissingToo() async throws {
        store.app.voiceMode = .pushToTalk
        await ears.setFlushTimeout(.milliseconds(150))
        for (index, loss) in Loss.allCases.enumerated() {
            let socket = index == 0 ? try await openAndConnect() : try await openAndConnectAgain()
            listener.holdTalk(true)
            await socket.say(.committed("Delete the old drafts."))
            #expect(await soon { listener.partialTranscript == "Delete the old drafts." })
            await speak()
            await lose(socket, loss)
            listener.finish()
            #expect(await soon { heard.ends == index + 1 }, "\(loss)")
            #expect(heard.sentences.isEmpty, "\(loss)")
            #expect(heard.unsent.last == "Delete the old drafts.", "\(loss)")
            #expect((heard.problems.last ?? nil) != nil, "\(loss)")
        }
    }

    /// The same after a tap, where the lost part is all there is: it doesn't end as if nothing had been said.
    @Test func aRequestOfWhichNothingShowedIsNoSilence() async throws {
        store.app.voiceMode = .pushToTalk
        await ears.setFlushTimeout(.milliseconds(150))
        for (index, loss) in Loss.allCases.enumerated() {
            let socket = index == 0 ? try await openAndConnect() : try await openAndConnectAgain()
            await speak()
            await lose(socket, loss)
            listener.finish()
            #expect(await soon { heard.ends == index + 1 }, "\(loss)")
            #expect(heard.sentences.isEmpty && heard.unsent.last == "", "\(loss)")
            #expect((heard.problems.last ?? nil) != nil, "\(loss)")
        }
    }

    /// "Open Notes", and the key held a second longer: whatever happens to the connection then, all of it was heard.
    @Test func silenceAfterTheLastCommitIsNoMissingPart() async throws {
        store.app.voiceMode = .pushToTalk
        await ears.setFlushTimeout(.milliseconds(150))
        for (index, loss) in Loss.allCases.enumerated() {
            let socket = index == 0 ? try await openAndConnect() : try await openAndConnectAgain()
            listener.holdTalk(true)
            await speak()
            await socket.say(.committed("Open Notes."))
            #expect(await soon { listener.partialTranscript == "Open Notes." })
            let handled = await ears.chunksHandled
            await mic.feed(25)
            #expect(await soon { await ears.chunksHandled >= handled + 25 })
            await lose(socket, loss)
            listener.finish()
            #expect(await soon { heard.sentences.count == index + 1 }, "\(loss)")
            #expect(heard.sentences.last?.0 == "Open Notes." && heard.ends == 0, "\(loss)")
        }
    }

    /// Scribe is often sure before the gate is: its text is here while the gate still waits out the last word. All of it was
    /// heard, whenever the key comes up then and whatever happens to the connection.
    @Test func aTextThatIsHereBeforeTheGateSaysTheyStoppedIsAllOfIt() async throws {
        store.app.voiceMode = .pushToTalk
        await ears.setFlushTimeout(.milliseconds(150))
        let cases: [(Bool, Loss?)] = [(false, nil), (true, nil), (true, .noAnswer), (true, .dropped), (true, .reconnected)]
        for (index, (gateTells, loss)) in cases.enumerated() {
            let socket = index == 0 ? try await openAndConnect() : try await openAndConnectAgain()
            listener.holdTalk(true)
            await speak(stops: false)
            let stopped = ContinuousClock.now
            await socket.say(.committed("Open Notes."))
            #expect(await soon { listener.partialTranscript == "Open Notes." })
            if gateTells {
                await mic.signal(.speechStopped(at: stopped))
                try await Task.sleep(for: .milliseconds(30))
            }
            // Within 0.3 s of its text, Scribe refuses the commit as the key comes up.
            if let loss { await lose(socket, loss) } else { await socket.refuseCommits() }
            let handled = await ears.chunksHandled
            await mic.feed()
            #expect(await soon { await ears.chunksHandled > handled })
            listener.finish()
            #expect(await soon { heard.sentences.count == index + 1 || heard.ends > 0 })
            #expect(heard.sentences.last?.0 == "Open Notes." && heard.ends == 0, "gate \(gateTells), \(String(describing: loss))")
            heard.ends = 0
            while heard.sentences.count <= index { heard.sentences.append(("", false)) }
        }
    }

    /// The same for Dictate: nothing is missing, and nothing is said to be.
    @Test func dictationThatWasAllHeardIsNotSaidToBeMissing() async throws {
        #expect(listener.startDictation() == nil)
        #expect(await soon { await ears.isListening })
        let socket = try #require(sockets.all.first)
        #expect(await soon { await socket.connected })
        await speak(stops: false)
        await socket.say(.committed("Hello Anna."))
        #expect(await soon { heard.dictated.count == 1 })
        await socket.refuseCommits()
        listener.finishDictation()
        #expect(await soon { heard.ends == 1 })
        #expect(heard.missed.isEmpty && heard.problems == [nil])
    }

    /// But a text can also come in the middle of what is said without a pause: the rest of it is still due.
    @Test func theRestOfWhatATextCutInTwoIsMissing() async throws {
        store.app.voiceMode = .pushToTalk
        await ears.setFlushTimeout(.milliseconds(150))
        for (index, gateTells) in [false, true].enumerated() {
            let socket = index == 0 ? try await openAndConnect() : try await openAndConnectAgain()
            listener.holdTalk(true)
            await speak(stops: false)
            await socket.say(.committed("Delete the old drafts."))
            #expect(await soon { listener.partialTranscript == "Delete the old drafts." })
            try await Task.sleep(for: .milliseconds(30))
            await mic.feed(20)
            if gateTells { await mic.signal(.speechStopped(at: .now)) }
            listener.finish()
            #expect(await soon { heard.ends == index + 1 })
            #expect(heard.sentences.isEmpty && heard.unsent.last == "Delete the old drafts.")
        }
    }

    /// Music plays, so Scribe hears no pause and ends no turn. A chair creaks after one, and the key comes up: all of the
    /// request is in the one text that comes.
    @Test func aNoiseAfterAPauseDoesNotHoldTheRequestBack() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        let start = ContinuousClock.now - .seconds(3)
        await mic.signal(.speechStarted(at: start))
        await mic.signal(.speechStopped(at: start + .seconds(1)))
        await socket.say(.partial("open notes"))
        #expect(await soon { await ears.hasPendingSpeech })
        try await Task.sleep(for: .milliseconds(30))
        await speak(5)
        await ears.setFlushTimeout(.milliseconds(1200))
        await socket.answerCommits(with: "Open Notes.")
        listener.finish()
        #expect(await soon { heard.sentences.map(\.0) == ["Open Notes."] })
        #expect(heard.ends == 0)
    }

    /// The words that showed as the connection went, however Talk was pressed and whether or not it is over.
    @Test func wordsShowingAsTheConnectionGoesComeBack() async throws {
        store.app.voiceMode = .pushToTalk
        let words = "write to Anna that I am late because the train broke down"
        for (index, (held, finishes)) in [(true, true), (true, false), (false, true), (false, false)].enumerated() {
            let socket = index == 0 ? try await openAndConnect() : try await openAndConnectAgain()
            if held { listener.holdTalk(true) }
            await socket.say(.partial(words))
            #expect(await soon { await ears.hasPendingSpeech && listener.partialTranscript == words })
            if finishes {
                listener.finish()
                #expect(await soon { await socket.commits == 1 })
            }
            await socket.drop()
            #expect(await soon { await !ears.isMicSocketOpen })
            if held, !finishes { listener.finish() }
            #expect(await soon { heard.ends == index + 1 }, "held \(held), let go \(finishes)")
            #expect(heard.sentences.isEmpty && heard.unsent.last == words, "held \(held), let go \(finishes)")
            #expect((heard.problems.last ?? nil) != nil)
        }
    }

    /// After a short press too, what comes after a lost part would run without it.
    @Test func afterATapNothingRunsWithoutTheLostPart() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect()
        await socket.say(.partial("don't send the letter to Anna"))
        #expect(await soon { await ears.hasPendingSpeech })
        await socket.drop()
        #expect(await soon { await !ears.isMicSocketOpen })
        await mic.feed()
        if await soon({ sockets.all.count == 2 || !listener.micLive }), sockets.all.count == 2 {
            await sockets.all[1].say(.committed("Send it."))
        }
        #expect(await soon { heard.ends == 1 })
        #expect(heard.sentences.isEmpty && heard.unsent == ["don't send the letter to Anna"])
        #expect(await soon { await !ears.isListening })
    }

    /// The connection was slow to come, and all that was said came after: nothing is missing.
    @Test func aConnectionThatFailedBeforeAnythingWasSaidSpoilsNothing() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        await socket.say(.error(.rateLimited, ""))
        await socket.drop()
        #expect(await soon { await !ears.isMicSocketOpen })
        await speak(5)
        #expect(await soon { sockets.all.count == 2 })
        await sockets.all[1].answerCommits(with: "Open Notes.")
        #expect(await soon { await sockets.all[1].connected })
        listener.finish()
        #expect(await soon { heard.sentences.map(\.0) == ["Open Notes."] })
        #expect(heard.ends == 0)
    }

    /// What the user repeats of a call may be dropped as the computer's own sound. The rest alone says something else.
    @Test func whatWasTakenForAnEchoIsMissing() async throws {
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect(held: true)
        await socket.say(.committed("Delete the old drafts."))
        await socket.say(.echo("But keep the one about the budget."))
        await socket.say(.partial("please"))
        #expect(await soon { listener.partialTranscript.hasSuffix("please") })
        await socket.answerCommits(with: "Please.")
        listener.finish()
        #expect(await soon { heard.ends == 1 })
        #expect(heard.sentences.isEmpty)
        #expect(heard.unsent == ["Delete the old drafts. But keep the one about the budget. Please."])
        #expect(heard.problems.first??.message.contains("computer") == true)
        // After a tap it was the whole request, which is over.
        let tapped = try await openAndConnectAgain()
        await tapped.say(.echo("Can we meet on Thursday?"))
        #expect(await soon { heard.ends == 2 })
        #expect(heard.sentences.isEmpty && heard.unsent.last == "Can we meet on Thursday?" && !listener.micLive)
    }

    /// Planning ahead may open the app that is named. Not for a request that won't run any more, and never for words that
    /// were the computer's.
    @Test func nothingIsPlannedAheadOnceAPartIsMissing() async throws {
        store.app.voiceMode = .pushToTalk
        var steady: [String] = [], dropped = 0
        listener.onSteady = { steady.append($0) }
        listener.onSpeculationContradicted = { dropped += 1 }
        let first = try await openAndConnect(held: true)
        await first.say(.echo("Open Safari and search for flights."))
        #expect(await soon { !listener.partialTranscript.isEmpty })
        await first.say(.partial("open notes and make a note"))
        #expect(await soon { listener.partialTranscript.hasSuffix("make a note") })
        try await Task.sleep(for: SpeculationTimer.window * 2)
        #expect(steady.isEmpty, "\(steady)")
        _ = listener.stop()
        #expect(await soon { await !ears.isListening })

        let second = try await openAndConnectAgain()
        listener.holdTalk(true)
        await second.say(.partial("open notes and make a note"))
        #expect(await soon { !steady.isEmpty })
        try await Task.sleep(for: SpeculationTimer.window * 2)
        let planned = steady.count
        dropped = 0
        await second.say(.partial("open notes and make a note called groceries"))
        #expect(await soon { listener.partialTranscript.hasSuffix("groceries") })
        await second.drop()
        #expect(await soon { dropped == 1 }, "the plan made for it goes")
        try await Task.sleep(for: SpeculationTimer.window * 2)
        #expect(steady.count == planned, "\(steady)")
        #expect(listener.micLive && listener.partialTranscript.hasSuffix("groceries"))
    }

    /// A lock, much later, is no reason to give the words back once more.
    @Test func wordsGivenBackOnceAreNotGivenBackAgain() async throws {
        #expect(listener.startDictation() == nil)
        #expect(await soon { await ears.isListening })
        await mic.feed()
        let socket = try #require(sockets.all.first)
        await socket.say(.partial("see you on"))
        #expect(await soon { listener.partialTranscript == "see you on" })
        await socket.answerCommits(with: "")
        listener.finishDictation()
        #expect(await soon { heard.ends == 1 })
        _ = try await openAndConnectAgain()
        listener.system(.screenLocked)
        #expect(heard.ends == 2 && heard.unsent.last == "")
        // Nor in any other way the microphone closes.
        store.app.voiceMode = .pushToTalk
        let request = try await openAndConnectAgain()
        await request.say(.partial("write to Anna"))
        await request.answerCommits(with: "")
        #expect(await soon { listener.partialTranscript == "write to Anna" })
        listener.finish()
        #expect(await soon { heard.ends == 3 })
        #expect(heard.unsent.last == "write to Anna" && listener.unsentWords.isEmpty)
    }

    // MARK: A commit Scribe refuses

    /// Superdive's early commit crosses Scribe's own: it is refused, and the socket closes. The user goes straight on.
    /// With a slower connection there is 0.3 s of silence to commit by then, and Scribe says that no words were in it.
    @Test(arguments: [false, true], [ScribeErrorKind.commitThrottled, .insufficientAudioActivity])
    func afterARefusedCommitTheNextSentenceIsHeard(_ dictates: Bool, _ refusal: ScribeErrorKind) async throws {
        for begins in ["after the socket closed", "before it did"] {
            let made = sockets.all.count
            #expect((dictates ? listener.startDictation() : listener.start()) == nil)
            #expect(await soon { await ears.isListening && sockets.all.count > made })
            await mic.signal(.gateOpened)
            await speak(20)
            let first = sockets.all[made]
            await first.say(.committed("Open Notes."))
            #expect(await soon { heard.sentences.count + heard.dictated.count == 1 })
            await mic.feed(10, 0) // 0.4 s of silence
            let goesOn = begins == "before it did"
            if goesOn {
                await mic.signal(.speechStarted(at: .now))
                await mic.feed(5, 7)
                #expect(await soon { await first.sent.filter { $0 == 7 }.count == 5 })
                try await Task.sleep(for: .milliseconds(30))
            }
            await first.say(.error(refusal, "only 0.12s of uncommitted audio"))
            await first.drop()
            // What the microphone hears next, silence too, opens another at once.
            #expect(await soon { await !ears.isMicSocketOpen || sockets.all.count == made + 2 })
            if !goesOn { await mic.signal(.speechStarted(at: .now)) }
            await mic.feed(goesOn ? 70 : 75, 7)
            #expect(await soon { sockets.all.count == made + 2 }, "\(begins)")
            if sockets.all.count == made + 2 {
                let second = sockets.all[made + 1]
                #expect(await soon { await second.sent.filter { $0 == 7 }.count == 75 }, "all of it, \(begins)")
                await second.say(.committed("And make a new note called groceries."))
                #expect(await soon { heard.sentences.count + heard.dictated.count == 2 })
            }
            #expect(heard.problems.isEmpty && heard.ends == 0)
            _ = listener.stop()
            #expect(await soon { await !ears.isListening })
            heard.sentences = []
            heard.dictated = []
        }
    }

    /// Dictate let go while the answer to an early commit is still on its way: that isn't the answer to the last words.
    @Test func theAnswerToAnEarlierCommitIsNotTheLast() async throws {
        #expect(listener.startDictation() == nil)
        #expect(await soon { await ears.isListening })
        let socket = try #require(sockets.all.first)
        #expect(await soon { await socket.connected })
        await mic.signal(.speechStarted(at: .now))
        await mic.feed(10)
        await socket.say(.partial("Hello Anna."))
        await socket.say(.turn(0.97))
        #expect(await soon { await ears.hasPendingSpeech })
        await mic.signal(.speechStopped(at: .now))
        #expect(await soon { await socket.commits == 1 }, "committed early")
        await speak(10, stops: false)
        listener.finishDictation()
        #expect(await soon { await socket.commits == 2 })
        await socket.say(.committed("Hello Anna."))
        #expect(await soon { heard.dictated.count == 1 })
        #expect(await ears.isMicSocketOpen, "the last words are still to come")
        await socket.say(.committed("See you."))
        #expect(await soon { heard.dictated.map(\.0) == ["Hello Anna.", "See you."] })
        #expect(await soon { !listener.micLive && !listener.dictating })
    }

    /// The same for a held request on a slow connection: Scribe ended the turn at the pause, and its text comes only after
    /// the key is up. The first half alone must not run.
    @Test(arguments: [("delete the old drafts", "Delete the old drafts."), ("delete the old draft", "Delete the old drafts."),
                      ("kustuta vanad mustandit", "Kustuta vanad mustandid."), ("move it to half past five", "Move it to 5:30."),
                      ("call her at 10 am", "Call her at 10 a.m.")])
    func theTurnScribeEndedAtAPauseIsNotTheWholeRequest(_ shown: String, _ text: String) async throws {
        store.app.voiceMode = .pushToTalk
        await ears.setFlushTimeout(Starved.patience)
        let socket = try await openAndConnect(held: true)
        let start = ContinuousClock.now - .seconds(3)
        await mic.signal(.speechStarted(at: start))
        await mic.signal(.speechStopped(at: start + .seconds(1)))
        await socket.say(.partial(shown))
        // Scribe often shows less again right before its text: "Open Safari and", then all of it.
        await socket.say(.partial(String(shown.prefix(7))))
        #expect(await soon { listener.partialTranscript == shown.prefix(7).trimmingCharacters(in: .whitespaces) })
        try await Task.sleep(for: .milliseconds(30))
        await speak(20, stops: false) // two seconds after the first part
        listener.finish()
        #expect(await soon { await socket.commits == 1 })
        await socket.say(.committed(text))
        await socket.say(.committed("But keep the one about the budget."))
        #expect(await soon { heard.sentences.count == 1 })
        #expect(heard.sentences.first?.0 == "\(text) But keep the one about the budget.")
        #expect(heard.ends == 0)
    }

    @Test func dictationKeepsTheVoiceModesPauseAndSaysWhatWasTakenForAnEcho() async throws {
        #expect(listener.startDictation() == nil)
        #expect(await soon { await ears.isListening })
        await mic.feed()
        let socket = try #require(sockets.all.first)
        #expect(await soon { await socket.connected })
        #expect(socket.config.vadSilenceThresholdSecs == ScribeConfig.openMicSilence, "the open mic's: one on-device model does for both")
        await socket.say(.committed("Hello there."))
        #expect(await soon { heard.dictated.count == 1 })
        await socket.say(.partial("and welcome"))
        await socket.say(.echo("And welcome back."))
        #expect(await soon { heard.echoes.count == 1 })
        #expect(heard.echoes.first?.0 == "And welcome back." && heard.echoes.first?.1 == true)
        #expect(listener.partialTranscript.isEmpty && listener.micLive && heard.wordsLost == 0)
        _ = listener.stop()
    }

    @Test func scribeIsToldTheLanguageAndTurnPrediction() async throws {
        let socket = try await openAndConnect()
        #expect(socket.config.languageCode == "et", "the Settings language, not Scribe's guess")
        #expect(socket.config.commitStrategy == .turnPrediction)
        #expect(socket.config.vadSilenceThresholdSecs == 1.15)
        _ = listener.stop()
    }

    @Test func wordsShowingDoNotKeepTheOpenMicOpenOnlyWordsSaidToSuperdiveDo() async throws {
        listener.openMicIdle = Starved.lag
        let socket = try await openAndConnect()
        // A TV talks on: words keep coming, none of them said to Superdive.
        listener.openMicIdle = .seconds(1)
        var index = 0
        let closed = await soon {
            if !listener.micLive { return true }
            await socket.say(.partial("and in other news tonight \(index)"))
            index += 1
            try? await Task.sleep(for: .milliseconds(40))
            return !listener.micLive
        }
        #expect(closed, "closed after its idle time although words kept coming")
        #expect(await soon { await !ears.isListening })
        #expect(await soon { heard.ends == 1 })

        // Said to Superdive now and then: it stays open.
        heard.ends = 0
        listener.openMicIdle = Starved.lag
        let second = try await openAndConnectAgain()
        let keepUntil = ContinuousClock.now + listener.openMicIdle + .milliseconds(300)
        while ContinuousClock.now < keepUntil {
            listener.addressed()
            await second.say(.partial("open the"))
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(listener.micLive, "something was said to Superdive within each idle time")
        listener.openMicIdle = .seconds(1)
        #expect(await soon { !listener.micLive }, "then nothing: it closes")
    }

    @Test func aRunningTaskKeepsTheOpenMicOpen() async throws {
        listener.openMicIdle = .milliseconds(200)
        listener.keepsOpen = { true }
        _ = try await openAndConnect()
        try await Task.sleep(for: .milliseconds(700))
        #expect(listener.micLive, "the time a task acts doesn't count")
        listener.keepsOpen = { false }
        #expect(await soon { !listener.micLive })
    }

    @Test func aPausedTaskDoesNotHoldTheOpenMicOpen() async throws {
        // A task the user took over (a call came in) or one waiting on a review card is still there (busy), but never
        // goes on by itself: the mic closes after its idle time all the same.
        listener.openMicIdle = Starved.lag
        listener.isBusy = { true }
        listener.keepsOpen = { false }
        _ = try await openAndConnect()
        listener.openMicIdle = .milliseconds(200)
        #expect(await soon { !listener.micLive })
        #expect(await soon { await !ears.isListening })
        #expect(!VoiceRouting.taskKeepsMicOpen(taskRunning: true, paused: true, reviewWaiting: false))
        #expect(!VoiceRouting.taskKeepsMicOpen(taskRunning: true, paused: false, reviewWaiting: true))
        #expect(VoiceRouting.taskKeepsMicOpen(taskRunning: true, paused: false, reviewWaiting: false))
        #expect(!VoiceRouting.taskKeepsMicOpen(taskRunning: false, paused: false, reviewWaiting: false))
    }

    @Test func aSentenceGoesByTheModeOfTheSessionThatHeardIt() async throws {
        // Push to talk is live; Settings switches to the open mic meanwhile. The sentence closes the session, and is
        // still push to talk's: it runs as said, not checked.
        store.app.voiceMode = .pushToTalk
        let socket = try await openAndConnect()
        store.app.voiceMode = .openMic
        await socket.say(.committed("Open Safari."))
        #expect(await soon { heard.sentences.count == 1 })
        #expect(heard.modes == [.pushToTalk])
        #expect(!listener.micLive)

        // And the other way round.
        store.app.voiceMode = .openMic
        let second = try await openAndConnectAgain()
        store.app.voiceMode = .pushToTalk
        await second.say(.committed("What time is dinner?"))
        #expect(await soon { heard.sentences.count == 2 })
        #expect(heard.modes == [.pushToTalk, .openMic])
        _ = listener.stop()
    }

    @Test func lockingOrSleepingClosesTheMicAndUnlockingNeverOpensIt() async throws {
        _ = try await openAndConnect()
        listener.system(.screenLocked)
        #expect(!listener.micLive)
        #expect(heard.systemStops == 1 && heard.ends == 1)
        #expect(await soon { await !ears.isListening })
        listener.system(.screenUnlocked)
        listener.system(.didWake)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!listener.micLive)
        #expect(await !ears.isListening)
        #expect(sockets.all.count == 1, "nothing opened again")

        // The observers are wired: the Mac going to sleep, or its screen locking, closes it too. (Posted where only this
        // test's listener hears it: in the Mac's own center it closed the microphones of the tests next to it.)
        _ = try await openAndConnectAgain()
        signals.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(await soon { !listener.micLive })
        #expect(heard.systemStops == 2)
        _ = try await openAndConnectAgain()
        signals.distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        #expect(await soon { !listener.micLive })
        #expect(heard.systemStops == 3)
        // The app itself listens to the Mac's.
        let real = MacSignals.real
        #expect(real.workspace === NSWorkspace.shared.notificationCenter && real.distributed === DistributedNotificationCenter.default())
        #expect(real.hearsInput)
    }

    @Test func lockingOrSleepingNotifiesSystemStopEvenWhenMicIsClosed() {
        #expect(!listener.micLive)
        listener.system(.screenLocked)
        listener.system(.willSleep)
        listener.system(.screensDidSleep)
        #expect(heard.systemStops == 3)
        #expect(heard.ends == 0)
        // Unlock and wake never trigger a system stop.
        listener.system(.screenUnlocked)
        listener.system(.didWake)
        #expect(heard.systemStops == 3)
    }

    @Test func whatStopListeningAndSendCommitsIsExplicit() async throws {
        let socket = try await openAndConnect()
        await socket.answerCommits(with: "What time is dinner?")
        await socket.say(.partial("what time is dinner"))
        #expect(await soon { await ears.hasPendingSpeech })
        listener.finish()
        #expect(await soon { heard.sentences.count == 1 })
        #expect(heard.sentences.first?.0 == "What time is dinner?")
        #expect(heard.sentences.first?.1 == true, "sent by the user: it runs without the addressee check")
    }

    @Test func wordsThatGoWithoutACommitAreReported() async throws {
        let socket = try await openAndConnect()
        await socket.say(.partial("click the settings icon in the toolbar"))
        await socket.say(.partial("")) // Ears drops the commit as the computer's own audio
        #expect(await soon { heard.wordsLost == 1 })
        await socket.say(.partial("open the"))
        await socket.drop() // a Wi-Fi blip takes the socket
        #expect(await soon { heard.wordsLost == 2 })
        #expect(listener.micLive, "the open mic carries on")
        #expect(heard.sentences.isEmpty)
        _ = listener.stop()
    }

    @Test func aKeyRemovedWhileTheOpenMicRunsEndsItAsAMissingKey() async throws {
        let socket = try await openAndConnect()
        await socket.drop() // the socket goes: the next speech needs a new one
        #expect(await soon { await !ears.isMicSocketOpen })
        sockets.failFromNow(.missingKey("ElevenLabs"))
        await mic.feed()
        #expect(await soon { heard.ends == 1 })
        #expect(heard.problems == [.missingKey], "Setup opens for the key; no network notice")
        #expect(!listener.micLive)
    }

    /// Talk again after the last session ended: the next speech opens another socket.
    private func openAndConnectAgain() async throws -> ScriptedSocket {
        let before = sockets.all.count
        #expect(listener.start() == nil)
        #expect(await soon { await ears.isListening })
        // The new session's spare socket.
        #expect(await soon { sockets.all.count > before })
        await mic.feed()
        let socket = sockets.all[before]
        #expect(await soon { await socket.connected })
        #expect(await soon { await ears.isMicSocketOpen })
        return socket
    }
}
