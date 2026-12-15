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

    /// Whole rows, so a value on the wrong row fails.
    @Test func theSafetyPageStatesTheDefaultLimits() throws {
        let safety = try read("docs/safety.md")
        let settings = PilotSettings()
        let rows = [
            "| Steps per task, across re-plans | \(settings.maxSteps) |",
            "| Time per task, not counting time paused or on a review card | \(settings.timeLimit.components.seconds) s |",
            "| Re-plans | \(settings.maxReplans) |",
            "| Brain turns per task (first plan, re-plans and continuations) | \(settings.maxTurns) |",
            "| Waiting for a loading screen before re-planning | \(settings.loadingCap.components.seconds) s |",
        ]
        for row in rows {
            #expect(safety.contains(row), "safety.md lacks \(row)")
        }
        #expect(safety.contains("with probability \(String(settings.riskThreshold)) or more"))
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("the step budget (\(settings.maxSteps)), the time limit "
            + "(\(settings.timeLimit.components.seconds) s) and the number of re-plans (\(settings.maxReplans))"))
    }

    /// Pilot.perform asks in a sensitive app for clicks, keys and typing, but not for a scroll, a point, or opening one
    /// of these apps from another app, so the page names those instead of promising every action.
    @Test func theSafetyPageSaysWhichStepsInASensitiveAppAsk() throws {
        let safety = try read("docs/safety.md")
        let sensitive = try section("Sensitive apps", of: safety)
        #expect(sensitive.contains("Every click, key press and typed text in these apps needs an explicit OK"))
        for exception in ["scrolling", "pointing at a control", "opening one of these apps from another app"] {
            #expect(sensitive.contains(exception), "the Sensitive apps section doesn't name \(exception)")
        }
        for page in [safety, try read("docs/user-guide.md"), try read("README.md")] {
            #expect(!page.contains("every action in"), "a page promises a review for every action")
            #expect(!page.contains("every single action"))
        }
    }

    /// The pages' marker for what this build does where it differs from the decided v1 behaviour.
    static let notInThisBuild = "not in this build yet"

    /// Decided (#22): Escape twice within 1.0 s stops at any moment, also while listening.
    static let decidedEscapeWindow = 1.0

    /// TakeoverFilter: one Escape only arms the stop; a second within `escapeWindow` stops. The pages give the decided
    /// window, and this build's in a note for as long as TakeoverFilter's differs.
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
        for page in [guide, safety] {
            if window == decided {
                #expect(!page.contains("this build stops on Escape twice within"), "the decided window shipped: drop the note")
            } else {
                #expect(page.contains("this build stops on Escape twice within \(window) seconds, and only while a task runs"))
            }
        }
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

    /// The sentences of `text` that say the Talk shortcut ("Talk", or "the shortcut") stops or ends a task, outside
    /// lines with a "Not in this build yet" note. Decided (#22, #23): Talk never stops a task, in any voice mode, so only
    /// a note on what this build still does may say it. "Starts or stops listening" isn't a stop, nor is a negation
    /// ("never stops", "doesn't stop"), and "ends" counts only with "task" ("until your sentence ends").
    static func talkStops(in text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { !$0.lowercased().contains(notInThisBuild) }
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

    @Test func onlyANoteOnThisBuildSaysTalkStopsATask() throws {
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
        #expect(Self.talkStops(in: "> **Not in this build yet:** Talk during a task stops it.").isEmpty)
        for path in ["README.md", "docs/user-guide.md", "docs/safety.md", "docs/privacy.md"] {
            #expect(Self.talkStops(in: try read(path)) == [], "\(path)")
        }
        let guide = try read("docs/user-guide.md")
        #expect(guide.contains("Talk never stops a running task and never throws away what you said."))
        #expect(guide.contains("With push to talk, pressing Talk while you are saying a correction sends it at once: it "
            + "doesn't stop the task. To stop the task, press Stop or Escape twice."))
        // The note stays exactly as long as AppModel.talk still stops a task.
        let talk = try #require(AppSource("Sources/Superdive/AppModel.swift").body(of: "func talk()"))
        for path in ["docs/user-guide.md", "docs/safety.md"] {
            #expect(try read(path).contains("Talk during a task stops it, except while you are saying a correction")
                    == talk.contains("hud.stop()"), "\(path): the note on this build's Talk")
        }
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
}

/// The guide's shortcut rows, against the HUD that carries them out (HUDModel through AppUISharedHUDModel.swift).
@MainActor
@Suite struct DocsShortcutTests {
    let session = HUDTestSession()
    let hud: HUDModel

    init() {
        hud = HUDModel(session: session, settings: SettingsStore())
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

    /// HUDModel.toggleListening, which AppModel.talk calls while the mic is live: during a task it finishes listening
    /// (the session then sends the words as a correction) rather than stopping the task.
    /// EventTrace.sensors, the trace's HUD line: the request (which may hold text to type) as its length only.
    @Test func theTraceShowsTheRequestAsItsLength() {
        session.request = "type my PIN 4921"
        let line = EventTrace.sensors(hud: hud, session: session)
        #expect(line.contains("request <16 characters>"))
        #expect(!line.contains("4921"))
    }

    @Test func talkDuringASpokenCorrectionFinishesItRatherThanStopping() {
        [PilotEvent.state(.routing), .state(.acting)].forEach(hud.apply)
        session.hasTask = true
        hud.correctByVoice()
        session.micLive = true
        session.calls.removeAll()
        hud.toggleListening()
        #expect(session.calls == ["stopListening"])
    }
}
