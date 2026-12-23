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
        // An Ollama server that isn't running has no stand-in: the task doesn't start (`OllamaVisionEngine.problem`).
        #expect(vision(.ollama).contains("The server has to be running"))
        #expect(vision(.ollama).contains("Jev doesn't stand in for it"))
        let prepare = try #require(try AppSource("Sources/Superdive/Session/LiveSessionController.swift").body(of: "private func prepare("))
        #expect(AppSource.calls("ollamaVisionEngine.problem(with:", before: ["beginEarly()", "beginEyes(eyes)", "bringBack()"], in: prepare))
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
            #expect(text.contains("only sentences that start with “Superdive”, direct follow-ups to what it showed, and “stop”, "
                + "“wait” or “resume” during a task are acted on"))
        }
        for (word, control) in Self.controls {
            #expect(VoiceRouting.route(word, mode: .openMic, busy: true) == .control(control), "\(word)")
        }
        #expect(text(filters: true, jev: true).contains("Jev reads each sentence"))
        #expect(!text(filters: false, jev: true).contains("Jev"))
        // The timer runs from the last sentence said to Superdive, not from silence, and a task holds the mic open.
        #expect(VoiceRouting.openMicIdle == .seconds(60))
        #expect(VoiceRouting.taskKeepsMicOpen(taskRunning: true, paused: false, reviewWaiting: false))
        #expect(text(filters: true, jev: true).contains("a minute after the last thing you said to Superdive (a running task"))
    }

    private static let controls: [(String, SpokenControl)] = [("stop", .stop), ("wait", .pause), ("resume", .resume)]

    /// With the filter off the open mic takes every sentence but these (`SpokenRouter.heard` drops the speakers').
    @Test func theOpenMicTextSaysWhatIsLeftOutWithTheFilterOff() {
        let texts = [SettingsCopy.voice(.openMic, filtersSideTalk: false, engine: .local, hasJevKey: true), SettingsCopy.sideTalkHelp]
        for text in texts {
            #expect(text.contains("what may have come from the speakers and, during a task, single words other than “stop”, “wait” and “resume”"))
        }
        func taken(_ words: String) -> Bool { LiveSessionController.allowsActiveTaskOpenMicSentence(words, filterSideTalk: false) }
        #expect(!taken("Chrome") && !taken("okay um"))
        #expect(taken("use Chrome"))
        for (word, _) in Self.controls { #expect(taken(word), "\(word)") }
    }

    /// The notice says what helps: the name in front goes through while the speakers play (`AppSpokenRouterTests`), and
    /// names no button by its tooltip.
    @Test func theSpeakersNoticeSaysWhatWorks() {
        #expect(VoiceRouting.speakersNotice.contains("“Superdive” first"))
        #expect(!VoiceRouting.speakersNotice.contains("Stop listening"))
        #expect(VoiceRouting.route("Superdive, open Notes", mode: .openMic, busy: false) == .run("open Notes"))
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
        // A watch's next step runs as `.later` too.
        #expect(SettingsCopy.approval(.automatic).contains("What a coding agent, a schedule or a watch asks for still waits for you"))
    }

    /// `Pilot.approve` lets the user's own tasks through with Never ask, in every app; `handleHiddenApp` asks all the same.
    @Test func neverAskSaysWhichCardsStillShow() throws {
        let text = SettingsCopy.approval(.automatic)
        #expect(!text.contains("no review cards"))
        #expect(text.contains("asks before a task may see an app you hid"))
        #expect(HiddenAppsList.footer.contains("With Never ask (fully automatic), your own tasks don't wait."))
        #expect(SettingsCopy.backgroundMode.contains("with Never ask (fully automatic), your own tasks don't ask"))
        #expect(try !AppSource("Sources/Superdive/Settings/HiddenAppsSection.swift").text.contains("always asks"))
        // "Still refused", also with Never ask.
        #expect(SafetyRules.refusal(typing: "sudo rm -rf /") != nil)
        #expect(text.contains("delete folders, wipe a disk or run as an administrator are still refused"))
    }

    /// `SessionEnd`: such a card never counts down, and with Never ask the user's own restart shows none.
    @Test func theApprovalTextsSayWhatHappensToARestart() {
        let countdown = SettingsCopy.approval(.countdown(seconds: 5)), automatic = SettingsCopy.approval(.automatic)
        #expect(countdown.contains("Restarting, shutting down and logging out, payments, "))
        #expect(countdown.hasSuffix("always wait for your answer."))
        #expect(automatic.contains("When you ask it to restart, shut down or log out, it does that without a card too."))
    }

    /// The texts promise "password managers", not a few of them.
    @MainActor @Test func everyPasswordManagerSuperdiveKnowsIsPrivate() {
        #expect(HiddenAppsList.passwordManagers == PilotSettings.passwordManagers)
        for bundleID in HiddenAppsList.passwordManagers {
            #expect(AgentAccess.refusal(for: AppInfo(name: "X", bundleID: bundleID), sensitiveApps: [])?.contains("password managers") == true, "\(bundleID)")
            let app = HiddenApp(bundleID: bundleID, name: "X")
            let row = HiddenAppsList.rows(hidden: [], sensitive: [], added: [app], installed: [:]).first
            #expect(row?.asksAnyway == true, "\(bundleID)")
        }
        for text in [SettingsCopy.approval(.countdown(seconds: 5)), SettingsCopy.codingAgents, VoiceReviewSettingsSection.footer] {
            #expect(text.contains("password managers"))
        }
    }

    // MARK: Tasks

    /// Grammar's commands never reach the Brain, which is what gets the instructions.
    @Test func theInstructionsTextLeavesOutSimpleCommands() {
        #expect(!SettingsCopy.customInstructions.contains("every new task"))
        #expect(SettingsCopy.customInstructions.contains("that the Brain plans"))
        #expect(SettingsCopy.customInstructions.contains("“open Notes”"))
        #expect(Grammar.parse("open Notes", apps: ["Notes"]) == .openApp("Notes"))
    }

    @Test func theRepeatedTasksTextsSayWhatIsKeptAndWhere() {
        let kept = SettingsCopy.repeatedTasks
        #expect(SettingsCopy.repeatedTasksHelp.contains("If the steps don't begin with opening an app, you have to be in the same app"))
        let ownWords = "type hello world"
        // One line of the list for each thing that is never kept.
        #expect(Recipe.replayable(Step(kind: .click, target: "Send", risky: true), request: ownWords) == nil)
        #expect(kept.contains("send, delete, pay or post"))
        #expect(Recipe.replayable(Step(kind: .type, text: "Dear Anna"), request: ownWords) == nil)
        #expect(Recipe.replayable(Step(kind: .type, text: "hello world"), request: ownWords) != nil)
        #expect(kept.contains("text that wasn't in your own words"))
        #expect(Recipe.replayable(Step(kind: .drag, target: "a", toTarget: "b"), request: ownWords) == nil)
        #expect(Recipe.replayable(Step(kind: .draw, target: "a"), request: ownWords) == nil)
        #expect(kept.contains("drags and drawings"))
        #expect(Recipe.asksForAnAnswer("what's my next meeting"))
        #expect(kept.contains("questions"))
        #expect(kept.contains("more than \(Recipe.maxSteps) steps"))
        for part in ["hidden apps", "in the background", "plan again", "corrected, stopped or declined"] { #expect(kept.contains(part), "\(part)") }
    }

    /// `T3CodeVoiceCommand` is answered before anything a schedule starts reaches a review card.
    @Test func theSchedulesTextNamesTheOneThingThatGoesWithoutACard() throws {
        #expect(SettingsCopy.later.contains("except a message to T3 Code, which goes at once"))
        #expect(T3CodeVoiceCommand.parse("tell T3 Code to run the tests") != nil)
        #expect(try AppSource("Sources/Superdive/Settings/LaterSettingsSection.swift").text.contains("Text(SettingsCopy.later)"))
    }

    /// Each kind of step the text names asks for the front, and the text names no step there isn't.
    @Test func theBackgroundTextNamesStepsThatNeedTheFront() {
        for kind in [StepKind.scroll, .drag, .rightClick] {
            guard case .foreground = BackgroundPolicy.decide(.init(kind: kind, appClass: .appKit, keyWindow: true)) else {
                Issue.record("\(kind) works in the background")
                continue
            }
        }
        for key in ["s", "z"] {
            let chord = KeyChord(modifiers: [.command], key: key)
            guard case .foreground = BackgroundPolicy.decide(.init(kind: .key, appClass: .appKit, keys: chord, keyWindow: true)) else {
                Issue.record("⌘\(key) works in the background")
                continue
            }
        }
        for text in [SettingsCopy.backgroundMode, SetupCopy.backgroundNote] {
            #expect(!text.lowercased().contains("hover"))
            #expect(text.contains("scrolling, dragging") && text.contains("right-click") && text.contains("opening a menu"))
            #expect(text.contains("Save") && text.contains("Undo"))
        }
    }

    /// Everything that looks at the screen (`docs/privacy.md` has the same list).
    @Test func setupSaysWhenTheScreenIsCaptured() {
        for part in ["only while a task runs or Superdive starts planning as you talk", "that stops when the task pauses or ends",
                     "One window is captured while Superdive watches", "a coding agent you let in asks for one", "T3 Code's QR code"] {
            #expect(SetupCopy.diskPrivacy.contains(part), "\(part)")
        }
    }

    @Test func theWaitingReviewNamesTheButtonBesideIt() {
        #expect(HUDCopy.pausedReviewWaiting == "Review waiting. Press Show review.")
        #expect(HUDCopy.pausedReviewWaiting.contains(HUDCopy.showReview))
    }

    @Test func theCodingAgentsTextSaysEscapeTwiceStopsAnywhere() throws {
        #expect(SettingsCopy.codingAgents.contains("so does Escape twice, whatever app you are in"))
        #expect(try AppSource("Sources/Superdive/Settings/CodingAgentsSettingsSection.swift").text.contains("Text(SettingsCopy.codingAgents)"))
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
