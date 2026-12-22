import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
private let signalApp = AppInfo(name: "Signal", bundleID: signal.bundleID, pid: 7)
private let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 9)
private let passwords = "com.1password.1password"
/// Stands for what only the task that asked may tell. It must never be in anything sent for a later one.
private let secret = "ZEBRA"

private final class AnsweringMac: MacControl {
    let answer: @Sendable (MacCommand) throws -> MacOutcome
    init(_ answer: @escaping @Sendable (MacCommand) throws -> MacOutcome) { self.answer = answer }
    func perform(_ command: MacCommand) async throws -> MacOutcome { try answer(command) }
}

private struct Yes: ActionGuard {
    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool { true }
    func allowHidden(_ step: Step, _ hidden: HiddenAppInTheWay) async -> Bool { true }
}

/// Hands that open a hidden app only once the task may see it, as `CGEventHands` does.
private final class OpeningHands: Hands {
    let hidden: HiddenApps
    let onPerform = Locked<@Sendable (Action) -> Void>({ _ in })
    init(_ hidden: HiddenApps) { self.hidden = hidden }

    func perform(_ action: Action) async throws {
        if case .openApp(let name) = action, let app = hidden.hiddenNow.first(where: { $0.name == name }) {
            throw HiddenAppInTheWay(app: app, wanted: true)
        }
        onPerform.get()(action)
    }
}

/// What `SystemAudioSource` gives the log: a message that Signal plays, once the computer audio may have it in it.
private final class HearingSignal: Overhearing {
    let hidden: HiddenApps
    let isPlaying = Locked(false)
    let log = Locked<String?>(nil)
    init(_ hidden: HiddenApps) { self.hidden = hidden.outsideTask }

    func signalPlays() { if !hidden.hides(signal.bundleID) { log.set("Anna: the code word is \(secret)") } }
    func recentTranscript() async -> String? { log.get() }
}

/// A Pilot whose Brain streams, so sessions stay warm, and everything it sends to any model is kept.
private struct Rig {
    let hidden: HiddenApps
    let eyes = FakeEyes()
    let ax = FakeAccessibility()
    let reflexes = readyReflexes()
    let brain: StreamingBrain
    let hands: OpeningHands
    let hearing: HearingSignal
    let recipes = RecipeStore(fileURL: nil)
    let pilot: Pilot

    init(_ turns: [[Beat]] = [], hiding apps: [HiddenApp] = [], mac: @escaping @Sendable (MacCommand) throws -> MacOutcome = { _ in MacOutcome() }) {
        let list = HiddenApps(apps)
        hidden = list
        brain = StreamingBrain(turns)
        hands = OpeningHands(list)
        hearing = HearingSignal(list)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexes, brain: brain, hands: hands, guardian: Yes(),
                                        apps: FakeApps(), overhearing: hearing, recipes: recipes, mac: AnsweringMac(mac), hiddenApps: list),
                      settings: settings)
        front(notesApp)
        reflexes.followUpHandler.set { _, _ in nil }
    }

    func front(_ app: AppInfo) {
        ax.front.set(app)
        eyes.app.set(app)
    }

    /// Everything any model got from the `index`th Brain request on, and every quick question, as text.
    func sent(from index: Int) -> String {
        var text = ""
        for request in brain.requests.get().dropFirst(index) {
            dump(request, to: &text)
            text += BrainPrompt.user(for: request, screenshotAttached: false)
        }
        for call in reflexes.followUpCalls.get() { dump(call.recent, to: &text) }
        return text
    }
}

