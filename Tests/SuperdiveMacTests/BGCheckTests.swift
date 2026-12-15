import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite struct CheckReportTests {
    @Test func aSideEffectFailsEveryRowWhateverWasExpected() {
        for expect in [CheckRow.Expectation.works, .fails, .question] {
            for worked in [true, false, nil] as [Bool?] {
                #expect(CheckRow.Status.judge(expect, worked: worked, sideEffects: ["pointer moved"]) == .fail)
            }
        }
    }

    @Test func verdictsFollowTheExpectation() {
        #expect(CheckRow.Status.judge(.works, worked: true, sideEffects: []) == .pass)
        #expect(CheckRow.Status.judge(.works, worked: false, sideEffects: []) == .fail)
        #expect(CheckRow.Status.judge(.works, worked: nil, sideEffects: []) == .fail)
        #expect(CheckRow.Status.judge(.fails, worked: false, sideEffects: []) == .pass)
        #expect(CheckRow.Status.judge(.fails, worked: true, sideEffects: []) == .fail)
        #expect(CheckRow.Status.judge(.fails, worked: nil, sideEffects: []) == .fail)
        #expect(CheckRow.Status.judge(.question, worked: true, sideEffects: []) == .answered)
        #expect(CheckRow.Status.judge(.question, worked: false, sideEffects: []) == .answered)
        #expect(CheckRow.Status.judge(.question, worked: nil, sideEffects: []) == .skipped)
    }

    @Test func theTableSaysWhatFailedAndTheJSONRoundTrips() throws {
        let report = CheckReport(app: "fixture", notes: ["macOS test"], rows: [
            CheckRow(id: "ax-press", stage: "BG1", title: "AXPress", expect: .works, status: .pass, result: "pressed",
                     milliseconds: 0.4),
            CheckRow(id: "posted-click", stage: "BG1", title: "click", expect: .works, status: .fail, result: "pressed",
                     sideEffects: ["front app changed (pid 1 → 2)"]),
            .skipped("q-other-space", stage: "BG1", title: "Spaces", expect: .question, reason: "not automated"),
        ])
        #expect(!report.passed)
        let table = report.table()
        #expect(table.contains("PASS      BG1    ax-press"))
        #expect(table.contains("0.4 ms"))
        #expect(table.contains("SIDE EFFECTS: front app changed (pid 1 → 2)"))
        #expect(table.contains("1 pass, 1 fail, 0 answered, 1 skipped: FAIL"))
        // An open question left unanswered is said, whatever the verdict: BG1 wants them answered.
        #expect(report.unanswered == ["q-other-space"])
        #expect(table.hasSuffix("1 open question unanswered: q-other-space"))
        let decoded = try JSONDecoder().decode(CheckReport.self, from: Data(report.json().utf8))
        #expect(decoded == report)
        // Skipped rows don't fail a report.
        let skippedOnly = CheckReport(app: "fixture", rows: [report.rows[0], report.rows[2]])
        #expect(skippedOnly.passed)
        #expect(skippedOnly.table().contains("skipped: PASS\n1 open question unanswered"))
        // Answered questions and skipped checks aren't unanswered questions.
        let answered = CheckReport(app: "fixture", rows: [
            CheckRow(id: "q-scroll-ax-bar", stage: "BG1", title: "scroll", expect: .question, status: .answered, result: "y 50"),
            .skipped("capture-minimized", stage: "BG3", title: "minimized", expect: .works, reason: "needs --intrusive"),
        ])
        #expect(answered.unanswered.isEmpty)
        #expect(answered.table().hasSuffix("skipped: PASS"))
        // The exit status: 0 for a run that measured and passed, 1 for any failure, 2 when every row was skipped (no
        // Accessibility permission, no fixture, a locked screen).
        #expect(skippedOnly.exitCode == 0 && skippedOnly.verdict == "PASS")
        #expect(report.exitCode == 1 && report.verdict == "FAIL")
        let nothing = CheckReport(app: "fixture", rows: [report.rows[2],
            .skipped("launch", stage: "BG1", title: "launch", expect: .works, reason: "Accessibility permission is off")])
        #expect(nothing.passed && !nothing.ran)
        #expect(nothing.exitCode == 2)
        #expect(nothing.table().contains("0 pass, 0 fail, 0 answered, 2 skipped: NOT RUN"))
        #expect(CheckReport(app: "fixture").exitCode == 2)
    }

    @MainActor @Test func anAppBgcheckStartedIsQuitOnlyWhenTheUserDidntTakeItUp() {
        let quiet = BGCheck.leaveRunningReason(name: "Safari", pid: 42, userPIDs: [77], activated: false,
                                               windowsAtStart: [5], windowsNow: [5])
        #expect(quiet == nil)
        // Its window closing is fine too.
        #expect(BGCheck.leaveRunningReason(name: "Safari", pid: 42, userPIDs: [77], activated: false,
                                           windowsAtStart: [5], windowsNow: []) == nil)
        // The user is in it, it became active (a link opened from Mail), or it has a window bgcheck didn't open.
        #expect(BGCheck.leaveRunningReason(name: "Safari", pid: 42, userPIDs: [42], activated: false,
                                           windowsAtStart: [5], windowsNow: [5]) == "you're in Safari")
        #expect(BGCheck.leaveRunningReason(name: "Safari", pid: 42, userPIDs: [77], activated: true,
                                           windowsAtStart: [5], windowsNow: [5])?.contains("became active") == true)
        #expect(BGCheck.leaveRunningReason(name: "Calculator", pid: 42, userPIDs: [77], activated: false,
                                           windowsAtStart: [5], windowsNow: [5, 9]) == "Calculator has 1 window bgcheck didn't open")
    }

    @MainActor @Test func theCoveredPartOfAWindowIsOnScreen() {
        let screens = [CGRect(x: 0, y: 0, width: 1000, height: 800)]
        // 100 pt off the left edge and not covered: nothing on screen is hidden, so there is nothing to measure.
        let offLeft = CGRect(x: -100, y: 100, width: 400, height: 332)
        let visible = RectRegion.visible(window: offLeft, occluders: [], screens: screens)
        #expect(BGCheck.coveredContent(frame: offLeft, visible: visible, screens: screens).isEmpty)
        // Half covered by a window at x ≥ 100: the covered part is on screen, below the title bar.
        let half = RectRegion.visible(window: offLeft, occluders: [CGRect(x: 100, y: 0, width: 900, height: 800)], screens: screens)
        #expect(BGCheck.coveredContent(frame: offLeft, visible: half, screens: screens)
                == [CGRect(x: 100, y: 132, width: 200, height: 300)])
    }

    @MainActor @Test func questionsAboutCoveredWindowsAreAskedOnlyWhereTheyAreCovered() {
        // The fixture's window, its left half covered: the web view on the right shows, the button on the left doesn't.
        let window = CGRect(x: 0, y: 400, width: 600, height: 400)
        let visible = RectRegion.visible(window: window, occluders: [CGRect(x: 0, y: 0, width: 300, height: 1117)],
                                         screens: [CGRect(x: 0, y: 0, width: 1728, height: 1117)])
        #expect(BGCheck.notCovered(CGPoint(x: 100, y: 500), visible: visible, name: "the Press button's centre") == nil)
        #expect(BGCheck.notCovered(CGPoint(x: 400, y: 500), visible: visible, name: "the Press button's centre")
                == "the Press button's centre is visible: cover it to measure")
        #expect(BGCheck.notCovered(CGRect(x: 20, y: 600, width: 200, height: 150), visible: visible, name: "the web view") == nil)
        #expect(BGCheck.notCovered(CGRect(x: 200, y: 600, width: 200, height: 150), visible: visible, name: "the web view")
                == "50% of the web view is visible: cover it to measure")
        // Uncovered: everything shows.
        #expect(BGCheck.notCovered(window, visible: [window], name: "Safari's window") == "100% of Safari's window is visible: cover it to measure")
        #expect(BGCheck.notCovered(window, visible: [], name: "Safari's window") == nil)
    }

    @MainActor @Test func aRowThatStoppedIsSkippedOnlyWhenNothingHappenedToTheUser() {
        let spec = RowSpec("posted-click", "BG1", "posted click", .works)
        let stopped = Measurement.skip("posting stopped: you're in the fixture")
        // Nothing happened: skipped, with the reason.
        let quiet = BGCheck.verdict(spec, stopped, sideEffects: [])
        #expect(quiet.status == .skipped)
        #expect(quiet.result == "skipped: posting stopped: you're in the fixture")
        // The fixture took the keyboard and then posting stopped: a failure that keeps what happened.
        let effects = ["keyboard focus moved (pid 77 → 4242)", "the fixture became active"]
        let failed = BGCheck.verdict(spec, stopped, sideEffects: effects)
        #expect(failed.status == .fail)
        #expect(failed.sideEffects == effects)
        #expect(failed.result == "stopped: posting stopped: you're in the fixture")
        #expect(!CheckReport(app: "fixture", rows: [failed]).passed)
        // The same for rows expected to fail and for questions.
        for expect in [CheckRow.Expectation.fails, .question] {
            #expect(BGCheck.verdict(RowSpec("x", "BG1", "x", expect), stopped, sideEffects: effects).status == .fail)
        }
        // A measurement that ran is judged as before.
        #expect(BGCheck.verdict(spec, Measurement(worked: true, "pressed"), sideEffects: []).status == .pass)
        #expect(BGCheck.verdict(spec, Measurement(worked: true, "pressed"), sideEffects: ["pointer moved"]).status == .fail)
    }

    @MainActor @Test func identifierLookupsAreJudgedOnTheirFirstWalkNotTheCache() async {
        // Every Accessibility read takes 1 ms: a first lookup walks many nodes, a cached one reads once.
        let slow = FakeCalculator()
        slow.tree.readDelay = 0.001
        let judged = await BGCheck.identifierLookupRow(slow.scoped(lookupDeadline: Starved.patience),
                                                       identifiers: ["Seven", "Eight", "Nine"])
        #expect(judged.worked == false)
        #expect(judged.result.contains("first lookups (tree walk)"))
        #expect((judged.milliseconds ?? 0) > 5)
        // A missing identifier fails it, however quick.
        let quick = FakeCalculator()
        let missing = await BGCheck.identifierLookupRow(quick.scoped(), identifiers: ["Seven", "Eleven"])
        #expect(missing.worked == false)
        #expect(missing.result.contains("not found: Eleven"))
    }

    @MainActor @Test func withoutTheAgentEventTapsPostingRowsCantPass() {
        #expect(BGCheck.missingTaps(session: true, front: true, frontExists: true).isEmpty)
        #expect(BGCheck.missingTaps(session: true, front: false, frontExists: false).isEmpty)
        #expect(BGCheck.missingTaps(session: false, front: true, frontExists: true) == ["session"])
        #expect(BGCheck.missingTaps(session: true, front: false, frontExists: true) == ["front app"])
        #expect(BGCheck.missingTaps(session: false, front: false, frontExists: true) == ["session", "front app"])
    }

    @Test func aLockedScreenOrAMissingDisplayBlocksLiveChecks() {
        #expect(CheckEnvironment.screenBlocker(session: ["CGSSessionScreenIsLocked": NSNumber(value: true)], activeDisplays: 1)
                == "screen locked")
        #expect(CheckEnvironment.screenBlocker(session: ["kCGSSessionOnConsoleKey": NSNumber(value: false)], activeDisplays: 1)
                == "this session isn't on the console")
        #expect(CheckEnvironment.screenBlocker(session: ["kCGSSessionOnConsoleKey": NSNumber(value: true)], activeDisplays: 0)
                == "no active display")
        #expect(CheckEnvironment.screenBlocker(session: ["kCGSSessionOnConsoleKey": NSNumber(value: true),
                                                         "CGSSessionScreenIsLocked": NSNumber(value: false)], activeDisplays: 1) == nil)
    }

    @MainActor @Test func aBlockedRunSkipsEveryRowOfItsSuiteWithTheReason() {
        for app in ["fixture", "calculator", "com.apple.Safari", "com.example.editor"] {
            let report = BGCheck.skippedReport(app: app, reason: "screen locked", notes: [])
            #expect(report.rows.map(\.id) == BGCheck.rows(for: app).map(\.id))
            #expect(!report.rows.isEmpty)
            #expect(report.rows.allSatisfy { $0.status == .skipped && $0.result == "skipped: screen locked" })
            // Nothing failed, but nothing was measured either: never a pass.
            #expect(report.passed)
            #expect(!report.ran)
            #expect(report.verdict == "NOT RUN")
            #expect(report.exitCode == 2)
            #expect(report.table().contains("skipped: NOT RUN"))
        }
        #expect(BGCheck.suite(for: "Calculator") == "calculator")
        #expect(BGCheck.suite(for: "com.apple.calculator") == "calculator")
        #expect(BGCheck.suite(for: "com.apple.Safari") == "safari")
        #expect(BGCheck.suite(for: "com.apple.TextEdit") == "bundle")
    }

    @MainActor @Test func rowIDsAreUniqueAndOptInRowsAreMarked() {
        for app in ["fixture", "calculator", "safari", "bundle"] {
            let ids = BGCheck.rows(for: app).map(\.id)
            #expect(Set(ids).count == ids.count, "\(app)")
        }
        let intrusive = Set(BGCheck.fixtureRows.filter(\.intrusive).map(\.id))
        #expect(intrusive == ["q-context-menu", "q-popup-press", "q-sheet-capture", "q-secure-input", "capture-minimized",
                              "q-keys-ax-main"])
        // Measured: keys follow the app's key window, not field 51. Both are checked to work, so neither passes when the
        // keys reach no field at all.
        #expect(BGCheck.fixtureRows.first { $0.id == "posted-keys" }?.expect == .works)
        #expect(BGCheck.fixtureRows.first { $0.id == "posted-keys-follow-key-window" }?.expect == .works)
        #expect(!BGCheck.fixtureRows.contains { $0.id == "posted-keys-window2" })
        // Starting a real app can put its window in front of the user's: Safari's launch is opt-in.
        #expect(BGCheck.safariRows.first { $0.id == "safari-launch" }?.intrusive == true)
    }

    @MainActor @Test func bgcheckChangesNothingInAnAppTheUserIsInOrTookUpDuringTheRun() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let check = BGCheck(options: .init(executable: URL(fileURLWithPath: "/usr/bin/true")))
        let seven = try #require(await scoped.element(identifier: "Seven"))
        // Nobody's in it: the press goes out (to a pid no process has) and returns an AX code.
        #expect(await check.press(seven, in: scoped) != nil)
        // The user is in Calculator now, mid-row (a restoring Delete or Clear included).
        calculator.server.frontmost = FakeCalculator.pid
        #expect(await check.press(seven, in: scoped) == nil)
        #expect(await check.set(AX.focused, true, on: seven, in: scoped) == nil)
        // They left again, but took it up during the run.
        calculator.server.frontmost = 77
        check.activatedPIDs = [FakeCalculator.pid]
        #expect(await check.press(seven, in: scoped) == nil)
    }

    @MainActor @Test func anActivationWaitingOnTheMainQueueStopsTheNextAction() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let check = BGCheck(options: .init(executable: URL(fileURLWithPath: "/usr/bin/true")))
        let seven = try #require(await scoped.element(identifier: "Seven"))
        // The user took Calculator up and left while bgcheck was busy: NSWorkspace's activation waits on the main queue
        // and runs at bgcheck's next await, the lookup of the user's apps right before the press.
        DispatchQueue.main.async { MainActor.assumeIsolated { _ = check.activatedPIDs.insert(FakeCalculator.pid) } }
        #expect(await check.press(seven, in: scoped) == nil)
    }

    @MainActor @Test func aWindowChangeSkipsOnlyForTheUserNeverForAMissingWindow() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let check = BGCheck(options: .init(executable: URL(fileURLWithPath: "/usr/bin/true")))
        // Nobody's in Calculator, and the window server still has its window, but AX has no window: a failed lookup.
        calculator.tree.set(calculator.tree.app, AX.windows, [] as NSArray)
        #expect(try await check.change(windowOf: scoped) { _ in 0 } == nil)
        // The user is in Calculator: the one reason to skip.
        calculator.server.frontmost = FakeCalculator.pid
        await #expect(throws: BGCheck.UserInApp.self) { try await check.change(windowOf: scoped) { _ in 0 } }
    }

    @MainActor @Test func focusOnAnInputCountsOnlyInTheAppsKeyAndMainWindow() async throws {
        let calculator = FakeCalculator()
        let input = calculator.tree.add("AXTextField", parent: calculator.window, frame: CGRect(x: 170, y: 470, width: 100, height: 20),
                                        title: "Web input")
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, input)
        let scoped = calculator.scoped()
        let check = BGCheck(options: .init(executable: URL(fileURLWithPath: "/usr/bin/true")))
        let field = try #require(await scoped.element(role: "AXTextField", label: "Web input"))
        // The app's focus is on the input, but no focused window is named: keys may go to another window.
        let (inOtherKey, text) = await check.webFocus(on: field, in: scoped, code: 0)
        #expect(!inOtherKey)
        #expect(text.hasSuffix("key and main window: false"))
        calculator.tree.set(calculator.tree.app, AX.focusedWindow, calculator.window)
        #expect(await check.webFocus(on: field, in: scoped, code: 0).0)
    }

    @MainActor @Test func aMenuThatTookTheKeyboardAndGaveItBackFailsItsRow() {
        let spec = RowSpec("q-popup-press", "BG1", "pop-up", .question)
        // Gone before the after-snapshot: only the measurement saw it.
        let stolen = BGCheck.verdict(spec, BGCheck.stealing(180, Measurement(worked: true, "menu opened: true")), sideEffects: [])
        #expect(stolen.status == .fail)
        #expect(stolen.sideEffects == ["the target took the keyboard for a moment (after 180.0 ms)"])
        #expect(BGCheck.verdict(spec, BGCheck.stealing(nil, Measurement(worked: true, "menu opened: true")), sideEffects: []).status
                == .answered)
    }

    @MainActor @Test func theFrontAppTapCantVouchForAnAppThatWasntInFrontWhenItStarted() {
        #expect(BGCheck.missingTaps(session: true, front: true, frontExists: true, frontMoved: true) == ["front app"])
    }

    @MainActor @Test func anAppThatCameInFrontAndLeftDuringTheRowStillHadNoTap() {
        // Neither snapshot has a front app of the user's, but one became active in between.
        #expect(BGCheck.missingTaps(session: true, front: true, frontExists: false, frontMoved: true) == ["front app"])
    }

    @MainActor @Test func aLookupRowThatFoundNothingStillEncodesAsJSON() async throws {
        let measured = await BGCheck.identifierLookupRow(FakeCalculator().scoped(), identifiers: ["Eleven", "Twelve"])
        #expect(measured.milliseconds == nil)
        let report = CheckReport(app: "calculator",
                                 rows: [BGCheck.verdict(RowSpec("ax-identifier", "BG4", "lookup", .works), measured, sideEffects: [])])
        #expect(try JSONDecoder().decode(CheckReport.self, from: Data(report.json().utf8)) == report)
    }

    @MainActor @Test func ocrLookalikesCountForTheDigitTheyAre() {
        #expect(BGCheck.readsAs(1, "l"))
        #expect(BGCheck.readsAs(1, " 1 "))
        #expect(BGCheck.readsAs(0, "O"))
        #expect(BGCheck.readsAs(7, "7"))
        #expect(!BGCheck.readsAs(7, "1"))
        #expect(!BGCheck.readsAs(3, "8"))
    }
}

