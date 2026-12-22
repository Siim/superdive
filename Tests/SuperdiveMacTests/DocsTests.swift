import Foundation
import SuperdiveCore
import SuperdiveMac
import Testing

// G24: the guides state facts the code owns. These checks fail when the code changes and the guides don't.

@Suite struct DocsTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func read(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appending(path: path), encoding: .utf8)
    }

    /// The text of the page's `## title` section, up to the next `## ` heading.
    func section(_ title: String, of page: String) throws -> String {
        let after = try #require(page.components(separatedBy: "\n## \(title)\n").dropFirst().first, "no section \(title)")
        return after.components(separatedBy: "\n## ").first ?? after
    }

    @Test func theReadmeLinksEveryGuide() throws {
        let readme = try read("README.md")
        for guide in ["docs/user-guide.md", "docs/safety.md", "docs/privacy.md"] {
            #expect(readme.contains("](\(guide))"), "README doesn't link \(guide)")
            #expect(FileManager.default.fileExists(atPath: Self.root.appending(path: guide).path))
        }
    }

    /// The versions a permission list's name can differ on, from the app's minimum (macOS 26) and every later `since`
    /// in `PermissionNames.table`.
    static var nameVersions: [MacOSVersion] {
        [MacOSVersion(26)] + Set(PermissionNames.table.map(\.since).filter { $0 > MacOSVersion(26) }).sorted()
    }

    /// "macOS 27" for 27.0, "macOS 27.3" otherwise.
    static func label(_ version: MacOSVersion) -> String {
        version.minor == 0 && version.patch == 0 ? "macOS \(version.major)" : "macOS \(version)"
    }

    @Test func theUserGuideUsesEachMacOSVersionsPermissionNames() throws {
        let guide = try read("docs/user-guide.md")
        let versions = Self.nameVersions
        // The columns start where the table's names change, so moving a rename moves the guide's header.
        let columns = versions.enumerated().map { index, version in
            index > 0 && index == versions.count - 1 ? "\(Self.label(version)) and later" : Self.label(version)
        }
        let header = "| Setup needs | " + columns.joined(separator: " | ") + " |"
        #expect(guide.contains(header), "the guide's permission table header isn't \(header)")
        for permission in Permission.allCases where permission != .postEvents {
            let cells = versions.map { "| \(permission.title(on: $0)) " }.joined() + "|"
            #expect(guide.contains(cells), "the guide's row for \(permission) isn't \(cells)")
        }
        // The prose names the Accessibility rename where it starts, in the guide and the safety page.
        let renamed = try #require(PermissionNames.table.filter { $0.permission == .accessibility }.max { $0.since < $1.since })
        #expect(guide.contains("(on \(Self.label(renamed.since)), \(renamed.title))"))
        #expect(try read("docs/safety.md").contains("(\"\(renamed.title)\" on \(Self.label(renamed.since)))"))
    }

    @Test func theSafetyPageListsEverySensitiveApp() throws {
        let safety = try read("docs/safety.md")
        for bundleID in PilotSettings().sensitiveApps {
            #expect(safety.contains("`\(bundleID)`"), "safety.md doesn't list \(bundleID)")
        }
    }

    @Test func theSafetyPageListsEveryRiskyWord() throws {
        let line = try #require(try read("docs/safety.md").split(separator: "\n").first { $0.contains("contains a risky word:") })
        let listed = line.split(separator: ":", maxSplits: 1)[1].replacingOccurrences(of: " or ", with: ", ")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) }
        #expect(Set(listed) == Set(RiskWords.words))
    }

    /// Whole rows, so a value on the wrong row fails.
    @Test func theSafetyPageStatesTheDefaultLimits() throws {
        let safety = try read("docs/safety.md")
        let settings = PilotSettings()
        let rows = [
            "| Steps per task, across re-plans | \(settings.maxSteps) | Advanced thresholds › Step budget |",
            "| Time per task, not counting time paused or on a review card | \(settings.timeLimit.components.seconds) s | Advanced thresholds › Time limit |",
            "| Re-plans | \(settings.maxReplans) | Advanced thresholds › Re-plans |",
            "| Brain turns per task (first plan, re-plans and continuations) | \(settings.maxTurns) | Advanced thresholds › Brain turns |",
            "| Waiting for a loading screen before re-planning | \(settings.loadingCap.components.seconds) s | Not in Settings |",
            "| Running task reminder, not counting time paused or on a review card | \(settings.runningReminder.components.seconds) s (5 min) | Not in Settings |",
        ]
        for row in rows {
            #expect(safety.contains(row), "safety.md lacks \(row)")
        }
        #expect(safety.contains("with probability \(String(settings.riskThreshold)) or more"))
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("the step budget (\(settings.maxSteps)), the time limit "
            + "(\(settings.timeLimit.components.seconds) s), the number of re-plans (\(settings.maxReplans)) "
            + "and Brain turns (\(settings.maxTurns))"))
        #expect(guide.contains("\"Stopped after \(settings.maxSteps) steps.\""))
        let settingsView = try AppSource("Sources/Superdive/Settings/SettingsView.swift")
        let thresholds = try #require(settingsView.body(of: "struct ThresholdsView: View"))
        #expect(thresholds.contains("$settings.pilot.maxTurns"))
        #expect(thresholds.contains("LabeledContent(\"Brain turns\""))
    }

    /// Pilot.perform asks in a sensitive app for clicks, scrolls (`targetedScroll`, `fireUnaimed`), keys and typing, but
    /// not for a point, or opening one of these apps from another app, so the page names those instead of promising
    /// every action.
    @Test func theSafetyPageSaysWhichStepsInASensitiveAppAsk() throws {
        let safety = try read("docs/safety.md")
        let sensitive = try section("Sensitive apps", of: safety)
        #expect(sensitive.contains("Every click, scroll, key press and typed text in these apps needs an explicit OK"))
        for exception in ["pointing at a control", "opening one of these apps from another app"] {
            #expect(sensitive.contains(exception), "the Sensitive apps section doesn't name \(exception)")
        }
        #expect(!sensitive.contains("scrolling"), "a scroll there asks too")
        for page in [safety, try read("docs/user-guide.md"), try read("README.md")] {
            #expect(!page.contains("every action in"), "a page promises a review for every action")
            #expect(!page.contains("every single action"))
        }
    }

    /// Pilot.manyItemsSelected counts a delete's items only where the focused view says what is selected: unread,
    /// Finder's delete asks explicitly without a count, and Mail's goes by the other rules
    /// (PilotDestructiveActionTests).
    @Test func thePagesSayASeveralItemDeleteIsCountedOnlyWhereTheAppSays() throws {
        let safety = try read("docs/safety.md"), guide = try read("docs/user-guide.md")
        #expect(safety.contains("Superdive can count them only where the app says what is selected: where Finder "
            + "doesn't, its deletes still ask explicitly, without a count; in other apps, the other rules here decide."))
        #expect(safety.contains("- for deleting several items the app says are selected, or for a delete in Finder "
            + "when Finder doesn't say;"))
        #expect(guide.contains("for deleting several items the app says are selected (in Finder, also when it "
            + "doesn't say)"))
    }

    /// Pilot.typeStep checks a doneWhen on screen; only a typing step without one has the field's value read, where it
    /// can be read and either the text has no line break or it is typed into Apple Mail's multi-line compose body.
    @Test func theSafetyPageSaysWhenTypedTextIsCheckedAgainstTheField() throws {
        let safety = try read("docs/safety.md")
        #expect(safety.contains("A typing step that doesn't say what should show has the field's value checked for the "
            + "text instead, where it can be read and either the text has no line break or it is typed into Apple "
            + "Mail's compose body."))
        #expect(safety.contains("typing line breaks into Apple Mail's own multi-line compose body"))
        #expect(!safety.contains("typed text is checked against the field's value where it can be read"))
    }

    /// The old marker for a decided behaviour this build didn't have yet. Everything it marked has shipped.
    static let notInThisBuild = "not in this build yet"

    @Test func noPageHasANotInThisBuildNote() throws {
        for path in ["README.md", "docs/user-guide.md", "docs/safety.md", "docs/privacy.md"] {
            #expect(!(try read(path)).lowercased().contains(Self.notInThisBuild), "\(path)")
        }
    }

    /// Decided (#22): Escape twice within 1.0 s stops at any moment, also while listening.
    static let decidedEscapeWindow = 1.0

    /// TakeoverFilter: one Escape only arms the stop; a second within `escapeWindow` stops. The pages give that window.
    @Test func thePagesSayASingleEscapeDoesNotPause() throws {
        var filter = TakeoverFilter()
        let escape = TakeoverFilter.Input(kind: .keyDown(keyCode: Int64(KeyCodes.escape), isRepeat: false), time: 1)
        #expect(filter.handle(escape) == .ignore)
        let window = filter.escapeWindow, decided = Self.decidedEscapeWindow
        let safety = try read("docs/safety.md")
        #expect(safety.contains("press any key but a single Escape"))
        #expect(safety.contains("except a single Escape, pauses the task at once"))
        #expect(safety.contains("Escape twice within \(decided) seconds stops the task"))
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("(any key but a single Escape)"))
        #expect(guide.contains("**Escape twice** (within \(decided) seconds)"))
        #expect(try read("README.md").contains("Escape twice (within \(decided) seconds)"))
        #expect(window == decided)
    }

    /// A nudge of the mouse is waited out; the limits the safety page gives are `HandMotion`'s, and the guide says both
    /// that a bump doesn't stop the work and that taking the mouse does.
    @Test func thePagesSayWhatANudgeIs() throws {
        let safety = try read("docs/safety.md")
        #expect(HandMotion.smallReach == 40 && HandMotion.briefTime == 0.25)
        #expect(HandMotion.steadyTime == 0.5 && HandMotion.farReach == 120 && HandMotion.longest == 1)
        #expect(safety.contains("Going on past 40 points for a quarter of a second, moving steadily for half a second, 120 points "
            + "in all, shaking the pointer, or never quite resting for a second is you taking the mouse, and pauses."))
        #expect(ActionBrake.handRest == .milliseconds(150))
        #expect(safety.contains("waits until the mouse has been still for 0.15 seconds, looks at the screen again and goes on"))
        #expect(safety.contains("Right before every press Superdive checks that the pointer is where it aimed"))
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("**A bumped mouse doesn't stop the work.**"))
        let reason = try #require(HUDCopy.pauseReason(.clicked, app: "Mail"))
        for page in [safety, guide] { #expect(page.contains("\"Paused: \(reason)\"")) }
    }

    /// Review cards by voice: the words, the limits and the click-only list are the code's, and the pages say honestly
    /// what it can't tell.
    @MainActor @Test func thePagesSayHowACardIsAnsweredByVoice() throws {
        let safety = try read("docs/safety.md"), guide = try read("docs/user-guide.md")
        #expect(SpokenReview.readTime == .milliseconds(700) && safety.contains("at least 0.7 seconds after the card came up"))
        #expect(HUDModel.countdownAfterSpeech == 2 && safety.contains("runs for at least 2 seconds after they finish"))
        #expect(AppPreferences().voiceReviews && safety.contains("**Settings › Answering by voice** (on by default)"))
        #expect(guide.contains("| Answering by voice | Answer review cards by voice, such as \"send it\" or \"no\" (on by default) |"))
        let shown = ContinuousClock.now
        func answer(_ words: String, _ verb: SpokenReview.Verb = .send, hand: ReviewHand? = nil) -> SpokenReview.Answer {
            SpokenReview(request: 1, verb: verb, hand: hand, shownAt: shown)
                .answer(to: words, heard: .init(said: .init(began: shown + .seconds(2), alone: true)))
        }
        for (words, verb) in [("send it", SpokenReview.Verb.send), ("post it", .post), ("delete it", .delete),
                              ("bring it forward", .bringForward), ("saada ära", .send), ("postita", .post),
                              ("kustuta ära", .delete), ("too ette", .bringForward), ("approve", .send), ("kinnita", .send)] {
            #expect(safety.contains("\"\(words)\"") && answer(words, verb) == .approve, "\(words)")
        }
        for words in ["Yes", "ok", "go ahead", "send it?"] {
            #expect(safety.contains("\"\(words)\"") && answer(words) != .approve, "\(words)")
        }
        for words in ["cancel", "don't send it yet", "not now", "ei", "ära saada", "tühista"] {
            #expect(safety.contains("\"\(words)\"") && answer(words) == .decline, "\(words)")
        }
        #expect(safety.contains("These need a click however you say it: payments, deleting several items, calls, sensitive data, "))
        #expect(safety.contains("everything asked for by a coding agent or a schedule. \"No\" still cancels them."))
        #expect(safety.contains("Superdive doesn't know whose voice it hears."))
        #expect(try read("docs/privacy.md").contains("Answering a review card by voice sends nothing more than listening does"))
    }

    /// CodexBrain falls back to `codex exec`, which needs the screenshot in a file, whenever the app-server check says
    /// no or can't tell; Antigravity keeps its conversations on disk. The pages say what touches disk by mechanism.
    @Test func thePagesSayWhatTouchesDisk() throws {
        let pages = try ["README.md", "docs/privacy.md", "docs/safety.md"].map(read)
        for page in pages {
            #expect(page.contains("`codex exec` (a Codex without `app-server`, or"))
            #expect(!page.contains("older Codex"))
        }
        for page in pages.dropFirst() {
            #expect(page.contains("under `~/.gemini/antigravity`"))
            #expect(!page.contains("turning the setting off forgets it"))
        }
        #expect(!pages[2].contains("removed after each call"), "the Codex app-server and Claude sessions outlive a call")
    }

    /// KeyStore's lookup: both Keychain services, every environment variable and both dev files.
    @Test func thePagesListEveryPlaceAKeyIsReadFrom() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let places = [KeyStore.service, KeyStore.legacyService] + KeyKind.allCases.flatMap(\.variableNames)
            + [KeyStore.defaultDevFile, KeyStore.legacyDevFile].map { "~" + $0.path.dropFirst(home.count) }
        for path in ["docs/privacy.md", "docs/safety.md"] {
            let page = try read(path)
            for place in places {
                #expect(page.contains("`\(place)`"), "\(path) doesn't name \(place)")
            }
        }
    }

    /// EventTrace (v1's review fixes) shows the request and the live transcript as their length (`sensors`), and each
    /// text the task types as its length too, also where a done condition, a note, a failure reason or the reply quotes
    /// it (`TypedTexts`). Other text prints as it is.
    @Test func theSafetyPageSaysWhatATraceShows() throws {
        var typed = TypedTexts()
        var typing = Step(kind: .type)
        typing.text = "see you at five"
        #expect(!EventTrace.line(.plan(Plan(steps: [typing])), typed: &typed).contains("see you at five"))
        var wait = Step(kind: .wait)
        wait.doneWhen = "the message field shows see you at five"
        #expect(!EventTrace.line(.step(index: 0, wait), typed: &typed).contains("see you at five"))
        #expect(!EventTrace.line(.note("The screen shows it now: the field shows see you at five"), typed: &typed)
                .contains("see you at five"))
        #expect(!EventTrace.line(.outcome(.failed("Couldn't finish: Typed into Message, but \"the field shows see you "
            + "at five\" didn't show (outcome unknown).")), typed: &typed).contains("see you at five"))
        #expect(EventTrace.line(.reply("Sent to Anna Kask"), typed: &typed) == "reply: Sent to Anna Kask",
                "other text prints as it is")
        let safety = try read("docs/safety.md")
        #expect(safety.contains("the HUD's phase and sensors, the Brain's steps, replies and notes"))
        #expect(safety.contains("Your request and corrections, the live transcript and the text Superdive types show "
            + "only as their length, and so does a typed text wherever a step's check, a note, a failure reason, a "
            + "reply or a label quotes it"))
        #expect(!safety.contains("your request in full"), "the trace shows the request as its length")
        #expect(!safety.contains("Only the text Superdive types into fields"), "the old promise is gone")
    }

    @Test func thePrivacyNoteSaysTheBrainFollowsTheUsersAccount() throws {
        let privacy = try read("docs/privacy.md")
        #expect(privacy.contains("follows that account's own data, retention and training settings"))
    }

    /// The open mic asks Jev about each sentence before it runs, also with no task (`VoiceRouting.route`), unless
    /// "Ignore background & side talk" (`AppPreferences.filterSideTalk`, on by default) is off, and sends speech with
    /// the gate's pre-roll and hang until `openMicIdle` passes with nothing said to Superdive.
    @Test func thePagesSayWhatTheOpenMicSends() throws {
        #expect(VoiceRouting.route("open notes", mode: .openMic, busy: false) == .check("open notes"))
        #expect(AppPreferences().filterSideTalk)
        let gate = SpeechGateConfig()
        #expect(gate.preRoll == .milliseconds(400) && gate.hang == .seconds(2))
        #expect(VoiceRouting.openMicIdle == .seconds(60))
        let privacy = try read("docs/privacy.md"), safety = try read("docs/safety.md")
        #expect(privacy.contains("- **Jev**, with the open mic (the default voice mode) and **Ignore background & side "
            + "talk** on (the default), also before any task"))
        #expect(safety.contains("| Jev (TypeSafe), with your Jev key | With the open mic and **Ignore background & side "
            + "talk** on (the default): the text of each sentence heard"))
        for page in [privacy, safety] {
            #expect(page.contains("nothing is sent for this check"), "the page doesn't say what turning the filter off sends")
        }
        #expect(privacy.contains("each with the 0.4 seconds before it and up to 2 seconds after it"))
        #expect(safety.contains("each with the 0.4 s before it and up to 2 s after it"))
        for page in [privacy, safety] {
            #expect(page.contains("pass with nothing said to Superdive (time a task is acting doesn't count)"))
        }
    }

    /// The open mic drops a sentence only while an explicit review waits (`SpokenRouterHost.reviewWaiting`); a
    /// countdown's card leaves it a correction.
    @Test func theGuideSaysOnlyAnExplicitReviewDropsWhatYouSay() throws {
        func request(reviewWaiting: Bool) -> VoiceRouting.SpokenRequest {
            VoiceRouting.spokenRequest(taskRunning: true, paused: false, reviewWaiting: reviewWaiting, continues: false,
                                       heardOnItsOwn: true)
        }
        #expect(request(reviewWaiting: true) == .holdForReview)
        #expect(request(reviewWaiting: false) == .correct)
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("While a review waits for your explicit answer, spoken corrections are dropped"))
        #expect(!guide.contains("While a review card waits, answer it first: what you say then is dropped."))
    }

    /// Simple commands run without the Brain (`Grammar.parse`), so custom instructions go only when it plans.
    @Test func theGuideSaysCustomInstructionsGoWhenTheBrainPlans() throws {
        #expect(Grammar.parse("open Safari", apps: ["Safari"]) != nil)
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("| Custom instructions | How you like things done: preferences the Brain uses when "
            + "it plans |"))
        #expect(!guide.contains("with every new task"))
    }

    /// VoiceRouting.route: with the wake phrase, "stop" or "wait" on its own acts during a task without the name; any
    /// other sentence needs it.
    @Test func theGuideSaysWhatTheWakePhraseTakesWithoutItsName() throws {
        #expect(VoiceRouting.route("stop", mode: .wakePhrase, busy: true) == .control(.stop))
        #expect(VoiceRouting.route("wait", mode: .wakePhrase, busy: true) == .control(.pause))
        #expect(VoiceRouting.route("open Notes", mode: .wakePhrase, busy: true) == .ignore)
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("During a task, \"stop\" or \"wait\" on its own needs no name: it stops or pauses the "
            + "task at once."))
        #expect(!guide.contains("takes only sentences that start with its name"))
    }

    /// The sentences of `text` that say the Talk shortcut ("Talk", or "the shortcut") stops or ends a task. Decided (#22,
    /// #23): Talk never stops a task, in any voice mode. "Starts or stops listening" isn't a stop, nor is a negation
    /// ("never stops", "doesn't stop"), and "ends" counts only with "task" ("until your sentence ends").
    static func talkStops(in text: String) -> [String] {
        text.split(separator: "\n").map(String.init)
            .flatMap { $0.components(separatedBy: ". ") }
            .filter { sentence in
                let names = sentence.range(of: #"\bTalk\b|(?i:\bthe shortcut\b|\bshortcut again\b)"#,
                                           options: .regularExpression) != nil
                let rest = sentence
                    .replacingOccurrences(of: #"\b(starts or )?stops? listening\b"#, with: "",
                                          options: [.regularExpression, .caseInsensitive])
                    .replacingOccurrences(of: #"(never|not|n['’]t)\s+(stop|end)s?\b"#, with: "",
                                          options: [.regularExpression, .caseInsensitive])
                let stops = rest.range(of: #"\bstop(s|ped)?\b"#, options: [.regularExpression, .caseInsensitive]) != nil
                    || (rest.range(of: #"\bends?\b"#, options: [.regularExpression, .caseInsensitive]) != nil
                        && rest.range(of: #"\btasks?\b"#, options: [.regularExpression, .caseInsensitive]) != nil)
                return names && stops
            }
    }

    @Test func noPageSaysTalkStopsATask() throws {
        #expect(Self.talkStops(in: "- Stop when you press Stop, press Escape twice, or press the Talk shortcut during a "
            + "task.").count == 1, "the rule catches the promise")
        // The README's line before G24 said it without naming Talk or a task.
        #expect(Self.talkStops(in: "- Press Escape twice, or the shortcut again, to stop.").count == 1)
        #expect(Self.talkStops(in: "Talk starts or stops listening, and stops a running task.").count == 1)
        #expect(Self.talkStops(in: "The Talk shortcut also stops a task, except while you are saying a correction.")
                .count == 1, "a spoken correction no longer excuses it")
        #expect(Self.talkStops(in: "Talk starts or stops listening. Type opens the text field.").isEmpty)
        #expect(Self.talkStops(in: "Talk never stops a running task. Pressing Talk sends it: it doesn't stop the task.")
                .isEmpty)
        #expect(Self.talkStops(in: "Only while listening after you press Talk, at most until your sentence ends").isEmpty)
        for path in ["README.md", "docs/user-guide.md", "docs/safety.md", "docs/privacy.md"] {
            #expect(Self.talkStops(in: try read(path)) == [], "\(path)")
        }
        let guide = try read("docs/user-guide.md")
        // Muting the open mic drops what was being said (`LiveSessionController.setMicMuted`): only push to talk sends it.
        #expect(guide.contains("mutes or unmutes the microphone; muting drops what you were still saying."))
        #expect(guide.contains("Talk never stops a running task. |"))
        #expect(!guide.contains("never throws away what you said"))
        #expect(guide.contains("Pressing Talk while you are saying it sends it at once: it doesn't stop the task. To stop "
            + "the task, press Stop or Escape twice."))
    }

    /// PermissionCenter.askMissing walks PermissionWalk.order, one macOS dialog at a time; Input Monitoring comes with
    /// Accessibility and is asked for only where it is still missing. Setup's Screen Recording row offers Reopen, and
    /// bundle.sh signs with a Developer ID first. The guide says all three as the code does them.
    @Test func theGuideSaysHowPermissionsAreAskedAndKept() throws {
        #expect(PermissionWalk.order == [.screenRecording, .accessibility, .inputMonitoring])
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("one system dialog at a time: Screen Recording first, then Accessibility"))
        #expect(guide.contains("Superdive asks for Input Monitoring separately only if it is still missing"))
        let reopen = "Just allowed it? macOS applies it once Superdive reopens."
        #expect(guide.contains("\"\(reopen)\""))
        #expect(try AppSource("Sources/Superdive/Setup/SetupView.swift").text.contains("Text(\"\(reopen)\")"))
        #expect(try read("scripts/bundle.sh").contains("IDENTITY=\"$(print -r -- \"$IDENTITIES\" | awk '/\"Developer ID Application:/"))
        #expect(guide.contains("`bundle.sh` signs the app with your Developer ID when you have one"))
        #expect(guide.contains("With a Developer ID signature, macOS keeps Superdive's permissions across rebuilds"))
    }

    /// AntigravityBrain passes the whole prompt as `agentapi`'s last argument (the tool has no stdin option), where
    /// other local processes can read it; Claude Code and Codex get it on stdin. Both pages say so.
    @Test func thePagesSayAntigravitysPromptIsOnACommandLine() throws {
        #expect(AntigravityBrain.arguments(model: "flash", prompt: "the prompt").last == "the prompt")
        #expect(try read("docs/safety.md").contains("Antigravity's `agentapi` tool takes the planning prompt only as a "
            + "command-line argument, so while each call runs (up to 20 s) other processes and users on your Mac can read "
            + "it in the process list (`ps`)"))
        #expect(try read("docs/privacy.md").contains("the planning prompt goes to Antigravity's `agentapi` tool on its "
            + "command line"))
    }

    /// DiagnosticLog writes numbers-and-enums-only JSONL to ~/Library/Logs/Superdive/superdive.log (0600, 1 MB × 5,
    /// flushed at least once a second). Both privacy.md and safety.md state those facts and no longer say "no log files".
    @Test func thePagesDescribeTheDiagnosticLog() throws {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        #expect(DiagnosticLog.defaultURL(home: home).path == "/Users/example/Library/Logs/Superdive/superdive.log")
        #expect(DiagnosticLog.filePermissions == 0o600)
        #expect(DiagnosticLog.defaultMaxFileBytes == 1 << 20)
        #expect(DiagnosticLog.defaultMaxFiles == 5)
        #expect(DiagnosticLog.defaultFlushInterval <= .seconds(1))

        for path in ["docs/privacy.md", "docs/safety.md"] {
            let page = try read(path)
            #expect(!page.lowercased().contains("writes no log files"), "\(path) still promises no log files")
            #expect(page.contains("`~/Library/Logs/Superdive/superdive.log`"), "\(path) doesn't name the log path")
            #expect(page.contains("0600, rotated at 1 MB keeping 5 files, flushed at least once a second"), "\(path)")
            #expect(page.contains("numbers and enums only"), "\(path)")
            #expect(page.contains("never records words, labels, titles, recipients, replies or keys"), "\(path)")
        }
    }

    /// G30: cross-session memory is opt-in (off by default), saved locally with 0600 permissions, and removable via Reset memory.
    @Test func thePagesDocumentOptInCrossSessionMemoryAndReset() throws {
        #expect(!PilotSettings().memoryEnabled)
        for path in ["docs/privacy.md", "docs/safety.md"] {
            let page = try read(path)
            #expect(page.contains("memory.json"), "\(path) doesn't name memory.json")
            #expect(page.contains("0600"), "\(path) doesn't state 0600 permissions")
            #expect(page.contains("Reset memory"), "\(path) doesn't name Reset memory")
            #expect(page.contains("off by default"), "\(path) doesn't say opt-in/off by default")
        }
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("| Memory |"))
        #expect(guide.contains("Reset memory"))
    }

    /// G11: risky steps count down for 5 s by default, re-planned ones too; payments, new recipients, multi-item deletes,
    /// sensitive apps and Settings' "Ask me every time" always wait explicitly.
    @Test func thePagesDocumentTheFiveSecondCountdownDefaultAndAlwaysExplicitRules() throws {
        let seconds = ApprovalMode.defaultCountdownSeconds
        #expect(seconds == 5)
        #expect(PilotSettings().approval == .countdown(seconds: seconds))
        let safety = try read("docs/safety.md")
        #expect(safety.contains("3 to 30 seconds, \(seconds) by default"))
        #expect(safety.contains("Ask me every time"))
        #expect(safety.contains("for payments"))
        #expect(safety.contains("for sending to a new or unverified recipient"))
        #expect(safety.contains("card is withdrawn"))
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("3 to 30 seconds, \(seconds) by default"))
        #expect(guide.contains("Sending in \(seconds)s"))
        #expect(guide.contains("Ask me every time"))
        #expect(guide.contains("for payments"))
        #expect(guide.contains("for sending to a new or unverified recipient"))
    }
}

