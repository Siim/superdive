import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Hands that record every action and can cut the next ones off part-way, as `CGEventHands` does when the user takes
/// over mid-action (`ActionInterrupted`).
private final class CuttingHands: Hands, @unchecked Sendable {
    let actions = Locked<[Action]>([])
    /// The next actions throw these instead of finishing.
    let cuts = Locked<[ActionInterrupted]>([])
    let onPerform = Locked<@Sendable (Action) -> Void>({ _ in })

    func perform(_ action: Action) async throws {
        actions.mutate { $0.append(action) }
        onPerform.get()(action)
        if let cut = cuts.mutate({ list -> ActionInterrupted? in list.isEmpty ? nil : list.removeFirst() }) { throw cut }
    }
}

/// `FakeAccessibility` that also answers how many items the focused view has selected and observes focus reads.
private final class SelectingAccessibility: Accessibility, @unchecked Sendable {
    let base = FakeAccessibility()
    let selected = Locked<Int?>(nil)
    let focusedReads = Locked(0)
    let focusedValueReads = Locked(0)
    let onFocusedElement = Locked<@Sendable (Int) -> Void>({ _ in })

    func frontmostApp() async -> AppInfo? { await base.frontmostApp() }
    func actionableElement(at point: CGPoint) async -> UIElement? { await base.actionableElement(at: point) }
    func lookalikes(of element: UIElement) async -> [UIElement] { await base.lookalikes(of: element) }
    func focusedElement() async -> UIElement? {
        let count = focusedReads.mutate { value -> Int in value += 1; return value }
        onFocusedElement.get()(count)
        return await base.focusedElement()
    }
    func focusedValue() async -> String? {
        focusedValueReads.mutate { $0 += 1 }
        return await base.focusedValue()
    }
    func summary(limit: Int) async -> [UIElement] { await base.summary(limit: limit) }
    func isSecureInputActive() -> Bool { base.isSecureInputActive() }
    func labelled(_ target: String, near: CGPoint?) async -> [UIElement] { await base.labelled(target, near: near) }
    func windowOwner(at point: CGPoint) async -> String? { await base.windowOwner(at: point) }
    func focusedWindowTitle() async -> String? { await base.focusedWindowTitle() }
    func focusedWindowFrame() async -> CGRect? { await base.focusedWindowFrame() }
    func pointerLocation() async -> CGPoint? { await base.pointerLocation() }
    func elementUnderPointer(at point: CGPoint) async -> UIElement? { await base.elementUnderPointer(at: point) }
    func selectedText() async -> String? { await base.selectedText() }
    func recipientFieldValue() async -> String? { await base.recipientFieldValue() }
    func selectedItemCount() async -> Int? { selected.get() }
}

/// A Pilot over fakes with fast timeouts, with hands that can be cut off and a selection count.
private struct SafetyRig {
    let eyes = FakeEyes()
    let access = SelectingAccessibility()
    let reflexes: ScriptedReflexes
    let brain: ScriptedBrain
    let hands = CuttingHands()
    let guardian = FakeGuard()
    let pilot: Pilot
    let events = Locked<[PilotEvent]>([])

    var ax: FakeAccessibility { access.base }

    init(reflexes: ScriptedReflexes = readyReflexes(), plans: [Plan] = [], streaming: StreamingBrain? = nil,
         clock: FakeClock? = nil, configure: (inout PilotSettings) -> Void = { _ in }) {
        self.reflexes = reflexes
        brain = ScriptedBrain(plans)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        let now: @Sendable () -> ContinuousClock.Instant = if let clock { { clock.now() } } else { { .now } }
        pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: access, reflexes: reflexes, brain: streaming ?? brain,
                                        hands: hands, guardian: guardian, apps: FakeApps()),
                      settings: settings, now: now)
        let events = self.events
        let stream = pilot.events
        Task { for await event in stream { events.mutate { $0.append(event) } } }
    }

    func run(_ request: String) async -> Outcome {
        let outcome = await pilot.run(request)
        try? await Task.sleep(for: .milliseconds(10))
        return outcome
    }

    /// Resumes the Pilot once it has paused, after `hold` (the user still has the controls), running `meanwhile` first.
    func resumeWhenPaused(after hold: Duration = .milliseconds(20), meanwhile: @escaping @Sendable () -> Void = {}) {
        let pilot = pilot
        Task {
            for _ in 0..<400 {
                if await pilot.isPaused { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            try? await Task.sleep(for: hold)
            meanwhile()
            await pilot.resume()
        }
    }

    var notes: [String] { events.get().compactMap { if case .note(let text) = $0 { text } else { nil } } }

    /// Resumes the Pilot each time it pauses, up to `times`, after `hold`.
    func resumeEachPause(times: Int, after hold: Duration = .milliseconds(20)) {
        let pilot = pilot
        Task {
            for _ in 0..<times {
                for _ in 0..<400 {
                    if await pilot.isPaused { break }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                try? await Task.sleep(for: hold)
                await pilot.resume()
            }
        }
    }
}

/// Hands for Stop arriving while the brake is on: Hands stop the task, then report the action cut off by the brake
/// (`CGEventHands` before it checked Stop first, or Stop landing just after the brake's check).
/// With `pausesAfterStop`, the action finishes instead, and a takeover's pause arrives just after Stop.
private final class StoppedWhileBrakedHands: Hands, @unchecked Sendable {
    let pilot = Locked<Pilot?>(nil)
    let actions = Locked<[Action]>([])
    let pausesAfterStop = Locked(false)
    /// Stop cut the action off part-way (some of it landed) rather than before anything did.
    let partial = Locked(false)

    func perform(_ action: Action) async throws {
        actions.mutate { $0.append(action) }
        await pilot.get()?.stop()
        guard pausesAfterStop.get() else { throw ActionInterrupted(partial: partial.get()) }
        await pilot.get()?.pause()
    }
}

extension Pilot {
    /// Stop, then a takeover's pause, in one turn of the actor: the pause lands before a step Stop woke runs again.
    func stopThenPause() {
        stop()
        pause()
    }
}

/// A request the Grammar and the Router can't take: it goes to the Brain.
private let request = "tidy this up and then finish"
private let finder = AppInfo(name: "Finder", bundleID: "com.apple.finder", pid: 7)

// MARK: - User input wins mid-action (G2)

@Suite struct PilotInterruptedActionTests {
    @Test func aClickCutOffBeforeItLandedPausesThenLooksAgainAfterResume() async {
        let save = Step(kind: .click, target: "the Save button", doneWhen: "the document is saved")
        let rig = SafetyRig(plans: [Plan(steps: [save])])
        rig.ax.elements.set([button(1, "Save", CGRect(x: 480, y: 480, width: 40, height: 40))])
        rig.hands.cuts.set([ActionInterrupted(partial: false)])
        rig.resumeWhenPaused()
        let outcome = await rig.run(request)
        #expect(outcome == .done(nil))
        #expect(rig.events.get().contains(.state(.paused)), "user input wins: the task is theirs until Resume")
        #expect(rig.hands.actions.get().count == 2, "the cut-off click, then the click after Resume")
        #expect(rig.reflexes.asks.get().filter { $0.target != nil }.count == 2, "it found the target again first")
        #expect(rig.notes.contains("Interrupted: Click the Save button"))
        #expect(rig.brain.requests.get().count == 1, "nothing landed, so nothing to re-plan")
    }

    @Test func typingCutOffPartWayRePlansOnceTheUserLetsGoAndIsNeverTypedTwice() async {
        let typing = Step(kind: .type, text: "hello there")
        let rig = SafetyRig(plans: [Plan(steps: [typing]), Plan(reply: "Left it as it is.", steps: [])])
        rig.hands.cuts.set([ActionInterrupted(partial: true)])
        let asksWhilePaused = Locked<Int?>(nil)
        rig.resumeWhenPaused(after: .milliseconds(60)) { [requests = rig.brain.requests] in
            asksWhilePaused.set(requests.get().count)
        }
        _ = await rig.run(request)
        #expect(rig.hands.actions.get() == [.type("hello there", into: nil)], "what was typed stays: never typed again")
        #expect(asksWhilePaused.get() == 1, "the re-plan waits for Resume, so it sees what the user did")
        let replan = rig.brain.requests.get().last
        #expect(replan?.replanReason == Pilot.cutOffReason(typing))
        #expect(replan?.history.map(\.text).contains("Interrupted part-way when the user took over: Type \"hello there\"") == true)
    }

    @Test func takeoversPartWayThroughActionsDontUseUpTheRePlans() async {
        // maxReplans is 2: three cut-offs in a row, each a re-plan the user caused, still let the task finish.
        let typing = Step(kind: .type, text: "hello there")
        let rig = SafetyRig(plans: [Plan(steps: [typing]), Plan(steps: [typing]), Plan(steps: [typing]),
                                    Plan(reply: "Typed it.", steps: [])]) { $0.maxReplans = 2 }
        rig.hands.cuts.set(Array(repeating: ActionInterrupted(partial: true), count: 3))
        rig.resumeEachPause(times: 3)
        let outcome = await rig.run(request)
        #expect(outcome == .done("Typed it."))
        #expect(rig.brain.requests.get().count == 4)
        // Every re-plan was the user's.
        #expect(rig.brain.requests.get().compactMap(\.replanReason).allSatisfy { $0 == Pilot.cutOffReason(typing) })
    }

    @Test func anActionCutOffPartWayCountsAsAStepTaken() async {
        // Part of it landed, as for any action that went: it counts against maxSteps, once.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "hello there")]),
                                    Plan(steps: [Step(kind: .type, text: "and more")])]) { $0.maxSteps = 1 }
        rig.hands.cuts.set([ActionInterrupted(partial: true)])
        rig.resumeWhenPaused()
        #expect(await rig.run(request) == .failed("Stopped after 1 steps."))
        #expect(rig.hands.actions.get() == [.type("hello there", into: nil)], "no step past the limit")
    }

    @Test func stopWhileTheBrakeCutsAnActionOffEndsTheTaskWithoutPausing() async {
        let hands = StoppedWhileBrakedHands()
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        let pilot = Pilot(ports: PilotPorts(eyes: FakeEyes(), accessibility: FakeAccessibility(), reflexes: readyReflexes(),
                                            brain: ScriptedBrain([Plan(steps: [Step(kind: .key, keys: "cmd+b")])]),
                                            hands: hands, guardian: FakeGuard(), apps: FakeApps()), settings: settings)
        hands.pilot.set(pilot)
        let events = Locked<[PilotEvent]>([])
        let stream = pilot.events
        Task { for await event in stream { events.mutate { $0.append(event) } } }
        let run = Task { await pilot.run(request) }
        // Stopped once, as the CLI's Ctrl-C does: the run ends by itself, and never shows Paused after Stop.
        let ended = Locked(false)
        Task {
            _ = await run.value
            ended.set(true)
        }
        for _ in 0..<200 where !ended.get() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(ended.get(), "the stopped run ended")
        guard ended.get() else { return await pilot.stop() }
        if case .stopped = await run.value {} else { Issue.record("not stopped: \(await run.value)") }
        try? await Task.sleep(for: .milliseconds(10))
        #expect(!events.get().contains(.state(.paused)))
        #expect(hands.actions.get().count == 1)
    }

    @Test func aPauseThatArrivesAfterStopNeverHoldsTheStoppedTask() async {
        // The takeover's pause hop lands just after Stop (Ctrl-C with Ctrl a takeover), before the step checks its
        // done condition, which waits out a pause first: the stopped task still ends.
        let hands = StoppedWhileBrakedHands()
        hands.pausesAfterStop.set(true)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        let pilot = Pilot(ports: PilotPorts(eyes: FakeEyes(), accessibility: FakeAccessibility(), reflexes: readyReflexes(),
                                            brain: ScriptedBrain([Plan(steps: [Step(kind: .key, keys: "cmd+b",
                                                                                    doneWhen: "the text is bold"),
                                                                               Step(kind: .key, keys: "cmd+i")])]),
                                            hands: hands, guardian: FakeGuard(), apps: FakeApps()), settings: settings)
        hands.pilot.set(pilot)
        let run = Task { await pilot.run(request) }
        let ended = Locked(false)
        Task {
            _ = await run.value
            ended.set(true)
        }
        for _ in 0..<200 where !ended.get() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(ended.get(), "the stopped run ended")
        guard ended.get() else { return await pilot.stop() }
        #expect(hands.actions.get() == [pressed("cmd+b")], "nothing after Stop")
    }

    @Test func aPauseLandingAsStopWakesAPausedStepNeverHoldsTheStoppedTask() async {
        // The user took over before the key went down, so the step waits out the pause. Stop wakes it, and a late
        // takeover's pause lands before it runs again: the stopped task still ends.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+b")])])
        rig.hands.cuts.set([ActionInterrupted(partial: false)])
        let pilot = rig.pilot
        let run = Task { await pilot.run(request) }
        for _ in 0..<400 {
            if await pilot.isPaused { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        await pilot.stopThenPause()
        let ended = Locked(false)
        Task {
            _ = await run.value
            ended.set(true)
        }
        for _ in 0..<200 where !ended.get() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(ended.get(), "the stopped run ended")
        guard ended.get() else { return await pilot.stop() }
        #expect(rig.hands.actions.get() == [pressed("cmd+b")], "nothing after Stop")
    }

    @Test func aRiskyStepCutOffPartWayThenStoppedSaysNothingOfNothingSent() async {
        // A chat app where Return sends: "Hi" and its Return landed before the user grabbed the mouse, then they press
        // Stop while paused in a chat app. "Hi" was sent.
        let chat = AppInfo(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 9)
        let typing = Step(kind: .type, text: "Hi\nSee you at 5")
        let rig = SafetyRig(plans: [Plan(steps: [typing])])
        rig.eyes.app.set(chat)
        rig.ax.front.set(chat)
        rig.hands.cuts.set([ActionInterrupted(partial: true)])
        let pilot = rig.pilot
        Task {
            for _ in 0..<400 {
                if await pilot.isPaused { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            await pilot.stop()
        }
        #expect(await rig.run(request) == .stopped("Stopped."))
        #expect(rig.guardian.steps.get().count == 1, "approved as risky")

        // Cut off before anything landed, it still sent nothing.
        let early = SafetyRig(plans: [Plan(steps: [typing])])
        early.hands.cuts.set([ActionInterrupted(partial: false)])
        let earlyPilot = early.pilot
        Task {
            for _ in 0..<400 {
                if await earlyPilot.isPaused { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            await earlyPilot.stop()
        }
        #expect(await early.run(request) == .stopped("Stopped. Nothing sent."))
    }

    @Test func stopCuttingOffARiskyStepPartWaySaysNothingOfNothingSent() async {
        func stopped(typing text: String) async -> Outcome {
            let hands = StoppedWhileBrakedHands()
            hands.partial.set(true)
            let chat = AppInfo(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 9)
            let eyes = FakeEyes()
            let ax = FakeAccessibility()
            eyes.app.set(chat)
            ax.front.set(chat)
            var settings = PilotSettings()
            settings.settleTimeout = .milliseconds(5)
            let pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: readyReflexes(),
                                                brain: ScriptedBrain([Plan(steps: [Step(kind: .type, text: text)])]),
                                                hands: hands, guardian: FakeGuard(), apps: FakeApps()), settings: settings)
            hands.pilot.set(pilot)
            return await pilot.run(request)
        }
        #expect(await stopped(typing: "Hi\nSee you at 5") == .stopped("Stopped."), "its Return may have sent")
        #expect(await stopped(typing: "hello there") == .stopped("Stopped. Nothing sent."), "not risky: nothing to send")
    }

    @Test func stopDuringSlowTypingOfARiskyTextSaysNothingOfNothingSent() async {
        let chat = AppInfo(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 9)
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "Hi\nSee you at 5")])]) {
            $0.slowTypingApps = [chat.bundleID!]
        }
        rig.eyes.app.set(chat)
        rig.ax.front.set(chat)
        let pilot = rig.pilot
        rig.hands.onPerform.set { action in
            // Stop once the Return is in, between two characters.
            if action == .type("\n", into: nil) { Task { await pilot.stop() } }
        }
        #expect(await rig.run(request) == .stopped("Stopped."))
        #expect(!rig.hands.actions.get().contains(.type("5", into: nil)), "stopped before the end")
    }

    @Test func slowTypingGoesOnToItsEndWhenTheBrainTurnDiesMidText() async {
        // The turn dies after the step arrived, while its first character is typed: the rest of the text is typed (it is
        // one action under way), and only then does the step's turn re-plan, on a field that holds all of it.
        let gate = Gate()
        let brain = StreamingBrain([[.step(Step(kind: .type, text: "abcd")), .hold(gate), .fail("bad line")],
                                    [.end(reply: "Typed it.")]])
        let rig = SafetyRig(streaming: brain) { $0.slowTypingApps = [testApp.bundleID!] }
        rig.ax.value.set("abcd")
        // The failure lands while "a" is being typed.
        rig.hands.onPerform.set { action in
            guard action == .type("a", into: nil) else { return }
            gate.open()
            Thread.sleep(forTimeInterval: 0.03)
        }
        _ = await rig.run(request)
        #expect(rig.hands.actions.get() == "abcd".map { .type(String($0), into: nil) }, "never typed twice, never cut")
        #expect(brain.requests.get().last?.replanReason == "The Brain stopped mid-plan (bad line).")
    }

    @Test func aKeyCutOffBeforeItsKeyWentDownIsPressedAfterResume() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+b")])])
        rig.hands.cuts.set([ActionInterrupted(partial: false)])
        rig.resumeWhenPaused()
        let outcome = await rig.run(request)
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+b"), pressed("cmd+b")])
        #expect(rig.reflexes.asks.get().contains { $0.screen && $0.target == nil && $0.doneWhen == nil },
                "it looked at the screen again before pressing it")
    }

    @Test func aDeleteCutOffBeforeItsKeyWentDownIsJudgedAgainOnTheSelectionTheUserLeft() async {
        // Finder: Move to Trash for one file, approved on a countdown. The user takes over and selects 20 files.
        let trash = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        trash.ax.front.set(finder)
        trash.access.selected.set(1)
        trash.hands.cuts.set([ActionInterrupted(partial: false)])
        trash.resumeWhenPaused { [selected = trash.access.selected] in selected.set(20) }
        #expect(await trash.run(request) == .done(nil))
        #expect(trash.guardian.modes.get() == [.countdown(.seconds(5)), .explicit], "asked again, explicitly")
        #expect(trash.notes.contains("Deletes 20 items"))
        #expect(trash.hands.actions.get() == [pressed("cmd+delete"), pressed("cmd+delete")])

        // Mail: plain Delete on one message needs no card. Cut off, the user selects 30 meanwhile: now it does.
        let mail = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "delete")])])
        mail.ax.front.set(AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 8))
        mail.ax.focused.set(UIElement(id: 1, role: "AXTable", frame: CGRect(x: 0, y: 0, width: 600, height: 400)))
        mail.access.selected.set(1)
        mail.guardian.answer.set(false)
        mail.hands.cuts.set([ActionInterrupted(partial: false)])
        mail.resumeWhenPaused { [selected = mail.access.selected] in selected.set(30) }
        #expect(await mail.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(mail.guardian.modes.get() == [.explicit])
        #expect(mail.hands.actions.get() == [pressed("delete")], "only the press that was cut off")

        // 20 files approved explicitly; 40 selected meanwhile: the card said 20, so it asks again.
        let more = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])])
        more.ax.front.set(finder)
        more.access.selected.set(20)
        more.hands.cuts.set([ActionInterrupted(partial: false)])
        more.resumeWhenPaused { [selected = more.access.selected] in selected.set(40) }
        _ = await more.run(request)
        #expect(more.guardian.modes.get() == [.explicit, .explicit])
        #expect(more.notes.contains("Deletes 40 items"))

        // The same selection after Resume: the OK still stands.
        let same = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])])
        same.ax.front.set(finder)
        same.access.selected.set(20)
        same.hands.cuts.set([ActionInterrupted(partial: false)])
        same.resumeWhenPaused()
        #expect(await same.run(request) == .done(nil))
        #expect(same.guardian.modes.get() == [.explicit])
        #expect(same.hands.actions.get() == [pressed("cmd+delete"), pressed("cmd+delete")])
    }
}