@Suite struct UserImpactTests {
    private func windows(_ ids: [UInt32]) -> [WindowRecord] {
        ids.map { WindowRecord(id: $0, pid: Int32($0), bounds: CGRect(x: 0, y: 0, width: 100, height: 100)) }
    }

    @Test func aWindowClosingAboveTheTargetIsNotTheTargetMovingForward() {
        // The target (9) is under 1, 2 and 3; window 2 closes.
        let before = UserImpactSnapshot(windows: windows([1, 2, 3, 9]), target: 9)
        let after = UserImpactSnapshot(windows: windows([1, 3, 9]), target: 9)
        #expect(before.targetZ == 3)
        #expect(after.targetZ == 2)
        #expect(before.overtaken(by: after) == 0)
        #expect(UserImpact.changes(from: before, to: after, input: .none).isEmpty)
        // A new window opening above it (below the front one) is not either.
        let opened = UserImpactSnapshot(windows: windows([1, 5, 2, 3, 9]), target: 9)
        #expect(UserImpact.changes(from: before, to: opened, input: .none).isEmpty)
    }

    @Test func theTargetPassingTheUsersWindowsIsASideEffectUnlessTheyClicked() {
        let before = UserImpactSnapshot(windows: windows([1, 2, 3, 9]), target: 9)
        let raised = UserImpactSnapshot(windows: windows([1, 9, 2, 3]), target: 9)
        #expect(before.overtaken(by: raised) == 2)
        #expect(UserImpact.changes(from: before, to: raised, input: .none) == ["target window moved forward past 2 windows (z 3 → 1)"])
        #expect(UserImpact.changes(from: before, to: raised, input: UserInput(clicked: true)).isEmpty)
    }