/// The guide's shortcut rows, against the HUD that carries them out (HUDModel through AppUISharedHUDModel.swift).
@MainActor
@Suite struct DocsShortcutTests {
    let session = HUDTestSession()
    let settings = SettingsStore(defaults: UserDefaults(suiteName: "superdive.tests.docs.\(UUID().uuidString)")!)
    let hud: HUDModel

    init() {
        hud = HUDModel(session: session, settings: settings)
        hud.endTyping = { _ in }
    }

    /// HUDModel.beginComposing: a waiting review card has no text field, so Type only announces that it waits.
    @Test func typeLeavesAWaitingReviewCardAsTheGuideSays() throws {
        let send = Step(kind: .key, keys: "return", risky: true)
        [PilotEvent.state(.routing), .state(.acting), .confirm(send), .state(.confirming)].forEach(hud.apply)
        #expect(hud.phase == .needsYou)
        hud.beginComposing()
        #expect(!hud.isComposing)
        #expect(session.calls.isEmpty, "the task isn't paused either")
        #expect(try DocsTests().read("docs/user-guide.md").contains(
            "While a review card waits, answer the card first: Type doesn't open the field then."))
    }

    /// EventTrace.sensors, the trace's HUD line: the request (which may hold text to type) as its length only.
    @Test func theTraceShowsTheRequestAsItsLength() {
        session.request = "type my PIN 4921"
        let line = EventTrace.sensors(hud: hud, session: session)
        #expect(line.contains("request <16 characters>"))
        #expect(!line.contains("4921"))
    }

    /// HUDModel.talk, which the Talk shortcut and menu item call, in each voice mode during a task: the guide's defaults
    /// (the open mic, a 0.4 s hold, the wake phrase's examples) and what Talk does. It never stops the task or minimizes
    /// the panel; only the hover X makes the orb.
    @Test func talkDoesWhatTheGuideSaysInEachVoiceMode() throws {
        let guide = try DocsTests().read("docs/user-guide.md")
        #expect(settings.app.voiceMode == .openMic)
        #expect(guide.contains("- **Open mic**, the default."))
        #expect(TalkHold.threshold == .milliseconds(400))
        #expect(guide.contains("a press held longer than about 0.4 seconds sends when you release it"))
        for example in ["Superdive, open Notes", "Hey Superdive, open Notes"] {
            #expect(guide.contains("\"\(example)\""))
            #expect(WakePhrase.request(in: example) == "open Notes")
        }
        [PilotEvent.state(.routing), .state(.acting)].forEach(hud.apply)
        session.hasTask = true
        // The open mic and the wake phrase: Talk unmutes, then mutes.
        for mode in [VoiceMode.openMic, .wakePhrase] {
            settings.app.voiceMode = mode
            session.calls.removeAll()
            #expect(hud.talk() == .unmute)
            session.micStaysOpen = true
            #expect(hud.talk() == .mute)
            session.micStaysOpen = false
            #expect(session.calls == ["unmute", "mute"], "\(mode)")
        }
        // Push to talk: Talk pauses the task and listens for a correction; Talk again sends it.
        settings.app.voiceMode = .pushToTalk
        session.calls.removeAll()
        #expect(hud.talk() == .correct)
        #expect(hud.talk() == .finish)
        #expect(session.calls == ["pause", "startListening", "stopListening"])
        #expect(hud.isTaskActive && !hud.minimized)
        #expect(guide.contains("click its **X**: it shrinks to a small orb. Neither shortcut minimizes it."))
        hud.minimize()
        #expect(hud.minimized)
    }
}
