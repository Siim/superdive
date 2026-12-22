import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// A text field behind Accessibility, with a keyboard of its own: ⌘V and Delete act on it, not on the Mac.
private final class FakeFieldApp: Accessibility {
    struct State {
        var text = ""
        var selection = NSRange(location: 0, length: 0)
        var readable = true
        /// Says yes to a selection and doesn't make it, as some web editors do.
        var ignoresSelection = false
        /// Rewrites what is pasted (bullets for dashes).
        var restyles = false
        var takesPaste = true
        var secureInput = false
        var bundleID = "com.apple.Notes"
        var deletes = 0
        var pastes: [String] = []
        var deselected = 0
    }

    let state = Mutex(State())
    func change(_ body: @Sendable (inout State) -> Void) { state.withLock { body(&$0) } }
    var text: String { state.withLock { $0.text } }
    var now: State { state.withLock { $0 } }

    var keys: DictatingField.Keys {
        .init(paste: { [self] text, _ in
            state.withLock { state in
                state.pastes.append(text)
                guard state.takesPaste else { return false }
                Self.put(state.restyles ? text.replacingOccurrences(of: "- ", with: "• ") : text, in: &state)
                return true
            }
        }, delete: { [self] in
            state.withLock { state in
                state.deletes += 1
                // With nothing selected, Delete takes the user's own last character.
                if state.selection.length == 0, state.selection.location > 0 {
                    state.selection = NSRange(location: state.selection.location - 1, length: 1)
                }
                Self.put("", in: &state)
            }
        })
    }

    private static func put(_ text: String, in state: inout State) {
        state.text = (state.text as NSString).replacingCharacters(in: state.selection, with: text)
        state.selection = NSRange(location: state.selection.location + text.utf16.count, length: 0)
    }

    private static func place(_ state: State) -> DictationPlace { DictationPlace(pid: 9, field: 4, location: state.selection.location) }

    func frontmostApp() async -> AppInfo? { AppInfo(name: "Notes", bundleID: now.bundleID) }
    func actionableElement(at point: CGPoint) async -> UIElement? { nil }
    func lookalikes(of element: UIElement) async -> [UIElement] { [] }
    func focusedElement() async -> UIElement? { nil }
    func focusedValue() async -> String? { nil }
    func summary(limit: Int) async -> [UIElement] { [] }
    func isSecureInputActive() -> Bool { now.secureInput }

    func dictationTarget() async -> DictationTarget? {
        let state = now
        guard state.readable else { return DictationTarget(isSecure: false, caret: .unknown) }
        return DictationTarget(isSecure: false, caret: DictationTarget.caret(in: state.text, at: state.selection.location),
                               place: Self.place(state))
    }

    func dictatedStanding(of piece: DictatedPiece) async -> DictationStanding {
        let state = now
        guard state.readable, piece.place != nil else { return .unreadable }
        return state.selection.length == 0 && piece.stands(in: state.text, caret: Self.place(state)) ? .stands : .changed
    }

    func selectDictated(_ piece: DictatedPiece) async -> DictationStanding {
        let standing = await dictatedStanding(of: piece)
        guard standing == .stands, let start = piece.place?.location else { return standing }
        return state.withLock { state in
            guard !state.ignoresSelection else { return .unreadable }
            state.selection = NSRange(location: start, length: piece.text.utf16.count)
            return .stands
        }
    }

    func deselectDictated(_ piece: DictatedPiece) async {
        state.withLock { state in
            state.deselected += 1
            guard state.selection.length > 0 else { return }
            state.selection = NSRange(location: state.selection.upperBound, length: 0)
        }
    }
}

@Suite struct DictationEditingTests {
    private func make(_ text: String = "", _ change: @Sendable (inout FakeFieldApp.State) -> Void = { _ in }) -> (FakeFieldApp, DictatingField) {
        let app = FakeFieldApp()
        app.change { $0.text = text; $0.selection = NSRange(location: text.utf16.count, length: 0) }
        app.change(change)
        return (app, DictatingField(accessibility: app, keys: app.keys))
    }

