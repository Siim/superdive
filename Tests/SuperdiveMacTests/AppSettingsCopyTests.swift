import CoreGraphics
import Foundation
import SuperdiveCore
import SuperdiveMac
import Testing

/// What Settings and Setup say, held against the code that does it.
@Suite struct AppSettingsCopyTests {
    private func vision(_ backend: ReflexBackend, _ profile: LocalMLXProfile = .unified, ready: Bool = true, jev: Bool = true,
                        groq: Bool = true) -> String {
        var settings = LocalVisionSettings()
        settings.backend = backend
        settings.mlxProfile = profile
        return SettingsCopy.vision(settings, modelsReady: ready, hasJevKey: jev, hasGroqKey: groq)
    }

    /// Every Brain turn carries the screen, whichever engine checks the steps.
    @Test func everyVisionEngineSaysTheBrainStillGetsAScreenshot() {
        for backend in [ReflexBackend.jev, .groq, .localMLX, .ollama] {
            #expect(vision(backend).contains("When your Brain plans a task, it"), "\(backend)")
            #expect(vision(backend).contains("gets a screenshot"), "\(backend)")
        }
        for profile in LocalMLXProfile.allCases {
            #expect(vision(.localMLX, profile).contains("happens on this Mac"), "\(profile)")
        }
    }

    /// `ResilientReflexes.resolveBackend`: Jev stands in for an engine that isn't ready, when it has a key.
    @Test func theVisionTextSaysWhenJevStandsIn() async throws {
        #expect(vision(.localMLX, ready: false).contains("Until the model is downloaded, Jev does these checks"))
        #expect(!vision(.localMLX, ready: true).contains("Jev"))
        #expect(!vision(.localMLX, ready: false, jev: false).contains("Jev"))
        #expect(vision(.groq, groq: false).contains("until you add one, Jev does these checks"))
        #expect(!vision(.groq).contains("Jev"))
        #expect(!vision(.groq, jev: false, groq: false).contains("Jev"))
    }

    @Test func theListeningTextNamesTheEngineInUse() {
        for mode in [VoiceMode.openMic, .wakePhrase] {
            let cloud = SettingsCopy.voice(mode, filtersSideTalk: true, engine: .elevenLabs, hasJevKey: true)
            let local = SettingsCopy.voice(mode, filtersSideTalk: true, engine: .local, hasJevKey: true)
            #expect(cloud.contains("ElevenLabs"), "\(mode)")
            #expect(!local.contains("ElevenLabs"), "\(mode)")
            #expect(local.contains("on this Mac"), "\(mode)")
        }
        #expect(SettingsCopy.computerAudio(.elevenLabs).contains("by ElevenLabs"))
        #expect(!SettingsCopy.computerAudio(.local).contains("ElevenLabs"))
        #expect(SettingsCopy.computerAudio(.local).contains("sends them to your Brain when it plans"))
        #expect(SettingsCopy.spokenReplies.contains("up to 500 characters"))
    }

    /// `VoiceRouting.runsUnjudged`: without a Jev key nobody can tell whom a sentence was meant for, so only the name and
    /// what directly follows an answer run.
    @Test func theOpenMicTextSaysWhatHappensWithoutAJevKey() {
        let context = AddressContext(utterance: "open notes")
        let now = ContinuousClock.now
        #expect(!VoiceRouting.runsChecked(probability: nil, context: context))
        #expect(!VoiceRouting.runsUnjudged(lastAnswer: nil, at: now, context: context))
        #expect(VoiceRouting.runsUnjudged(lastAnswer: ("It's 14:05.", now), at: now + .seconds(2), context: context))
        func text(filters: Bool, jev: Bool) -> String {
            SettingsCopy.voice(.openMic, filtersSideTalk: filters, engine: .elevenLabs, hasJevKey: jev)
        }
        for text in [text(filters: true, jev: false), SettingsCopy.sideTalkHelp] {
            #expect(text.contains("only sentences that start with “Superdive”, and direct follow-ups to what it showed, are acted on"))
        }
        #expect(text(filters: true, jev: true).contains("Jev reads each sentence"))
        #expect(!text(filters: false, jev: true).contains("Jev"))
        // The timer runs from the last sentence said to Superdive, not from silence, and a task holds the mic open.
        #expect(VoiceRouting.openMicIdle == .seconds(60))
        #expect(VoiceRouting.taskKeepsMicOpen(taskRunning: true, paused: false, reviewWaiting: false))
        #expect(text(filters: true, jev: true).contains("a minute after the last thing you said to Superdive (a running task"))
    }

    @Test func theWakePhraseTextNamesWhatNeedsNoName() {
        let text = SettingsCopy.voice(.wakePhrase, filtersSideTalk: true, engine: .elevenLabs, hasJevKey: true)
        for (word, control) in [("stop", SpokenControl.stop), ("wait", .pause)] {
            #expect(VoiceRouting.route(word, mode: .wakePhrase, busy: true) == .control(control))
            #expect(text.contains("“\(word)”"))
        }
        // Said to a colleague, "continue" mustn't restart a paused task.
        #expect(VoiceRouting.route("continue", mode: .wakePhrase, busy: true) != .control(.resume))
        #expect(!text.contains("“continue”"))
    }