// MARK: - Destructive actions (G4)

@Suite struct PilotDestructiveActionTests {
    @Test(arguments: [
        ("cmd+option+delete", "com.apple.finder"), ("cmd+shift+option+delete", "com.apple.finder"),
        ("cmd+delete", "com.apple.finder"), ("cmd+shift+delete", "com.apple.finder"),
        ("cmd+shift+d", "com.apple.mail"), ("cmd+return", "com.microsoft.Outlook"),
        ("cmd+shift+q", "com.apple.finder"), ("cmd+shift+option+q", "com.apple.TextEdit"),
    ])
    func deleteAndSendChordsAreReviewedWhateverThePlanSays(keys: String, app: String) async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: keys, risky: false)])])
        rig.ax.front.set(AppInfo(name: "App", bundleID: app, pid: 9))
        rig.guardian.answer.set(false)
        let outcome = await rig.run(request)
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get().map(\.keys) == [keys])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func theSameChordsElsewhereAreNotRisky() {
        let mailSend = KeyChord(parsing: "cmd+shift+d")!
        #expect(SafetyRules.isRisky(mailSend, app: "com.apple.mail"))
        #expect(SafetyRules.isRisky(mailSend, app: "com.apple.mail.helper"))
        #expect(!SafetyRules.isRisky(mailSend, app: "com.apple.Safari"), "bookmarks all tabs there")
        #expect(!SafetyRules.isRisky(KeyChord(parsing: "cmd+delete")!, app: "com.apple.TextEdit"))
        #expect(SafetyRules.isRisky(KeyChord(parsing: "cmd+option+delete")!, app: nil))
        #expect(!SafetyRules.isRisky(KeyChord(parsing: "cmd+s")!, app: "com.apple.finder"))
    }

    @Test func aChordIsJudgedInTheAppWithTheKeyboardFocusToo() async {
        // Mail's panel has the keyboard while another app stays in front: ⇧⌘D sends there.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+shift+d")])])
        rig.ax.front.set(AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 9))
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", frame: CGRect(x: 0, y: 0, width: 600, height: 400),
                                     ownerBundleID: "com.apple.mail"))
        rig.guardian.answer.set(false)
        #expect(await rig.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get().map(\.keys) == ["cmd+shift+d"])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aDeleteAfterSelectAllIsReviewedUnlessItOnlyClearsAField() async {
        let plan = Plan(steps: [Step(kind: .key, keys: "cmd+a"), Step(kind: .key, keys: "delete")])
        let files = SafetyRig(plans: [plan])
        files.ax.focused.set(UIElement(id: 1, role: "AXOutline", frame: CGRect(x: 0, y: 0, width: 500, height: 400)))
        files.guardian.answer.set(false)
        _ = await files.run(request)
        #expect(files.guardian.steps.get().map(\.keys) == ["delete"])
        #expect(files.hands.actions.get() == [pressed("cmd+a")], "nothing deleted without an OK")

        let field = SafetyRig(plans: [plan])
        field.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "Search", frame: CGRect(x: 0, y: 0, width: 200, height: 22)))
        #expect(await field.run(request) == .done(nil))
        #expect(field.guardian.steps.get().isEmpty, "clearing a search field is editing")
        #expect(field.hands.actions.get() == [pressed("cmd+a"), pressed("delete")])

        // Anything between them but a scroll ends the select-all: another key, or typing over the selection.
        for middle in [Step(kind: .key, keys: "right"), Step(kind: .type, text: "x")] {
            let between = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+a"), middle, Step(kind: .key, keys: "delete")])])
            between.ax.focused.set(UIElement(id: 1, role: "AXTextArea", frame: CGRect(x: 0, y: 0, width: 500, height: 400)))
            between.ax.value.set("x")
            #expect(await between.run(request) == .done(nil))
            #expect(between.guardian.steps.get().isEmpty, "\(middle.summary)")
        }
    }

    @Test func deletingSeveralFilesAsksExplicitlyAndSaysHowMany() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        rig.ax.front.set(finder)
        rig.access.selected.set(20)
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit], "never counts down")
        #expect(rig.notes.contains("Deletes 20 items"))

        let one = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        one.ax.front.set(finder)
        one.access.selected.set(1)
        _ = await one.run(request)
        #expect(one.guardian.modes.get() == [.countdown(.seconds(5))], "one file goes as any risky step does")

        // A Finder view that doesn't say what is selected may hold many files.
        let unread = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        unread.ax.front.set(finder)
        _ = await unread.run(request)
        #expect(unread.guardian.modes.get() == [.explicit])
        // Elsewhere an unread selection says nothing: Mail's Delete goes as any risky step does.
        let mail = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        mail.ax.front.set(AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 8))
        _ = await mail.run(request)
        #expect(mail.guardian.modes.get() == [.countdown(.seconds(5))])
    }

    @Test func aPlainDeleteOnSeveralSelectedItemsAsksExplicitlyWhateverThePlanSays() async {
        // Mail's message list with 30 messages selected: plain Delete is no risky chord, but it deletes all of them.
        let mailApp = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 8)
        for keys in ["delete", "forwarddelete"] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: keys, risky: false)])]) {
                $0.approval = .countdown(seconds: 5)
            }
            rig.ax.front.set(mailApp)
            rig.ax.focused.set(UIElement(id: 1, role: "AXTable", frame: CGRect(x: 0, y: 0, width: 600, height: 400)))
            rig.access.selected.set(30)
            rig.guardian.answer.set(false)
            #expect(await rig.run(request) == .stopped("Stopped. Nothing sent."))
            #expect(rig.guardian.modes.get() == [.explicit], "\(keys)")
            #expect(rig.hands.actions.get().isEmpty, "nothing deleted without an OK")
            #expect(rig.notes.contains("Deletes 30 items"))
        }

        // Approved, it counts as a risky step that fired: stopping later no longer says nothing was sent.
        let approved = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "delete"), Step(kind: .key, keys: "cmd+return")])])
        approved.ax.front.set(mailApp)
        approved.ax.focused.set(UIElement(id: 1, role: "AXTable", frame: CGRect(x: 0, y: 0, width: 600, height: 400)))
        approved.access.selected.set(30)
        approved.guardian.onConfirm.set { [answer = approved.guardian.answer] step in
            answer.set(step.keys == "delete")  // the delete approved, the send after it declined
        }
        #expect(await approved.run(request) == .stopped("Stopped."))
        #expect(approved.hands.actions.get() == [pressed("delete")])

        // One selected message, or Delete in text (whatever the view around it has selected), goes as before.
        let one = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "delete")])])
        one.ax.front.set(mailApp)
        one.ax.focused.set(UIElement(id: 1, role: "AXTable", frame: CGRect(x: 0, y: 0, width: 600, height: 400)))
        one.access.selected.set(1)
        #expect(await one.run(request) == .done(nil))
        #expect(one.guardian.steps.get().isEmpty)
        let text = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "delete")])])
        text.ax.focused.set(UIElement(id: 1, role: "AXTextArea", frame: CGRect(x: 0, y: 0, width: 600, height: 400)))
        text.access.selected.set(5)
        #expect(await text.run(request) == .done(nil))
        #expect(text.guardian.steps.get().isEmpty, "a backspace in text")
        // Finder's unreadable selection makes a delete already flagged explicit, not every backspace there (a rename).
        let rename = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "delete")])])
        rename.ax.front.set(finder)
        #expect(await rename.run(request) == .done(nil))
        #expect(rename.guardian.steps.get().isEmpty)
    }

    @Test func clickingMoveToTrashOnSeveralFilesAsksExplicitly() async {
        let trash = Step(kind: .click, target: "the Move to Trash item", doneWhen: "the files are in the Trash")
        let rig = SafetyRig(plans: [Plan(steps: [trash])]) { $0.approval = .countdown(seconds: 5) }
        rig.ax.front.set(finder)
        rig.eyes.app.set(finder)
        rig.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: "Move to Trash",
                                       frame: CGRect(x: 450, y: 490, width: 100, height: 20), actions: ["AXPress"])])
        rig.access.selected.set(12)
        rig.guardian.answer.set(false)
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func moveToTrashOnSeveralFilesAsksExplicitlyWhenNothingElseCallsItRisky() async {
        // The plan doesn't mark it risky, Jev sees little risk and the menu item has no label to read: the planned
        // target and the selection alone make it explicit.
        let trash = Step(kind: .click, target: "the Move to Trash item", doneWhen: "the files are in the Trash")
        let rig = SafetyRig(plans: [Plan(steps: [trash])])
        rig.ax.front.set(finder)
        rig.eyes.app.set(finder)
        rig.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", frame: CGRect(x: 450, y: 490, width: 100, height: 20),
                                       actions: ["AXPress"])])
        rig.access.selected.set(12)
        rig.guardian.answer.set(false)
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty, "nothing trashed without an OK")
    }

    @Test func draggingSeveralItemsToTheTrashAsksExplicitlyWhenNothingElseCallsItRisky() async {
        // The plan doesn't mark the drag risky, Jev sees little risk, neither end has a label to read and the app in
        // front doesn't move items by rule: the planned target and the selection alone make it explicit, as for a click.
        let drag = Step(kind: .drag, target: "the Trash", path: [[0.2, 0.3], [0.6, 0.7]])
        let rig = SafetyRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, size: 0.8) },
                            plans: [Plan(steps: [drag])])
        rig.access.selected.set(12)
        rig.guardian.answer.set(false)
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty, "nothing dragged to the Trash without an OK")
    }

    @Test func aSecondLookThatFindsSeveralFilesSelectedAsksAgainExplicitly() async {
        let trash = Step(kind: .click, target: "the Move to Trash item", doneWhen: "the files are in the Trash")
        let rig = SafetyRig(plans: [Plan(steps: [trash])]) { $0.approval = .countdown(seconds: 5) }
        rig.ax.front.set(finder)
        rig.eyes.app.set(finder)
        rig.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: "Move to Trash",
                                       frame: CGRect(x: 450, y: 490, width: 100, height: 20), actions: ["AXPress"])])
        rig.access.selected.set(1)
        // The screen moved under the target after the first OK; meanwhile the selection grew to 12 files.
        rig.eyes.changedAnswers.set([true])
        rig.eyes.onChanged.set { [selected = rig.access.selected] in selected.set(12) }
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .explicit])

        // Explicitly approved for 12, then 30 on the second look: the card said 12, so it asks again.
        let grew = SafetyRig(plans: [Plan(steps: [trash])])
        grew.ax.front.set(finder)
        grew.eyes.app.set(finder)
        grew.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: "Move to Trash",
                                        frame: CGRect(x: 450, y: 490, width: 100, height: 20), actions: ["AXPress"])])
        grew.access.selected.set(12)
        grew.eyes.changedAnswers.set([true])
        grew.eyes.onChanged.set { [selected = grew.access.selected] in selected.set(30) }
        _ = await grew.run(request)
        #expect(grew.guardian.modes.get() == [.explicit, .explicit])
    }

    @Test func theCardSaysItDeletesAndHowManyWhateverTheControlIsCalled() async {
        // A British Finder calls Move to Trash "Move to Bin": no delete word in the label the card is about.
        let trash = Step(kind: .click, target: "the Move to Trash item", doneWhen: "the files are in the Trash")
        let rig = SafetyRig(plans: [Plan(steps: [trash])])
        rig.ax.front.set(finder)
        rig.eyes.app.set(finder)
        rig.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: "Move to Bin",
                                       frame: CGRect(x: 450, y: 490, width: 100, height: 20), actions: ["AXPress"])])
        rig.access.selected.set(12)
        rig.guardian.answer.set(false)
        _ = await rig.run(request)
        #expect(rig.guardian.steps.get().map(\.summary) == ["Click Move to Bin (delete 12 items)"])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aDragsCardSaysItDeletesAndHowManyWhenTheTrashHasNoLabel() async {
        // The file under the press is labelled; nothing labelled is read under the drop, the Trash the plan names.
        let drag = Step(kind: .drag, target: "report.pdf to the Trash", path: [[0.2, 0.3], [0.6, 0.7]])
        let rig = SafetyRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, size: 0.8) },
                            plans: [Plan(steps: [drag])])
        rig.ax.front.set(finder)
        rig.eyes.app.set(finder)
        rig.ax.elements.set([button(1, "report.pdf", CGRect(x: 190, y: 290, width: 20, height: 20))])
        rig.access.selected.set(12)
        rig.guardian.answer.set(false)
        _ = await rig.run(request)
        #expect(rig.guardian.steps.get().map(\.summary) == ["Drag in report.pdf (delete 12 items) (2 points)"])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aDragToTheTrashIsJudgedAgainOnTheSelectionLeftWhenItsOKComes() async {
        // Approved explicitly for 12 files; the user selects 30 while the card waits, without taking over.
        let drag = Step(kind: .drag, target: "report.pdf to the Trash", path: [[0.2, 0.3], [0.6, 0.7]])
        let rig = SafetyRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, size: 0.8) },
                            plans: [Plan(steps: [drag])])
        rig.ax.front.set(finder)
        rig.eyes.app.set(finder)
        rig.ax.elements.set([button(1, "report.pdf", CGRect(x: 190, y: 290, width: 20, height: 20))])
        rig.access.selected.set(12)
        rig.guardian.onConfirm.set { [selected = rig.access.selected, answer = rig.guardian.answer] _ in
            answer.set(selected.get() == 12)  // the OK for 12 given, the card for 30 declined
            selected.set(30)
        }
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit, .explicit], "asked again, explicitly")
        #expect(rig.guardian.steps.get().map(\.summary)
            == ["Drag in report.pdf (delete 12 items) (2 points)", "Drag in report.pdf (delete 30 items) (2 points)"])
        #expect(rig.hands.actions.get().isEmpty, "the OK for 12 never drags 30")
    }

    @Test func aDeleteIsJudgedAgainOnTheSelectionLeftWhenItsOKComes() async {
        // Approved on a countdown for one file; the user selects 30 while it counts down, without taking over.
        let key = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        key.ax.front.set(finder)
        key.access.selected.set(1)
        key.guardian.onConfirm.set { [selected = key.access.selected] _ in selected.set(30) }
        #expect(await key.run(request) == .done(nil))
        #expect(key.guardian.modes.get() == [.countdown(.seconds(5)), .explicit], "asked again, explicitly")
        #expect(key.notes.contains("Deletes 30 items"))
        #expect(key.hands.actions.get() == [pressed("cmd+delete")])

        // Clicking Move to Trash the same way.
        let trash = Step(kind: .click, target: "the Move to Trash item", doneWhen: "the files are in the Trash")
        let click = SafetyRig(plans: [Plan(steps: [trash])]) { $0.approval = .countdown(seconds: 5) }
        click.ax.front.set(finder)
        click.eyes.app.set(finder)
        click.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: "Move to Trash",
                                         frame: CGRect(x: 450, y: 490, width: 100, height: 20), actions: ["AXPress"])])
        click.access.selected.set(1)
        click.guardian.onConfirm.set { [selected = click.access.selected] _ in selected.set(30) }
        _ = await click.run(request)
        #expect(click.guardian.modes.get() == [.countdown(.seconds(5)), .explicit], "asked again, explicitly")
        #expect(click.notes.contains("Deletes 30 items"))
        #expect(click.hands.actions.get().count == 1)
    }

    @Test(arguments: [
        "sudo rm -rf /", "rm -rf ~/Documents", "cd ~ && rm -r Projects", "/bin/rm -Rf build", "rm *.jpg",
        "diskutil eraseDisk APFS Blank disk4", "diskutil apfs deleteContainer disk3", "shred -u secrets.txt",
        "echo ok; sudo shutdown -h now", "xargs rm -rf < list.txt", "dd if=/dev/zero of=/dev/disk2", "mkfs.ext4 /dev/sdb1",
        // Quoted, escaped or looked-up command names run the same command.
        "\\rm -rf ~", "'rm' -rf ~", "\"/bin/rm\" -r build", "$(which rm) -rf ~", "`which rm` -rf build",
        "$(command -v sudo) reboot", "\"sudo\" reboot",
        // Mass deletes by other commands.
        "find ~ -delete", "find . -name '*.log' -exec rm {} \\;", "find . -execdir /bin/rm -f {} +", "xargs rm < list.txt",
        "cat list | xargs -0 -n 1 rm",
        // Run by a shell's -c, by AppleScript, or behind a wrapper with options of its own.
        "bash -c 'rm -rf ~'", "sh -c \"sudo reboot\"", "zsh -c 'rm -rf ~/Documents'", "bash -lc 'diskutil eraseDisk APFS X disk4'",
        "osascript -e 'do shell script \"rm -rf ~\"'", "do shell script \"rm -rf ~/Documents\"",
        "do shell script \"ls\" with administrator privileges", "nice -n 10 rm -rf ~", "timeout 60 rm -rf ~/Documents",
        "caffeinate -i rm -rf ~", "env -i HOME=/tmp rm -rf ~",
        // su as a command: alone, with options, a user name or a command to run; shred and srm on files.
        "su", "su -", "su root", "su -l admin", "su admin -c 'ls'", "su -c 'reboot' admin", "shred secrets.txt",
        "shred ~/notes", "srm -rf ~/old", "find . -exec shred -u {} +",
    ])
    func destructiveCommandsAreRefusedWithoutACard(command: String) async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: command)])])
        let outcome = await rig.run(request)
        guard case .failed(let message) = outcome else { Issue.record("not refused: \(outcome)"); return }
        #expect(message.hasPrefix("Superdive won't"))
        #expect(message.hasSuffix("Do it yourself if you're sure."))
        #expect(rig.guardian.steps.get().isEmpty, "no card to approve")
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test(arguments: [
        "Let's use sudo for that next time", "rm notes.txt", "rm -f old.log", "git rm --cached file", "Remember: rm -rf is dangerous",
        "diskutil list", "the form says sudo", "ls -la", "find . -name '*.swift'", "find . -exec grep -l TODO {} +",
        "xargs echo < list.txt", "echo $(which python3)", "bash -c 'echo hi'", "command -v sudo", "do shell script \"ls\"",
        "nice -n 10 make", "time to go home", "zsh -l",
        // "su" and "shred" in prose, at the start of a line or after "&".
        "Su pedido ha sido enviado.", "Su Lin will join at 5", "Tom & Su are coming tonight", "Su - see you at 5",
        "Shred the old bank statements.", "Shred it all, then recycle", "Su, andiamo",
    ])
    func harmlessTextIsTyped(text: String) {
        #expect(SafetyRules.refusal(typing: text) == nil, "\(text)")
    }

    @Test func diskUtilityEraseIsRefused() async {
        let diskUtility = AppInfo(name: "Disk Utility", bundleID: SafetyRules.diskUtility, pid: 11)
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Erase button in the toolbar")])])
        rig.ax.front.set(diskUtility)
        rig.eyes.app.set(diskUtility)
        rig.ax.elements.set([button(1, "Erase", CGRect(x: 480, y: 480, width: 40, height: 40))])
        let outcome = await rig.run(request)
        #expect(outcome == .failed("Superdive won't erase, partition or restore a disk. Do it yourself in Disk Utility if you're sure."))
        #expect(rig.guardian.steps.get().isEmpty)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(SafetyRules.refusal(control: "First Aid", target: "the First Aid button", apps: [SafetyRules.diskUtility]) == nil)
        #expect(SafetyRules.refusal(control: "Erase", target: "the Erase button", apps: ["com.apple.Notes"]) == nil)
    }

    @Test func diskUtilityEraseByKeyIsRefusedToo() async {
        // ⇧⌘E opens the Erase sheet, Return answers it (Erase is its default button), Space presses a focused button.
        let diskUtility = AppInfo(name: "Disk Utility", bundleID: SafetyRules.diskUtility, pid: 11)
        for keys in ["cmd+shift+e", "shift+cmd+p", "cmd+shift+r", "return", "enter", "space"] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: keys)])])
            rig.ax.front.set(diskUtility)
            guard case .failed(let message) = await rig.run(request) else { Issue.record("\(keys) not refused"); continue }
            #expect(message.hasPrefix("Superdive won't"), "\(keys)")
            #expect(rig.guardian.steps.get().isEmpty, "no card: \(keys)")
            #expect(rig.hands.actions.get().isEmpty, "\(keys)")
        }
        // Typed: a line break is Return, and a space on a focused button presses it.
        for (text, focus) in [("Backup\n", "AXTextField"), ("a b", "AXButton")] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: text)])])
            rig.ax.front.set(diskUtility)
            rig.ax.focused.set(UIElement(id: 1, role: focus, frame: CGRect(x: 0, y: 0, width: 100, height: 22)))
            guard case .failed = await rig.run(request) else { Issue.record("\(text) not refused"); continue }
            #expect(rig.hands.actions.get().isEmpty)
        }
        // Closing the window, or naming a volume, goes on an explicit card as anything in Disk Utility does.
        let close = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+w")])])
        close.ax.front.set(diskUtility)
        #expect(await close.run(request) == .done(nil))
        #expect(close.guardian.modes.get() == [.explicit])
        let name = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "My Backup")])])
        name.ax.front.set(diskUtility)
        name.ax.focused.set(UIElement(id: 1, role: "AXTextField", frame: CGRect(x: 0, y: 0, width: 100, height: 22)))
        name.ax.value.set("My Backup")
        #expect(await name.run(request) == .done(nil))
        // Shift or Option still answer a sheet; with Command or Control the key goes to a menu or macOS (Spotlight).
        for keys in ["shift+return", "option+space", "shift+space"] {
            #expect(SafetyRules.refusal(chord: KeyChord(parsing: keys)!, apps: [SafetyRules.diskUtility]) != nil, "\(keys)")
        }
        for keys in ["cmd+space", "ctrl+space", "cmd+return"] {
            #expect(SafetyRules.refusal(chord: KeyChord(parsing: keys)!, apps: [SafetyRules.diskUtility]) == nil, "\(keys)")
        }
        let spotlight = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+space")])])
        spotlight.ax.front.set(diskUtility)
        #expect(await spotlight.run(request) == .done(nil), "opening Spotlight over Disk Utility")
        #expect(spotlight.hands.actions.get() == [pressed("cmd+space")])
        // The same keys elsewhere are no refusal.
        #expect(SafetyRules.refusal(chord: KeyChord(parsing: "return")!, apps: ["com.apple.mail"]) == nil)
        #expect(SafetyRules.refusal(chord: KeyChord(parsing: "cmd+shift+e")!, apps: ["com.apple.finder"]) == nil)
    }

    @Test func clickingAllowOnAPermissionPromptStopsTheTask() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Allow button")])])
        rig.ax.elements.set([button(1, "Allow", CGRect(x: 480, y: 480, width: 40, height: 40))])
        rig.ax.windowOwnerAnswer.set { _ in "com.apple.UserNotificationCenter" }
        let outcome = await rig.run(request)
        #expect(outcome == .failed(SafetyRules.promptMessage))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.steps.get().isEmpty)
    }

    @Test(arguments: ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent", "com.apple.tcc.AuthorizationPromptService",
                      "com.apple.accessibility.universalAccessAuthWarn"])
    func keysAndTypingOnAPasswordPromptStopTheTask(owner: String) async {
        for step in [Step(kind: .key, keys: "return"), Step(kind: .type, text: "hunter2")] {
            let rig = SafetyRig(plans: [Plan(steps: [step])])
            rig.ax.front.set(AppInfo(name: "Prompt", bundleID: owner, pid: 3))
            #expect(await rig.run(request) == .failed(SafetyRules.promptMessage))
            #expect(rig.hands.actions.get().isEmpty)
        }
    }

    @Test func clickingOnTheAccessibilityPermissionPromptStopsTheTask() async {
        // "… would like to control this computer using accessibility features": its windows carry the bundle ID, not the
        // launchd label.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Open System Settings button")])])
        rig.ax.elements.set([button(1, "Open System Settings", CGRect(x: 480, y: 480, width: 40, height: 40))])
        rig.ax.windowOwnerAnswer.set { _ in "com.apple.accessibility.universalAccessAuthWarn" }
        #expect(await rig.run(request) == .failed(SafetyRules.promptMessage))
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aKeyForAPasswordPromptOverASensitiveAppStopsTheTask() async {
        // System Settings stays in front while its unlock prompt (SecurityAgent) has the keyboard.
        let settings = AppInfo(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 4)
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])])
        rig.ax.front.set(settings)
        rig.ax.focused.set(UIElement(id: 1, role: "AXButton", label: "Modify Settings",
                                     frame: CGRect(x: 400, y: 400, width: 100, height: 30),
                                     ownerBundleID: "com.apple.SecurityAgent"))
        #expect(await rig.run(request) == .failed(SafetyRules.promptMessage))
        #expect(rig.guardian.steps.get().isEmpty, "no card that would answer the prompt once approved")
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func pointingAtAPromptForTheUserIsFine() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .point, target: "the Allow button")])])
        rig.ax.elements.set([button(1, "Allow", CGRect(x: 480, y: 480, width: 40, height: 40))])
        rig.ax.windowOwnerAnswer.set { _ in "com.apple.UserNotificationCenter" }
        #expect(await rig.run(request) == .done(nil))
    }

    @Test func anEditorsTerminalNeedsAnExplicitOK() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "make deploy")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        rig.ax.front.set(AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5))
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Terminal 1, zsh",
                                     frame: CGRect(x: 0, y: 600, width: 900, height: 200), ownerBundleID: "com.microsoft.VSCode"))
        rig.ax.value.set("make deploy")
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit])

        // Keys there too: Ctrl-C, a paste or Return runs or stops a command.
        for keys in ["ctrl+c", "cmd+v"] {
            let key = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: keys)])]) { $0.approval = .countdown(seconds: 5) }
            key.ax.front.set(AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5))
            key.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Terminal 1, zsh",
                                         frame: CGRect(x: 0, y: 600, width: 900, height: 200), ownerBundleID: "com.microsoft.VSCode"))
            _ = await key.run(request)
            #expect(key.guardian.modes.get() == [.explicit], "\(keys)")
        }

        let editor = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "let x = 1")])])
        editor.ax.front.set(AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5))
        editor.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Editor content",
                                        frame: CGRect(x: 0, y: 0, width: 900, height: 600), ownerBundleID: "com.microsoft.VSCode"))
        editor.ax.value.set("let x = 1")
        _ = await editor.run(request)
        #expect(editor.guardian.steps.get().isEmpty, "the editor itself isn't a terminal")
    }

    @Test func typingIntoAnEditorsTerminalTooLargeToGroundStillNeedsAnExplicitOK() async {
        // The terminal pane is far larger than Jev's box, so grounding doesn't take it; the click lands on it all the
        // same.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, target: "the terminal", text: "make deploy")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        rig.ax.front.set(AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5))
        rig.eyes.app.set(AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5))
        rig.ax.elements.set([UIElement(id: 1, role: "AXTextArea", label: "Terminal 1, zsh",
                                       frame: CGRect(x: 0, y: 300, width: 1000, height: 400),
                                       ownerBundleID: "com.microsoft.VSCode")])
        rig.guardian.answer.set(false)
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty, "nothing typed into the terminal without an OK")
    }

    @Test func diskUtilityAndMoreTerminalsAreSensitiveApps() {
        let sensitive = PilotSettings().sensitiveApps
        for app in ["com.apple.DiskUtility", "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm"] {
            #expect(sensitive.contains(app), "\(app)")
        }
    }

    @Test func settingsSavedBeforeAnAppBecameSensitiveStillTreatItAsSensitive() async throws {
        // A copy saved with the old list (any change to the approval mode or a threshold saved one) lacks kitty.
        var older = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(PilotSettings())) as? [String: Any])
        older["sensitiveApps"] = ["com.apple.Terminal", "com.googlecode.iterm2", "com.apple.systempreferences"]
        let saved = try JSONDecoder().decode(PilotSettings.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(!saved.sensitiveApps.contains("net.kovidgoyal.kitty"), "saved as it was")
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "ls")])]) {
            $0.sensitiveApps = saved.sensitiveApps
            $0.approval = .countdown(seconds: 5)
        }
        rig.ax.front.set(AppInfo(name: "kitty", bundleID: "net.kovidgoyal.kitty", pid: 12))
        rig.ax.value.set("ls")
        _ = await rig.run(request)
        #expect(rig.guardian.modes.get() == [.explicit], "every step in a terminal asks")
    }
}

