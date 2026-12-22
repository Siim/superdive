import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// StopWatch, TalkShortcut and AutoResume come from the AppUIShared*.swift symlinks (Sources/Superdive/Logic).

@Suite struct AppStopControlsTests {
    private let start = ContinuousClock.now

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    @Test func escapeTwiceIsHeardWheneverThereIsSomethingToStop() {
        #expect(StopWatch.mode(taskRunning: false, micLive: false) == .off, "nothing listens to the keyboard")
        #expect(StopWatch.mode(taskRunning: false, micLive: false, composing: false) == .off)
        #expect(StopWatch.mode(taskRunning: false, micLive: true) == .escapeOnly, "talking a request in")
        #expect(StopWatch.mode(taskRunning: false, micLive: false, composing: true) == .escapeOnly, "composing a request")
        #expect(StopWatch.mode(taskRunning: false, micLive: true, composing: true) == .escapeOnly)
        #expect(StopWatch.mode(taskRunning: true, micLive: false) == .takeover)
        #expect(StopWatch.mode(taskRunning: true, micLive: true) == .takeover, "a correction by voice")
        #expect(StopWatch.mode(taskRunning: true, micLive: false, composing: true) == .takeover, "a typed correction")
    }

    @Test func escapeTwiceIsHeardFromTheMomentATaskIsAskedFor() {
        // A typed task with no mic: before `prepare` starts takeover (capture starting, the checks), Escape twice stops it.
        #expect(StopWatch.change(for: .takeover, armed: false) == .escapeOnly)
        // Running for the task already (full takeover, or Escape alone until it starts): left as it is.
        #expect(StopWatch.change(for: .takeover, armed: true) == .keep)
        #expect(StopWatch.change(for: .escapeOnly, armed: true) == .escapeOnly, "a task ended while the user talks or types")
        #expect(StopWatch.change(for: .escapeOnly, armed: false) == .escapeOnly)
        #expect(StopWatch.change(for: .off, armed: true) == .stop)
    }

    @Test func composeEscapeClearsDraftArmsAndStopsWithinOneSecond() {
        var escape = ComposeEscape()
        #expect(escape.window == .seconds(1), "matches TakeoverFilter's 1.0 s window")
        #expect(!escape.isArmed)
        // Non-empty draft: first Escape clears and arms without stopping.
        #expect(escape.press(hasDraft: true, at: at(0)) == .clearedDraft)
        #expect(escape.isArmed)
        #expect(escape.isArmed(at: at(1000)))
        #expect(!escape.isArmed(at: at(1001)))
        // Second Escape within 1.0 s stops.
        #expect(escape.press(hasDraft: false, at: at(950)) == .stop)
        #expect(!escape.isArmed)
        // Boundary: exactly 1.0 s still stops.
        #expect(escape.press(hasDraft: true, at: at(2000)) == .clearedDraft)
        #expect(escape.press(hasDraft: false, at: at(3000)) == .stop)
    }

    @Test func composeEscapeAfterMoreThanOneSecondReArmsInsteadOfStopping() {
        var escape = ComposeEscape()
        #expect(escape.press(hasDraft: true, at: at(0)) == .clearedDraft)
        #expect(escape.press(hasDraft: false, at: at(1001)) == .armed, "window expired")
        #expect(escape.isArmed)
        #expect(escape.press(hasDraft: false, at: at(1500)) == .stop, "second Escape within 1.0 s of the re-armed press")
    }

    @Test func composeEscapeOnEmptyFieldAndDisarm() {
        var escape = ComposeEscape()
        #expect(escape.press(hasDraft: false, at: at(0)) == .armed, "first Escape on empty field arms without stopping")
        escape.disarm()
        #expect(!escape.isArmed)
        #expect(escape.press(hasDraft: false, at: at(200)) == .armed, "other input broke the Escape pair")
        #expect(escape.press(hasDraft: false, at: at(600)) == .stop)
    }

