import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

// Background mode (docs/background-mode.md, Issue #37 BG7):
// Pilot venue selection, per-step BackgroundPolicy, allowForeground flow, OutcomeUnknown,
// review card preview crop, BrainPrompt background hints, and takeover-to-foreground resume.

private let bgWindowFrame = CGRect(x: 200, y: 120, width: 320, height: 420)
private let calcApp = AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 500)
private let calcWindow = TargetWindow(app: calcApp, windowID: 1001)
private let safariApp = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 501)
private let safariWindow = TargetWindow(app: safariApp, windowID: 1002)
private let terminalApp = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 502)
private let terminalWindow = TargetWindow(app: terminalApp, windowID: 1003)
private let gameApp = AppInfo(name: "ChessGame", bundleID: "com.example.chessgame", pid: 503)
private let gameWindow = TargetWindow(app: gameApp, windowID: 1004)
private let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 504)
private let notesWindow = TargetWindow(app: notesApp, windowID: 1005)
private let mailApp = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 505)
private let mailWindow = TargetWindow(app: mailApp, windowID: 1006)
private let chromeApp = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 506)
private let chromeWindow = TargetWindow(app: chromeApp, windowID: 1007)

/// Fake `Hands` that can throw scripted `NeedsForeground` or `OutcomeUnknown` errors per call.
private final class BackgroundScriptedHands: Hands, @unchecked Sendable {
    let actions = Locked<[Action]>([])
    let errors = Locked<[(any Error)?]>([])
    let onPerform = Locked<@Sendable (Action) -> Void>({ _ in })

    func perform(_ action: Action) async throws {
        actions.mutate { $0.append(action) }
        onPerform.get()(action)
        if let error = errors.mutate({ list -> (any Error)? in list.isEmpty ? nil : list.removeFirst() }) {
            throw error
        }
    }
}

/// Fake `Eyes` that records crop calls so review preview tests verify both the crop region and event order.
private final class BackgroundEyes: Eyes, @unchecked Sendable {
    let sequence = Locked<UInt64>(0)
    let observeCount = Locked(0)
    let app = Locked<AppInfo?>(calcApp)
    let windowFrame = Locked<CGRect>(bgWindowFrame)
    let failure = Locked<SuperdiveError?>(nil)
    let cropRegions = Locked<[CGRect]>([])
    let cropImage = Locked<Data>(Data([0xFF, 0xD8, 0xBE, 0xEF]))
    let changedAnswers = Locked<[Bool]>([])

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        if let failure = failure.get() { throw failure }
        observeCount.mutate { $0 += 1 }
        let next = sequence.mutate { value -> UInt64 in value += 1; return value }
        let frame = Frame(sequence: next, capturedAt: .now, image: Data([0xFF, 0xD8, 0x01]), format: .jpeg,
                          pixelSize: CGSize(width: 640, height: 840), displayFrame: windowFrame.get())
        return Observation(frame: frame, app: app.get())
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}

    func crop(_ region: CGRect) async throws -> Frame {
        cropRegions.mutate { $0.append(region) }
        return Frame(sequence: sequence.get(), capturedAt: .now, image: cropImage.get(), format: .jpeg,
                     pixelSize: CGSize(width: 320, height: 320), displayFrame: region)
    }

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        changedAnswers.mutate { answers in answers.isEmpty ? false : answers.removeFirst() }
    }
}

/// Fake `ActionGuard` that records both `confirm` and `allowForeground` calls (and the event count at call time).
private final class BackgroundGuard: ActionGuard, @unchecked Sendable {
    let confirmAnswer = Locked(true)
    let confirmModes = Locked<[ConfirmMode]>([])
    let confirmSteps = Locked<[Step]>([])
    let onConfirm = Locked<@Sendable (Step, ConfirmMode) -> Void>({ _, _ in })

    struct ForegroundAsk: Equatable, Sendable {
        var step: Step
        var app: String
        var reason: String
    }

    let foregroundAnswers = Locked<[Bool]>([])
    let foregroundAsks = Locked<[ForegroundAsk]>([])

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        confirmModes.mutate { $0.append(mode) }
        confirmSteps.mutate { $0.append(step) }
        onConfirm.get()(step, mode)
        return confirmAnswer.get()
    }

    func allowForeground(_ step: Step, app: String, reason: String) async -> Bool {
        foregroundAsks.mutate { $0.append(ForegroundAsk(step: step, app: app, reason: reason)) }
        return foregroundAnswers.mutate { list in list.isEmpty ? false : list.removeFirst() }
    }
}

/// Guard that deliberately does NOT override `allowForeground`, verifying the protocol default (`false`).
private final class DefaultForegroundGuard: ActionGuard, @unchecked Sendable {
    let confirmCount = Locked(0)
    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        confirmCount.mutate { $0 += 1 }
        return true
    }
}

/// Fake `Stage` backed by separate foreground and background port sets.
private final class FakeStage: Stage, @unchecked Sendable {
    let targets = Locked<[String: TargetWindow]>([
        "Calculator": calcWindow,
        "Safari": safariWindow,
        "Terminal": terminalWindow,
        "ChessGame": gameWindow,
        "Notes": notesWindow,
        "Mail": mailWindow,
        "Google Chrome": chromeWindow,
    ])
    let classes = Locked<[String: AppClass]>([
        "com.apple.calculator": .appKit,
        "com.apple.Safari": .webKit,
        "com.apple.Terminal": .sensitive,
        "com.example.chessgame": .game,
        "com.apple.Notes": .appKit,
        "com.apple.mail": .appKit,
        "com.google.Chrome": .chromium,
    ])
    /// What a window's own content makes of its app, by window ID.
    let windowClasses = Locked<[UInt32: AppClass]>([:])
    let userPIDList = Locked<Set<Int32>>([testApp.pid])
    let bringForwardResult = Locked(true)
    let broughtForward = Locked<[TargetWindow]>([])
    let requestedVenues = Locked<[Venue]>([])
    let targetLookups = Locked<[AppInfo]>([])
    let onBringForward = Locked<@Sendable (TargetWindow) -> Void>({ _ in })

    let fgPorts: VenuePorts
    let bgPorts: VenuePorts