    @Test func onlyNormalWindowsCount() {
        var records = windows([1, 9])
        records.insert(WindowRecord(id: 50, pid: 50, layer: 25, bounds: .zero), at: 0)
        let snapshot = UserImpactSnapshot(windows: records, target: 9)
        #expect(snapshot.targetAbove == [1])
        #expect(snapshot.topWindowPID == 1)
        #expect(UserImpactSnapshot(windows: records, target: 77).targetAbove == nil)
    }

    @Test func theUsersOwnInputExplainsTheirChanges() {
        let before = UserImpactSnapshot(pointer: CGPoint(x: 10, y: 10), frontPID: 1, focusPID: 1, topWindowPID: 1)
        let after = UserImpactSnapshot(pointer: CGPoint(x: 50, y: 10), frontPID: 2, focusPID: 2, topWindowPID: 2)
        #expect(UserImpact.changes(from: before, to: after, input: .none).count == 4)
        #expect(UserImpact.changes(from: before, to: after, input: UserInput(movedPointer: true, clicked: true)).isEmpty)
        // Typing explains a focus change, not a pointer move or a new front window.
        #expect(UserImpact.changes(from: before, to: after, input: UserInput(typed: true)).count == 2)
    }

    @Test func typingOrClickingElsewhereNeverExplainsTheKeyboardOrTheFrontMovingToTheTarget() {
        let before = UserImpactSnapshot(frontPID: 77, focusPID: 77, topWindowPID: 77, targetActive: false)
        // A menu of the target takes the keyboard while frontmost stays the user's app (measured).
        let stolen = UserImpactSnapshot(frontPID: 77, focusPID: 4242, topWindowPID: 77, targetActive: false)
        for input in [UserInput(typed: true), UserInput(clicked: true), UserInput(movedPointer: true, clicked: true, typed: true)] {
            #expect(UserImpact.changes(from: before, to: stolen, input: input, agent: 4242)
                    == ["keyboard focus moved (pid 77 → 4242)"], "\(input)")
        }
        let front = UserImpactSnapshot(frontPID: 4242, focusPID: 77, topWindowPID: 4242, targetActive: false)
        #expect(UserImpact.changes(from: before, to: front, input: UserInput(clicked: true, typed: true), agent: 4242)
                == ["front app changed (pid 77 → 4242)", "front window changed (pid 77 → 4242)"])
        // Between the user's own apps, their input still explains it.
        let theirs = UserImpactSnapshot(frontPID: 88, focusPID: 88, topWindowPID: 88, targetActive: false)
        #expect(UserImpact.changes(from: before, to: theirs, input: UserInput(clicked: true, typed: true), agent: 4242).isEmpty)
        #expect(UserImpact.changes(from: before, to: theirs, input: UserInput(typed: true), agent: 4242)
                == ["front window changed (pid 77 → 88)"])
    }

    @Test func theAgentsWindowsPassingTheUsersCountWhateverTheUserDid() {
        // The user's windows 1 (front), 2 and 3; the target app's window 9 at the back.
        let stack = { (ids: [(UInt32, Int32)]) in ids.map { WindowRecord(id: $0.0, pid: $0.1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100)) } }
        let before = UserImpactSnapshot(windows: stack([(1, 77), (2, 78), (3, 79), (9, 4242)]), target: 9)
        // It raised past 2 and 3.
        let raised = UserImpactSnapshot(windows: stack([(1, 77), (9, 4242), (2, 78), (3, 79)]), target: 9)
        #expect(before.windowsPassed(by: 4242, after: raised) == 2)
        #expect(UserImpact.changes(from: before, to: raised, input: UserInput(clicked: true, typed: true), agent: 4242)
                == ["the target app's windows moved in front of 2 of your windows (target z 3 → 1)"])
        // A new window of the app lands just behind the user's front one (a launch, measured): it passes 2 and 3.
        let launched = UserImpactSnapshot(windows: stack([(1, 77), (10, 4242), (2, 78), (3, 79), (9, 4242)]), target: nil)
        #expect(before.windowsPassed(by: 4242, after: launched) == 2)
        // A new window at the back passes nothing; nor do the app's windows reordering among themselves.
        let behind = UserImpactSnapshot(windows: stack([(1, 77), (2, 78), (3, 79), (10, 4242), (9, 4242)]), target: 9)
        #expect(before.windowsPassed(by: 4242, after: behind) == 0)
        // The user closing, opening or reordering their own windows passes nothing.
        let userMoves = UserImpactSnapshot(windows: stack([(5, 80), (3, 79), (1, 77), (9, 4242)]), target: 9)
        #expect(before.windowsPassed(by: 4242, after: userMoves) == 0)
        #expect(UserImpact.changes(from: before, to: userMoves, input: UserInput(clicked: true), agent: 4242).isEmpty)
        // A launch with no windows of the app before: nothing to pass from when they appear at the back.
        let empty = UserImpactSnapshot(windows: stack([(1, 77), (2, 78)]), target: nil)
        let atBack = UserImpactSnapshot(windows: stack([(1, 77), (2, 78), (11, 4242)]), target: nil)
        #expect(UserImpact.changes(from: empty, to: atBack, input: .none, agent: 4242).isEmpty)
        let atFront = UserImpactSnapshot(windows: stack([(1, 77), (11, 4242), (2, 78)]), target: nil)
        #expect(UserImpact.changes(from: empty, to: atFront, input: .none, agent: 4242)
                == ["the target app's windows moved in front of 1 of your windows"])
    }

    @Test func theTargetBecomingActiveAlwaysCounts() {
        let before = UserImpactSnapshot(targetActive: false)
        let after = UserImpactSnapshot(targetActive: true)
        let input = UserInput(movedPointer: true, clicked: true, typed: true)
        #expect(UserImpact.changes(from: before, to: after, input: input) == ["target app became active"])
    }

    @Test func taggedEventsThatReachedTheUserAreSideEffects() {
        #expect(UserImpact.taggedEvents(session: 0, front: 0, frontName: "Mail").isEmpty)
        #expect(UserImpact.taggedEvents(session: 2, front: 1, frontName: "Mail")
                == ["2 agent events reached the session tap", "1 agent events reached Mail"])
    }
}