    @Test func composingDoubleEscapeWiringInViewsAndLiveSession() throws {
        let views = try AppSource("Sources/Superdive/HUD/HUDViews.swift")
        for view in ["struct ComposeStrip: View", "struct CorrectionBar: View"] {
            let body = try #require(views.body(of: view), "no \(view)")
            #expect(body.contains("onCancel: { model.escapeComposing() }"), "\(view)")
            #expect(body.contains("onActivity: { model.disarmEscape() }"), "\(view)")
        }
        let live = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        let sync = try #require(live.body(of: "private func syncStopWatch()"))
        #expect(sync.contains("StopWatch.mode(taskRunning: runner != nil, micLive: listener.micLive, composing: composing)"))
        let stop = try #require(live.body(of: "func stop()"))
        #expect(stop.contains("onStop?()"))
    }

    /// The hand on the mouse reaches the card: the monitor watches only while one counts down, and what it hears turns the
    /// review into one that waits, without answering or pausing.
    @Test func aStoppedCountdownIsWiredFromTheMonitorToTheCard() throws {
        let live = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        #expect(live.text.contains("monitor.onStoppedCountdown = { [weak self] in Task { @MainActor in self?.stopCountdown() } }"))
        let update = try #require(live.body(of: "private func updateMonitor()"))
        #expect(update.contains("monitor.countingDown = reviewing != nil && countdownReview != nil"))
        let stop = try #require(live.body(of: "func stopCountdown()"))
        #expect(stop.contains("review = held"))
        #expect(stop.contains("confirmMode = .explicit"))
        #expect(stop.contains("hud?.stopCountdown()"))
        for never in ["answer(", "pause()", "takeOver", "gate."] { #expect(!stop.contains(never), "\(never)") }
    }

    @Test func theTalkShortcutListensThenSendsAndNeverStopsOrDiscards() {
        #expect(TalkShortcut.action(micLive: false, taskActive: false) == .listen, "a new request")
        #expect(TalkShortcut.action(micLive: true, taskActive: false) == .send, "the request being dictated goes at once")
        #expect(TalkShortcut.action(micLive: false, taskActive: true) == .correct, "the task pauses for a correction")
        #expect(TalkShortcut.action(micLive: true, taskActive: true) == .send, "the correction goes; the task isn't stopped")
    }
}

@Suite struct AppAutoResumeTests {
    private let start = ContinuousClock.now

    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int(seconds * 1000)) }

    @Test func itGoesOnOnceTheUserHasLetGoForTheDelay() {
        var wait = AutoResume()
        #expect(wait.delay == .seconds(3), "3 s by default")
        #expect(!wait.isWaiting && wait.secondsLeft(at: at(0)) == nil)
        wait.input(at: at(0))
        #expect(wait.isWaiting)
        #expect(wait.secondsLeft(at: at(0.2)) == nil, "the takeover may still be going on: no countdown yet")
        #expect(wait.secondsLeft(at: at(0.5)) == 3, "let go: whole seconds, rounded up")
        #expect(wait.secondsLeft(at: at(2.5)) == 1)
        #expect(!wait.isDue(at: at(2.9)))
        #expect(wait.isDue(at: at(3.0)), "3 s after the last input")
        #expect(wait.secondsLeft(at: at(3.2)) == 0)
    }

    @Test func inputBeforeTheCountdownShowsIsTheTakeoverStillGoingOn() {
        var wait = AutoResume(delay: .seconds(3))
        // The takeover's own moves, less than half a second apart.
        for time in stride(from: 0.0, through: 2.0, by: 0.1) { wait.input(at: at(time)) }
        #expect(!wait.declined)
        #expect(wait.secondsLeft(at: at(2.3)) == nil)
        #expect(!wait.isDue(at: at(4.9)))
        #expect(wait.isDue(at: at(5.0)), "3 s after the user let go")
    }

    @Test func movingThePointerWhileItCountsDownOnlyStartsTheWaitOver() {
        // With 1 s to wait, a pause of half a second in moving the mouse kept the task paused for good.
        var wait = AutoResume(delay: .seconds(1))
        wait.input(at: at(0), onlyMoved: true)
        for time in [0.7, 1.4, 2.1] { wait.input(at: at(time), onlyMoved: true) }
        #expect(!wait.declined && !wait.isDue(at: at(3.0)))
        #expect(wait.isDue(at: at(3.1)), "1 s after the last move")
        wait.input(at: at(2.8))
        #expect(wait.declined, "a click, scroll or key keeps control")
    }

    @Test func actingWhileItCountsDownCancelsItUntilResume() {
        var wait = AutoResume(delay: .seconds(3))
        wait.input(at: at(0))
        #expect(wait.secondsLeft(at: at(1.5)) == 2)
        wait.input(at: at(1.5))
        #expect(wait.declined, "moving again cancelled the countdown")
        #expect(!wait.isWaiting)
        #expect(!wait.isDue(at: at(10)) && wait.secondsLeft(at: at(10)) == nil)
        // The user keeps control: more input and letting go again start nothing.
        wait.input(at: at(20))
        #expect(!wait.isWaiting && !wait.isDue(at: at(30)))
        // Resume, Stop or the next task start from scratch.
        wait.reset()
        wait.input(at: at(40))
        #expect(wait.isDue(at: at(43)))
    }

    @Test func cancellingMeansNothingWaits() {
        var wait = AutoResume()
        wait.input(at: at(0))
        wait.cancel()
        #expect(!wait.isWaiting && !wait.declined)
        #expect(!wait.isDue(at: at(10)))
        #expect(wait.secondsLeft(at: at(10)) == nil)
        // A correction or a review ended: the next input waits again.
        wait.input(at: at(11))
        #expect(wait.isDue(at: at(14)))
    }

    @Test func itNeverWaitsWhileTheUserIsBusyOrTheMacIsLocked() {
        func may(enabled: Bool = true, running: Bool = true, stopping: Bool = false, correcting: Bool = false,
                 reviewHeld: Bool = false, talking: Bool = false, asked: Bool = false, locked: Bool = false) -> Bool {
            AutoResume.mayWait(enabled: enabled, taskRunning: running, stopping: stopping, correcting: correcting,
                               reviewHeld: reviewHeld, talking: talking, asked: asked, locked: locked)
        }
        #expect(may())
        #expect(!may(enabled: false), "off by default")
        #expect(!may(running: false))
        #expect(!may(stopping: true))
        #expect(!may(correcting: true), "typing a correction")
        #expect(!may(reviewHeld: true), "a review card left for later")
        #expect(!may(talking: true), "push to talk, or dictating")
        #expect(!may(asked: true), "the user said wait: only they end it")
        #expect(!may(locked: true), "paused for a lock: only Resume goes on")
    }

    @Test func itIsOffByDefaultAndRemembered() throws {
        let fresh = AppPreferences()
        #expect(!fresh.autoResume, "never takes the pointer back unless asked")
        #expect(fresh.autoResumeSeconds == 3)
        // Preferences saved before the setting existed read as off.
        let older = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"showDebugStrip": true}"#.utf8))
        #expect(!older.autoResume && older.autoResumeSeconds == 3)
        var on = AppPreferences()
        on.autoResume = true
        on.autoResumeSeconds = 5
        let saved = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(on))
        #expect(saved.autoResume && saved.autoResumeSeconds == 5)
    }

    @Test func answeringCardsByVoiceIsOnUnlessTurnedOff() throws {
        #expect(AppPreferences().voiceReviews)
        // Preferences saved before the setting existed, or that can't be read, keep the default and lose nothing else.
        for json in [#"{"showDebugStrip": true}"#, #"{"showDebugStrip": true, "voiceReviews": "maybe"}"#] {
            let older = try JSONDecoder().decode(AppPreferences.self, from: Data(json.utf8))
            #expect(older.voiceReviews && older.showDebugStrip)
        }
        var off = AppPreferences()
        off.voiceReviews = false
        #expect(try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(off)).voiceReviews == false)
    }

    @Test func thePausedStripCountsDown() {
        #expect(HUDCopy.resuming(in: 3) == "Going on in 3 s. Click or press a key to stay in control.")
        #expect(HUDCopy.resuming(in: 0) == "Going on in 1 s. Click or press a key to stay in control.")
        #expect(HUDCopy.notResumingElsewhere(app: "Messages")
            == "Not going on by itself while Messages isn't in front. Click it, or press Resume.")
    }

    @Test func secureInputHoldsTheWaitWithoutCancellingIt() {
        // A password typed under secure input never reaches the takeover: while it is on, the wait starts over.
        var wait = AutoResume(delay: .seconds(3))
        wait.input(at: at(0))
        #expect(wait.secondsLeft(at: at(1)) == 2, "counting down")
        for time in stride(from: 1.0, through: 6.0, by: 0.1) { wait.hold(at: at(time)) }
        #expect(!wait.declined, "held, not cancelled: the user may have stopped typing")
        #expect(wait.secondsLeft(at: at(6.2)) == nil, "the countdown goes from the HUD while it is held")
        #expect(!wait.isDue(at: at(8.9)), "3 s from the last moment secure input was on")
        #expect(wait.isDue(at: at(9.0)))
        // Input the tap sees right after secure input ends is the takeover still going on, not a cancel.
        wait.input(at: at(6.3))
        #expect(!wait.declined && wait.isDue(at: at(9.3)))

        // Nothing waiting, or a countdown the user cancelled: holding starts nothing.
        var idle = AutoResume()
        idle.hold(at: at(0))
        #expect(!idle.isWaiting)
        var cancelled = AutoResume(delay: .seconds(3))
        cancelled.input(at: at(0))
        cancelled.input(at: at(1))
        cancelled.hold(at: at(2))
        #expect(cancelled.declined && !cancelled.isWaiting)
    }

    @Test func aButtonOrAModifierHeldStillHoldsTheWait() {
        // A drag the user holds still, deciding where to drop it, or Cmd held after a Cmd-click: one event, then none.
        #expect(AutoResume.isHeld(buttonDown: true, flags: []))
        #expect(AutoResume.isHeld(buttonDown: false, flags: .maskCommand))
        #expect(AutoResume.isHeld(buttonDown: false, flags: .maskShift))
        #expect(AutoResume.isHeld(buttonDown: false, flags: [.maskAlternate, .maskNonCoalesced]))
        #expect(AutoResume.isHeld(buttonDown: false, flags: .maskControl))
        #expect(!AutoResume.isHeld(buttonDown: false, flags: []))
        #expect(!AutoResume.isHeld(buttonDown: false, flags: [.maskAlphaShift, .maskNonCoalesced]), "Caps Lock on holds nothing")
    }

    @Test func aCountdownThatRanOutGoesOnOnlyWithTheTasksAppAlreadyInFront() {
        let own: pid_t = 1, task: pid_t = 20, other: pid_t = 30
        #expect(AutoResume.goesOn(target: task, targetQuit: false, front: task, own: own))
        #expect(!AutoResume.goesOn(target: task, targetQuit: false, front: other, own: own),
                "never brought forward under the user's keys")
        #expect(!AutoResume.goesOn(target: task, targetQuit: true, front: task, own: own), "quit")
        #expect(AutoResume.goesOn(target: nil, targetQuit: false, front: other, own: own), "no task app known yet")
        #expect(!AutoResume.goesOn(target: nil, targetQuit: false, front: own, own: own), "Superdive's own window")
    }
}