// MARK: - Scroll at the step's target (G5)

@Suite struct PilotScrollTargetTests {
    @Test func aScrollWithATargetScrollsThere() async {
        let reflexes = ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.2, y: 0.5) : .done(obs) }
        let rig = SafetyRig(reflexes: reflexes,
                            plans: [Plan(steps: [Step(kind: .scroll, target: "the sidebar", direction: .down)])])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        rig.ax.pointer.set(CGPoint(x: 700, y: 400))
        #expect(await rig.run(request) == .done(nil))
        guard case .scroll(.down, let point?, _)? = rig.hands.actions.get().first, rig.hands.actions.get().count == 1 else {
            Issue.record("not one scroll with a point: \(rig.hands.actions.get())")
            return
        }
        #expect(abs(point.x - 200) < 0.5 && abs(point.y - 500) < 0.5, "at the sidebar Jev boxed: \(point)")
        #expect(rig.events.get().contains { if case .target = $0 { true } else { false } }, "shown where it scrolls")
    }

    @Test func aScrollAtItsTargetGoesThroughTheGuardWhenRiskyOrOverASensitiveApp() async {
        let reflexes = ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.2, y: 0.5) : .done(obs) }
        // The pane named lies under a password manager's window: as any scroll there, only with an explicit OK.
        let sensitive = SafetyRig(reflexes: reflexes,
                                  plans: [Plan(steps: [Step(kind: .scroll, target: "the sidebar", direction: .down)])])
        sensitive.ax.windowOwnerAnswer.set { _ in "com.1password.1password" }
        sensitive.guardian.answer.set(false)
        #expect(await sensitive.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(sensitive.guardian.modes.get() == [.explicit])
        #expect(sensitive.hands.actions.get().isEmpty)

        // A scroll at its target the plan marks risky.
        let risky = SafetyRig(reflexes: reflexes, plans: [Plan(steps: [
            Step(kind: .scroll, target: "the feed", direction: .down, risky: true),
        ])])
        risky.guardian.answer.set(false)
        #expect(await risky.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(risky.guardian.steps.get().count == 1)
        #expect(risky.hands.actions.get().isEmpty)
    }

    @Test func aScrollWhoseTargetIsntFoundScrollsTheFrontWindowNotUnderThePointer() async {
        let reflexes = ScriptedReflexes { ask, obs, _ in ask.target != nil ? .screen(obs, .ready, visible: 0.1) : .done(obs) }
        let rig = SafetyRig(reflexes: reflexes,
                            plans: [Plan(steps: [Step(kind: .scroll, target: "the sidebar", direction: .up)])])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        // The pointer rests over another pane of the front app's window (an inspector): not the one the step named.
        rig.ax.pointer.set(CGPoint(x: 850, y: 650))
        rig.ax.windowOwnerAnswer.set { _ in testApp.bundleID }
        #expect(await rig.run(request) == .done(nil))
        #expect(rig.hands.actions.get() == [.scroll(.up, at: CGPoint(x: 500, y: 400))])
        #expect(rig.notes.contains("Couldn't find the sidebar: scrolling the front window"))
    }

    @Test func aScrollWithoutATargetCarriesAPoint() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .scroll, direction: .down)])])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        // The pointer was left over another app's window.
        rig.ax.pointer.set(CGPoint(x: 1500, y: 900))
        #expect(await rig.run(request) == .done(nil))
        #expect(rig.hands.actions.get() == [.scroll(.down, at: CGPoint(x: 500, y: 400))])
    }
}