/// What a task saw in an app that is hidden or sensitive, or read in the calendar, stays in that task. Each test asks for
/// everything sent afterwards, so a new way for words to travel is caught by the same line.
@Suite(.timeLimit(.minutes(1))) struct PilotKeptInTaskTests {
    static let agenda = "One thing today: \(secret) clinic at 9:00."

    /// The built-in command answers it on this Mac, in either language, and for reminders too. The next question is one the
    /// quick answers would take ("how …?"), and the one after that goes to the Brain.
    @Test(arguments: ["what's on my calendar today", "mis mul täna kalendris on", "what are my reminders", "when is my next meeting"])
    func whatTheCalendarSaidIsNotToldToTheNextQuestion(question: String) async {
        let rig = Rig([[.end(reply: "Two and a half hours.")], [.end(reply: "Rain.")]]) { command in
            guard case .calendar = command else { return MacOutcome() }
            return MacOutcome(said: Self.agenda, facts: Self.agenda)
        }
        #expect(await rig.pilot.run(question, origin: .typed) == .done(Self.agenda), "the user hears it")
        #expect(await rig.pilot.latestFollowUpRecord() == nil)
        _ = await rig.pilot.run("how far is it to Tartu by car?", origin: .typed)
        _ = await rig.pilot.run("what is the weather like there and here", origin: .typed)
        #expect(rig.reflexes.followUpCalls.get().allSatisfy { $0.recent.request != question })
        #expect(rig.brain.requests.get().count == 2)
        #expect(!rig.sent(from: 0).contains(secret), "\(rig.sent(from: 0))")
        // It does hear that it was asked, and that it can be read again.
        let recap = rig.brain.requests.get().first?.recent.first
        #expect(recap?.request == question)
        #expect(recap?.outcome == Pilot.doneReading)
    }

    /// For "do this every morning": whose words may go into a schedule. A task it doesn't know is never one of them.
    @Test func itSaysWhichTasksKeepToThemselves() async {
        let rig = Rig([[.end(reply: "Bold.")]]) { _ in MacOutcome(said: Self.agenda) }
        #expect(await rig.pilot.keepsToItself(1) == nil)
        _ = await rig.pilot.run("set the volume to 30 percent", task: 1, origin: .typed)
        #expect(await rig.pilot.keepsToItself(1) == false)
        _ = await rig.pilot.run("what's on my calendar today", task: 2, origin: .typed)
        #expect(await rig.pilot.keepsToItself(2) == true)
        #expect(await rig.pilot.keepsToItself(1) == nil, "only the last one")
        // A coding agent's isn't the user's, and leaves theirs as it was.
        _ = await rig.pilot.run("set the volume to 30 percent", task: 3, origin: .agent)
        #expect(await rig.pilot.keepsToItself(3) == nil)
        #expect(await rig.pilot.keepsToItself(2) == true)
        rig.front(AppInfo(name: "1Password", bundleID: passwords, pid: 11))
        _ = await rig.pilot.run("select everything and then bold it", task: 4, origin: .typed)
        #expect(await rig.pilot.keepsToItself(4) == true)
        rig.front(notesApp)
        _ = await rig.pilot.run("remember that I work on Fridays", task: 5, origin: .typed)
        #expect(await rig.pilot.keepsToItself(5) == nil, "what Superdive remembers is nothing to do again")
        _ = await rig.pilot.run("set the volume to 30 percent", task: 6, origin: .typed)
        await rig.pilot.forgetRecentTasks()
        #expect(await rig.pilot.keepsToItself(6) == nil)
    }

    /// The Brain read it for its own task: its session, which knows it, ends with that task, and no steps are saved.
    @Test func whatTheBrainReadInTheCalendarEndsWithItsSession() async {
        let rig = Rig([
            [.step(Step(kind: .mac, text: "agenda 2026-12-25")), .end(more: true)],
            [.end(reply: "You are free after the \(secret) clinic.")],
            [.step(keyStep("cmd+b")), .end()],
        ]) { _ in MacOutcome(said: Self.agenda, facts: Self.agenda) }
        #expect(await rig.pilot.run("find an hour for lunch with Anna on Friday and tell me", origin: .typed)
            == .done("You are free after the \(secret) clinic."))
        #expect(await !rig.pilot.hasWarmSession)
        #expect(rig.brain.closed == 1)
        _ = await rig.pilot.run("select everything and then bold it", origin: .typed)
        #expect(rig.brain.opened == 2)
        #expect(!rig.sent(from: 2).contains(secret))
    }

    /// "Added “Lunch”. It overlaps with …", and "There's no calendar called …. You have: …", tell of what is there too.
    @Test func whatAddingAnEventSaysStaysToo() async {
        for fails in [false, true] {
            let rig = Rig([[.end(reply: "ok")]]) { command in
                guard case .calendar = command else { return MacOutcome() }
                if fails { throw SuperdiveError.refused("There's no calendar called Work. You have: \(secret).") }
                return MacOutcome(said: "Added “Lunch”. It overlaps with \(secret).")
            }
            _ = await rig.pilot.run("add lunch to my calendar tomorrow at 12", origin: .typed)
            _ = await rig.pilot.run("select everything and then bold it", origin: .typed)
            #expect(rig.brain.requests.get().last?.recent.count == 1)
            #expect(!rig.sent(from: 0).contains(secret), "fails: \(fails)")
        }
    }

    /// No Brain heard the calendar's answer, so the session that waits for the user's next words goes on waiting.
    @Test func aCalendarQuestionInBetweenKeepsAWarmSession() async {
        let rig = Rig([[.end(reply: "Drafted.")], [.end(reply: "Shorter.")]]) { _ in MacOutcome(said: Self.agenda) }
        _ = await rig.pilot.run("write an email to Anna and check the subject", origin: .typed)
        _ = await rig.pilot.run("what's on my calendar today", origin: .typed)
        #expect(await rig.pilot.hasWarmSession)
        _ = await rig.pilot.run("make it shorter and keep the tone friendly", origin: .typed)
        #expect(rig.brain.opened == 1)
        #expect(!rig.sent(from: 0).contains(secret))
    }

    /// Other things macOS does say nothing of the user's: the next task hears of them as before.
    @Test func otherAnswersTravelAsBefore() async {
        let rig = Rig([[.end(reply: "ok")]]) { _ in MacOutcome(said: "Volume 30%.") }
        _ = await rig.pilot.run("set the volume to 30 percent", origin: .typed)
        #expect(await rig.pilot.latestFollowUpRecord()?.reply == "Volume 30%.")
        #expect(await rig.pilot.recentTasks().first?.outcome == "done")
    }

    /// A voice message plays in Signal while the task may see it. The user said yes to one task, not to what is heard for
    /// the next five minutes.
    @Test func whatAHiddenAppPlaysDuringATaskThatMaySeeItIsNotHeardLater() async {
        let rig = Rig([[.end(reply: "Bold.")]], hiding: [signal])
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes, hidden = rig.hidden, hearing = rig.hearing] action in
            guard case .openApp = action else { return }
            ax.front.set(signalApp)
            eyes.app.set(signalApp)
            #expect(!hidden.hides(signal.bundleID), "the task itself may see it now")
            hearing.signalPlays()
        }
        #expect(await rig.pilot.run("open Signal", origin: .typed) == .done(nil))
        rig.front(notesApp)
        _ = await rig.pilot.run("select everything and then bold it", origin: .typed)
        #expect(rig.brain.requests.get().count == 1)
        #expect(rig.brain.requests.get().first?.heard == nil)
        #expect(!rig.sent(from: 0).contains(secret))
    }

    /// The user hides the app a running task has been looking at. What was kept from before goes (`forgetRecentTasks`), and
    /// so does what this task would have left behind.
    @Test func hidingAnAppDuringATaskKeepsWhatItSawOutOfTheNextOnes() async {
        let rig = Rig([
            [.step(keyStep("cmd+a")), .end(reply: "Anna wrote \(secret).")],
            [.end(reply: "ok")],
        ])
        rig.front(signalApp)
        rig.ax.windowTitle.set("\(secret) family")
        rig.hands.onPerform.set { [hidden = rig.hidden, pilot = rig.pilot] _ in
            hidden.set([signal])
            Task { await pilot.forgetRecentTasks() }
        }
        _ = await rig.pilot.run("select all of it and then tell me what it says", origin: .typed)
        rig.front(notesApp)
        rig.ax.windowTitle.set("Groceries")
        _ = await rig.pilot.run("select everything and then bold it", origin: .typed)
        #expect(await rig.recipes.count() == 0)
        #expect(rig.brain.opened == 2)
        #expect(!rig.sent(from: 1).contains(secret), "\(rig.sent(from: 1))")
        #expect(!rig.sent(from: 1).contains("Signal"))
    }

    /// The run that asked for Signal broke off for good (the Brain is signed out), which leaves no trace of it. Its
    /// correction may see Signal without asking again, and is as private.
    @Test func aCorrectionThatMaySeeAHiddenAppIsPrivateHoweverTheFirstRunEnded() async {
        let rig = Rig([
            [.step(Step(kind: .openApp, app: "Signal")), .end(more: true)],
            [.fail("not signed in")],
            [.end(reply: "Anna wrote \(secret).")],
            [.end(reply: "ok")],
        ], hiding: [signal])
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            guard case .openApp = action else { return }
            ax.front.set(signalApp)
            eyes.app.set(signalApp)
        }
        guard case .failed = await rig.pilot.run("bring Signal up and tell me what Anna wrote", task: 1, origin: .typed) else {
            Issue.record("the first run should fail")
            return
        }
        #expect(await rig.pilot.run("only the last message and nothing more", task: 1, origin: .typed) == .done("Anna wrote \(secret)."))
        rig.front(notesApp)
        _ = await rig.pilot.run("select everything and then bold it", task: 2, origin: .typed)
        #expect(!rig.sent(from: 3).contains(secret), "\(rig.sent(from: 3))")
    }

    /// The Brain saw a password manager's panel over Notes while the user was still speaking. Its plan is taken up, and its
    /// answer may quote that panel.
    @Test func aSensitivePanelSeenWhileTheUserSpokeKeepsTheTaskPrivate() async {
        let request = "tell me what it says and then stop"
        let rig = Rig([[.end(reply: "It says \(secret).")], [.end(reply: "ok")]])
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "Search", frame: CGRect(x: 10, y: 10, width: 200, height: 30),
                                     ownerBundleID: passwords))
        await rig.pilot.prepare(request)
        await rig.brain.sessions.get().last?.turnFinished.wait()
        #expect(await rig.pilot.run(request, origin: .typed) == .done("It says \(secret)."))
        #expect(rig.brain.requests.get().count == 1, "the plan made ahead was used")
        rig.ax.focused.set(nil)
        _ = await rig.pilot.run("select everything and then bold it", origin: .typed)
        #expect(rig.brain.opened == 2)
        #expect(!rig.sent(from: 1).contains(secret))
    }

    /// Jev found a simple command in the request, so the Brain's turn was dropped. The warm session it ran on had been
    /// shown the password manager's panel by then, and isn't kept for the next task.
    @Test func aWarmSessionThatSawASensitivePanelForADroppedTurnIsNotKept() async {
        let started = Gate(), never = Gate()
        defer { never.open() }
        let rig = Rig([[.end(reply: "Drafted.")], [.mark(started), .hold(never), .end()], [.end(reply: "ok")]])
        _ = await rig.pilot.run("write an email to Anna and check the subject", origin: .typed)
        #expect(await rig.pilot.hasWarmSession)
        rig.reflexes.routeHandler.set { _, _ in
            await started.wait()
            return Route(intent: .openApp, probability: 0.97, confidence: 0.94, app: "Safari", appProbability: 0.95,
                         single: 0.92, complexity: .trivial, complexityProbability: 0.93)
        }
        rig.hands.onPerform.set { [ax = rig.ax] action in
            if case .openApp(let name) = action { ax.front.set(AppInfo(name: name, bundleID: "com.apple.Safari", pid: 11)) }
        }
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "\(secret) vault", frame: CGRect(x: 10, y: 10, width: 200, height: 30),
                                     ownerBundleID: passwords))
        #expect(await rig.pilot.run("bring my web browser up front", origin: .typed) == .done(nil))
        #expect(rig.brain.requests.get().count == 2, "the Brain had been shown the screen")
        #expect(await !rig.pilot.hasWarmSession)
        #expect(rig.brain.closed == 1)
    }
}