@Suite struct AppDeleteCardTests {
    @Test func aDeleteOfSeveralItemsSaysHowManyOnTheCard() {
        let trash = Step(kind: .key, keys: "cmd+delete", risky: true)
        let place = ReviewPlace(app: "Finder", window: "Holiday photos", selectedItems: 20)
        let card = ReviewSummary.make(step: trash, plan: Plan(steps: [trash]), index: 0, app: nil, place: place)
        #expect(card.title == "Delete 20 items?")
        #expect(card.rows.contains(ReviewSummary.Row(label: "Items", value: "20")))
        #expect(card.approve == "Delete")
    }

    @Test func everySpellingOfADeleteKeySaysHowMany() {
        // The Pilot asks explicitly for each of these with 20 files selected: the card says how many, whatever the plan
        // called the key.
        let place = ReviewPlace(app: "Finder", window: "Holiday photos", selectedItems: 20)
        for keys in ["cmd+backspace", "⌘⌫", "cmd+del", "delete"] {
            let trash = Step(kind: .key, keys: keys, risky: true)
            let card = ReviewSummary.make(step: trash, plan: Plan(steps: [trash]), index: 0, app: nil, place: place)
            #expect(card.title == "Delete 20 items?", "\(keys)")
            #expect(card.rows.contains(ReviewSummary.Row(label: "Items", value: "20")), "\(keys)")
        }
        // A key that doesn't delete stays what it is.
        let bold = Step(kind: .key, keys: "cmd+b", risky: true)
        #expect(ReviewSummary.make(step: bold, plan: nil, index: nil, app: nil, place: place).title == "Press cmd+b?")
    }