    private func typed(_ text: String, into field: DictatingField) async throws -> DictatedPiece {
        guard case .inserted(let piece, _) = await field.type(text, continues: false) else {
            throw SuperdiveError.invalidOutput("not typed")
        }
        return piece
    }

    @Test func exactlyTheDictatedTextIsReplacedAndNothingAroundIt() async throws {
        let (app, field) = make("Mine 👋🏽")
        let piece = try await typed("see you at five", into: field)
        #expect(app.text == "Mine 👋🏽 see you at five")
        let new = DictatedPiece(text: " See you at 5.", place: piece.place)
        #expect(await field.replace(piece, with: " See you at 5.") == .replaced(new))
        #expect(app.text == "Mine 👋🏽 See you at 5.")
        #expect(await field.standing(of: new) == .stands)
        #expect(await field.replace(new, with: "") == .replaced(DictatedPiece(text: "", place: piece.place)))
        #expect(app.text == "Mine 👋🏽")
        #expect(app.now.deletes == 1)
    }

    /// No key is pressed unless exactly the dictated text is known to be selected.
    @Test func noKeyIsPressedOnADoubt() async throws {
        let doubts: [(@Sendable (inout FakeFieldApp.State) -> Void, DictationStanding)] = [
            ({ $0.readable = false }, .unreadable), ({ $0.ignoresSelection = true }, .unreadable), ({ $0.secureInput = true }, .secure),
            ({ $0.text += "x"; $0.selection.location += 1 }, .changed), ({ $0.selection = NSRange(location: 1, length: 0) }, .changed),
            ({ $0.selection = NSRange(location: 0, length: 3) }, .changed),
        ]
        for (doubt, why) in doubts {
            let (app, field) = make("Mine")
            let piece = try await typed("words", into: field)
            app.change(doubt)
            let before = app.now
            #expect(await field.replace(piece, with: "") == .refused(why))
            #expect(await field.replace(piece, with: "other") == .refused(why))
            #expect(app.text == before.text)
            #expect(app.now.deletes == 0 && app.now.pastes == [" words"])
            #expect(app.now.selection == before.selection)
        }
    }

    @Test func aReplacementNobodyTookLeavesTheTextAndTheCaret() async throws {
        let (app, field) = make()
        let piece = try await typed("words", into: field)
        app.change { $0.takesPaste = false }
        #expect(await field.replace(piece, with: "other") == .refused(.unreadable))
        #expect(app.text == "words")
        #expect(app.now.selection == NSRange(location: 5, length: 0))
    }

    @Test func anEditorThatRestylesTheTextIsNotEditedAgain() async throws {
        let (app, field) = make()
        let piece = try await typed("milk and eggs", into: field)
        app.change { $0.restyles = true }
        let result = await field.replace(piece, with: "- milk\n- eggs", settle: .milliseconds(50))
        #expect(result == .replaced(DictatedPiece(text: "- milk\n- eggs", place: nil)))
        #expect(app.text == "• milk\n• eggs")
        #expect(await field.standing(of: DictatedPiece(text: "- milk\n- eggs", place: nil)) == .unreadable)
    }

    @Test func lineBreaksArePastedAndNeverInATerminal() async throws {
        let (app, field) = make("Hi")
        #expect(await field.breakLine("\n") == .inserted(
            DictatedPiece(text: "\n", place: DictationPlace(pid: 9, field: 4, location: 2)), appName: "Notes"))
        #expect(app.text == "Hi\n")
        for terminal in DictatingField.terminals {
            app.change { $0.bundleID = terminal }
            #expect(await field.breakLine("\n") == .noLineBreaks)
        }
        app.change { $0.bundleID = "com.apple.Terminal" }
        let piece = try await typed("ls", into: field)
        #expect(await field.replace(piece, with: "a\nb") == .refused(.unreadable), "nor by way of a change")
        #expect(app.text == "Hi\nls")
        app.change { $0.bundleID = "com.apple.Notes"; $0.secureInput = true }
        #expect(await field.breakLine("\n") == .blockedSecureInput)
        #expect(await field.isSecure())
    }

    @Test func aWholeDictationWithEditsLeavesTheClipboardAndTheUsersTextAlone() async {
        let (app, field) = make("Note:")
        let dictation = Dictation(field: field) { nil }
        await dictation.begin()
        for sentence in ["buy milk", "Scratch that.", "Buy oat milk.", "New line.", "And eggs.", "Type scratch that."] {
            _ = await dictation.take(DictationCommand.parse(sentence) ?? .words(sentence), options: .init())
        }
        #expect(app.text == "Note: Buy oat milk.\nAnd eggs. Scratch that.")
        for _ in 0..<9 { _ = await dictation.take(.takeBack, options: .init()) }
        #expect(app.text == "Note:")
    }
}