// MARK: - Adaptive typing pace (G29)

@Suite struct PilotTypingPaceTests {
    @Test func charactersAFieldDroppedAreNeverSelectedAndTypedOverByItself() async {
        // The field shows "Ana Ksk" of "Anna Kask": nothing proves it is still the field typed into (another
        // conversation's box keeps the role, app and place), so nothing is selected there and typed over. It re-plans.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "Anna Kask")]), Plan(steps: [])])
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "Name", frame: CGRect(x: 0, y: 0, width: 200, height: 22)))
        rig.hands.onPerform.set { [value = rig.ax.value] action in
            if case .type = action { value.set("Ana Ksk") }
        }
        _ = await rig.run(request)
        #expect(rig.hands.actions.get() == [.type("Anna Kask", into: nil)], "no select-all, no typing it again")
        #expect(rig.brain.requests.get().last?.replanReason?.contains("doesn't show the text") == true)
    }

    @Test func anAppOnTheSlowListGetsOneCharacterAtATime() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "abc")])]) {
            $0.slowTypingApps = [testApp.bundleID!]
        }
        rig.ax.value.set("abc")
        let started = ContinuousClock.now
        #expect(await rig.run(request) == .done(nil))
        #expect(rig.hands.actions.get() == [.type("a", into: nil), .type("b", into: nil), .type("c", into: nil)])
        #expect(started.duration(to: .now) >= TypingPace.slowGap * 2)
    }

    @Test func slowTypingCutOffPartWayRePlans() async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "abcd")]), Plan(steps: [])]) {
            $0.slowTypingApps = [testApp.bundleID!]
        }
        let pilot = rig.pilot
        rig.hands.onPerform.set { action in
            // The user takes over once two characters are in.
            if action == .type("b", into: nil) { Task { await pilot.pause() } }
        }
        rig.resumeWhenPaused()
        _ = await rig.run(request)
        #expect(rig.hands.actions.get().count == 2, "the rest isn't typed")
        #expect(rig.brain.requests.get().last?.replanReason?.hasPrefix("You took over in the middle of") == true)
    }

    @Test func slowTypingStopsWhenTheFocusMovesSomewhereSensitiveButGoesOnIntoTheNextField() async {
        // VS Code on the slow list, typing in its editor (no OK needed). After two characters the focus moves on its own
        // into its terminal, or to a macOS password prompt: the rest isn't typed there.
        let code = AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5)
        let editor = UIElement(id: 1, role: "AXTextArea", label: "Editor content",
                               frame: CGRect(x: 0, y: 0, width: 900, height: 600), ownerBundleID: "com.microsoft.VSCode")
        let terminal = UIElement(id: 2, role: "AXTextArea", label: "Terminal 1, zsh",
                                 frame: CGRect(x: 0, y: 600, width: 900, height: 200), ownerBundleID: "com.microsoft.VSCode")
        let prompt = UIElement(id: 3, role: "AXTextField", label: "User Name",
                               frame: CGRect(x: 400, y: 400, width: 200, height: 22), ownerBundleID: "com.apple.SecurityAgent")
        for moved in [terminal, prompt] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "abcd")]), Plan(steps: [])]) {
                $0.slowTypingApps = [code.bundleID!]
            }
            rig.ax.front.set(code)
            rig.ax.focused.set(editor)
            rig.hands.onPerform.set { [focused = rig.ax.focused] action in
                if action == .type("b", into: nil) { focused.set(moved) }
            }
            _ = await rig.run(request)
            #expect(rig.hands.actions.get() == [.type("a", into: nil), .type("b", into: nil)], "\(moved.label ?? "")")
            #expect(rig.brain.requests.get().last?.replanReason == Pilot.focusMovedMidTextReason)
        }

        // A code form that moves on to its next box by itself takes the rest.
        let form = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "1234")])]) {
            $0.slowTypingApps = [testApp.bundleID!]
        }
        form.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "Digit 1",
                                      frame: CGRect(x: 0, y: 0, width: 30, height: 30), ownerBundleID: testApp.bundleID))
        form.hands.onPerform.set { [focused = form.ax.focused] action in
            if action == .type("1", into: nil) {
                focused.set(UIElement(id: 2, role: "AXTextField", label: "Digit 2",
                                      frame: CGRect(x: 40, y: 0, width: 30, height: 30), ownerBundleID: testApp.bundleID))
            }
        }
        #expect(await form.run(request) == .done(nil))
        #expect(form.hands.actions.get().count == 4)
    }

    @Test func slowTypingClearedForOneSensitiveAppStopsWhenTheFocusMovesToAnother() async {
        // Terminal on the slow list, typing there with its explicit OK. After two characters the focus moves on its own
        // into 1Password's search field, or into VS Code's terminal: the OK was for Terminal, so the rest isn't typed.
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 6)
        let shell = UIElement(id: 1, role: "AXTextArea", label: "shell",
                              frame: CGRect(x: 0, y: 0, width: 900, height: 600), ownerBundleID: "com.apple.Terminal")
        let vault = UIElement(id: 2, role: "AXTextField", label: "Search",
                              frame: CGRect(x: 0, y: 0, width: 300, height: 22), ownerBundleID: "com.1password.1password")
        let editorTerminal = UIElement(id: 3, role: "AXTextArea", label: "Terminal 1, zsh",
                                       frame: CGRect(x: 0, y: 600, width: 900, height: 200),
                                       ownerBundleID: "com.microsoft.VSCode")
        let otherShell = UIElement(id: 4, role: "AXTextArea", label: "shell",
                                   frame: CGRect(x: 40, y: 40, width: 900, height: 600), ownerBundleID: "com.apple.Terminal")
        for moved in [vault, editorTerminal, otherShell] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "abcd")]), Plan(steps: [])]) {
                $0.slowTypingApps = [terminal.bundleID!]
            }
            rig.ax.front.set(terminal)
            rig.ax.focused.set(shell)
            rig.ax.value.set("abcd")
            rig.hands.onPerform.set { [focused = rig.ax.focused] action in
                if action == .type("b", into: nil) { focused.set(moved) }
            }
            _ = await rig.run(request)
            #expect(rig.guardian.modes.get() == [.explicit], "\(moved.label ?? "")")
            if moved == otherShell {
                // Still in Terminal, which the OK was for: the rest goes in.
                #expect(rig.hands.actions.get().count == 4)
                continue
            }
            #expect(rig.hands.actions.get() == [.type("a", into: nil), .type("b", into: nil)], "\(moved.label ?? "")")
            #expect(rig.brain.requests.get().last?.replanReason == Pilot.focusMovedMidTextReason)
        }
    }

    @Test func slowTypingStopsWhenTheFocusCantBeReadAndAPromptIsInFront() async {
        // The live port hides a focused password field (nil): a macOS prompt that came up part-way is found by the app
        // in front, and the rest isn't typed into it.
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "abcd")]), Plan(steps: [])]) {
            $0.slowTypingApps = [testApp.bundleID!]
        }
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "Name",
                                     frame: CGRect(x: 0, y: 0, width: 200, height: 22), ownerBundleID: testApp.bundleID))
        rig.hands.onPerform.set { [focused = rig.ax.focused, front = rig.ax.front] action in
            guard action == .type("b", into: nil) else { return }
            focused.set(nil)
            front.set(AppInfo(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", pid: 7))
        }
        _ = await rig.run(request)
        #expect(rig.hands.actions.get() == [.type("a", into: nil), .type("b", into: nil)])
        #expect(rig.brain.requests.get().last?.replanReason == Pilot.focusMovedMidTextReason)
    }

    @Test func slowTypingStopsWhenTheFocusMovesIntoAnEditorsTerminalWithNoOwner() async {
        // Focus moves into VS Code's terminal whose element omits ownerBundleID: the frontmost app identifies the
        // editor, so the rest isn't typed there.
        let code = AppInfo(name: "Code", bundleID: "com.microsoft.VSCode", pid: 5)
        let editor = UIElement(id: 1, role: "AXTextArea", label: "Editor content",
                               frame: CGRect(x: 0, y: 0, width: 900, height: 600), ownerBundleID: "com.microsoft.VSCode")
        let terminal = UIElement(id: 2, role: "AXTextArea", label: "Terminal 1, zsh",
                                 frame: CGRect(x: 0, y: 600, width: 900, height: 200), ownerBundleID: nil)
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "abcd")]), Plan(steps: [])]) {
            $0.slowTypingApps = [code.bundleID!]
        }
        rig.ax.front.set(code)
        rig.ax.focused.set(editor)
        rig.hands.onPerform.set { [focused = rig.ax.focused] action in
            if action == .type("b", into: nil) { focused.set(terminal) }
        }
        _ = await rig.run(request)
        #expect(rig.hands.actions.get() == [.type("a", into: nil), .type("b", into: nil)])
        #expect(rig.brain.requests.get().last?.replanReason == Pilot.focusMovedMidTextReason)
    }

    @Test func theSlowListMatchesAnAppAndItsHelpers() {
        #expect(TypingPace.isSlow("com.example.slow", list: ["com.example.slow"]))
        #expect(TypingPace.isSlow("com.example.slow.helper", list: ["com.example.slow"]))
        #expect(!TypingPace.isSlow("com.example.slower", list: ["com.example.slow"]))
    }
}