    @Test func oneItemOrAStepThatDoesntDeleteShowsNoCount() {
        let trash = Step(kind: .click, target: "the Move to Trash item", risky: true)
        let one = ReviewSummary.make(step: trash, plan: nil, index: nil, app: nil,
                                     place: ReviewPlace(app: "Finder", selectedItems: 1))
        #expect(one.title == "Delete?")
        #expect(!one.rows.contains { $0.label == "Items" })
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let sending = ReviewSummary.make(step: send, plan: nil, index: nil, app: "Mail",
                                         place: ReviewPlace(app: "Mail", selectedItems: 9))
        #expect(!sending.rows.contains { $0.label == "Items" })
    }

    @Test func anOffScopeWarningAppearsFirstOnTheReviewCard() {
        let step = Step(kind: .click, target: "the Send button", risky: true)
        let warning = "\(ScopeGuard.warningPrefix)sending or posting wasn't requested"
        let card = ReviewSummary.make(step: step, plan: nil, index: nil, app: "Mail",
                                      place: ReviewPlace(app: "Mail", window: "Inbox"), warning: warning)
        #expect(card.rows.first == ReviewSummary.Row(label: "Warning", value: warning))
        #expect(card.rows.dropFirst().first?.label == "In")
    }
}

@Suite struct AppSensitiveDataCardTests {
    @Test func reviewCardHighlightsSensitiveDataAndMasksRawCardForTypeStep() {
        let step = Step(kind: .type, target: "the message body", text: "email the card number 4111 1111 1111 1111")
        let card = ReviewSummary.make(step: step, plan: Plan(steps: [step]), index: 0, app: "Mail",
                                      place: ReviewPlace(app: "Mail", window: "New Message"))
        #expect(card.title == "Type sensitive data?")
        #expect(card.sensitiveFindings.map(\.label) == ["Card number (•••• 1111)"])
        #expect(card.rows.contains(ReviewSummary.Row(label: ReviewSummary.sensitiveDataLabel,
                                                     value: "Card number (•••• 1111)", emphasized: true)))
        #expect(!card.title.contains("4111 1111 1111 1111"))
        #expect(!card.rows.contains { $0.value.contains("4111 1111 1111 1111") }, "\(card.rows)")
        #expect(card.rows.contains { $0.label == "Action" && $0.value.contains("[redacted card ••••1111]") })
    }

    @Test func reviewCardHighlightsSensitiveDataTypedEarlierBeforeSending() {
        let key = ["sk-", "ant-", "api03-1234567890abcdef1234567890"].joined()
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Mail"),
            Step(kind: .type, target: "the To field", text: "me@example.com"),
            Step(kind: .type, target: "the message body", text: "Card 4111 1111 1111 1111 and key \(key)"),
            Step(kind: .click, target: "the Send button", risky: true),
        ])
        let card = ReviewSummary.make(step: plan.steps[3], plan: plan, index: 3, app: nil,
                                      place: ReviewPlace(app: "Mail", window: "New Message", recipient: "me@example.com"))
        #expect(card.title == "Send email to me@example.com?")
        #expect(card.rows.contains(ReviewSummary.Row(label: ReviewSummary.sensitiveDataLabel,
                                                     value: "Card number (•••• 1111), API key (sk-a••••)",
                                                     emphasized: true)))
        #expect(!card.rows.contains { $0.value.contains("4111 1111 1111 1111") })
        #expect(!card.rows.contains { $0.value.contains("1234567890abcdef") })
        #expect(card.rows.contains(ReviewSummary.Row(label: "Message",
                                                     value: "“Card [redacted card ••••1111] and key [redacted API key]”")))
    }

    @MainActor
    @Test func hudNeverCountsDownOnSensitiveReviewAndMasksReplies() {
        let session = HUDTestSession()
        session.confirmMode = .countdown(.seconds(5))
        let hud = HUDModel(session: session, settings: SettingsStore(defaults: UserDefaults(suiteName: "superdive.tests.sensitive.\(UUID().uuidString)")!))
        let step = Step(kind: .type, text: "email the card number 4111 1111 1111 1111")
        [PilotEvent.state(.routing), .state(.acting), .confirm(step), .state(.confirming)].forEach(hud.apply)
        #expect(hud.phase == .needsYou)
        #expect(hud.countdown == nil, "sensitive review card never counts down")
        #expect(hud.review?.sensitiveFindings.map(\.label) == ["Card number (•••• 1111)"])

        let key = ["sk-", "ant-", "api03-1234567890abcdef1234567890"].joined()
        hud.apply(.reply("API key \(key)"))
        #expect(hud.reply == "API key [redacted API key]")
    }
}