    init(fgPorts: VenuePorts, bgPorts: VenuePorts) {
        self.fgPorts = fgPorts
        self.bgPorts = bgPorts
    }

    func target(in app: AppInfo) async -> TargetWindow? {
        targetLookups.mutate { $0.append(app) }
        return targets.get()[app.name]
    }

    func userPIDs() async -> Set<Int32> { userPIDList.get() }

    func appClass(of app: AppInfo) async -> AppClass {
        if let bundleID = app.bundleID, let known = classes.get()[bundleID] { return known }
        return .appKit
    }

    func appClass(in target: TargetWindow) async -> AppClass {
        if let known = windowClasses.get()[target.windowID] { return known }
        return await appClass(of: target.app)
    }

    func ports(for venue: Venue) -> VenuePorts {
        requestedVenues.mutate { $0.append(venue) }
        switch venue {
        case .foreground: return fgPorts
        case .background: return bgPorts
        }
    }

    func bringForward(_ target: TargetWindow) async -> Bool {
        broughtForward.mutate { $0.append(target) }
        let ok = bringForwardResult.get()
        if ok { onBringForward.get()(target) }
        return ok
    }
}

private struct BackgroundApps: AppCatalog {
    var names = ["Calculator", "Safari", "Terminal", "ChessGame", "Notes", "Mail", "Google Chrome", "TestApp"]
    func appNames() async -> [String] { names }
}

/// Complete test rig with distinct foreground and background ports wired through `FakeStage`.
private struct BackgroundRig {
    let fgEyes = FakeEyes()
    let fgAx = FakeAccessibility()
    let fgHands = RecordingHands()

    let bgEyes = BackgroundEyes()
    let bgAx = FakeAccessibility()
    let bgHands = BackgroundScriptedHands()
    let mac = FakeMac()

    let reflexes: ScriptedReflexes
    let brain: ScriptedBrain
    let guardian: BackgroundGuard
    let stage: FakeStage
    let pilot: Pilot
    let events = Locked<[PilotEvent]>([])

    init(reflexes: ScriptedReflexes = ScriptedReflexes(), plans: [Plan] = [],
         backgroundMode: Bool = true, useStage: Bool = true, guardian customGuard: (any ActionGuard)? = nil,
         configure: (inout PilotSettings) -> Void = { _ in }) {
        self.reflexes = reflexes
        self.brain = ScriptedBrain(plans)
        self.guardian = BackgroundGuard()
        bgAx.front.set(calcApp)
        bgAx.windowFrame.set(bgWindowFrame)
        bgAx.windowTitle.set("Calculator")
        stage = FakeStage(
            fgPorts: VenuePorts(eyes: fgEyes, accessibility: fgAx, hands: fgHands),
            bgPorts: VenuePorts(eyes: bgEyes, accessibility: bgAx, hands: bgHands)
        )
        // When bringForward succeeds, switch foreground accessibility to the target app just like macOS activation.
        let fgAx = self.fgAx
        let fgEyes = self.fgEyes
        stage.onBringForward.set { target in
            fgAx.front.set(target.app)
            fgEyes.app.set(target.app)
        }
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(40)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        settings.backgroundMode = backgroundMode
        configure(&settings)
        let ports = PilotPorts(
            eyes: fgEyes, accessibility: fgAx, reflexes: reflexes, brain: brain, hands: fgHands,
            guardian: customGuard ?? guardian, apps: BackgroundApps(), stage: useStage ? stage : nil, mac: mac
        )
        pilot = Pilot(ports: ports, settings: settings)
        let events = self.events
        let stream = pilot.events
        Task { for await event in stream { events.mutate { $0.append(event) } } }
    }

    func run(_ request: String) async -> Outcome {
        let outcome = await pilot.run(request)
        try? await Task.sleep(for: .milliseconds(15))
        return outcome
    }

    var venues: [Venue] {
        events.get().compactMap { if case .venue(let venue) = $0 { venue } else { nil } }
    }

    var cursors: [(point: CGPoint, gesture: AgentGesture)] {
        events.get().compactMap { if case .agentCursor(let point, let gesture) = $0 { (point, gesture) } else { nil } }
    }

    var previews: [Frame] {
        events.get().compactMap { if case .preview(let frame) = $0 { frame } else { nil } }
    }
}

/// Reflex script that finds a target at (0.5, 0.5) and reports `done` once any verify call arrives.
private func clickAndDoneReflexes(risk: Double = 0.05) -> ScriptedReflexes {
    ScriptedReflexes { ask, obs, _ in
        if ask.target != nil {
            return .found(obs, x: 0.5, y: 0.5, done: ask.doneWhen != nil ? 0.1 : nil, risk: risk)
        }
        return .done(obs)
    }
}

@Suite struct PilotBackgroundTests {

    // MARK: 1. Background mode OFF -> 100% identical foreground behavior