@Suite struct FixtureLogTests {
    @Test func parsesCompleteJSONLinesAndSkipsTheRest() {
        let text = """
        {"event":"ready","pid":"42","active":"false"}
        not json
        {"no":"event"}
        {"event":"text","id":"field","value":"he","count":3,"active":"true"}
        """
        let events = FixtureEvent.parse(text)
        #expect(events.map(\.name) == ["ready", "text"])
        #expect(events[0]["pid"] == "42")
        #expect(!events[0].wasActive)
        #expect(events[1]["count"] == "3")
        #expect(events[1].wasActive)
    }

    @Test func aPartialLastLineWaitsForTheNextRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bgcheck-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(("{\"event\":\"ready\"}\n" + "{\"event\":\"te").utf8).write(to: url)
        let reader = FixtureLogReader(url: url)
        #expect(reader.read().map(\.name) == ["ready"])
        let mark = reader.mark
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("xt\",\"id\":\"field\"}\n".utf8))
        try handle.close()
        #expect(reader.read().map(\.name) == ["text"])
        #expect(reader.events(after: mark).map { $0["id"] } == ["field"])
        #expect(reader.events(after: 99).isEmpty)
    }

    @Test func waitFindsAnEventAlreadyInTheLogAndGivesUpAfterTheTimeout() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bgcheck-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{\"event\":\"button\",\"id\":\"press\"}\n".utf8).write(to: url)
        let reader = FixtureLogReader(url: url)
        let found = await reader.wait(after: 0, timeout: .milliseconds(200)) { $0.name == "button" }
        #expect(found?.0["id"] == "press")
        let missing = await reader.wait(after: reader.mark, timeout: .milliseconds(30)) { $0.name == "button" }
        #expect(missing == nil)
    }
}

