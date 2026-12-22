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
        /// The app isn't named, as one the user hides.
        var hidden = false
        /// What Accessibility on this Mac knows of the app all the same.
        var isTerminal = false
        var pid: Int32 = 9
        var copied: String?
        /// Each text handed over to be kept, on its own.
        var copies: [String] = []
        var looks = 0
    }

    let state = Mutex(State())
    func change(_ body: @Sendable (inout State) -> Void) { state.withLock { body(&$0) } }
    var text: String { state.withLock { $0.text } }
    var now: State { state.withLock { $0 } }

    var keys: DictatingField.Keys {
        .init(paste: { [self] text in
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
        }, copy: { [self] text in state.withLock { $0.copied = text; $0.copies.append(text) } })
    }

    private static func put(_ text: String, in state: inout State) {
        state.text = (state.text as NSString).replacingCharacters(in: state.selection, with: text)
        state.selection = NSRange(location: state.selection.location + text.utf16.count, length: 0)
    }

    private static func place(_ state: State) -> DictationPlace { DictationPlace(pid: state.pid, field: 4, location: state.selection.location) }

    func frontmostApp() async -> AppInfo? { now.hidden ? .hiddenApp(pid: 9) : AppInfo(name: "Notes", bundleID: now.bundleID) }
    func dictationSpot() async -> DictationSpot? {
        let state = state.withLock { state in
            state.looks += 1
            return state
        }
        return DictationSpot(pid: state.pid, field: 4, caret: state.selection.location, selects: state.selection.length > 0,
                             isSecure: state.secureInput, isTerminal: state.isTerminal)
    }
    func actionableElement(at point: CGPoint) async -> UIElement? { nil }
    func lookalikes(of element: UIElement) async -> [UIElement] { [] }
    func focusedElement() async -> UIElement? { nil }
    func focusedValue() async -> String? { nil }
    func summary(limit: Int) async -> [UIElement] { [] }
    func isSecureInputActive() -> Bool { now.secureInput }

    func dictationTarget() async -> DictationTarget? {
        let state = now
        guard state.readable else { return DictationTarget(isSecure: false, caret: .unknown, isTerminal: state.isTerminal) }
        return DictationTarget(isSecure: false, caret: DictationTarget.caret(in: state.text, at: state.selection.location),
                               place: Self.place(state), isTerminal: state.isTerminal)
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

    /// A terminal shows its line as text that can be selected, but Delete and Paste go to the shell: "scratch that" would
    /// take one letter, and a change would come after what it changes.
    @Test func textInATerminalIsNeverChanged() async throws {
        let terminals: [@Sendable (inout FakeFieldApp.State) -> Void] = DictatingField.terminals.sorted().map { id in { $0.bundleID = id } } + [
            { $0.hidden = true; $0.isTerminal = true }, { $0.bundleID = "com.microsoft.VSCode"; $0.isTerminal = true },
        ]
        for terminal in terminals {
            let (app, field) = make()
            app.change(terminal)
            let piece = try await typed("git status", into: field)
            #expect(await field.standing(of: piece) == .unreadable, "said before a model is asked")
            #expect(await field.replace(piece, with: "") == .refused(.unreadable))
            #expect(await field.replace(piece, with: "git diff") == .refused(.unreadable))
            #expect(app.text == "git status")
            #expect(app.now.deletes == 0 && app.now.pastes == ["git status"] && app.now.selection.length == 0)
            let dictation = Dictation(field: field) { nil }
            await dictation.begin()
            _ = await dictation.take(.words("again"), options: .init())
            let answer = await dictation.take(.takeBack, options: .init())
            #expect(answer == .refused(.unreadable) && answer.notice?.isEmpty == false, "with a reason")
        }
    }

    @Test func aHiddenTerminalGetsNoLineBreakAndAHiddenAppIsNotNamed() async throws {
        let (app, field) = make("ls")
        app.change { $0.hidden = true; $0.isTerminal = true }
        #expect(await field.breakLine("\n") == .noLineBreaks)
        #expect(app.text == "ls" && app.now.pastes.isEmpty)
        app.change { $0.isTerminal = false }
        guard case .inserted(_, let name) = await field.breakLine("\n") else { Issue.record("not typed"); return }
        #expect(name == nil)
    }

    @Test func whichAppsAreTerminals() {
        #expect(AXAccessibility.isTerminal(owner: "com.googlecode.iterm2", label: nil))
        #expect(AXAccessibility.isTerminal(owner: "com.apple.Terminal", label: "shell"))
        #expect(AXAccessibility.isTerminal(owner: "com.microsoft.VSCode", label: "Terminal 1, zsh"))
        #expect(!AXAccessibility.isTerminal(owner: "com.microsoft.VSCode", label: "main.swift"))
        #expect(!AXAccessibility.isTerminal(owner: "com.apple.Notes", label: "Terminal"), "a note about one")
        #expect(!AXAccessibility.isTerminal(owner: nil, label: "Terminal"))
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
    private var voice: AsyncStream<VoiceActivity>.Continuation?
    private(set) var starts = 0

    func start() async throws -> AudioCapture {
        stop()
        starts += 1
        let (stream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        let (activity, voice) = AsyncStream.makeStream(of: VoiceActivity.self)
        levelSink.finish()
        self.chunks = chunks
        self.voice = voice
        return AudioCapture(chunks: stream, levels: levels, voice: activity)
    }

    func stop() {
        chunks?.finish()
        chunks = nil
        voice?.finish()
        voice = nil
    }

    func feed() { chunks?.yield(Data(repeating: 1, count: 1280)) }

    /// The user is heard speaking.
    func speak() {
        voice?.yield(.speechStarted(at: .now))
        feed()
    }
}

/// A recogniser that hears what the test says.
private final class ScriptedRecogniser: SpeechSession {
    let events: AsyncStream<TranscriptEvent>
    let config: ScribeConfig
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private let last = Mutex("")
    private let answers = Mutex(true)

    init(_ config: ScribeConfig) {
        self.config = config
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws { continuation.yield(.started) }
    func send(pcm: Data) async {}
    func commit() async { if answers.withLock({ $0 }) { continuation.yield(.committed(last.withLock { $0 })) } }
    func close() async { continuation.finish() }

    func say(_ sentence: String) {
        continuation.yield(.partial(sentence))
        continuation.yield(.committed(sentence))
    }
    func hear(_ event: TranscriptEvent) { continuation.yield(event) }
    /// The connection goes.
    func drop() { continuation.finish() }
    /// The connection stalls: no commit is answered any more.
    func stall() { answers.withLock { $0 = false } }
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
                Task {
                    while brain.thinks.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
                    if let reply {
                        stream.yield(.end(reply: reply, more: false))
                        stream.finish()
                    } else {
                        stream.finish(throwing: SuperdiveError.brain("offline"))
                    }
                }
            }
        }
        func close() async { brain.closed.withLock { $0 += 1 } }
    }

    let tasks = Mutex<[String]>([])
    let reply = Mutex<String?>(nil)
    let opened = Mutex(0)
    let closed = Mutex(0)
    /// Its answers wait until this is off.
    let thinks = Mutex(false)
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
        let locked = Mutex(false)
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
        let defaults = try #require(MemoryDefaults(suiteName: suite))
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
            makeBrain: { _ in box.brains.withLock { $0 += 1 }; return box.brain }, diagnostics: nil,
            // In memory: a failed expectation prints the session, and the real store would ask for the Keychain.
            t3CodeTokens: .inMemory(), screenIsLocked: { box.locked.withLock { $0 } }, ears: ears,
            dictationField: DictatingField(accessibility: box.app, keys: box.app.keys), signals: .quiet)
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

    // MARK: What happens around it

    /// A translation may take seconds after Dictate is let go. What the user does about the mic meanwhile stands.
    @Test func theOpenMicComesBackOnlyWhenNothingWasDoneAboutItMeanwhile() async throws {
        let ways: [(name: String, act: (HUDModel, LiveSessionController) -> Void, comesBack: Bool)] = [
            ("nothing", { _, _ in }, true),
            ("dictated again", { hud, _ in hud.dictate(); hud.dictate() }, true),
            ("muted while dictating again", { hud, session in hud.dictate(); session.setMicMuted(true) }, false),
            ("Talk on and off", { hud, _ in hud.toggleListening(); hud.toggleListening() }, false),
            ("Type", { hud, _ in hud.beginComposing() }, false),
            ("closed from the orb", { hud, _ in hud.closeSession() }, false),
        ]
        for way in ways {
            try await run { $0.app.voiceMode = .openMic; $0.app.dictationLanguage = "en" } _: { controller, settings, box in
                let hud = HUDModel(session: controller, settings: settings)
                controller.hud = hud
                hud.toggleListening()
                #expect(await waitUntil { await box.mic.starts == 1 })
                box.brain.reply.withLock { $0 = "Hello." }
                box.brain.thinks.withLock { $0 = true }
                let recogniser = try await dictate(controller, box)
                recogniser.say("Tere.")
                #expect(await waitUntil { box.brain.tasks.withLock { $0.count } == 1 })
                hud.dictate()
                #expect(await waitUntil { controller.isFinishingDictation && !controller.micLive })
                way.act(hud, controller)
                box.brain.thinks.withLock { $0 = false }
                #expect(await waitUntil { !controller.isFinishingDictation && !controller.isDictating })
                #expect(await waitUntil { box.app.text == "Hello." })
                let opens = way.comesBack
                #expect(await waitUntil { controller.micLive == opens }, "\(way.name)")
                try await Task.sleep(for: .milliseconds(50))
                let live = controller.micLive
                #expect(live == opens, "\(way.name)")
            }
        }
    }

    /// Typing to Superdive closes the mic without the end the mic otherwise tells.
    @Test func typingToSuperdiveEndsTheDictationToo() async throws {
        try await run { $0.app.dictationLanguage = "en" } _: { controller, settings, box in
            let hud = HUDModel(session: controller, settings: settings)
            controller.hud = hud
            box.brain.reply.withLock { $0 = "Hello." }
            let recogniser = try await dictate(controller, box)
            recogniser.say("Tere.")
            #expect(await waitUntil { box.app.text == "Hello." })
            recogniser.hear(.partial("ja veel"))
            #expect(await waitUntil { controller.partialTranscript == "ja veel" })
            hud.beginComposing()
            #expect(hud.draft == "ja veel")
            #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
            #expect(await waitUntil { box.brain.closed.withLock { $0 } == box.brain.opened.withLock { $0 } }, "the model is let go")
            hud.cancelComposing()
            #expect(box.app.text == "Hello.")
        }
    }

    /// Dictate with the HUD's text field open: the words go into it, after what is typed there.
    @Test func dictatedWordsGoIntoTheOpenField() async throws {
        try await run { controller, settings, box in
            let hud = HUDModel(session: controller, settings: settings)
            controller.hud = hud
            hud.beginComposing()
            hud.draft = "Tell Anna"
            hud.dictate()
            #expect(controller.isDictating && hud.isComposing && hud.draft == "Tell Anna")
            #expect(await waitUntil { box.recogniser != nil })
            await box.mic.feed()
            let recogniser = try #require(box.recogniser)
            recogniser.say("I'm running late.")
            #expect(await waitUntil { hud.draft == "Tell Anna I'm running late." })
            recogniser.say("See you at six.")
            #expect(await waitUntil { hud.draft == "Tell Anna I'm running late. See you at six." })
            recogniser.say("Scratch that.")
            #expect(await waitUntil { hud.draft == "Tell Anna I'm running late." })
            hud.dictate()
            #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
            #expect(hud.isComposing && hud.draft == "Tell Anna I'm running late.")
            #expect(box.app.text.isEmpty && box.app.now.pastes.isEmpty)
            hud.cancelComposing()
        }
    }

    /// The HUD's text field with "Tell Anna" in it, and "Tere." dictated into it, whose translation is on its way.
    private func dictatedIntoTheField(_ body: (HUDModel, LiveSessionController, Box) async throws -> Void) async throws {
        try await run { $0.app.dictationLanguage = "en" } _: { controller, settings, box in
            let hud = HUDModel(session: controller, settings: settings)
            hud.endTyping = { _ in }
            controller.hud = hud
            box.brain.reply.withLock { $0 = "Hello." }
            box.brain.thinks.withLock { $0 = true }
            hud.beginComposing()
            hud.draft = "Tell Anna"
            hud.dictate()
            #expect(await waitUntil { box.recogniser != nil })
            await box.mic.feed()
            try #require(box.recogniser).say("Tere.")
            #expect(await waitUntil { box.brain.tasks.withLock { $0.count } == 1 })
            hud.dictate()
            #expect(await waitUntil { controller.isFinishingDictation && !controller.isDictating })
            #expect(hud.draft == "Tell Anna")
            try await body(hud, controller, box)
            #expect(box.app.text.isEmpty && box.app.now.copied == nil, "nothing goes to the app behind or on the clipboard")
        }
    }

    private func wordsAreIn(_ controller: LiveSessionController, _ box: Box) async throws {
        box.brain.thinks.withLock { $0 = false }
        #expect(await waitUntil { !controller.isFinishingDictation })
        try await Task.sleep(for: .milliseconds(40))
    }

    /// Return, before the last words are in: half of what they said mustn't run, and the rest mustn't be lost.
    @Test func whatIsSentWaitsForTheLastDictatedWords() async throws {
        try await dictatedIntoTheField { hud, controller, box in
            hud.submitDraft()
            #expect(hud.isComposing && controller.request == nil && controller.tasksStarted == 0)
            try await wordsAreIn(controller, box)
            #expect(await waitUntil { controller.request == "Tell Anna Hello." })
            #expect(!hud.isComposing && hud.draft.isEmpty)
        }
    }

    /// Typing on after that Return takes it back, and so does Escape.
    @Test(arguments: [false, true]) func typingOnTakesTheReturnBack(escapes: Bool) async throws {
        try await dictatedIntoTheField { hud, controller, box in
            hud.submitDraft()
            if escapes { hud.escapeComposing() } else { hud.disarmEscape(); hud.draft += " and Mart" }
            try await wordsAreIn(controller, box)
            #expect(hud.isComposing && controller.tasksStarted == 0)
            #expect(hud.draft == (escapes ? "Hello." : "Tell Anna and Mart Hello."))
        }
    }

    /// Closed before the last words are in, the field keeps them with the rest. Its Close button drops them too.
    @Test(arguments: ["Type", "Resume", "Close"]) func theFieldKeepsWordsThatComeAfterItCloses(way: String) async throws {
        try await dictatedIntoTheField { hud, controller, box in
            switch way {
            case "Type": hud.closeField()
            case "Resume": hud.resume()
            default: hud.cancelComposing()
            }
            #expect(!hud.isComposing)
            try await wordsAreIn(controller, box)
            #expect(hud.draft == (way == "Close" ? "" : "Tell Anna Hello."))
        }
    }

    /// Talk goes on from all of it, once it is in.
    @Test func talkFromTheFieldTakesTheLastDictatedWordsAlong() async throws {
        try await dictatedIntoTheField { hud, controller, box in
            hud.settings.app.voiceMode = .pushToTalk
            hud.talkPressed()
            try await wordsAreIn(controller, box)
            #expect(await waitUntil { controller.micLive && !controller.isDictating })
            #expect(!hud.isComposing && hud.draft.isEmpty && controller.takeSpokenDraft() == "Tell Anna Hello.")
        }
    }

    /// Stop and the Mac locking drop what was being dictated, and send nothing.
    @Test(arguments: [false, true]) func aDroppedDictationSendsNothing(locks: Bool) async throws {
        try await dictatedIntoTheField { hud, controller, box in
            hud.submitDraft()
            if locks { controller.screenLock.onLock() } else { controller.stop() }
            box.brain.thinks.withLock { $0 = false }
            try await Task.sleep(for: .milliseconds(80))
            #expect(controller.tasksStarted == 0 && hud.isComposing && hud.draft == "Tell Anna")
        }
    }

    /// A task in front types and clicks where the dictated words go; one behind the user's windows doesn't.
    @Test func dictationHoldsUpOnlyATaskInTheSameApp() {
        let mail = Venue.background(TargetWindow(app: AppInfo(name: "Mail", pid: 7), windowID: 1))
        #expect(VoiceRouting.dictationGoesIntoTask(at: .foreground, front: 9))
        #expect(!VoiceRouting.dictationGoesIntoTask(at: mail, front: 9))
        #expect(VoiceRouting.dictationGoesIntoTask(at: mail, front: 7))
    }

    /// A phone or a script can't open the microphone of a Mac nobody may be at.
    @Test func onlySomeoneAtTheMacOpensTheMicrophoneWithARequest() {
        for origin in [RequestOrigin.typed, .pushToTalk, .openMic] { #expect(LiveSessionController.opensMic(for: origin)) }
        for origin in [RequestOrigin.cli, .agent, .later, .laterOverheard] { #expect(!LiveSessionController.opensMic(for: origin)) }
    }

    /// From a phone or `--run`, it is only the setting: nobody at the Mac asked it to listen.
    @Test func onlySomeoneAtTheMacStartsDictatingWithARequest() async throws {
        try await run { controller, settings, box in
            controller.submit("Dictate in English.", origin: .cli)
            #expect(settings.app.dictationLanguage == "en")
            try await Task.sleep(for: .milliseconds(80))
            let live = controller.micLive, starts = await box.mic.starts
            #expect(!live && starts == 0)
            controller.submit("Dictate in English.")
            #expect(await waitUntil { controller.isDictating })
        }
    }

    @Test func nothingOpensTheMicrophoneOfALockedMac() async throws {
        for mode in VoiceMode.allCases {
            try await run { $0.app.voiceMode = mode } _: { controller, _, box in
                box.locked.withLock { $0 = true }
                controller.submit("Dictate in English.", origin: .openMic)
                controller.startDictation()
                controller.startListening()
                controller.setMicMuted(false)
                try await Task.sleep(for: .milliseconds(80))
                let live = controller.micLive || controller.isDictating, starts = await box.mic.starts
                #expect(!live && starts == 0)
            }
        }
    }

    // MARK: Where the words go

    /// The translation took a moment, and by then the user is in another app, or has selected something.
    @Test func aSentenceIsTypedOnlyWhereItWasSaid() async throws {
        let moves: [@Sendable (inout FakeFieldApp.State) -> Void] = [
            { $0.pid = 10 }, { $0.selection = NSRange(location: 0, length: 4) }, { $0.selection = NSRange(location: 2, length: 0) },
        ]
        for move in moves {
            try await run { $0.app.dictationLanguage = "en" } _: { controller, settings, box in
                box.app.change { $0.text = "Mine"; $0.selection = NSRange(location: 4, length: 0) }
                box.brain.reply.withLock { $0 = "Hello." }
                box.brain.thinks.withLock { $0 = true }
                let recogniser = try await dictate(controller, box)
                #expect(await waitUntil { box.app.now.looks > 0 })
                recogniser.say("Tere.")
                #expect(await waitUntil { box.brain.tasks.withLock { $0.count } == 1 })
                controller.stopDictation()
                #expect(await waitUntil { controller.isFinishingDictation })
                #expect(AgentTasks(session: controller, settings: settings) { false }.userActivity() != nil,
                        "a coding agent doesn't start among the words")
                box.app.change(move)
                box.brain.thinks.withLock { $0 = false }
                #expect(await waitUntil { box.app.now.copied == "Hello." })
                #expect(await waitUntil { controller.notice == VoiceRouting.dictationMovedNotice })
                #expect(box.app.text == "Mine" && box.app.now.pastes.isEmpty)
            }
        }
    }

    /// Scribe ends a sentence a second or more after its last word: long enough to click into another window.
    @Test func leavingBeforeTheSentenceIsInKeepsItFromTheNextApp() async throws {
        try await run { controller, _, box in
            let recogniser = try await dictate(controller, box)
            recogniser.say("First.")
            #expect(await waitUntil { box.app.text == "First." })
            let looks = box.app.now.looks
            recogniser.hear(.partial("my secret"))
            #expect(await waitUntil { box.app.now.looks > looks })
            #expect(await waitUntil { controller.partialTranscript == "my secret" })
            try await Task.sleep(for: .milliseconds(30))
            box.app.change { $0.pid = 10; $0.text = ""; $0.selection = NSRange(location: 0, length: 0) }
            recogniser.hear(.committed("My secret."))
            #expect(await waitUntil { box.app.now.copied == "My secret." })
            #expect(await waitUntil { controller.notice == VoiceRouting.dictationMovedNotice })
            #expect(box.app.text.isEmpty)
            // What is said there goes there.
            recogniser.say("Hello Anna.")
            #expect(await waitUntil { box.app.text == "Hello Anna." })
        }
    }

    @Test func aSentenceTakenForAnEchoIsKeptAndSaid() async throws {
        try await run { controller, _, box in
            let recogniser = try await dictate(controller, box)
            recogniser.hear(.echo("Can we meet on Thursday?"))
            #expect(await waitUntil { box.app.now.copied == "Can we meet on Thursday?" })
            #expect(await waitUntil { controller.notice == VoiceRouting.dictationEchoNotice })
            #expect(box.app.text.isEmpty)
            recogniser.say("Yes.")
            #expect(await waitUntil { box.app.text == "Yes." })
        }
    }

    /// The words showed, and no final text ever came for them.
    @Test func whatWasNotHeardToItsEndIsKeptAndSaid() async throws {
        try await run { controller, _, box in
            let recogniser = try await dictate(controller, box)
            recogniser.say("Hello.")
            recogniser.hear(.partial("see you on"))
            #expect(await waitUntil { controller.partialTranscript == "see you on" && box.app.text == "Hello." })
            controller.stopDictation()
            #expect(await waitUntil { controller.notice == VoiceRouting.dictationCutNotice })
            #expect(await waitUntil { box.app.now.copied == "see you on" })
            #expect(box.app.text == "Hello.")
        }
    }

    /// The connection goes while words show: they are on the clipboard at once, and as the dictation ends too it says so,
    /// not only where the rest went.
    @Test func whatShowedAsTheConnectionWentIsKeptAtOnce() async throws {
        let words = "thank you for the long letter you wrote last week"
        for letsGoFirst in [false, true] {
            try await run { controller, _, box in
                let recogniser = try await dictate(controller, box)
                recogniser.say("Hello.")
                recogniser.hear(.partial(words))
                #expect(await waitUntil { controller.partialTranscript == words && box.app.text == "Hello." })
                if letsGoFirst {
                    recogniser.stall()
                    controller.stopDictation()
                }
                recogniser.drop()
                #expect(await waitUntil { box.app.now.copied == words }, "let go first: \(letsGoFirst)")
                #expect(await waitUntil { controller.notice == VoiceRouting.dictationCutNotice })
                if !letsGoFirst {
                    let live = controller.isDictating
                    #expect(live, "it goes on")
                    controller.stopDictation()
                }
                #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
                #expect(controller.notice == VoiceRouting.dictationCutNotice)
                #expect(box.app.text == "Hello." && box.app.now.copies == [words])
            }
        }
    }

    /// Nothing of the last sentence ever showed: there is nothing to paste, and that is said instead of "Dictated".
    @Test func aSentenceThatNeverShowedIsSaidToBeMissing() async throws {
        for loses in ["never answered", "dropped"] {
            try await run { controller, _, box in
                let recogniser = try await dictate(controller, box)
                recogniser.say("Hello.")
                #expect(await waitUntil { box.app.text == "Hello." })
                await box.mic.speak()
                try await Task.sleep(for: .milliseconds(50))
                if loses == "dropped" { recogniser.drop() } else { recogniser.stall() }
                controller.stopDictation()
                #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
                let notice = controller.notice ?? ""
                #expect(notice.contains("missing"), "\(loses): \(notice)")
                #expect(box.app.now.copied == nil && box.app.text == "Hello.")
            }
        }
    }

    /// One sentence is on the clipboard, and the last never came: the end says both, not only where the first went.
    @Test func aMissingSentenceIsSaidAlsoWhenAnotherWasKept() async throws {
        try await run { controller, _, box in
            let recogniser = try await dictate(controller, box)
            recogniser.hear(.echo("Can we meet on Thursday?"))
            #expect(await waitUntil { controller.notice == VoiceRouting.dictationEchoNotice })
            await box.mic.speak()
            try await Task.sleep(for: .milliseconds(50))
            recogniser.stall()
            controller.stopDictation()
            #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
            let notice = controller.notice ?? ""
            #expect(notice.hasPrefix(VoiceRouting.dictationEchoNotice) && notice.contains("missing"), "\(notice)")
        }
    }

    /// The quota runs out while words show: they are on the clipboard, once, and the HUD says both.
    @Test func whatTheQuotaCutsOffIsKeptOnce() async throws {
        try await run { controller, _, box in
            let recogniser = try await dictate(controller, box)
            recogniser.hear(.partial("see you on"))
            #expect(await waitUntil { controller.partialTranscript == "see you on" })
            recogniser.hear(.error(.quotaExceeded, ""))
            #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
            #expect(box.app.now.copies == ["see you on"])
        }
    }

    /// A push-to-talk request that wasn't heard to its end is in the text field.
    @Test func aRequestCutOffIsInTheTextField() async throws {
        try await run { controller, settings, box in
            let hud = HUDModel(session: controller, settings: settings)
            controller.hud = hud
            let before = box.recognisers.withLock { $0.count }
            controller.startListening()
            controller.holdTalk(true)
            #expect(await waitUntil { box.recognisers.withLock { $0.count } > before })
            await box.mic.feed()
            let recogniser = try #require(box.recogniser)
            recogniser.hear(.committed("Delete the old drafts."))
            recogniser.hear(.partial("but keep"))
            #expect(await waitUntil { controller.partialTranscript == "Delete the old drafts. but keep" })
            recogniser.drop()
            try await Task.sleep(for: .milliseconds(50))
            controller.stopListening()
            #expect(await waitUntil { !controller.micLive })
            #expect(await waitUntil { hud.draft == "Delete the old drafts. but keep" })
            #expect(controller.tasksStarted == 0)
        }
    }

    /// Dictate pressed while Talk listens, and the mic muted while dictating: what was being said isn't thrown away.
    @Test func whatWasBeingSaidOutlivesTheOtherShortcut() async throws {
        try await run { controller, settings, box in
            let hud = HUDModel(session: controller, settings: settings)
            controller.hud = hud
            controller.startListening()
            #expect(await waitUntil { box.recogniser != nil })
            await box.mic.feed()
            try #require(box.recogniser).hear(.partial("write to Anna"))
            #expect(await waitUntil { controller.partialTranscript == "write to Anna" })
            let recogniser = try await dictate(controller, box)
            #expect(hud.draft == "write to Anna")
            recogniser.hear(.partial("see you on"))
            #expect(await waitUntil { controller.partialTranscript == "see you on" })
            controller.setMicMuted(true)
            #expect(await waitUntil { box.app.now.copied == "see you on" })
            #expect(await waitUntil { !controller.isFinishingDictation && controller.notice == VoiceRouting.dictationCutNotice })
            #expect(box.app.text.isEmpty)
        }
    }

    /// What a program prints moves a terminal's cursor, not the user.
    @Test func whatATerminalPrintsIsNoMoveOfTheUsers() async throws {
        for (moves, isTyped) in [(false, true), (true, false)] {
            try await run { $0.app.dictationLanguage = "en" } _: { controller, _, box in
                let before = "building 41%\n> "
                box.app.change {
                    $0.bundleID = "com.googlecode.iterm2"
                    $0.isTerminal = true
                    $0.text = before
                    $0.selection = NSRange(location: before.utf16.count, length: 0)
                }
                box.brain.reply.withLock { $0 = "Run the tests." }
                box.brain.thinks.withLock { $0 = true }
                let recogniser = try await dictate(controller, box)
                #expect(await waitUntil { box.app.now.looks > 0 })
                recogniser.say("Käivita testid.")
                #expect(await waitUntil { box.brain.tasks.withLock { $0.count } == 1 })
                let after = "building 41%\nbuilding 42%\n> "
                box.app.change {
                    $0.text = after
                    $0.selection = NSRange(location: after.utf16.count, length: 0)
                    if moves { $0.pid = 10 }
                }
                box.brain.thinks.withLock { $0 = false }
                if isTyped {
                    #expect(await waitUntil { box.app.text.hasSuffix("> Run the tests.") })
                    #expect(box.app.now.copied == nil)
                } else {
                    #expect(await waitUntil { box.app.now.copied == "Run the tests." })
                    #expect(box.app.now.pastes.isEmpty)
                }
            }
        }
    }

    /// Neither goes on the clipboard when it was said into a password field.
    @Test func whatIsSaidIntoAPasswordFieldIsNotKept() async throws {
        try await run { controller, _, box in
            box.app.change { $0.secureInput = true }
            let recogniser = try await dictate(controller, box)
            #expect(await waitUntil { box.app.now.looks > 0 })
            recogniser.hear(.echo("Correct horse."))
            recogniser.hear(.partial("battery staple"))
            #expect(await waitUntil { controller.partialTranscript == "battery staple" })
            controller.stopDictation()
            #expect(await waitUntil { !controller.isDictating && !controller.isFinishingDictation })
            #expect(controller.notice?.contains("password field") == true)
            #expect(box.app.now.copied == nil && box.app.text.isEmpty && box.app.now.pastes.isEmpty)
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