// MARK: - The whole way from the microphone to the field

private actor SilentMic: AudioCaptureSource {
    private var chunks: AsyncStream<Data>.Continuation?

    func start() async throws -> AudioCapture {
        stop()
        let (stream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        levelSink.finish()
        self.chunks = chunks
        return AudioCapture(chunks: stream, levels: levels)
    }

    func stop() {
        chunks?.finish()
        chunks = nil
    }

    func feed() { chunks?.yield(Data(repeating: 1, count: 1280)) }
}

/// A recogniser that hears what the test says.
private final class ScriptedRecogniser: SpeechSession {
    let events: AsyncStream<TranscriptEvent>
    let config: ScribeConfig
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private let last = Mutex("")

    init(_ config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws { continuation.yield(.started) }
    func send(pcm: Data) async {}
    func commit() async { continuation.yield(.committed(last.withLock { $0 })) }
    func close() async { continuation.finish() }

    func say(_ sentence: String) {
        continuation.yield(.partial(sentence))
        continuation.yield(.committed(sentence))
    }
    /// Said right before Dictate is let go: committed as the mic closes.
    func sayLast(_ sentence: String) {
        last.withLock { $0 = sentence }
        continuation.yield(.partial(sentence))
    }
}

private final class ScriptedBrain: Brain {
    struct Session: BrainSession {
        let brain: ScriptedBrain

        func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
            brain.tasks.withLock { $0.append(request.task) }
            let reply = brain.reply.withLock { $0 }
            return AsyncThrowingStream { stream in
                if let reply {
                    stream.yield(.end(reply: reply, more: false))
                    stream.finish()
                } else {
                    stream.finish(throwing: SuperdiveError.brain("offline"))
                }
            }
        }
        func close() async {}
    }

    let tasks = Mutex<[String]>([])
    let reply = Mutex<String?>(nil)
    let opened = Mutex(0)
    var supportsStreaming: Bool { get async { true } }
    func plan(_ request: BrainRequest) async throws -> Plan { throw SuperdiveError.brain("no plans here") }
    func open(effort: String?) async -> any BrainSession {
        opened.withLock { $0 += 1 }
        return Session(brain: self)
    }
}

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

@MainActor
@Suite struct DictationSessionTests {
    private final class Box: Sendable {
        let app = FakeFieldApp()
        let brain = ScriptedBrain()
        let brains = Mutex(0)
        let mic = SilentMic()
        let recognisers = Mutex<[ScriptedRecogniser]>([])
        var recogniser: ScriptedRecogniser? { recognisers.withLock { $0.last } }
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + Starved.patience
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func run(_ prepare: (SettingsStore) -> Void = { _ in },
                     _ body: (LiveSessionController, SettingsStore, Box) async throws -> Void) async throws {
        let suite = "superdive.tests.dictation.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.app.voiceMode = .pushToTalk
        settings.app.speechEngine = .elevenLabs
        settings.app.voiceLanguage = "et"
        settings.app.secondaryVoiceLanguage = "en"
        prepare(settings)
        let box = Box()
        let ears = Ears(microphone: box.mic, computer: SilentMic()) { config in
            let recogniser = ScriptedRecogniser(config)
            box.recognisers.withLock { $0.append(recogniser) }
            return recogniser
        }
        let controller = LiveSessionController(
            settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: ["ELEVENLABS_API_KEY": "test-key"], devFiles: []),
            makeBrain: { _ in box.brains.withLock { $0 += 1 }; return box.brain }, diagnostics: nil, ears: ears,
            dictationField: DictatingField(accessibility: box.app, keys: box.app.keys))
        try await body(controller, settings, box)
        controller.stop()
        controller.shutdown()
    }

    /// Presses Dictate and waits until the recogniser listens.
    private func dictate(_ controller: LiveSessionController, _ box: Box) async throws -> ScriptedRecogniser {
        let before = box.recognisers.withLock { $0.count }
        controller.startDictation()
        #expect(controller.isDictating)
        #expect(await waitUntil { box.recognisers.withLock { $0.count } > before })
        await box.mic.feed()
        let recogniser = try #require(box.recogniser)
        return recogniser
    }

    @Test func sentencesAndEditsReachTheFieldInOrderWithNoModel() async throws {
        try await run { $0.app.vocabulary = Vocabulary("Superscribe") } _: { controller, settings, box in
            let recogniser = try await dictate(controller, box)
            #expect(recogniser.config.keyterms == ["Superscribe"], "the user's words, no app names")
            #expect(controller.dictationLead == nil)
            for sentence in ["Open super scribe.", "No, not that.", "Scratch that.", "Add Haugas to my words.", "Ask haugas."] {
                recogniser.say(sentence)
            }
            #expect(await waitUntil { box.app.text == "Open Superscribe. Ask Haugas." })
            #expect(settings.app.vocabulary.words == ["Superscribe", "Haugas"])
            recogniser.sayLast("Scratch that.")
            #expect(await waitUntil { !controller.partialTranscript.isEmpty })
            controller.stopDictation()
            #expect(await waitUntil { box.app.text == "Open Superscribe." })
            #expect(await waitUntil { controller.notice == "Removed “Ask Haugas.”" })
            #expect(box.brains.withLock { $0 } == 0, "no Brain was even made")
        }
    }

    @Test func aSentenceIsTypedInTheOtherLanguageOrAsSpoken() async throws {
        try await run { $0.app.dictationLanguage = "en" } _: { controller, _, box in
            box.brain.reply.withLock { $0 = "Hello." }
            let recogniser = try await dictate(controller, box)
            #expect(controller.dictationLead == "Dictating in English…")
            #expect(await waitUntil { box.brain.opened.withLock { $0 } == 1 }, "its session opens before the first sentence")
            #expect(box.brain.tasks.withLock { $0.isEmpty })
            recogniser.say("Tere.")
            #expect(await waitUntil { box.app.text == "Hello." })
            box.brain.reply.withLock { $0 = nil }
            recogniser.say("Kuidas läheb?")
            #expect(await waitUntil { box.app.text == "Hello. Kuidas läheb?" })
            #expect(await waitUntil { controller.notice == "Typed as spoken: the translation didn't come." })
            recogniser.say("Dikteeri nagu räägin.")
            #expect(await waitUntil { controller.dictationLead == nil })
            let asked = box.brain.tasks.withLock { $0.count }
            recogniser.say("Nägemist.")
            #expect(await waitUntil { box.app.text == "Hello. Kuidas läheb? Nägemist." })
            #expect(box.brain.tasks.withLock { $0.count } == asked)
        }
    }

    @Test func nothingIsTranslatedWhenOnlyThatLanguageIsSpoken() async throws {
        try await run { settings in
            settings.app.dictationLanguage = "en"
            settings.app.voiceLanguage = "en"
            settings.app.secondaryVoiceLanguage = ""
        } _: { controller, _, box in
            let recogniser = try await dictate(controller, box)
            #expect(controller.dictationLead == nil)
            recogniser.say("Hello.")
            #expect(await waitUntil { box.app.text == "Hello." })
            #expect(box.brains.withLock { $0 } == 0)
        }
    }

    @Test func aChangeSaidAsDictateIsLetGoIsStillMade() async throws {
        try await run { controller, _, box in
            box.brain.reply.withLock { $0 = "See you at 5." }
            let recogniser = try await dictate(controller, box)
            recogniser.say("I will be seeing you at five o'clock then.")
            #expect(await waitUntil { !box.app.text.isEmpty })
            #expect(box.brains.withLock { $0 } == 0)
            recogniser.sayLast("Make it shorter.")
            #expect(await waitUntil { box.brain.opened.withLock { $0 } == 1 }, "ready while it is still being said")
            controller.stopDictation()
            #expect(await waitUntil { box.app.text == "See you at 5." })
            #expect(await waitUntil { controller.notice == "Done. Say “scratch that” to undo it." })
            // Dictate again, to take it back.
            let again = try await dictate(controller, box)
            again.say("Kustuta see.")
            #expect(await waitUntil { box.app.text == "I will be seeing you at five o'clock then." })
        }
    }

    @Test func aRequestChangesTheSettingAndStartsNoTask() async throws {
        try await run { controller, settings, box in
            controller.submit("Add Haugas to my words.")
            #expect(settings.app.vocabulary.words == ["Haugas"])
            #expect(controller.notice == "Added “Haugas” to your words.")
            controller.submit("remove haugas from my words", origin: .pushToTalk)
            #expect(settings.app.vocabulary.isEmpty)
            #expect(controller.tasksStarted == 0 && !controller.hasTask)

            controller.submit("Dikteeri inglise keeles.", origin: .openMic)
            #expect(settings.app.dictationLanguage == "en")
            #expect(await waitUntil { controller.isDictating }, "and dictation starts")
            #expect(controller.dictationLead == "Dictating in English…")
            #expect(controller.tasksStarted == 0)
        }
    }

    /// A coding agent, or a schedule, can't change what the user's words do.
    @Test func onlyTheUserChangesTheSettings() {
        for sentence in ["add Haugas to my words", "dictate in English"] {
            for origin in [RequestOrigin.typed, .pushToTalk, .openMic] {
                #expect(LiveSessionController.dictationSetting(in: sentence, origin: origin) != nil)
            }
            for origin in [RequestOrigin.agent, .later] {
                #expect(LiveSessionController.dictationSetting(in: sentence, origin: origin) == nil)
            }
        }
    }

    @Test func stopDropsWhatHasNotGoneInYet() async throws {
        try await run { $0.app.dictationLanguage = "en" } _: { controller, _, box in
            box.brain.reply.withLock { $0 = "Hello." }
            let recogniser = try await dictate(controller, box)
            recogniser.say("Tere.")
            #expect(await waitUntil { box.app.text == "Hello." })
            recogniser.sayLast("Ja veel midagi.")
            #expect(await waitUntil { !controller.partialTranscript.isEmpty })
            controller.stop()
            #expect(!controller.isDictating)
            try? await Task.sleep(for: .milliseconds(50))
            #expect(box.app.text == "Hello.")
        }
    }
}

@Suite struct DictationPreferencesTests {
    @Test @MainActor func theyAreKeptAndOldSettingsReadAsBefore() throws {
        var app = AppPreferences()
        #expect(app.dictationLanguage == "" && app.vocabulary.isEmpty)
        #expect(app.brainPreferences == nil)
        app.vocabulary.text = "Superscribe\nhau gas = Haugas"
        app.dictationLanguage = "et"
        #expect(try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(app)) == app)
        let odd = Data(#"{"dictationLanguage": 5, "vocabulary": ["x"], "showDebugStrip": true}"#.utf8)
        let read = try JSONDecoder().decode(AppPreferences.self, from: odd)
        #expect(read.dictationLanguage == "" && read.vocabulary.isEmpty && read.showDebugStrip)
        // The Brain gets them after the instructions; the feedback report counts only the instructions.
        app.customInstructions = "Use Apple Mail"
        #expect(app.brainPreferences == "Use Apple Mail\nSpell these names and terms exactly like this: Superscribe, Haugas.")
        #expect(app.brainInstructions == "Use Apple Mail")
        #expect(LiveSessionController.makePilotSetup(service: ServiceSettings(), pilot: PilotSettings(), app: app).instructions
                == app.brainPreferences)
    }

    @Test @MainActor func neitherLongInstructionsNorManyWordsAreCutForTheOther() throws {
        var app = AppPreferences()
        app.customInstructions = String(repeating: "x", count: AppPreferences.customInstructionsLimit)
        app.vocabulary.text = (1...200).map { "Haugas\($0)" }.joined(separator: "\n")
        let sent = try #require(app.brainPreferences)
        #expect(sent.hasSuffix("."))
        #expect(sent.count <= BrainPrompt.maxInstructionsCharacters)
    }
}