// MARK: - Apple Mail multi-line compose body fast typing (#44)

@Suite struct PilotMailComposeBodyTests {
    private let mail = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 8, ownerBundleID: "com.apple.mail")
    private let paragraph = "Hi Anna,\n\nAre you free for lunch tomorrow?\n\nBest,\nSiim"
    private let bodyFrame = CGRect(x: 100, y: 260, width: 620, height: 420)

    private func mailBody(id: Int = 1, role: String = "AXWebArea", label: String? = "Message body",
                          owner: String? = "com.apple.mail", isEnabled: Bool = true,
                          subrole: String? = nil) -> UIElement {
        UIElement(id: id, role: role, subrole: subrole, label: label, frame: bodyFrame,
                  isEnabled: isEnabled, inWebArea: role == "AXWebArea", ownerBundleID: owner)
    }

    @Test(arguments: [
        ("AXWebArea", "Message body"),
        ("AXWebArea", nil),
        ("AXTextArea", "Message body"),
        ("AXTextArea", nil),
    ] as [(String, String?)])
    func appleMailComposeBodyTypesMultiLineWithoutACardAndVerifiesValue(role: String, label: String?) async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph)])])
        rig.eyes.app.set(mail)
        rig.ax.front.set(mail)
        rig.ax.windowTitle.set("New Message")
        rig.ax.focused.set(mailBody(role: role, label: label))
        let readsAtFire = Locked<Int?>(nil)
        rig.hands.onPerform.set { [value = rig.ax.value, reads = rig.access.focusedReads] action in
            if case .type(let typed, _) = action {
                readsAtFire.set(reads.get())
                value.set(typed)
            }
        }
        let outcome = await rig.run("write Anna an email about lunch tomorrow")
        #expect(outcome == .done(nil), "\(role) \(label ?? "nil")")
        #expect(rig.guardian.steps.get().isEmpty, "no Type it? card for Apple Mail compose body")
        #expect(rig.hands.actions.get() == [.type(paragraph, into: nil)])
        // Initial drive notePlace (1), brainObservation (2), typeStep initial read (3), pre-fire re-check (4).
        #expect((readsAtFire.get() ?? 0) >= 4, "re-checked focus right before firing")
        #expect(rig.access.focusedValueReads.get() == 1, "verified text landed via AXValue")
    }

    @Test func appleMailComposeBodyReplansWhenAXValueDoesNotShowTheTypedText() async {
        let rig = SafetyRig(plans: [
            Plan(steps: [Step(kind: .type, text: paragraph)]),
            Plan(reply: "Body stayed empty.", steps: []),
        ])
        rig.eyes.app.set(mail)
        rig.ax.front.set(mail)
        rig.ax.focused.set(mailBody(role: "AXWebArea"))
        rig.ax.value.set("")
        let outcome = await rig.run("write Anna an email about lunch tomorrow")
        #expect(outcome == .done("Body stayed empty."))
        #expect(rig.guardian.steps.get().isEmpty)
        #expect(rig.hands.actions.get() == [.type(paragraph, into: nil)], "never typed twice")
        #expect(rig.access.focusedValueReads.get() == 1)
        #expect(rig.brain.requests.get().last?.replanReason?.contains("doesn't show the text") == true)
    }

    @Test func targetedAppleMailComposeBodySkipsCardOnlyWhenFocusAndAllOwnersAreMailBody() async {
        let body = mailBody(role: "AXWebArea", label: "Message body")
        let reflexes = ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.41, y: 0.47) : .done(obs)
        }
        let ok = SafetyRig(reflexes: reflexes,
                           plans: [Plan(steps: [Step(kind: .type, target: "the message body", text: paragraph)])])
        ok.eyes.app.set(mail)
        ok.ax.front.set(mail)
        ok.ax.elements.set([body])
        ok.ax.focused.set(body)
        ok.ax.windowOwnerAnswer.set { _ in "com.apple.mail" }
        ok.hands.onPerform.set { [value = ok.ax.value] action in
            if case .type(let typed, _) = action { value.set(typed) }
        }
        #expect(await ok.run("write Anna an email about lunch tomorrow") == .done(nil))
        #expect(ok.guardian.steps.get().isEmpty)
        guard case .type(let typed, let into?)? = ok.hands.actions.get().first, ok.hands.actions.get().count == 1 else {
            Issue.record("expected one targeted type action, got \(ok.hands.actions.get())")
            return
        }
        #expect(typed == paragraph)
        #expect(abs(into.x - bodyFrame.midX) < 0.5 && abs(into.y - bodyFrame.midY) < 0.5)

        // Fail closed when windowOwner is unknown (nil) or focus is still on Subject.
        for (name, focused, windowOwner) in [
            ("unknown window owner", body, nil as String?),
            ("mixed window owner", body, "com.tinyspeck.slackmacgap"),
            ("focus still in Subject", UIElement(id: 2, role: "AXTextField", label: "Subject",
                                                 frame: CGRect(x: 100, y: 180, width: 500, height: 22),
                                                 ownerBundleID: "com.apple.mail"), "com.apple.mail"),
        ] {
            let blocked = SafetyRig(reflexes: reflexes,
                                    plans: [Plan(steps: [Step(kind: .type, target: "the message body", text: paragraph)])])
            blocked.eyes.app.set(mail)
            blocked.ax.front.set(mail)
            blocked.ax.elements.set([body])
            blocked.ax.focused.set(focused)
            blocked.ax.windowOwnerAnswer.set { _ in windowOwner }
            blocked.guardian.answer.set(false)
            #expect(await blocked.run("write Anna an email about lunch tomorrow") == .stopped("Stopped. Nothing sent."), "\(name)")
            #expect(blocked.guardian.steps.get().count == 1, "\(name)")
            #expect(blocked.hands.actions.get().isEmpty, "\(name)")
        }
    }

    @Test func focusShiftingAwayFromAppleMailBodyBeforeTypingNeverBypassesTheGuard() async {
        let body = mailBody(role: "AXWebArea", label: "Message body")
        let subject = UIElement(id: 2, role: "AXTextField", label: "Subject",
                                frame: CGRect(x: 100, y: 180, width: 500, height: 22), ownerBundleID: "com.apple.mail")
        let toField = UIElement(id: 3, role: "AXTextField", label: "To",
                                frame: CGRect(x: 100, y: 120, width: 500, height: 22), ownerBundleID: "com.apple.mail")
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 9)
        let gmailBody = UIElement(id: 4, role: "AXWebArea", label: "Message Body", frame: bodyFrame,
                                  inWebArea: true, ownerBundleID: "com.google.Chrome")
        let otherBody = mailBody(id: 99, role: "AXWebArea", label: "Message body")

        // Case 1: Focus shifts right before firing (after initial check passed, caught by pre-fire re-check).
        // On re-plan with focus now in the new field/app, the guard MUST be shown (does not bypass).
        let shifts: [(String, @Sendable (SafetyRig) -> Void)] = [
            ("to Subject", { $0.ax.focused.set(subject) }),
            ("to To field", { $0.ax.focused.set(toField) }),
            ("to Chrome", { rig in
                rig.eyes.app.set(chrome)
                rig.ax.front.set(chrome)
                rig.ax.focused.set(gmailBody)
            }),
            ("to different element identity", { $0.ax.focused.set(otherBody) }),
            ("to nil focus", { $0.ax.focused.set(nil) }),
        ]
        for (name, shift) in shifts {
            // For shifts onto another Mail compose body (`id: 99`), Plan 1 must abort on the pre-fire re-check and
            // replan; Plan 2 stops cleanly without typing so we assert Plan 1 never fired. For shifts onto a non-body
            // control or another app, Plan 2 retries the type step and must ask the Guard.
            let secondPlan = name == "to different element identity"
                ? Plan(steps: [])
                : Plan(steps: [Step(kind: .type, text: paragraph)])
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph)]), secondPlan])
            rig.eyes.app.set(mail)
            rig.ax.front.set(mail)
            rig.ax.focused.set(body)
            rig.guardian.answer.set(false)
            // Read 1: drive notePlace; Read 2: brainObservation; Read 3: typeStep initial check; Read 4: pre-fire re-check.
            rig.access.onFocusedElement.set { count in
                if count == 4 { shift(rig) }
            }
            _ = await rig.run("write Anna an email about lunch tomorrow")
            #expect(rig.hands.actions.get().isEmpty, "never typed after focus shifted \(name)")
            #expect(rig.brain.requests.get().last?.replanReason == Pilot.driftedReason, "aborted and replanned \(name)")
            if name != "to different element identity" {
                #expect(rig.guardian.steps.get().count == 1, "re-plan with shifted focus asks guard \(name)")
            }
        }

        // Case 2: Focus shifts while the Brain is planning (before typeStep even evaluates the guard).
        let planned = Gate(), written = Gate()
        let streaming = StreamingBrain([[.mark(planned), .hold(written), .step(Step(kind: .type, text: paragraph)), .end()]])
        let rig = SafetyRig(streaming: streaming)
        rig.eyes.app.set(mail)
        rig.ax.front.set(mail)
        rig.ax.focused.set(body)
        rig.guardian.answer.set(false)
        let run = Task { await rig.run("write Anna an email about lunch tomorrow") }
        await planned.wait()
        rig.ax.focused.set(subject)
        written.open()
        #expect(await run.value == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get().count == 1, "guard was asked when focus shifted to Subject")
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func slowTypingInAppleMailBodyStopsIfFocusShiftsMidText() async {
        let body = mailBody(role: "AXTextArea", label: "Message body")
        let subject = UIElement(id: 2, role: "AXTextField", label: "Subject",
                                frame: CGRect(x: 100, y: 180, width: 500, height: 22), ownerBundleID: "com.apple.mail")
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "Hi\nBye")]), Plan(steps: [])]) {
            $0.slowTypingApps = [SafetyRules.mail]
        }
        rig.eyes.app.set(mail)
        rig.ax.front.set(mail)
        rig.ax.focused.set(body)
        rig.hands.onPerform.set { [focused = rig.ax.focused] action in
            if action == .type("i", into: nil) { focused.set(subject) }
        }
        _ = await rig.run("write Anna an email about lunch tomorrow")
        #expect(rig.guardian.steps.get().isEmpty)
        #expect(rig.hands.actions.get() == [.type("H", into: nil), .type("i", into: nil)], "stopped before newline")
        #expect(rig.brain.requests.get().last?.replanReason == Pilot.focusMovedMidTextReason)
    }

    @Test func riskyFlagDestructiveTextAndKeyStepsInAppleMailStillKeepGuards() async {
        let body = mailBody(role: "AXWebArea", label: "Message body")
        // Explicit risky flag on step still asks Guard.
        let risky = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph, risky: true)])])
        risky.eyes.app.set(mail)
        risky.ax.front.set(mail)
        risky.ax.focused.set(body)
        risky.guardian.answer.set(false)
        #expect(await risky.run("write Anna an email") == .stopped("Stopped. Nothing sent."))
        #expect(risky.guardian.steps.get().count == 1)
        #expect(risky.hands.actions.get().isEmpty)

        // Destructive shell text is still refused outright without a card.
        let destructive = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "Hi\nsudo rm -rf /")])])
        destructive.eyes.app.set(mail)
        destructive.ax.front.set(mail)
        destructive.ax.focused.set(body)
        guard case .failed(let message) = await destructive.run("write Anna an email") else {
            Issue.record("destructive text not refused")
            return
        }
        #expect(message.hasPrefix("Superdive won't"))
        #expect(destructive.guardian.steps.get().isEmpty)
        #expect(destructive.hands.actions.get().isEmpty)

        // Real send shortcuts (Cmd+Return, Cmd+Shift+D) in Apple Mail compose body still ask Guard.
        for keys in ["cmd+return", "cmd+shift+d"] {
            let keyRig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: keys)])])
            keyRig.eyes.app.set(mail)
            keyRig.ax.front.set(mail)
            keyRig.ax.focused.set(body)
            keyRig.guardian.answer.set(false)
            #expect(await keyRig.run("send the email now") == .stopped("Stopped. Nothing sent."), "\(keys)")
            #expect(keyRig.guardian.steps.get().map(\.keys) == [keys], "\(keys)")
            #expect(keyRig.hands.actions.get().isEmpty, "\(keys)")
        }

        // Plain Return in a chat app still asks Guard.
        let messages = AppInfo(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 15, ownerBundleID: "com.apple.MobileSMS")
        let chatKeyRig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])])
        chatKeyRig.eyes.app.set(messages)
        chatKeyRig.ax.front.set(messages)
        chatKeyRig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "iMessage", frame: bodyFrame,
                                            ownerBundleID: "com.apple.MobileSMS"))
        chatKeyRig.guardian.answer.set(false)
        #expect(await chatKeyRig.run("message Anna") == .stopped("Stopped. Nothing sent."))
        #expect(chatKeyRig.guardian.steps.get().map(\.keys) == ["return"])
        #expect(chatKeyRig.hands.actions.get().isEmpty)
    }

    // Positive: Gmail "Message Body" (AXWebArea & AXTextArea) across browsers types multi-line drafts hands-free and verifies value.
    @Test(arguments: [
        ("Safari", "com.apple.Safari", "com.apple.WebKit.WebContent"),
        ("Safari", "com.apple.Safari", "com.apple.Safari"),
        ("Google Chrome", "com.google.Chrome", "com.google.Chrome"),
        ("Arc", "company.thebrowser.Browser", "company.thebrowser.Browser"),
        ("Firefox", "org.mozilla.firefox", "org.mozilla.firefox"),
        ("Brave Browser", "com.brave.Browser", "com.brave.Browser"),
        ("Microsoft Edge", "com.microsoft.edgemac", "com.microsoft.edgemac"),
    ] as [(String, String, String)])
    func gmailInAnyBrowserTypesMultiLineDraftWithoutACardAndVerifiesValue(name: String, bundleID: String,
                                                                          elementOwner: String) async {
        let browser = AppInfo(name: name, bundleID: bundleID, pid: 14, ownerBundleID: bundleID)
        for role in ["AXWebArea", "AXTextArea"] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph)])])
            rig.eyes.app.set(browser)
            rig.ax.front.set(browser)
            rig.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
            rig.ax.focused.set(UIElement(id: 1, role: role, label: "Message Body", frame: bodyFrame,
                                         inWebArea: true, ownerBundleID: elementOwner))
            let readsAtFire = Locked<Int?>(nil)
            rig.hands.onPerform.set { [value = rig.ax.value, reads = rig.access.focusedReads] action in
                if case .type(let typed, _) = action {
                    readsAtFire.set(reads.get())
                    value.set(typed)
                }
            }
            let outcome = await rig.run("write Anna an email in Gmail")
            #expect(outcome == .done(nil), "\(name) \(role) \(elementOwner)")
            #expect(rig.guardian.steps.get().isEmpty, "no review card for Gmail Message Body (\(name) \(role))")
            #expect(rig.hands.actions.get() == [.type(paragraph, into: nil)], "\(name) \(role)")
            #expect((readsAtFire.get() ?? 0) >= 4, "re-checked focus right before firing (\(name) \(role))")
            #expect(rig.access.focusedValueReads.get() == 1, "verified text landed via AXValue (\(name) \(role))")
        }
    }

    @Test func gmailComposeBodyReplansWhenTabTitleOrFocusShiftsBeforeOrDuringTyping() async {
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 14,
                             ownerBundleID: "com.google.Chrome")
        let gmailBody = UIElement(id: 1, role: "AXTextArea", label: "Message Body", frame: bodyFrame,
                                  inWebArea: true, ownerBundleID: "com.google.Chrome")
        let gmailSubject = UIElement(id: 2, role: "AXTextField", label: "Subject",
                                     frame: CGRect(x: 100, y: 180, width: 500, height: 24),
                                     inWebArea: true, ownerBundleID: "com.google.Chrome")

        // 1) Focus shifts from Gmail Message Body to Subject right before firing -> aborts, replans, and asks Guard.
        let focusShift = SafetyRig(plans: [
            Plan(steps: [Step(kind: .type, text: paragraph)]),
            Plan(steps: [Step(kind: .type, text: paragraph)]),
        ])
        focusShift.eyes.app.set(chrome)
        focusShift.ax.front.set(chrome)
        focusShift.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
        focusShift.ax.focused.set(gmailBody)
        focusShift.guardian.answer.set(false)
        focusShift.access.onFocusedElement.set { [focused = focusShift.ax.focused] count in
            if count == 4 { focused.set(gmailSubject) }
        }
        _ = await focusShift.run("write Anna an email in Gmail")
        #expect(focusShift.hands.actions.get().isEmpty)
        #expect(focusShift.brain.requests.get().last?.replanReason == Pilot.driftedReason)
        #expect(focusShift.guardian.steps.get().count == 1)

        // 2) Tab switches from Gmail to Slack while Brain is planning -> Guard MUST be asked.
        let planned = Gate(), written = Gate()
        let streaming = StreamingBrain([[.mark(planned), .hold(written), .step(Step(kind: .type, text: paragraph)), .end()]])
        let tabShift = SafetyRig(streaming: streaming)
        tabShift.eyes.app.set(chrome)
        tabShift.ax.front.set(chrome)
        tabShift.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
        tabShift.ax.focused.set(gmailBody)
        tabShift.guardian.answer.set(false)
        let run = Task { await tabShift.run("write Anna an email in Gmail") }
        await planned.wait()
        tabShift.ax.windowTitle.set("general - Acme - Slack")
        written.open()
        #expect(await run.value == .stopped("Stopped. Nothing sent."))
        #expect(tabShift.guardian.steps.get().count == 1)
        #expect(tabShift.hands.actions.get().isEmpty)

        // 3) Slow typing in Gmail Message Body stops immediately before newline if tab switches to Google Chat mid-text.
        let slowShift = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "Hi\nBye")]), Plan(steps: [])]) {
            $0.slowTypingApps = ["com.google.Chrome"]
        }
        slowShift.eyes.app.set(chrome)
        slowShift.ax.front.set(chrome)
        slowShift.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
        slowShift.ax.focused.set(gmailBody)
        slowShift.hands.onPerform.set { [title = slowShift.ax.windowTitle] action in
            if action == .type("i", into: nil) { title.set("Google Chat - Gmail") }
        }
        _ = await slowShift.run("write Anna an email in Gmail")
        #expect(slowShift.guardian.steps.get().isEmpty)
        #expect(slowShift.hands.actions.get() == [.type("H", into: nil), .type("i", into: nil)], "stopped before newline")
        #expect(slowShift.brain.requests.get().last?.replanReason == Pilot.focusMovedMidTextReason)
    }

    // Positive: Plain Return in Gmail To/Cc/Bcc/Subject/Message Body and Apple Mail To/Subject/Message body skips Guard.
    @Test func plainReturnInGmailAndAppleMailComposeFieldsSkipsGuard() async {
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 14,
                             ownerBundleID: "com.google.Chrome")
        let gmailFields: [(String, String)] = [
            ("AXTextField", "To"),
            ("AXComboBox", "To recipients"),
            ("AXTextField", "Cc"),
            ("AXTextField", "Bcc"),
            ("AXTextField", "Subject"),
            ("AXTextArea", "Message Body"),
            ("AXWebArea", "Message Body"),
        ]
        for (role, label) in gmailFields {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])])
            rig.eyes.app.set(chrome)
            rig.ax.front.set(chrome)
            rig.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
            rig.ax.focused.set(UIElement(id: 1, role: role, label: label,
                                         frame: CGRect(x: 100, y: 120, width: 500, height: 24),
                                         inWebArea: true, ownerBundleID: "com.google.Chrome"))
            rig.guardian.answer.set(false)
            #expect(await rig.run("confirm recipient in Gmail") == .done(nil), "Gmail \(role) \(label)")
            #expect(rig.guardian.steps.get().isEmpty, "no card for plain Return in Gmail \(label)")
            #expect(rig.hands.actions.get() == [pressed("return")], "Gmail \(role) \(label)")
            // Confirming a To chip must not falsely record a "Sent" entry in the follow-up send ledger.
            if label == "To" {
                rig.reflexes.followUpHandler.set { _, _ in
                    FollowUpClassification(route: .sentStatus, probability: 0.96, confidence: 0.94, acts: 0.02)
                }
                let fastFollowUp = await rig.run("Did you send it?")
                if case .done(let reply?) = fastFollowUp {
                    #expect(reply.localizedCaseInsensitiveContains("no") || reply.localizedCaseInsensitiveContains("not"),
                            "expected negative ledger reply, got: \(reply)")
                } else {
                    Issue.record("expected fast local follow-up reply, got \(fastFollowUp)")
                }
                // Also exercise the Jev follow-up classifier path to inspect the transmitted `sentSteps` ledger directly.
                let followUp = await rig.run("did you click send?")
                #expect(rig.reflexes.followUpCalls.get().last?.recent.sentSteps.isEmpty == true,
                        "plain Return in Gmail To must not log a Sent step")
                if case .done(let reply?) = followUp {
                    #expect(reply.localizedCaseInsensitiveContains("no") || reply.localizedCaseInsensitiveContains("not"),
                            "expected negative ledger reply, got: \(reply)")
                } else {
                    Issue.record("expected quick follow-up reply, got \(followUp)")
                }
            }
        }

        let appleMailFields: [(String, String?)] = [
            ("AXTextField", "To:"),
            ("AXTokenField", "To recipients"),
            ("AXTextField", "Cc:"),
            ("AXTextField", "Subject:"),
            ("AXWebArea", "Message body"),
            ("AXTextArea", "Message body"),
        ]
        for (role, label) in appleMailFields {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])])
            rig.eyes.app.set(mail)
            rig.ax.front.set(mail)
            rig.ax.windowTitle.set("New Message")
            rig.ax.focused.set(UIElement(id: 1, role: role, label: label,
                                         frame: CGRect(x: 100, y: 120, width: 500, height: 24),
                                         inWebArea: role == "AXWebArea", ownerBundleID: "com.apple.mail"))
            rig.guardian.answer.set(false)
            #expect(await rig.run("confirm field in Mail") == .done(nil), "Mail \(role) \(label ?? "nil")")
            #expect(rig.guardian.steps.get().isEmpty, "no card for plain Return in Mail \(label ?? "nil")")
            #expect(rig.hands.actions.get() == [pressed("return")], "Mail \(role) \(label ?? "nil")")
        }
    }

    // Negative controls for Gmail: real send shortcuts, clicking Send, multi-line header typing, risky flag & refusals still keep guards.
    @Test func gmailSendShortcutsClickingSendAndHeaderNewlinesStillAskGuard() async {
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 14,
                             ownerBundleID: "com.google.Chrome")
        let gmailBody = UIElement(id: 1, role: "AXTextArea", label: "Message Body", frame: bodyFrame,
                                  inWebArea: true, ownerBundleID: "com.google.Chrome")

        // 1) cmd+return and modified return chords in Gmail still ask Guard.
        for keys in ["cmd+return", "shift+return", "option+return", "ctrl+return"] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: keys)])])
            rig.eyes.app.set(chrome)
            rig.ax.front.set(chrome)
            rig.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
            rig.ax.focused.set(gmailBody)
            rig.guardian.answer.set(false)
            #expect(await rig.run("send the email in Gmail") == .stopped("Stopped. Nothing sent."), "\(keys)")
            #expect(rig.guardian.steps.get().map(\.keys) == [keys], "\(keys)")
            #expect(rig.hands.actions.get().isEmpty, "\(keys)")
        }

        // 2) Clicking "Send" in Gmail still asks Guard.
        let sendClick = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Send button")])])
        sendClick.eyes.app.set(chrome)
        sendClick.ax.front.set(chrome)
        sendClick.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
        sendClick.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40), web: true)])
        sendClick.guardian.answer.set(false)
        #expect(await sendClick.run("send the email in Gmail") == .stopped("Stopped. Nothing sent."))
        #expect(sendClick.guardian.steps.get().count == 1)
        #expect(sendClick.hands.actions.get().isEmpty)

        // 3) Multi-line typing into Gmail To or Subject still asks Guard.
        for (role, label) in [("AXTextField", "To"), ("AXComboBox", "To recipients"),
                              ("AXTextArea", "To"), ("AXTextField", "Subject")] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph)])])
            rig.eyes.app.set(chrome)
            rig.ax.front.set(chrome)
            rig.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
            rig.ax.focused.set(UIElement(id: 1, role: role, label: label,
                                         frame: CGRect(x: 100, y: 120, width: 500, height: 24),
                                         inWebArea: true, ownerBundleID: "com.google.Chrome"))
            rig.guardian.answer.set(false)
            #expect(await rig.run("write Anna an email in Gmail") == .stopped("Stopped. Nothing sent."), "\(role) \(label)")
            #expect(rig.guardian.steps.get().count == 1, "\(role) \(label)")
            #expect(rig.hands.actions.get().isEmpty, "\(role) \(label)")
        }

        // 4) Explicit risky flag and destructive shell text in Gmail Message Body still keep guards/refusals.
        for riskyStep in [Step(kind: .type, text: paragraph, risky: true), Step(kind: .key, keys: "return", risky: true)] {
            let riskyRig = SafetyRig(plans: [Plan(steps: [riskyStep])])
            riskyRig.eyes.app.set(chrome)
            riskyRig.ax.front.set(chrome)
            riskyRig.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
            riskyRig.ax.focused.set(gmailBody)
            riskyRig.guardian.answer.set(false)
            #expect(await riskyRig.run("write Anna an email in Gmail") == .stopped("Stopped. Nothing sent."),
                    "\(riskyStep.summary)")
            #expect(riskyRig.guardian.steps.get().count == 1, "\(riskyStep.summary)")
            #expect(riskyRig.hands.actions.get().isEmpty, "\(riskyStep.summary)")
        }

        let destructive = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: "Hi\nsudo rm -rf /")])])
        destructive.eyes.app.set(chrome)
        destructive.ax.front.set(chrome)
        destructive.ax.windowTitle.set("Inbox - anna@gmail.com - Gmail")
        destructive.ax.focused.set(gmailBody)
        guard case .failed(let message) = await destructive.run("write Anna an email in Gmail") else {
            Issue.record("destructive text in Gmail not refused")
            return
        }
        #expect(message.hasPrefix("Superdive won't"))
        #expect(destructive.guardian.steps.get().isEmpty)
        #expect(destructive.hands.actions.get().isEmpty)
    }

    // Negative control: Non-mail browser tabs and embedded chat tabs MUST still ask Guard for both multi-line type and plain Return.
    @Test(arguments: [
        ("Google Chrome", "com.google.Chrome", "Chat — Google Chrome"),
        ("Arc", "company.thebrowser.Browser", "Slack — Arc"),
        ("Safari", "com.apple.Safari", "Untitled — Safari"),
        ("Google Chrome", "com.google.Chrome", "Google Chat - Gmail"),
        ("Google Chrome", "com.google.Chrome", "Hangouts - Gmail"),
        ("Google Chrome", "com.google.Chrome", "Messenger - Facebook"),
    ] as [(String, String, String)])
    func nonMailAndChatBrowserTabsStillAskGuardForNewlinesAndPlainReturn(name: String, bundleID: String,
                                                                         title: String) async {
        let browser = AppInfo(name: name, bundleID: bundleID, pid: 14, ownerBundleID: bundleID)
        let bodyField = UIElement(id: 1, role: "AXTextArea", label: "Message Body", frame: bodyFrame,
                                  inWebArea: true, ownerBundleID: bundleID)
        let toField = UIElement(id: 2, role: "AXTextField", label: "To",
                                frame: CGRect(x: 100, y: 120, width: 500, height: 24),
                                inWebArea: true, ownerBundleID: bundleID)
        for (step, field) in [
            (Step(kind: .type, text: paragraph), bodyField),
            (Step(kind: .key, keys: "return"), bodyField),
            (Step(kind: .key, keys: "return"), toField),
        ] {
            let rig = SafetyRig(plans: [Plan(steps: [step])])
            rig.eyes.app.set(browser)
            rig.ax.front.set(browser)
            rig.ax.windowTitle.set(title)
            rig.ax.focused.set(field)
            rig.guardian.answer.set(false)
            #expect(await rig.run("write a message") == .stopped("Stopped. Nothing sent."), "\(title) \(step.summary)")
            #expect(rig.guardian.steps.get().count == 1, "\(title) \(step.summary)")
            #expect(rig.hands.actions.get().isEmpty, "\(title) \(step.summary)")
        }
    }

    // Negative control 2: Apple Mail single-line fields (To, Cc, Bcc, Subject, Search) & non-body controls MUST still ask.
    @Test(arguments: [
        ("AXTextField", nil, "To:"),
        ("AXTokenField", nil, "To recipients"),
        ("AXComboBox", nil, "To"),
        ("AXTextField", nil, "Cc:"),
        ("AXTextField", nil, "Bcc:"),
        ("AXTextField", nil, "Subject:"),
        ("AXSearchField", "AXSearchField", "Search"),
        ("AXTextField", "AXSearchField", "Search Mail"),
        ("AXButton", nil, "Send"),
        ("AXMenuItem", nil, "Send"),
        ("AXTextArea", nil, "To:"),
        ("AXTextArea", nil, "Subject:"),
        ("AXTextArea", nil, "Search Mail"),
    ] as [(String, String?, String?)])
    func appleMailSingleLineAndNonBodyFieldsStillAskForLineBreaks(role: String, subrole: String?, label: String?) async {
        let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph)])])
        rig.eyes.app.set(mail)
        rig.ax.front.set(mail)
        rig.ax.focused.set(UIElement(id: 1, role: role, subrole: subrole, label: label,
                                     frame: CGRect(x: 100, y: 120, width: 500, height: 24),
                                     ownerBundleID: "com.apple.mail"))
        rig.guardian.answer.set(false)
        #expect(await rig.run("write Anna an email") == .stopped("Stopped. Nothing sent."), "\(role) \(label ?? "")")
        #expect(rig.guardian.steps.get().count == 1, "\(role) \(label ?? "")")
        #expect(rig.hands.actions.get().isEmpty, "\(role) \(label ?? "")")
    }

    // Negative control 3: Native chat apps MUST still ask for both line breaks and plain Return.
    @Test(arguments: [
        ("Messages", "com.apple.MobileSMS"),
        ("Slack", "com.tinyspeck.slackmacgap"),
        ("Discord", "com.hnc.Discord"),
        ("WhatsApp", "net.whatsapp.WhatsApp"),
        ("Telegram", "ru.keepcoder.Telegram"),
        ("Microsoft Teams", "com.microsoft.teams2"),
    ] as [(String, String)])
    func chatAppsStillAskForLineBreaks(name: String, bundleID: String) async {
        let chat = AppInfo(name: name, bundleID: bundleID, pid: 15, ownerBundleID: bundleID)
        for step in [Step(kind: .type, text: paragraph), Step(kind: .key, keys: "return")] {
            let rig = SafetyRig(plans: [Plan(steps: [step])])
            rig.eyes.app.set(chat)
            rig.ax.front.set(chat)
            rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Message", frame: bodyFrame,
                                         ownerBundleID: bundleID))
            rig.guardian.answer.set(false)
            #expect(await rig.run("message Anna about lunch") == .stopped("Stopped. Nothing sent."),
                    "\(name) \(step.summary)")
            #expect(rig.guardian.steps.get().count == 1, "\(name) \(step.summary)")
            #expect(rig.hands.actions.get().isEmpty, "\(name) \(step.summary)")
        }
    }

    // Negative control 4: Unknown or mixed owners fail closed and MUST still ask.
    @Test func unknownOrMixedOwnersFailClosedAndStillAsk() async {
        let cases: [(String, AppInfo, UIElement)] = [
            ("nil element owner", mail, mailBody(role: "AXWebArea", owner: nil)),
            ("different element owner", mail, mailBody(role: "AXWebArea", owner: "com.apple.Safari")),
            ("mail helper frontmost", AppInfo(name: "Mail", bundleID: "com.apple.mail.helper", pid: 8),
             mailBody(role: "AXWebArea", owner: "com.apple.mail")),
            ("nil frontmost bundleID", AppInfo(name: "Mail", bundleID: nil, pid: 8),
             mailBody(role: "AXWebArea", owner: "com.apple.mail")),
            ("mismatched app ownerBundleID", AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 8,
                                                     ownerBundleID: "com.other.host"),
             mailBody(role: "AXWebArea", owner: "com.apple.mail")),
            ("disabled body", mail, mailBody(role: "AXWebArea", isEnabled: false)),
        ]
        for (name, front, focused) in cases {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: paragraph)])])
            rig.eyes.app.set(front)
            rig.ax.front.set(front)
            rig.ax.focused.set(focused)
            rig.guardian.answer.set(false)
            #expect(await rig.run("write Anna an email") == .stopped("Stopped. Nothing sent."), "\(name)")
            #expect(rig.guardian.steps.get().count == 1, "\(name)")
            #expect(rig.hands.actions.get().isEmpty, "\(name)")
        }
    }

    @Test func isAppleMailComposeBodyNormalizesAndFailsClosed() {
        let normalizedMail = AppInfo(name: "Mail", bundleID: " COM.APPLE.MAIL \n", pid: 8, ownerBundleID: "Com.Apple.Mail")
        let body = mailBody(role: "AXWebArea", owner: " com.apple.MAIL ")
        #expect(SafetyRules.isAppleMailComposeBody(app: normalizedMail, field: body,
                                                   focusOwner: "COM.APPLE.MAIL",
                                                   owners: ["com.apple.mail", " COM.APPLE.MAIL "]))
        #expect(!SafetyRules.isAppleMailComposeBody(app: mail, field: body, focusOwner: nil))
        #expect(!SafetyRules.isAppleMailComposeBody(app: mail, field: body, focusOwner: "com.apple.mail",
                                                    owners: ["com.apple.mail", nil]))
        #expect(!SafetyRules.isAppleMailComposeBody(app: mail, field: body, focusOwner: "com.apple.mail",
                                                    owners: ["com.apple.mail", "com.google.Chrome"]))
        #expect(!SafetyRules.isAppleMailComposeBody(app: mail, field: nil, focusOwner: "com.apple.mail"))
    }

    @Test func isWebmailComposeBodyAndReturnFieldFailClosed() {
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 14,
                             ownerBundleID: "com.google.Chrome")
        let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 15, ownerBundleID: "com.apple.Safari")
        let gmailTitle = "Inbox - anna@gmail.com - Gmail"
        let chromeBody = UIElement(id: 1, role: "AXTextArea", label: "Message Body", frame: bodyFrame,
                                   inWebArea: true, ownerBundleID: "com.google.Chrome")
        let safariWebKitBody = UIElement(id: 2, role: "AXWebArea", label: "Sõnumi sisu", frame: bodyFrame,
                                         inWebArea: true, ownerBundleID: "com.apple.WebKit.WebContent")
        let chromeTo = UIElement(id: 3, role: "AXComboBox", label: "To recipients",
                                 frame: CGRect(x: 100, y: 120, width: 500, height: 24),
                                 inWebArea: true, ownerBundleID: "com.google.Chrome")

        #expect(SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: gmailTitle, field: chromeBody,
                                                 focusOwner: "com.google.Chrome.helper",
                                                 owners: ["com.google.Chrome"]))
        #expect(SafetyRules.isWebmailComposeBody(app: safari, windowTitle: "Inbox | Proton Mail",
                                                 field: safariWebKitBody, focusOwner: "com.apple.WebKit.WebContent",
                                                 owners: ["com.apple.Safari"]))
        #expect(SafetyRules.isMailComposeBody(app: chrome, windowTitle: gmailTitle, field: chromeBody,
                                              focusOwner: "com.google.Chrome"))
        #expect(SafetyRules.isMailComposeReturnField(app: chrome, windowTitle: gmailTitle, field: chromeTo,
                                                     focusOwner: "com.google.Chrome", owners: ["com.google.Chrome"]))

        // Fail closed on missing/chat window title, non-webArea, foreign/nil owners, non-body labels, search/from/send headers.
        #expect(!SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: nil, field: chromeBody,
                                                  focusOwner: "com.google.Chrome"))
        #expect(!SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: "Google Chat - Gmail", field: chromeBody,
                                                  focusOwner: "com.google.Chrome"))
        #expect(!SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: gmailTitle, field: chromeBody,
                                                  focusOwner: "com.apple.WebKit.WebContent"),
                "WebKit helper only accepted for Safari")
        #expect(!SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: gmailTitle, field: chromeBody,
                                                  focusOwner: "com.google.Chrome", owners: [nil]))
        let notInWebArea = UIElement(id: 4, role: "AXTextArea", label: "Message Body", frame: bodyFrame,
                                     inWebArea: false, ownerBundleID: "com.google.Chrome")
        #expect(!SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: gmailTitle, field: notInWebArea,
                                                  focusOwner: "com.google.Chrome"))
        let chatLabel = UIElement(id: 5, role: "AXTextArea", label: "Message", frame: bodyFrame,
                                  inWebArea: true, ownerBundleID: "com.google.Chrome")
        #expect(!SafetyRules.isWebmailComposeBody(app: chrome, windowTitle: gmailTitle, field: chatLabel,
                                                  focusOwner: "com.google.Chrome"))
        for badHeader in ["Search Mail", "Find", "From:", "Send", "Submit"] {
            let field = UIElement(id: 6, role: "AXTextField", label: badHeader, frame: bodyFrame,
                                  inWebArea: true, ownerBundleID: "com.google.Chrome")
            #expect(!SafetyRules.isMailComposeReturnField(app: chrome, windowTitle: gmailTitle, field: field,
                                                          focusOwner: "com.google.Chrome"), "\(badHeader)")
        }
    }
}