@Suite struct FixtureBundleTests {
    @Test func theAssembledInfoPlistMatchesTheSourceOne() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Sources/BackgroundFixture/Info.plist"))
        let source = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary)
        #expect(source == FixtureBundle.infoPlist as NSDictionary)
        #expect(source["CFBundleIdentifier"] as? String == FixtureBundle.bundleID)
    }

    @Test func locatingWithAnExplicitPathNeedsABundleThere() {
        let nowhere = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString).app")
        #expect(throws: FixtureError.self) {
            try FixtureBundle.locate(explicit: nowhere.path, executable: URL(fileURLWithPath: "/usr/bin/true"))
        }
    }

    @Test func anExplicitPathMustBeTheFixtureItself() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bgcheck-explicit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func bundle(_ name: String, identifier: String) throws -> URL {
            let app = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            var plist = FixtureBundle.infoPlist
            plist["CFBundleIdentifier"] = identifier
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            return app
        }
        // Another app by mistake: never launched, driven or force-quit.
        let other = try bundle("Mail.app", identifier: "com.apple.mail")
        #expect(throws: FixtureError.self) {
            try FixtureBundle.locate(explicit: other.path, executable: URL(fileURLWithPath: "/usr/bin/true"))
        }
        let fixture = try bundle(FixtureBundle.appName, identifier: FixtureBundle.bundleID)
        #expect(try FixtureBundle.locate(explicit: fixture.path, executable: URL(fileURLWithPath: "/usr/bin/true")).path == fixture.path)
    }

    @Test func aBundleOlderThanItsBinaryIsRebuilt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bgcheck-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent(FixtureBundle.appName)
        let inside = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let bundled = inside.appendingPathComponent(FixtureBundle.executableName)
        let binary = folder.appendingPathComponent(FixtureBundle.executableName)
        try Data("old".utf8).write(to: bundled)
        try Data("new".utf8).write(to: binary)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: bundled.path)
        #expect(!FixtureBundle.isCurrent(app, binary: binary))
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: bundled.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: binary.path)
        #expect(FixtureBundle.isCurrent(app, binary: binary))
        #expect(!FixtureBundle.isCurrent(folder.appendingPathComponent("Missing.app"), binary: binary))
    }
}