    @Test func backgroundModeOffKeepsIdenticalForegroundBehavior() async {
        let buttonFrame = CGRect(x: 480, y: 480, width: 40, height: 40)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Pressed 7.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])],
            backgroundMode: false
        )
        rig.fgAx.elements.set([button(1, "7", buttonFrame)])

        let outcome = await rig.run("in Calculator compute 12 times 7")
        #expect(outcome == .done("Pressed 7."))
        #expect(rig.stage.requestedVenues.get().isEmpty, "stage is never consulted when backgroundMode is off")
        #expect(rig.stage.targetLookups.get().isEmpty)
        #expect(rig.venues.isEmpty, "no .venue events emitted when backgroundMode is off")
        #expect(rig.cursors.isEmpty)
        #expect(rig.previews.isEmpty)
        #expect(rig.bgHands.actions.get().isEmpty)
        #expect(rig.fgHands.actions.get().count == 1)
        #expect(rig.brain.requests.get().first?.venue == .foreground)
    }

    @Test func pilotInitBackgroundModeDefaultsToFalse() async {
        let pilot = Pilot(ports: PilotPorts(
            eyes: FakeEyes(), accessibility: FakeAccessibility(), reflexes: ScriptedReflexes(),
            brain: ScriptedBrain([]), hands: RecordingHands(), guardian: FakeGuard(), apps: FakeApps()
        ))
        #expect(await pilot.settings.backgroundMode == false)
    }

    // MARK: 2. Background mode ON -> runs in .background, emits .venue and .agentCursor, never brings forward

    @Test func backgroundModeOnRunsNamedAppInBackgroundAndEmitsVenueAndCursor() async {
        // Centre of bgWindowFrame (200, 120, 320x420) is (360, 330).
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Computed.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 is shown")])]
        )
        rig.bgAx.elements.set([key7])

        let outcome = await rig.run("in Calculator compute 12 times 7")
        #expect(outcome == .done("Computed."))
        #expect(rig.venues == [.background(calcWindow)])
        #expect(rig.stage.broughtForward.get().isEmpty, "never brings the target app forward")
        #expect(rig.fgHands.actions.get().isEmpty, "foreground hands never touched")
        #expect(rig.bgHands.actions.get() == [.press(key7, clickIfFails: false)],
                "background click uses AXPress first, never a pointer click")
        #expect(rig.cursors.count == 1)
        #expect(rig.cursors[0].gesture == .press)
        #expect(rig.cursors[0].point == key7.frame.center)
    }

    @Test func backgroundTypingEmitsTypeCursorAtLeadingEdge() async {
        let field = UIElement(id: 1, role: "AXTextField", label: "Search",
                              frame: CGRect(x: 240, y: 200, width: 200, height: 30),
                              actions: [], ownerBundleID: notesApp.bundleID)
        let rig = BackgroundRig(
            reflexes: ScriptedReflexes { _, obs, _ in .done(obs) },
            plans: [Plan(reply: "Typed.", steps: [Step(kind: .type, text: "hello", doneWhen: "hello appears")])]
        )
        rig.bgAx.front.set(notesApp)
        rig.bgAx.focused.set(field)
        rig.bgEyes.app.set(notesApp)

        let outcome = await rig.run("in Notes write hello")
        #expect(outcome == .done("Typed."))
        #expect(rig.venues == [.background(notesWindow)])
        #expect(rig.bgHands.actions.get() == [.type("hello", into: nil)])
        #expect(rig.cursors.count == 1)
        #expect(rig.cursors[0].gesture == .type)
        #expect(rig.cursors[0].point == CGPoint(x: field.frame.minX + 12, y: field.frame.midY))
    }

    @Test func backgroundMenuCommandEmitsMenuCursorAndNeverRefires() async {
        let menuItem = UIElement(id: 3, role: "AXMenuItem", label: "View > RPN Mode", frame: .zero,
                                 actions: ["AXPress"], isEnabled: true, ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: ScriptedReflexes { _, obs, _ in .done(obs, 0.1) },
            plans: [
                Plan(steps: [Step(kind: .click, target: "View > RPN Mode", doneWhen: "RPN mode is on")]),
                Plan(reply: "Done.", steps: []),
            ],
            configure: { $0.maxReplans = 1 }
        )
        rig.bgAx.labelledAnswer.set { target, _ in target == "View > RPN Mode" ? [menuItem] : [] }

        _ = await rig.run("in Calculator switch to RPN mode")
        #expect(rig.bgHands.actions.get() == [.press(menuItem, clickIfFails: false)],
                "menu command fires once and never re-fires")
        #expect(rig.cursors.count == 1)
        #expect(rig.cursors[0].gesture == .menu)
        #expect(rig.cursors[0].point == CGPoint(x: bgWindowFrame.midX, y: bgWindowFrame.minY + 14))
    }

    // MARK: 3. NeedsForeground -> allowForeground approve / decline / default false

    @Test func rightClickAsksAllowForegroundAndApprovalSwitchesToForegroundForRestOfTask() async {
        let displayBtn = UIElement(id: 1, role: "AXButton", label: "Display",
                                   frame: CGRect(x: 480, y: 480, width: 40, height: 40),
                                   actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [
                Step(kind: .rightClick, target: "the display", doneWhen: "context menu open"),
                Step(kind: .click, target: "the Copy button", doneWhen: "copied"),
            ])]
        )
        rig.fgAx.elements.set([displayBtn])
        rig.guardian.foregroundAnswers.set([true])

        let outcome = await rig.run("in Calculator copy the display")
        #expect(outcome == .done("Done."))
        #expect(rig.guardian.foregroundAsks.get().count == 1)
        #expect(rig.guardian.foregroundAsks.get()[0].app == "Calculator")
        #expect(rig.guardian.foregroundAsks.get()[0].reason == BackgroundPolicy.Reason.rightClick)
        #expect(rig.stage.broughtForward.get() == [calcWindow])
        #expect(rig.venues == [.background(calcWindow), .foreground])
        #expect(rig.bgHands.actions.get().isEmpty, "right-click never ran in background")
        // Both the right-click AND the subsequent click ran in foreground.
        #expect(rig.fgHands.actions.get().count == 2)
        if case .click(_, let button, 1) = rig.fgHands.actions.get()[0] {
            #expect(button == .right)
        } else {
            Issue.record("expected foreground right-click, got \(rig.fgHands.actions.get())")
        }
    }

    /// A page would open over the user's windows, so a task behind them asks first.
    @Test func aPageTheBrainOpensAsksBeforeItComesInFront() async {
        for allowed in [true, false] {
            let rig = BackgroundRig(reflexes: ScriptedReflexes { _, observation, _ in .done(observation) },
                                    plans: [Plan(steps: [Step(kind: .mac, text: "open https://example.com")])])
            rig.guardian.foregroundAnswers.set([allowed])
            _ = await rig.run("in Calculator compute the total and open example.com")
            #expect(rig.guardian.foregroundAsks.get().map(\.reason) == [BackgroundPolicy.Reason.openApp])
            #expect(rig.mac.specs == (allowed ? ["open https://example.com"] : []))
        }
    }

    @Test func handsThrowingNeedsForegroundAsksAllowForegroundAndSwitchesOnApprove() async {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let fgKey7 = UIElement(id: 7, role: "AXButton", label: "7",
                               frame: CGRect(x: 480, y: 480, width: 40, height: 40),
                               actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Pressed 7.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 is shown")])]
        )
        rig.bgAx.elements.set([key7])
        rig.fgAx.elements.set([fgKey7])
        rig.bgHands.errors.set([NeedsForeground(reason: "view refused first mouse")])
        rig.guardian.foregroundAnswers.set([true])

        let outcome = await rig.run("in Calculator press 7")
        #expect(outcome == .done("Pressed 7."))
        #expect(rig.guardian.foregroundAsks.get().count == 1)
        #expect(rig.guardian.foregroundAsks.get()[0].reason == "view refused first mouse")
        #expect(rig.stage.broughtForward.get() == [calcWindow])
        #expect(rig.venues == [.background(calcWindow), .foreground])
        #expect(rig.fgHands.actions.get().count == 1)
    }

    /// The app took the keyboard during a step (`FocusStolen`): the step may have landed, so it is neither tried again nor
    /// asked about, and the user reads what happened as it is.
    @Test func anErrorThatEndsTheTaskShowsItsOwnMessageAndNothingIsTriedAgain() async {
        struct KeyboardTaken: TaskEnding {
            var endingMessage: String { "Calculator took your keyboard. The task stopped there." }
        }
        let key7 = UIElement(id: 7, role: "AXButton", label: "7", frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(reflexes: clickAndDoneReflexes(), plans: [
            Plan(steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 is shown")]),
            Plan(steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 is shown")]),
        ])
        rig.bgAx.elements.set([key7])
        rig.bgHands.errors.set([KeyboardTaken()])
        #expect(await rig.run("in Calculator press 7") == .failed("Calculator took your keyboard. The task stopped there."))
        #expect(rig.bgHands.actions.get().count == 1)
        #expect(rig.guardian.foregroundAsks.get().isEmpty)
        #expect(rig.brain.requests.get().count == 1)
    }

    /// The class is asked for with the window: one that shows nothing readable stays in front.
    @Test func anAppWhoseWindowShowsNothingReadableStaysInFront() async {
        let rig = BackgroundRig(reflexes: clickAndDoneReflexes(), plans: [Plan(reply: "Done.", steps: [])])
        rig.stage.windowClasses.set([calcWindow.windowID: .opaque])
        _ = await rig.run("in Calculator press 7")
        #expect(rig.venues == [.foreground])
    }

    @Test func declineAllowForegroundReplansOnceWithAlternativeAndSucceedsInBackground() async {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                // Turn 1: right-click -> needs foreground -> user declines.
                Plan(steps: [Step(kind: .rightClick, target: "the display")]),
                // Turn 2 (re-plan): background-capable AX button click -> succeeds in background!
                Plan(reply: "Used button.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")]),
            ]
        )
        rig.bgAx.elements.set([key7])
        rig.guardian.foregroundAnswers.set([false])

        let outcome = await rig.run("in Calculator press 7")
        #expect(outcome == .done("Used button."))
        #expect(rig.stage.broughtForward.get().isEmpty, "must never bring app forward when declined")
        #expect(rig.fgHands.actions.get().isEmpty)
        #expect(rig.venues == [.background(calcWindow)])
        #expect(rig.brain.requests.get().count == 2)
        let replanReason = rig.brain.requests.get()[1].replanReason ?? ""
        #expect(replanReason.contains("user declined bringing Calculator to the front: \(BackgroundPolicy.Reason.rightClick); try a background-capable alternative"))
    }

    @Test func declineAllowForegroundReplansOnceThenFailsCleanlyWithoutSecondAsk() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .rightClick, target: "the display")]),
                // Re-plan tries right-click again (same reason): must fail cleanly with NO second ask!
                Plan(steps: [Step(kind: .rightClick, target: "the display")]),
            ]
        )
        rig.guardian.foregroundAnswers.set([false])

        let outcome = await rig.run("in Calculator open context menu")
        #expect(outcome == .failed("That needs Calculator in front."))
        #expect(rig.guardian.foregroundAsks.get().count == 1, "must not ask a second time for the same declined reason")
        #expect(rig.stage.broughtForward.get().isEmpty, "must never bring app forward without OK")
        #expect(rig.brain.requests.get().count == 2, "re-plans once after decline, then fails")
        #expect(rig.fgHands.actions.get().isEmpty)
    }

    @Test func declineSecondDifferentForegroundReasonFailsWithoutSecondReplan() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .rightClick, target: "the display")]),
                // Re-plan tries a different foreground-only step (double-click), which is also declined.
                Plan(steps: [Step(kind: .doubleClick, target: "the display")]),
                // Must NEVER reach turn 3!
                Plan(reply: "Should not run.", steps: []),
            ]
        )
        rig.guardian.foregroundAnswers.set([false, false])

        let outcome = await rig.run("in Calculator inspect display")
        #expect(outcome == .failed("That needs Calculator in front."))
        #expect(rig.brain.requests.get().count == 2, "re-plans at most once on foreground decline")
        #expect(rig.stage.broughtForward.get().isEmpty)
    }

    @Test func defaultActionGuardNeverSilentlySwitchesToForeground() async {
        let defaultGuard = DefaultForegroundGuard()
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .rightClick, target: "the display")]),
                Plan(steps: [Step(kind: .rightClick, target: "the display")]),
            ],
            guardian: defaultGuard
        )

        let outcome = await rig.run("in Calculator right click display")
        #expect(outcome == .failed("That needs Calculator in front."))
        #expect(rig.stage.broughtForward.get().isEmpty, "default allowForeground is false; never silent switch")
        #expect(rig.venues == [.background(calcWindow)])
    }

    // MARK: 4. OutcomeUnknown -> NEVER fires again, re-plans with "fired, outcome unknown"

    @Test func outcomeUnknownNeverFiresTwiceAndReplansWithReason() async {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")]),
                Plan(reply: "Confirmed.", steps: [Step(kind: .wait, doneWhen: "7 shows")]),
            ]
        )
        rig.bgAx.elements.set([key7])
        rig.bgHands.errors.set([OutcomeUnknown(technique: .axMenuItem)])

        let outcome = await rig.run("in Calculator press 7")
        #expect(outcome == .done("Confirmed."))
        #expect(rig.bgHands.actions.get().count == 1, "OutcomeUnknown must NEVER fire or re-fire the step a second time")
        #expect(rig.stage.broughtForward.get().isEmpty, "OutcomeUnknown never moves to front")
        #expect(rig.brain.requests.get().count == 2)
        let reason = rig.brain.requests.get()[1].replanReason ?? ""
        #expect(reason.contains("fired, outcome unknown"), "replan reason was: \(reason)")
    }

    // MARK: 5. Risky background step -> emits .preview crop BEFORE Guard, explicit mode only

    @Test func riskyBackgroundStepEmitsPreviewCropBeforeGuardAndForcesExplicitMode() async {
        let deleteBtn = UIElement(id: 9, role: "AXButton", label: "Delete",
                                  frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                                  actions: ["AXPress"], ownerBundleID: notesApp.bundleID)
        let previewSeenAtConfirm = Locked(0)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(risk: 0.9),
            plans: [Plan(reply: "Deleted.", steps: [Step(kind: .click, target: "the Delete button", doneWhen: "deleted", risky: true)])],
            configure: {
                // Even with countdown configured, background reviews MUST be explicit!
                $0.approval = .countdown(seconds: 3)
            }
        )
        rig.bgAx.front.set(notesApp)
        rig.bgAx.elements.set([deleteBtn])
        rig.bgEyes.app.set(notesApp)
        let events = rig.events
        rig.guardian.onConfirm.set { _, _ in
            // Allow stream delivery tick check directly against cropRegions count; also inspect events order below.
            previewSeenAtConfirm.set(events.get().filter { if case .preview = $0 { true } else { false } }.count)
        }

        let outcome = await rig.run("in Notes delete the draft")
        #expect(outcome == .done("Deleted."))
        #expect(rig.guardian.confirmModes.get() == [.explicit], "risky background step must always be explicit, never countdown")
        #expect(rig.bgEyes.cropRegions.get().count == 1, "cropped around target in the background window")
        let cropRegion = rig.bgEyes.cropRegions.get()[0]
        #expect(cropRegion.contains(deleteBtn.frame.center))
        #expect(rig.previews.count == 1)
        #expect(rig.previews[0].image == rig.bgEyes.cropImage.get())

        // Verify `.preview` event was emitted strictly BEFORE `.confirm` in the event stream!
        let allEvents = rig.events.get()
        let previewIndex = allEvents.firstIndex { if case .preview = $0 { true } else { false } }
        let confirmIndex = allEvents.firstIndex { if case .confirm = $0 { true } else { false } }
        #expect(previewIndex != nil && confirmIndex != nil)
        if let p = previewIndex, let c = confirmIndex {
            #expect(p < c, "preview crop must be emitted before confirm")
        }
    }

    // MARK: 6. Brain background hints

    @Test func brainReceivesBackgroundHintsOnlyInBackgroundVenue() async {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])]
        )
        rig.bgAx.elements.set([key7])

        _ = await rig.run("in Calculator compute 12 times 7")
        let request = try! #require(rig.brain.requests.get().first)
        #expect(request.venue == .background(calcWindow))

        let prompt = BrainPrompt.user(for: request, screenshotAttached: true)
        #expect(prompt.contains("Background mode (window \(calcWindow.windowID) of Calculator (com.apple.calculator))"))
        #expect(prompt.contains("behind the user's work"))
        #expect(prompt.contains("Menu > Item"))
        #expect(prompt.contains("drags"))
        #expect(prompt.contains("right-clicks"))
        #expect(prompt.contains("opening menus"))
        #expect(prompt.contains("document menu commands"))
        #expect(prompt.contains("Prefer Accessibility-friendly clicks"))

        let followUp = BrainPrompt.followUp(for: request, newHistory: [], heard: nil, taskChanged: false,
                                            screenshotAttached: true)
        #expect(followUp.contains("Background mode (window \(calcWindow.windowID) of Calculator"))

        // Foreground request carries NO background hints.
        let fgPrompt = BrainPrompt.user(for: BrainRequest(task: "click OK", venue: .foreground), screenshotAttached: true)
        #expect(!fgPrompt.contains("Background mode"))
        let fgFollowUp = BrainPrompt.followUp(for: BrainRequest(task: "click OK", venue: .foreground),
                                              newHistory: [], heard: nil, taskChanged: false, screenshotAttached: true)
        #expect(!fgFollowUp.contains("Background mode"))
    }

    // MARK: 7. Venue guardrails: sensitive, user-frontmost, "this", game, teach, alwaysInFrontApps, not running

    @Test func sensitiveAppStaysForegroundWithExplicitGuard() async {
        let btn = UIElement(id: 1, role: "AXButton", label: "Run",
                            frame: CGRect(x: 480, y: 480, width: 40, height: 40),
                            actions: ["AXPress"], ownerBundleID: terminalApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the Run button", doneWhen: "ran")])],
            configure: { $0.approval = .countdown(seconds: 3) }
        )
        rig.fgAx.front.set(terminalApp)
        rig.fgEyes.app.set(terminalApp)
        rig.fgAx.elements.set([btn])

        let outcome = await rig.run("in Terminal run tests")
        #expect(outcome == .done("Done."))
        #expect(rig.venues == [.foreground], "sensitive app must never run in background")
        #expect(rig.bgHands.actions.get().isEmpty)
        #expect(rig.guardian.confirmModes.get() == [.explicit], "sensitive app still requires explicit OK")
    }

    @Test func userFrontmostAppStaysForeground() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])]
        )
        // Calculator IS in stage.userPIDs() (user is currently in Calculator!).
        rig.stage.userPIDList.set([calcApp.pid])
        rig.fgAx.front.set(calcApp)
        rig.fgEyes.app.set(calcApp)
        rig.fgAx.elements.set([button(1, "7", CGRect(x: 480, y: 480, width: 40, height: 40))])

        let outcome = await rig.run("in Calculator compute 12 times 7")
        #expect(outcome == .done("Done."))
        #expect(rig.venues == [.foreground], "app in stage.userPIDs() must stay foreground")
        #expect(rig.bgHands.actions.get().isEmpty)
        #expect(rig.fgHands.actions.get().count == 1)
    }

    @Test func requestAboutThisStaysForeground() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the Send button", doneWhen: "sent")])]
        )
        rig.fgAx.elements.set([button(1, "OK", CGRect(x: 480, y: 480, width: 40, height: 40))])

        let outcome = await rig.run("reply to this email in Mail")
        #expect(outcome == .done("Done."))
        #expect(rig.venues == [.foreground], "a request about 'this' refers to the user's screen and stays foreground")
        #expect(rig.bgHands.actions.get().isEmpty)
    }

    @Test func teachModeStaysForeground() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Here.", steps: [Step(kind: .point, target: "the 7 key", text: "7")])]
        )
        rig.fgAx.elements.set([button(1, "7", CGRect(x: 480, y: 480, width: 40, height: 40))])

        let outcome = await rig.run("show me how to compute in Calculator")
        #expect(outcome == .done("Here."))
        #expect(rig.venues == [.foreground], "teach mode always stays foreground")
        #expect(rig.bgHands.actions.get().isEmpty)
    }

    @Test func gameAndUnmeasuredAppsStayForeground() async {
        for (request, label) in [("in ChessGame start a match", "game"), ("in Google Chrome search swift", "unmeasured chromium")] {
            let rig = BackgroundRig(
                reflexes: clickAndDoneReflexes(),
                plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the button", doneWhen: "done")])]
            )
            rig.fgAx.elements.set([button(1, "button", CGRect(x: 480, y: 480, width: 40, height: 40))])
            let outcome = await rig.run(request)
            #expect(outcome == .done("Done."), "\(label)")
            #expect(rig.venues == [.foreground], "\(label) must stay foreground")
            #expect(rig.bgHands.actions.get().isEmpty, "\(label)")
        }
    }

    @Test func alwaysInFrontAppsStayForeground() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])],
            configure: { $0.alwaysInFrontApps = ["com.apple.calculator"] }
        )
        rig.fgAx.elements.set([button(1, "7", CGRect(x: 480, y: 480, width: 40, height: 40))])

        let outcome = await rig.run("in Calculator compute 12 times 7")
        #expect(outcome == .done("Done."))
        #expect(rig.venues == [.foreground], "apps in alwaysInFrontApps must stay foreground")
        #expect(rig.bgHands.actions.get().isEmpty)
    }

    // MARK: 8. Target window closed / minimized / brought to front by user

    @Test func targetWindowClosedFailsCleanly() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(steps: [Step(kind: .click, target: "the 7 key")])]
        )
        rig.bgEyes.failure.set(.refused("Calculator's window closed."))

        let outcome = await rig.run("in Calculator compute 12 times 7")
        #expect(outcome == .failed("Calculator's window closed."))
        #expect(rig.stage.broughtForward.get().isEmpty)
    }

    @Test func targetWindowMinimizedAsksAllowForeground() async {
        let fgBtn = button(1, "7", CGRect(x: 480, y: 480, width: 40, height: 40))
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])]
        )
        rig.fgAx.elements.set([fgBtn])
        // First observe (for Brain) returns nil on minimized, then locate's observe throws minimized -> asks allowForeground!
        rig.bgEyes.failure.set(.refused("Calculator's window is minimized."))
        rig.guardian.foregroundAnswers.set([true])

        let outcome = await rig.run("in Calculator compute 12 times 7")
        #expect(outcome == .done("Done."))
        #expect(rig.guardian.foregroundAsks.get().count == 1)
        #expect(rig.guardian.foregroundAsks.get()[0].reason.contains("minimized"))
        #expect(rig.stage.broughtForward.get() == [calcWindow])
        #expect(rig.venues == [.background(calcWindow), .foreground])
    }

    @Test func targetBroughtToFrontByUserPausesAndResumesInForeground() async throws {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let fgKey7 = UIElement(id: 7, role: "AXButton", label: "7",
                               frame: CGRect(x: 480, y: 480, width: 40, height: 40),
                               actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let stageBox = Locked<FakeStage?>(nil)
        let movedFrontOnce = Locked(false)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                // Right as the background locate finishes (before fire), the user brings Calculator to front!
                if obs.frame.displayFrame == bgWindowFrame,
                   movedFrontOnce.mutate({ done -> Bool in defer { done = true }; return !done }) {
                    stageBox.get()?.userPIDList.set([calcApp.pid])
                }
                return .found(obs, x: 0.5, y: 0.5, done: ask.doneWhen != nil ? 0.1 : nil)
            }
            return .done(obs)
        }
        let rig = BackgroundRig(
            reflexes: reflexes,
            plans: [Plan(reply: "Pressed 7.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])]
        )
        stageBox.set(rig.stage)
        rig.fgAx.elements.set([fgKey7])
        rig.fgAx.front.set(calcApp)
        rig.fgEyes.app.set(calcApp)
        rig.bgAx.elements.set([key7])

        let runTask = Task { await rig.run("in Calculator press 7") }
        // Wait for the Pilot to pause when it detects Calculator is now in userPIDs before firing.
        let paused = await Starved.eventually {
            rig.events.get().contains(.state(.paused))
        }
        try #require(paused, "Pilot should pause when user brings target to front")
        #expect(rig.bgHands.actions.get().isEmpty, "must never fire background action once user is in the target app")
        #expect(rig.stage.broughtForward.get().isEmpty, "user brought it forward; stage.bringForward is not called")

        // User resumes -> runs the rest of the task in foreground!
        await rig.pilot.resume()
        let outcome = await runTask.value
        #expect(outcome == .done("Pressed 7."))
        #expect(rig.venues == [.background(calcWindow), .foreground])
        #expect(rig.bgHands.actions.get().isEmpty)
        #expect(rig.fgHands.actions.get().count == 1)
    }

    // MARK: 9. Redundant leading open_app for target app & webKit AXPress without posted-click refire

    @Test func redundantOpenAppForBackgroundTargetDoesNotBringForward() async {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(reply: "Done.", steps: [
                Step(kind: .openApp, app: "Calculator"),
                Step(kind: .click, target: "the 7 key", doneWhen: "7 shows"),
            ])]
        )
        rig.bgAx.elements.set([key7])

        let outcome = await rig.run("open Calculator and compute 12 times 7")
        #expect(outcome == .done("Done."))
        #expect(rig.venues == [.background(calcWindow)])
        #expect(rig.stage.broughtForward.get().isEmpty)
        #expect(rig.bgHands.actions.get() == [.press(key7, clickIfFails: false)])
    }

    @Test func safariWebButtonUsesAXPressWithoutPostedClickRefire() async {
        let webBtn = UIElement(id: 1, role: "AXButton", label: "Submit",
                               frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                               actions: ["AXPress"], inWebArea: true, ownerBundleID: safariApp.bundleID)
        // Done never flips to true -> verify times out; native would refire posted click, webKit MUST NOT!
        let rig = BackgroundRig(
            reflexes: ScriptedReflexes { ask, obs, _ in
                ask.target != nil ? .found(obs, x: 0.5, y: 0.5, done: 0.1) : .done(obs, 0.1)
            },
            plans: [
                Plan(steps: [Step(kind: .click, target: "the Submit button", doneWhen: "submitted")]),
                Plan(reply: "Stopped.", steps: []),
            ],
            configure: { $0.maxReplans = 1 }
        )
        rig.bgAx.front.set(safariApp)
        rig.bgAx.elements.set([webBtn])
        rig.bgEyes.app.set(safariApp)

        _ = await rig.run("in Safari click Submit")
        #expect(rig.venues == [.background(safariWindow)])
        #expect(rig.bgHands.actions.get() == [.press(webBtn, clickIfFails: false)],
                "Safari web buttons use AXPress and never re-fire a posted mouse click")
    }

    // MARK: 10. Grammar.namedApp & Router-sourced app selection

    @Test func grammarNamedAppExtractsAppAndRejectsThisTeachAndBareOpen() {
        let apps = ["Calculator", "Notes", "Safari", "Safari Technology Preview", "Google Chrome", "Preview", "Mail"]
        #expect(Grammar.namedApp(in: "in Calculator compute 12 times 7", apps: apps) == "Calculator")
        #expect(Grammar.namedApp(in: "Hey Superdive, in Calculator, compute 12 times 7 please", apps: apps) == "Calculator")
        #expect(Grammar.namedApp(in: "think hard: in Calculator compute 12 times 7", apps: apps) == "Calculator")
        #expect(Grammar.namedApp(in: "compute 12 times 7 in Calculator", apps: apps) == "Calculator")
        #expect(Grammar.namedApp(in: "open Calculator and compute 12 times 7", apps: apps) == "Calculator")
        #expect(Grammar.namedApp(in: "use Calculator to compute 12 times 7", apps: apps) == "Calculator")
        #expect(Grammar.namedApp(in: "in Safari Technology Preview open apple.com", apps: apps) == "Safari Technology Preview")
        #expect(Grammar.namedApp(in: "in the Preview app rotate left", apps: apps) == "Preview")
        #expect(Grammar.namedApp(in: "write \"in Calculator\" in Notes", apps: apps) == "Notes")
        // Negative cases: must stay foreground.
        #expect(Grammar.namedApp(in: "open Calculator", apps: apps) == nil)
        #expect(Grammar.namedApp(in: "type in Calculator", apps: apps) == nil)
        #expect(Grammar.namedApp(in: "click this button", apps: apps) == nil)
        #expect(Grammar.namedApp(in: "reply to this in Mail", apps: apps) == nil)
        #expect(Grammar.namedApp(in: "where is the 7 key in Calculator", apps: apps) == nil)
        #expect(Grammar.namedApp(in: "show me how to compute in Calculator", apps: apps) == nil)
        #expect(Grammar.namedApp(in: "click the button in the preview", apps: apps) == nil)
    }

    @Test func routerAppChoiceEntersBackgroundWhenGrammarFindsNoApp() async {
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        let reflexes = clickAndDoneReflexes()
        reflexes.routeResult.set(Route(intent: .task, probability: 0.95, confidence: 0.95,
                                       app: "Calculator", appProbability: 0.95, single: 0.1))
        let rig = BackgroundRig(
            reflexes: reflexes,
            plans: [Plan(reply: "84.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "84 shows")])]
        )
        rig.bgAx.elements.set([key7])

        let outcome = await rig.run("multiply 12 by 7")
        #expect(outcome == .done("84."))
        #expect(rig.venues == [.foreground, .background(calcWindow)])
        #expect(rig.bgHands.actions.get() == [.press(key7, clickIfFails: false)])
        #expect(rig.stage.broughtForward.get().isEmpty)
    }

    // MARK: 11. Additional edge cases (Pilot.init override, Policy-blocked keys/controls, bringForward false, risky key preview)

    @Test func pilotInitBackgroundModeOverrideEnablesBackgroundVenue() async {
        let fgEyes = FakeEyes(), fgAx = FakeAccessibility(), fgHands = RecordingHands()
        let bgEyes = BackgroundEyes(), bgAx = FakeAccessibility(), bgHands = BackgroundScriptedHands()
        bgAx.front.set(calcApp)
        bgAx.windowFrame.set(bgWindowFrame)
        let key7 = UIElement(id: 7, role: "AXButton", label: "7",
                             frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                             actions: ["AXPress"], ownerBundleID: calcApp.bundleID)
        bgAx.elements.set([key7])
        let stage = FakeStage(
            fgPorts: VenuePorts(eyes: fgEyes, accessibility: fgAx, hands: fgHands),
            bgPorts: VenuePorts(eyes: bgEyes, accessibility: bgAx, hands: bgHands)
        )
        let pilot = Pilot(
            ports: PilotPorts(eyes: fgEyes, accessibility: fgAx, reflexes: clickAndDoneReflexes(),
                              brain: ScriptedBrain([Plan(reply: "Done.", steps: [Step(kind: .click, target: "the 7 key", doneWhen: "7 shows")])]),
                              hands: fgHands, guardian: BackgroundGuard(), apps: BackgroundApps(), stage: stage),
            backgroundMode: true
        )
        #expect(await pilot.settings.backgroundMode == true)
        let outcome = await pilot.run("in Calculator press 7")
        #expect(outcome == .done("Done."))
        #expect(bgHands.actions.get() == [.press(key7, clickIfFails: false)])
        #expect(fgHands.actions.get().isEmpty)
    }

    @Test func backgroundPolicyBlocksDocumentCommandsPopUpsAndTitleBarControls() async {
        // 1. Document shortcut (cmd+z) in background asks allowForeground.
        let field = UIElement(id: 1, role: "AXTextField", label: "Note",
                              frame: CGRect(x: 240, y: 200, width: 200, height: 30),
                              ownerBundleID: notesApp.bundleID)
        let undoRig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .key, keys: "cmd+z")]),
                Plan(steps: [Step(kind: .key, keys: "cmd+z")]),
            ]
        )
        undoRig.bgAx.front.set(notesApp)
        undoRig.bgAx.focused.set(field)
        undoRig.bgEyes.app.set(notesApp)
        undoRig.guardian.foregroundAnswers.set([false])
        #expect(await undoRig.run("in Notes undo") == .failed("That needs Notes in front."))
        #expect(undoRig.guardian.foregroundAsks.get().first?.reason == BackgroundPolicy.Reason.documentCommand)
        #expect(undoRig.bgHands.actions.get().isEmpty)

        // 2. Pop-up button (menu-opening role) in background asks allowForeground.
        let popUp = UIElement(id: 2, role: "AXPopUpButton", label: "Font",
                              frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                              actions: ["AXPress"], ownerBundleID: notesApp.bundleID)
        let popUpRig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .click, target: "the Font menu")]),
                Plan(steps: [Step(kind: .click, target: "the Font menu")]),
            ]
        )
        popUpRig.bgAx.front.set(notesApp)
        popUpRig.bgAx.elements.set([popUp])
        popUpRig.bgEyes.app.set(notesApp)
        popUpRig.guardian.foregroundAnswers.set([false])
        #expect(await popUpRig.run("in Notes change font") == .failed("That needs Notes in front."))
        #expect(popUpRig.guardian.foregroundAsks.get().first?.reason == BackgroundPolicy.Reason.opensMenu)
        #expect(popUpRig.bgHands.actions.get().isEmpty)

        // 3. Title-bar close button asks allowForeground.
        let closeBtn = UIElement(id: 3, role: "AXButton", subrole: "AXCloseButton", label: "close",
                                 frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                                 actions: ["AXPress"], ownerBundleID: notesApp.bundleID)
        let closeRig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [
                Plan(steps: [Step(kind: .click, target: "the close button")]),
                Plan(steps: [Step(kind: .click, target: "the close button")]),
            ]
        )
        closeRig.bgAx.front.set(notesApp)
        closeRig.bgAx.elements.set([closeBtn])
        closeRig.bgEyes.app.set(notesApp)
        closeRig.guardian.foregroundAnswers.set([false])
        #expect(await closeRig.run("in Notes close the window") == .failed("That needs Notes in front."))
        #expect(closeRig.guardian.foregroundAsks.get().first?.reason == BackgroundPolicy.Reason.windowCommand)
        #expect(closeRig.bgHands.actions.get().isEmpty)
    }

    @Test func bringForwardFailureFailsCleanlyWithoutSwitchingVenue() async {
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(),
            plans: [Plan(steps: [Step(kind: .rightClick, target: "the display")])]
        )
        rig.guardian.foregroundAnswers.set([true])
        rig.stage.bringForwardResult.set(false)

        let outcome = await rig.run("in Calculator right click display")
        #expect(outcome == .failed("Calculator didn't come to the front."))
        #expect(rig.stage.broughtForward.get() == [calcWindow])
        #expect(rig.venues == [.background(calcWindow)], "must not switch to .foreground when bringForward fails")
        #expect(rig.fgHands.actions.get().isEmpty)
    }

    @Test func riskyKeyStepInBackgroundEmitsPreviewCropAndExplicitGuard() async {
        let composer = UIElement(id: 1, role: "AXTextArea", label: "Message",
                                 frame: CGRect(x: 240, y: 200, width: 220, height: 120),
                                 ownerBundleID: mailApp.bundleID)
        let rig = BackgroundRig(
            reflexes: ScriptedReflexes { _, obs, _ in .done(obs) },
            plans: [Plan(reply: "Sent.", steps: [Step(kind: .key, keys: "return", doneWhen: "sent")])],
            configure: { $0.approval = .countdown(seconds: 3) }
        )
        rig.bgAx.front.set(mailApp)
        rig.bgAx.focused.set(composer)
        rig.bgEyes.app.set(mailApp)

        let outcome = await rig.run("in Mail send the reply")
        #expect(outcome == .done("Sent."))
        #expect(rig.guardian.confirmModes.get() == [.explicit])
        #expect(rig.previews.count == 1)
        let allEvents = rig.events.get()
        let previewIndex = allEvents.firstIndex { if case .preview = $0 { true } else { false } }
        let confirmIndex = allEvents.firstIndex { if case .confirm = $0 { true } else { false } }
        #expect(previewIndex != nil && confirmIndex != nil && previewIndex! < confirmIndex!)
    }

    @Test func outcomeUnknownOnRiskyStepMarksRiskyAsFired() async {
        let sendBtn = UIElement(id: 5, role: "AXButton", label: "Send",
                                frame: CGRect(x: 340, y: 310, width: 40, height: 40),
                                actions: ["AXPress"], ownerBundleID: mailApp.bundleID)
        let rig = BackgroundRig(
            reflexes: clickAndDoneReflexes(risk: 0.95),
            plans: [
                Plan(steps: [Step(kind: .click, target: "the Send button", doneWhen: "sent", risky: true)]),
                // Re-plan tries another risky step which user declines -> must say "Stopped.", NOT "Nothing sent."!
                Plan(steps: [Step(kind: .click, target: "the Send button", doneWhen: "sent", risky: true)]),
            ]
        )
        rig.bgAx.front.set(mailApp)
        rig.bgAx.elements.set([sendBtn])
        rig.bgEyes.app.set(mailApp)
        rig.bgHands.errors.set([OutcomeUnknown(technique: .axPress)])
        let confirmCount = Locked(0)
        rig.guardian.onConfirm.set { _, _ in
            let n = confirmCount.mutate { count -> Int in count += 1; return count }
            if n == 2 { rig.guardian.confirmAnswer.set(false) }
        }
        // On the first confirm, allow; on the second (after OutcomeUnknown replan), decline!
        let outcome = await rig.run("in Mail send message")
        #expect(rig.bgHands.actions.get().count == 1, "Send was fired once and never repeated")
        #expect(outcome == .stopped("Stopped."), "after risky OutcomeUnknown, stopped must NOT say 'Nothing sent.'")
    }
}