// MARK: - Sensitive data scanning (G20)

@Suite struct PilotSensitiveDataTests {
    @Test func typingACardNumberForcesAnExplicitCardEvenInCountdownMode() async {
        let secret = "email the card number 4111 1111 1111 1111"
        let declined = SafetyRig(plans: [Plan(steps: [Step(kind: .type, text: secret)])]) {
            $0.approval = .countdown(seconds: 5)
        }
        declined.guardian.answer.set(false)
        #expect(await declined.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(declined.guardian.modes.get() == [.explicit], "never counts down on sensitive data")
        #expect(declined.hands.actions.get().isEmpty, "nothing typed when declined")
        let asked = declined.guardian.steps.get().first
        #expect(asked?.sensitiveFindings.map(\.label) == ["Card number (•••• 1111)"])
        #expect(asked?.summary.contains("Card number (•••• 1111)") == true)
        #expect(asked?.summary.contains("4111 1111 1111 1111") == false, "never leaks raw card in Guard step")
        #expect(declined.notes.contains("Sensitive data detected: Card number (•••• 1111)"))
        #expect(!declined.notes.contains { $0.contains("4111 1111 1111 1111") }, "never leaks raw card in notes")

        // When explicitly approved, the original text is typed and the task recap stays bare.
        let approved = SafetyRig(plans: [
            Plan(reply: "Typed it.", steps: [Step(kind: .type, text: secret, doneWhen: "the text appears")]),
            Plan(reply: "ok", steps: []),
        ]) { $0.approval = .countdown(seconds: 5) }
        #expect(await approved.run(request) == .done("Typed it."))
        #expect(approved.guardian.modes.get() == [.explicit])
        #expect(approved.hands.actions.get() == [.type(secret, into: nil)])
        _ = await approved.run("what did I just do")
        let recap = approved.brain.requests.get().last?.recent.first
        #expect(recap?.reply == nil && recap?.steps.isEmpty == true, "sensitive task keeps a bare recap")
    }