@Suite struct ProcessEventsTests {
    /// A pid no process has: these tests build events and never post one.
    private let events = ProcessEvents(pid: 999_999, windowID: 215_105) { false }

    @Test func everyEventIsTaggedAndAddressedToTheTargetWindow() throws {
        let key = try #require(events.keyEvent(code: 4, down: true, text: "h"))
        let mouse = try #require(events.mouseEvent(.leftMouseDown, at: CGPoint(x: 300, y: 500), clickState: 2,
                                                   windowOrigin: CGPoint(x: 40, y: 398)))
        let wheel = try #require(events.scrollEvent(at: CGPoint(x: 300, y: 500), lines: -3, windowOrigin: nil))
        for event in [key, mouse, wheel] {
            #expect(event.getIntegerValueField(.eventSourceUserData) == SuperdiveEventTag)
            #expect(event.getIntegerValueField(ProcessEvents.windowField) == 215_105)
        }
        #expect(mouse.getIntegerValueField(.mouseEventClickState) == 2)
        #expect(mouse.location == CGPoint(x: 300, y: 500))
        var length = 0
        var units = [UniChar](repeating: 0, count: 4)
        key.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &units)
        #expect(String(utf16CodeUnits: units, count: length) == "h")
    }

    @Test func eventsComeFromAPrivateSourceNotTheUsersKeyboardState() throws {
        let key = try #require(events.keyEvent(code: 4, down: true, text: "h"))
        let state = key.getIntegerValueField(.eventSourceStateID)
        #expect(state != Int64(CGEventSourceStateID.hidSystemState.rawValue))
        #expect(state != Int64(CGEventSourceStateID.combinedSessionState.rawValue))
    }

    @Test func nothingIsPostedOnceMayPostSaysNo() async {
        let posted = PostRecorder()
        let refused = ProcessEvents(pid: 999_999, windowID: 215_105, mayPost: { false }, deliver: posted.record)
        #expect(await refused.type("hello") == false)
        #expect(await refused.press(KeyChord(modifiers: [.command], key: "n")) == false)
        #expect(await refused.click(at: CGPoint(x: 1, y: 1), windowOrigin: nil) == false)
        #expect(await refused.scroll(at: CGPoint(x: 1, y: 1), lines: 1, windowOrigin: nil) == false)
        #expect(posted.types.isEmpty)
    }

    @Test func aDownThatWasPostedAlwaysGetsItsUp() async {
        // The user switches to the target during the hold: `mayPost` says no from its second answer on.
        for (gesture, expectedTypes) in [
            ("click", [CGEventType.leftMouseDown, .leftMouseUp]),
            ("double click", [.leftMouseDown, .leftMouseUp]),
            ("type", [.keyDown, .keyUp]),
            ("press", [.keyDown, .keyUp]),
        ] {
            let answers = Atomic<Int>(0)
            let posted = PostRecorder()
            let events = ProcessEvents(pid: 999_999, windowID: 215_105, mayPost: {
                answers.add(1, ordering: .relaxed).oldValue == 0
            }, deliver: posted.record)
            let finished: Bool
            switch gesture {
            case "click": finished = await events.click(at: CGPoint(x: 5, y: 5), windowOrigin: nil, hold: .milliseconds(5))
            case "double click":
                finished = await events.click(at: CGPoint(x: 5, y: 5), windowOrigin: nil, count: 2, hold: .milliseconds(5))
            case "type": finished = await events.type("hi")
            default: finished = await events.press(KeyChord(modifiers: [.command], key: "n"))
            }
            // The first gesture went out whole; nothing after it did.
            #expect(posted.types == expectedTypes, "\(gesture)")
            #expect(posted.pids == [999_999, 999_999], "\(gesture)")
            #expect(finished == (gesture == "click" || gesture == "press"), "\(gesture)")
        }
    }
}