@Suite struct ScreenLockTests {
    @Test func theSessionDictionarySaysWhenTheMacIsLocked() {
        #expect(!ScreenLock.isLocked(session: ["kCGSSessionOnConsoleKey": true]))
        #expect(ScreenLock.isLocked(session: ["kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": true]))
        #expect(ScreenLock.isLocked(session: ["CGSSessionScreenIsLocked": NSNumber(value: 1)]))
        #expect(!ScreenLock.isLocked(session: ["CGSSessionScreenIsLocked": false]))
        #expect(ScreenLock.isLocked(session: ["kCGSSessionOnConsoleKey": false]), "another user has the screen")
        #expect(ScreenLock.isLocked(session: nil), "no login session: nothing can act on the screen")
    }

    @Test func theCLIsWatchHearsEachLock() async {
        // Locked, unlocked, locked again: two locks, each heard once.
        let states = Mutex([false, true, true, false, true, true])
        let heard = Mutex(0)
        let watch = ScreenLockWatch.start(every: .milliseconds(2), isLocked: {
            states.withLock { list in list.count > 1 ? list.removeFirst() : list[0] }
        }, onLock: { heard.withLock { $0 += 1 } })
        for _ in 0..<200 where states.withLock({ $0.count }) > 1 { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(20))
        watch.cancel()
        #expect(heard.withLock { $0 } == 2)
    }

    @Test func thisSessionIsReadable() {
        // Tests run in the user's login session, so this only checks the call works; the screen may be locked.
        _ = ScreenLock.isLocked()
        #expect(ScreenLock.lockedMessage == "Your Mac is locked. Unlock it, then try again.")
    }
}