    @Test func fastPathTypingSensitiveDataAlsoForcesExplicitReview() async {
        let key = ["sk-", "ant-", "api03-1234567890abcdef1234567890"].joined()
        let rig = SafetyRig { $0.approval = .countdown(seconds: 5) }
        rig.guardian.answer.set(false)
        #expect(await rig.run("type \(key)") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.guardian.steps.get().first?.sensitiveFindings.map(\.label) == ["API key (sk-a••••)"])
        #expect(rig.guardian.steps.get().first?.summary.contains(key) == false)
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func sendStepsWithSensitiveDataForceExplicitReviewEvenInCountdownMode() async {
        // 1) Click Send after typing a card number earlier in the same task.
        let cardStep = Step(kind: .type, text: "4111 1111 1111 1111")
        let sendClick = Step(kind: .click, target: "the Send button", risky: true)
        let afterType = SafetyRig(plans: [Plan(steps: [cardStep, sendClick])]) {
            $0.approval = .countdown(seconds: 5)
        }
        afterType.ax.value.set("4111 1111 1111 1111")
        afterType.ax.elements.set([button(1, "Send", CGRect(x: 480, y: 480, width: 40, height: 40))])
        #expect(await afterType.run(request) == .done(nil))
        #expect(afterType.guardian.modes.get() == [.explicit, .explicit], "both type and Send are explicit")
        let hands = afterType.guardian.reviewHands.get()
        #expect(hands.count == 2 && !hands.contains(nil), "and need a click: \(hands)")
        #expect(afterType.guardian.steps.get().last?.sensitiveFindings.map(\.label) == ["Card number (•••• 1111)"])

        // 2) Send chord (cmd+return) when the focused field already holds an IBAN.
        let ibanKey = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+return")])]) {
            $0.approval = .countdown(seconds: 5)
        }
        ibanKey.ax.value.set("Transfer to EE38 2200 2210 2014 5685")
        ibanKey.guardian.answer.set(false)
        #expect(await ibanKey.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(ibanKey.guardian.modes.get() == [.explicit])
        #expect(ibanKey.guardian.reviewHands.get().first.flatMap(\.self) != nil)
        #expect(ibanKey.guardian.steps.get().first?.sensitiveFindings.map(\.label) == ["IBAN (EE•• •••• 5685)"])
        #expect(ibanKey.hands.actions.get().isEmpty)

        // 3) Click Send when the focused field holds an API key.
        let keySend = SafetyRig(plans: [Plan(steps: [sendClick])]) { $0.approval = .countdown(seconds: 5) }
        keySend.ax.elements.set([button(1, "Send", CGRect(x: 480, y: 480, width: 40, height: 40))])
        keySend.ax.value.set("Key: " + ["sk-", "ant-", "api03-1234567890abcdef1234567890"].joined())
        keySend.guardian.answer.set(false)
        #expect(await keySend.run(request) == .stopped("Stopped. Nothing sent."))
        #expect(keySend.guardian.modes.get() == [.explicit])
        #expect(keySend.guardian.steps.get().first?.sensitiveFindings.map(\.label) == ["API key (sk-a••••)"])
        #expect(keySend.hands.actions.get().isEmpty)
    }