/// Records what `ProcessEvents` would post, instead of posting it.
final class PostRecorder: Sendable {
    private let events = Mutex<[(CGEventType, Int32)]>([])

    var types: [CGEventType] { events.withLock { $0.map(\.0) } }
    var pids: [Int32] { events.withLock { $0.map(\.1) } }

    @Sendable func record(_ event: CGEvent, _ pid: Int32) {
        let type = event.type
        events.withLock { $0.append((type, pid)) }
    }
}

@Suite struct PixelMeasureTests {
    /// A `width` × `height` image of one colour, with an optional rectangle of another.
    private func image(_ width: Int, _ height: Int, fill: (UInt8, UInt8, UInt8),
                       rect: (x: Int, y: Int, w: Int, h: Int)? = nil, colour: (UInt8, UInt8, UInt8) = (0, 0, 0)) -> RGBAImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let inside = rect.map { x >= $0.x && x < $0.x + $0.w && y >= $0.y && y < $0.y + $0.h } ?? false
                let c = inside ? colour : fill
                let i = (y * width + x) * 4
                pixels[i] = c.0
                pixels[i + 1] = c.1
                pixels[i + 2] = c.2
            }
        }
        return RGBAImage(width: width, height: height, pixels: pixels)
    }

    @Test func findsAColouredBoxAndMapsItToScreenPoints() throws {
        let shot = image(200, 100, fill: (20, 140, 110), rect: (40, 20, 30, 10), colour: (250, 5, 5))
        let box = try #require(PixelMeasure.box(of: (255, 0, 0), in: shot))
        #expect(box == CGRect(x: 40, y: 20, width: 30, height: 10))
        // A 2x image of a 100 × 50 pt window at (300, 400).
        let global = PixelMeasure.global(box, imageSize: CGSize(width: 200, height: 100),
                                         frame: CGRect(x: 300, y: 400, width: 100, height: 50))
        #expect(global == CGRect(x: 320, y: 410, width: 15, height: 5))
        #expect(PixelMeasure.edgeError(global, CGRect(x: 321, y: 410, width: 15, height: 7)) == 2)
        #expect(PixelMeasure.box(of: (0, 0, 255), in: shot) == nil)
    }

    @Test func aBlankCaptureIsOneColour() {
        #expect(PixelMeasure.dominantShare(image(120, 80, fill: (30, 30, 30))) == 1)
        let half = image(120, 80, fill: (30, 30, 30), rect: (0, 0, 60, 80), colour: (240, 200, 20))
        #expect(PixelMeasure.dominantShare(half) < 0.6)
    }

    @Test func aWindowCaptureEqualToTheScreenMatchesAndADifferentOneDoesNot() {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 50)
        let screen = image(100, 50, fill: (40, 40, 40), rect: (10, 10, 30, 20), colour: (230, 230, 230))
        let same = PixelMeasure.matchingFraction(window: screen, windowFrame: frame, display: screen, displayRect: frame, in: [frame])
        #expect(same.fraction == 1)
        let other = image(100, 50, fill: (200, 120, 20))
        let differs = PixelMeasure.matchingFraction(window: other, windowFrame: frame, display: screen, displayRect: frame, in: [frame])
        #expect(differs.fraction == 0)
        #expect(differs.samples == same.samples)
    }

    @Test func aWindowPartlyOffScreenIsComparedPointForPointWithEachDisplaysPart() {
        // A 200 × 100 pt window at x = -100 (half off the left edge), captured at 1x: its left half is red, its right
        // half grey. The screen shows the right half, x 0..<100, which is grey too.
        let windowFrame = CGRect(x: -100, y: 0, width: 200, height: 100)
        let window = image(200, 100, fill: (90, 90, 90), rect: (0, 0, 100, 100), colour: (250, 0, 0))
        let onScreen = CGRect(x: 0, y: 0, width: 100, height: 100)
        let display = image(100, 100, fill: (90, 90, 90))
        let measured = PixelMeasure.matchingFraction(window: window, windowFrame: windowFrame,
                                                     displays: [(display, onScreen)], in: [windowFrame])
        #expect(measured.fraction == 1)
        #expect(measured.samples == 50 * 50)
        // Mapped as if the display image showed the whole window, half of it compares the wrong pixels.
        let wrong = PixelMeasure.matchingFraction(window: window, windowFrame: windowFrame, display: display,
                                                  displayRect: windowFrame, in: [windowFrame])
        #expect(wrong.fraction < 0.9)
        // Two displays side by side: each compares its own part, and the samples add up.
        let left = image(100, 100, fill: (250, 0, 0))
        let both = PixelMeasure.matchingFraction(window: window, windowFrame: windowFrame,
                                                 displays: [(left, CGRect(x: -100, y: 0, width: 100, height: 100)), (display, onScreen)],
                                                 in: [windowFrame])
        #expect(both.fraction == 1)
        #expect(both.samples == 2 * 50 * 50)
        #expect(PixelMeasure.matchingFraction(window: window, windowFrame: windowFrame, displays: [], in: [windowFrame]).samples == 0)
    }

    @Test func detailOnlyIgnoresFlatAreasThatMatchByChance() {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 50)
        // A dark window under a dark window: equal colours, but the screen has one bright box with edges.
        let screen = image(100, 50, fill: (40, 40, 40), rect: (10, 10, 30, 20), colour: (230, 230, 230))
        let window = image(100, 50, fill: (40, 40, 40))
        let all = PixelMeasure.matchingFraction(window: window, windowFrame: frame, display: screen, displayRect: frame, in: [frame])
        let detail = PixelMeasure.matchingFraction(window: window, windowFrame: frame, display: screen, displayRect: frame,
                                                   in: [frame], detailOnly: true)
        #expect(all.fraction > 0.8)
        #expect(detail.samples > 0 && detail.samples < all.samples)
        #expect(detail.fraction < 0.6)
        // A flat screen has no detail at all.
        let flat = PixelMeasure.matchingFraction(window: window, windowFrame: frame, display: window, displayRect: frame,
                                                 in: [frame], detailOnly: true)
        #expect(flat.samples == 0)
    }

    @Test func aLightWindowUnderALightPageWithTextDoesntMatchItsStrokes() {
        // A white page with thin dark strokes (text) covers a white window: half the pixels next to a stroke are white
        // on both, yet the window shows none of the strokes. A capture of the screen itself repeats them all.
        let frame = CGRect(x: 0, y: 0, width: 120, height: 60)
        var page = image(120, 60, fill: (250, 250, 250))
        for column in stride(from: 6, to: 114, by: 8) {
            page = overlay(page, x: column, width: 2, colour: (20, 20, 20))
        }
        let window = image(120, 60, fill: (248, 248, 248))
        let all = PixelMeasure.matchingFraction(window: window, windowFrame: frame, display: page, displayRect: frame, in: [frame])
        let detail = PixelMeasure.matchingFraction(window: window, windowFrame: frame, display: page, displayRect: frame,
                                                   in: [frame], detailOnly: true)
        #expect(all.fraction > 0.6)
        #expect(detail.samples > 0)
        #expect(detail.fraction < 0.05)
        let screen = PixelMeasure.matchingFraction(window: page, windowFrame: frame, display: page, displayRect: frame,
                                                   in: [frame], detailOnly: true)
        #expect(screen.fraction == 1)
    }

    /// `base` with a full-height column band of `colour`.
    private func overlay(_ base: RGBAImage, x: Int, width: Int, colour: (UInt8, UInt8, UInt8)) -> RGBAImage {
        var pixels = base.pixels
        for row in 0..<base.height {
            for column in x..<min(base.width, x + width) {
                let i = (row * base.width + column) * 4
                pixels[i] = colour.0
                pixels[i + 1] = colour.1
                pixels[i + 2] = colour.2
            }
        }
        return RGBAImage(width: base.width, height: base.height, pixels: pixels)
    }
}