    /// A snap is no more careful than the setting: only an agent's or a schedule's request always asks.
    @Test func soundTriggersFollowTheApprovalSetting() throws {
        #expect(!RequestOrigin.openMic.alwaysAsks)
        #expect(RequestOrigin.agent.alwaysAsks && RequestOrigin.later.alwaysAsks)
        let trigger = try #require(try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
            .body(of: "private func soundTriggered("))
        #expect(trigger.contains("origin: .openMic"))
        #expect(SettingsCopy.soundTriggers.contains("with Never ask, it runs without a card"))
        #expect(SettingsCopy.approval(.automatic).contains("What a coding agent or a schedule asks for still waits for you"))
    }

    /// `TakeoverFilter` while a card counts down: a move stops the countdown, a click outside leaves the card.
    @Test func theCountdownTextSaysTouchingTheMouseStopsIt() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        filter.reviewing = true
        filter.countingDown = true
        filter.holdsNudges = true
        // The first move only sets where the pointer is.
        _ = filter.handle(.init(kind: .mouseMoved, location: .zero, time: 0.5))
        let far = CGPoint(x: 400, y: 400)
        #expect(filter.handle(.init(kind: .mouseMoved, location: far, time: 1)) == .stoppedCountdown)
        #expect(filter.handle(.init(kind: .mouseDown, location: far, time: 2)) == .leftReview)
        #expect(SettingsCopy.approval(.countdown(seconds: 5)).contains("Touching the mouse stops the countdown, and the card waits"))
    }

    @Test func theAutoResumeHelpSaysWhatCancelsAndWhatStartsOver() {
        let start = ContinuousClock.now
        var moved = AutoResume(), clicked = AutoResume()
        moved.input(at: start)
        clicked.input(at: start)
        moved.input(at: start + .seconds(1), onlyMoved: true)
        clicked.input(at: start + .seconds(1))
        #expect(moved.isWaiting && !moved.declined)
        #expect(clicked.declined)
        #expect(SettingsCopy.autoResumeHelp.contains("Moving the mouse starts the countdown over."))
        #expect(!AutoResume.goesOn(target: 1, targetQuit: false, front: 2, own: 3))
        #expect(SettingsCopy.autoResumeHelp.contains("if the task's app is still in front"))
    }

    /// The pattern check refuses a labelled password and can't know an unlabelled one.
    @Test func theMemoryTextSaysTheSecretCheckCanMiss() {
        #expect(MemoryStore.looksLikeSecret("my password is hunter2"))
        #expect(!MemoryStore.looksLikeSecret("the word for the door is hunter two"))
        #expect(SettingsCopy.memory.contains("but can miss one"))
        #expect(SettingsCopy.memory.contains("sent to your Brain"))
    }

    @Test func theRemoteTextSaysItIsUnencryptedAndWhatAPhoneGets() {
        let text = SettingsCopy.phoneRemote(port: 4100)
        for part in ["port 4100", "without encryption", "every network", "the app in front", "the current request",
                     "the last reply or error", "what a waiting card asks", "with Never ask"] {
            #expect(text.contains(part), "\(part)")
        }
    }

    /// A time or "fastest" in the interface needs a measurement behind it. None of these had one.
    @Test func noTextPromisesASpeedNobodyMeasured() throws {
        for (path, text) in try Self.sources(in: ["Settings", "Setup", "Keys", "Logic"]) {
            for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                #expect(line.range(of: #""[^"]*~\s?\d[\d–-]*\s?(ms|s)\b"#, options: .regularExpression) == nil, "\(path): \(line)")
                #expect(line.range(of: #""[^"]*([Uu]ltra-fast|Fastest|[Zz]ero cloud|[Zz]ero CPU)"#, options: .regularExpression) == nil,
                        "\(path): \(line)")
            }
        }
    }

    // MARK: Nothing is asked for by looking

    static func sources(in folders: [String]) throws -> [(String, String)] {
        try folders.flatMap { folder in
            let root = DocsTests.root.appending(path: "Sources/Superdive/\(folder)")
            return try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".swift") }.sorted()
                .map { ("\(folder)/\($0)", try String(contentsOf: root.appending(path: $0), encoding: .utf8)) }
        }
    }

    /// Opening Settings or Setup contacts no server. A request there starts with something the user pressed or picked.
    @Test func showingSettingsOrSetupAsksNoServer() throws {
        let requests = ["refreshManifest", "loadList", "listModels", "onDetectOllama", "onRefresh", "refreshThreads", "snapshot(",
                        "onPair", "keys.test", "onDownload", "download(", "URLSession", "onWarmUp", "checkOrInstall"]
        var shown = 0
        for (path, text) in try Self.sources(in: ["Settings", "Setup"]) {
            for opener in [".onAppear {", ".task {", ".task(id:"] {
                var rest = text[...]
                while let found = rest.range(of: opener) {
                    let body = try #require(try Self.block(from: rest[found.lowerBound...]), "\(path)")
                    for request in requests { #expect(!body.contains(request), "\(path) asks for \(request) when it shows") }
                    shown += 1
                    rest = rest[found.upperBound...]
                }
            }
        }
        #expect(shown > 3)
        let speech = try AppSource("Sources/Superdive/Settings/LocalSpeechSettingsSection.swift").text
        #expect(speech.contains(".onChange(of: engine)"))
        #expect(speech.contains("if engine == .local { Task { await speechState.refreshManifest() } }"))
        #expect(speech.contains("if open { Task { await speechState.refreshManifest() } }"))
    }

    private static func block(from text: Substring) throws -> Substring? {
        guard let open = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        for index in text.indices[open...] {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1; if depth == 0 { return text[open...index] } }
        }
        return nil
    }
}