    @Test func brainRepliesAndSayStepsMaskSecretsReadFromScreen() async {
        let rawKey = ["sk-", "ant-", "api03-1234567890abcdef1234567890"].joined()
        let rawCard = "4111 1111 1111 1111"
        let rawIBAN = "EE38 2200 2210 2014 5685"

        // Plan.reply with API key + card number read off screen.
        let replyRig = SafetyRig(plans: [
            Plan(reply: "Found key \(rawKey) and card \(rawCard) on screen.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        let outcome = await replyRig.run(request)
        let expected = "Found key [redacted API key] and card [redacted card ••••1111] on screen."
        #expect(outcome == .done(expected))
        let replies = replyRig.events.get().compactMap { if case .reply(let text) = $0 { text } else { nil } }
        #expect(replies == [expected])
        for event in replyRig.events.get() {
            let dump = String(describing: event)
            #expect(!dump.contains(rawKey), "raw key leaked in event: \(dump)")
            #expect(!dump.contains(rawCard), "raw card leaked in event: \(dump)")
        }
        // Sensitive reply keeps the next task's recap bare.
        _ = await replyRig.run("next task")
        #expect(replyRig.brain.requests.get().last?.recent.first?.reply == nil)

        // Say step with IBAN + password assignment.
        let sayRig = SafetyRig(plans: [
            Plan(steps: [Step(kind: .say, text: "IBAN \(rawIBAN), password=hunter2")]),
        ])
        let sayOutcome = await sayRig.run(request)
        #expect(sayOutcome == .done("IBAN [redacted IBAN ••••5685], [redacted secret]"))
        let sayReplies = sayRig.events.get().compactMap { if case .reply(let text) = $0 { text } else { nil } }
        #expect(sayReplies == ["IBAN [redacted IBAN ••••5685], [redacted secret]"])
        for event in sayRig.events.get() {
            let dump = String(describing: event)
            #expect(!dump.contains(rawIBAN), "raw IBAN leaked in event: \(dump)")
            #expect(!dump.contains("hunter2"), "raw password leaked in event: \(dump)")
        }

        // Contingency say-only branch echoing an API key.
        let blocked = Step(kind: .click, target: "the Export button",
                           unless: [Contingency(when: "a key dialog is shown",
                                                steps: [Step(kind: .say, text: "Screen shows \(rawKey)")])])
        let branchRig = SafetyRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .screen(obs, .dialog, visible: 0.1) : .done(obs)
        }, plans: [Plan(steps: [blocked]), Plan(reply: nil, steps: [])])
        _ = await branchRig.run(request)
        let branchReplies = branchRig.events.get().compactMap { if case .reply(let text) = $0 { text } else { nil } }
        #expect(branchReplies == ["Screen shows [redacted API key]"])
    }
}

// MARK: - Skydive-style 5 s countdown default, payments, and new recipients (G11)

@Suite struct PilotFastReviewAndCountdownDefaultTests {
    private static let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 11)
    private static let mail = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 12)

    @Test func defaultApprovalIsFiveSecondCountdownForFirstPlanNonSensitiveRiskyStep() async {
        #expect(ApprovalMode.defaultCountdownSeconds == 5)
        #expect(PilotSettings().approval == .countdown(seconds: 5))

        let post = Step(kind: .click, target: "the Post button", risky: true)
        let defaulted = SafetyRig(plans: [Plan(steps: [post])])
        #expect(await defaulted.run("post the update and stop") == .done(nil))
        #expect(defaulted.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(defaulted.guardian.reviewHands.get() == [nil], "one the user can also approve by voice")

        // Setting explicit-always still forces explicit approval on first-plan non-sensitive steps.
        let explicit = SafetyRig(plans: [Plan(steps: [post])]) { $0.approval = .explicit }
        #expect(await explicit.run("post the update and stop") == .done(nil))
        #expect(explicit.guardian.modes.get() == [.explicit])
    }

    @Test func aReplanCountsDownByDefaultWhileSensitiveAppsAndMultiDeletesStayExplicit() async {
        // Routine re-plan risky step still goes through the Guard and honors default 5 s countdown.
        let replan = SafetyRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target == "the Missing button" ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .found(obs, x: 0.5, y: 0.5, done: nil)
        }, plans: [
            Plan(steps: [Step(kind: .click, target: "the Missing button")]),
            Plan(steps: [Step(kind: .click, target: "the Post button", risky: true)]),
        ])
        _ = await replan.run("post the update and tell me when")
        #expect(replan.guardian.modes.get() == [.countdown(.seconds(5))])

        // Sensitive apps force explicit OK with default settings.
        for app in [
            AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5),
            AppInfo(name: "1Password", bundleID: "com.1password.1password", pid: 6),
            AppInfo(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 7),
            AppInfo(name: "Disk Utility", bundleID: "com.apple.DiskUtility", pid: 8),
        ] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Continue button")])])
            rig.eyes.app.set(app)
            rig.ax.front.set(app)
            _ = await rig.run("click Continue and finish")
            #expect(rig.guardian.modes.get() == [.explicit], "\(app.name)")
            #expect(rig.guardian.reviewHands.get() == [.sensitiveApp], "\(app.name): never approved by voice")
        }

        // Multi-item delete stays explicit with default settings.
        let multiDelete = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+delete")])])
        multiDelete.eyes.app.set(finder)
        multiDelete.ax.front.set(finder)
        multiDelete.access.selected.set(4)
        _ = await multiDelete.run("delete the selected files and finish")
        #expect(multiDelete.guardian.modes.get() == [.explicit])
        #expect(multiDelete.guardian.reviewHands.get() == [.severalItems])
    }

    @Test func paymentControlsAndPaymentPagesAlwaysForceExplicitApproval() async {
        // Direct payment buttons always require explicit OK (never count down).
        for label in ["Pay €24.90", "Place order", "Buy now", "Checkout", "Complete purchase"] {
            let rig = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the \(label) button", risky: true)])])
            rig.eyes.app.set(Self.safari)
            rig.ax.front.set(Self.safari)
            rig.ax.elements.set([button(1, label, CGRect(x: 460, y: 480, width: 120, height: 40))])
            _ = await rig.run("finish the purchase and tell me")
            #expect(rig.guardian.modes.get() == [.explicit], "\(label)")
            #expect(rig.guardian.reviewHands.get() == [.payment], "\(label): paying is never approved by voice")
        }

        // Generic "Confirm" button on a payment page (window title "Checkout" or Total + price elements) forces explicit.
        let byWindow = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Confirm button", risky: true)])])
        byWindow.eyes.app.set(Self.safari)
        byWindow.ax.front.set(Self.safari)
        byWindow.ax.windowTitle.set("Checkout — Acme Store")
        byWindow.ax.elements.set([button(1, "Confirm", CGRect(x: 460, y: 480, width: 100, height: 40))])
        _ = await byWindow.run("confirm the order and tell me")
        #expect(byWindow.guardian.modes.get() == [.explicit])
        #expect(byWindow.guardian.reviewHands.get() == [.payment])

        let byElements = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Continue button")])])
        byElements.eyes.app.set(Self.safari)
        byElements.ax.front.set(Self.safari)
        byElements.ax.windowTitle.set("Acme Store")
        byElements.ax.elements.set([
            UIElement(id: 1, role: "AXStaticText", label: "Order total", frame: CGRect(x: 100, y: 200, width: 120, height: 20)),
            UIElement(id: 2, role: "AXStaticText", label: "$49.99", frame: CGRect(x: 260, y: 200, width: 80, height: 20)),
            button(3, "Continue", CGRect(x: 460, y: 480, width: 100, height: 40)),
        ])
        _ = await byElements.run("continue on the checkout page and tell me")
        #expect(byElements.guardian.modes.get() == [.explicit])
        #expect(byElements.guardian.reviewHands.get() == [.payment])

        // Pressing Return on a checkout page also forces explicit approval.
        let returnPay = SafetyRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])])
        returnPay.eyes.app.set(Self.safari)
        returnPay.ax.front.set(Self.safari)
        returnPay.ax.windowTitle.set("Payment — Acme Store")
        _ = await returnPay.run("submit the payment form and tell me")
        #expect(returnPay.guardian.modes.get() == [.explicit])
        #expect(returnPay.guardian.reviewHands.get() == [.payment])

        // Non-payment controls on a checkout page (e.g. Remove item) don't false-positive as payments.
        let remove = SafetyRig(plans: [Plan(steps: [Step(kind: .click, target: "the Remove button", risky: true)])])
        remove.eyes.app.set(Self.safari)
        remove.ax.front.set(Self.safari)
        remove.ax.windowTitle.set("Checkout — Acme Store")
        remove.ax.elements.set([button(1, "Remove", CGRect(x: 460, y: 480, width: 100, height: 40))])
        _ = await remove.run("remove the item from cart and tell me")
        #expect(remove.guardian.modes.get() == [.countdown(.seconds(5))])
    }

    @Test func paymentTotalExtractionPrefersTotalOverSubtotal() {
        let elements = [
            UIElement(id: 1, role: "AXStaticText", label: "Subtotal", frame: CGRect(x: 100, y: 120, width: 100, height: 20)),
            UIElement(id: 2, role: "AXStaticText", label: "$39.99", frame: CGRect(x: 260, y: 120, width: 80, height: 20)),
            UIElement(id: 3, role: "AXStaticText", label: "Shipping", frame: CGRect(x: 100, y: 150, width: 100, height: 20)),
            UIElement(id: 4, role: "AXStaticText", label: "$10.00", frame: CGRect(x: 260, y: 150, width: 80, height: 20)),
            UIElement(id: 5, role: "AXStaticText", label: "Total", frame: CGRect(x: 100, y: 190, width: 100, height: 20)),
            UIElement(id: 6, role: "AXStaticText", label: "$49.99", frame: CGRect(x: 260, y: 190, width: 80, height: 20)),
        ]
        #expect(SafetyRules.paymentTotal(target: nil, label: nil, elements: elements) == "$49.99")
        #expect(SafetyRules.paymentTotal(target: "Pay €24.90", label: nil, elements: elements) == "€24.90")
        #expect(SafetyRules.paymentTotal(target: nil, label: nil, elements: [
            UIElement(id: 1, role: "AXStaticText", label: "Total due: £19.50", frame: CGRect(x: 100, y: 100, width: 160, height: 20)),
        ]) == "£19.50")
    }

    @Test func newRecipientForcesExplicitWhileApprovedOrKnownRecipientUsesCountdown() async {
        let clock = FakeClock()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let rig = SafetyRig(plans: [Plan(steps: [send]), Plan(steps: [send]), Plan(steps: [send]), Plan(steps: [send])],
                            clock: clock) {
            $0.knownRecipients = ["anna@example.com"]
        }
        rig.eyes.app.set(Self.mail)
        rig.ax.front.set(Self.mail)
        rig.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])

        // 1. Unfamiliar recipient -> explicit OK.
        rig.ax.recipient.set("Bob <bob@example.com>")
        #expect(await rig.run("email Bob and send it") == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit])

        // 2. Immediately after: Bob was already approved this session -> 5 s countdown works hands-free.
        #expect(await rig.run("email Bob again and send it") == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit, .countdown(.seconds(5))])

        // 3. Later in the same session, Bob stays approved -> 5 s countdown!
        clock.advance(by: .seconds(601))
        #expect(await rig.run("email Bob later and send it") == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit, .countdown(.seconds(5)), .countdown(.seconds(5))])

        // 4. After screen lock (`forgetRecentTasks`), Bob is treated as new again -> explicit OK!
        await rig.pilot.forgetRecentTasks()
        #expect(await rig.run("email Bob after unlock and send it") == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit, .countdown(.seconds(5)), .countdown(.seconds(5)), .explicit])

        // 4. Known recipient from settings -> 5 s countdown.
        let knownRig = SafetyRig(plans: [Plan(steps: [send])]) { $0.knownRecipients = ["anna@example.com"] }
        knownRig.eyes.app.set(Self.mail)
        knownRig.ax.front.set(Self.mail)
        knownRig.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])
        knownRig.ax.recipient.set("Anna Kask <anna@example.com>")
        _ = await knownRig.run("email Anna and send it")
        #expect(knownRig.guardian.modes.get() == [.countdown(.seconds(5))])

        // 5. Display-name spoofing ("Anna <evil@example.com>") or mixed known + stranger -> explicit OK!
        for spoofed in ["Anna <evil@example.com>", "anna@example.com, stranger@example.com"] {
            let spoofRig = SafetyRig(plans: [Plan(steps: [send])]) { $0.knownRecipients = ["anna@example.com"] }
            spoofRig.eyes.app.set(Self.mail)
            spoofRig.ax.front.set(Self.mail)
            spoofRig.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])
            spoofRig.ax.recipient.set(spoofed)
            _ = await spoofRig.run("email Anna and send it")
            #expect(spoofRig.guardian.modes.get() == [.explicit], "\(spoofed)")
        }

        // 6. Unverified typed To recipient when Accessibility can't read the field back -> explicit OK!
        let unverified = SafetyRig(plans: [Plan(steps: [
            Step(kind: .type, target: "the To field", text: "anna@example.com"),
            send,
        ])]) { $0.knownRecipients = ["anna@example.com"] }
        unverified.eyes.app.set(Self.mail)
        unverified.ax.front.set(Self.mail)
        unverified.ax.elements.set([
            UIElement(id: 1, role: "AXTextField", label: "To", frame: CGRect(x: 460, y: 480, width: 120, height: 24)),
        ])
        unverified.ax.recipient.set(nil)
        _ = await unverified.run("write to Anna and send it")
        #expect(unverified.guardian.modes.get() == [.explicit])

        // 7. Recipient changing from known to new during a countdown re-asks explicitly before firing!
        let swapped = SafetyRig(plans: [Plan(steps: [send])]) { $0.knownRecipients = ["anna@example.com"] }
        swapped.eyes.app.set(Self.mail)
        swapped.ax.front.set(Self.mail)
        swapped.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])
        swapped.ax.recipient.set("anna@example.com")
        let asked = Locked(0)
        swapped.guardian.onConfirm.set { [ax = swapped.ax, guardian = swapped.guardian] _ in
            if asked.mutate({ n -> Int in n += 1; return n }) == 1 {
                ax.recipient.set("stranger@example.com")
            } else {
                guardian.answer.set(false)
            }
        }
        #expect(await swapped.run("email Anna and send it") == .stopped("Stopped. Nothing sent."))
        #expect(swapped.guardian.modes.get() == [.countdown(.seconds(5)), .explicit])
        #expect(swapped.hands.actions.get().isEmpty)
    }
}

/// Why a card's OK has to be a click (`ReviewHand`): what the app keeps from being approved by voice.
@Suite struct ReviewHandTests {
    private let post = Step(kind: .click, target: "the Post button", risky: true)

    @Test func everythingAskedForByAnAgentOrAScheduleNeedsAClick() async {
        for (origin, hand) in [(RequestOrigin.typed, ReviewHand?.none), (.pushToTalk, nil), (.openMic, nil), (.cli, nil),
                               (.agent, .askedForYou), (.later, .askedForYou), (.laterOverheard, .askedForYou)] {
            let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [post])])
            _ = await rig.run("post the update and stop", origin: origin)
            #expect(rig.guardian.reviewHands.get() == [hand], "\(origin)")
        }
    }

    @Test func aSensitiveAppsCardNeedsAClickAndAnOrdinaryOneDoesnt() async {
        let ordinary = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [post])])
        _ = await ordinary.run("post the update and stop")
        #expect(ordinary.guardian.reviewHands.get() == [nil])
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
        let sensitive = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [post])])
        sensitive.eyes.app.set(terminal)
        sensitive.ax.front.set(terminal)
        _ = await sensitive.run("post the update and stop")
        #expect(sensitive.guardian.reviewHands.get() == [.sensitiveApp])
    }

    @Test func aGuardThatDoesntKnowAboutHandsIsStillAsked() async {
        struct Plain: ActionGuard {
            let asked = Locked(0)
            func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
                asked.mutate { $0 += 1 }
                return true
            }
        }
        let plain = Plain()
        #expect(await plain.confirm(post, mode: .explicit, hand: .payment))
        #expect(plain.asked.get() == 1)
    }
}
