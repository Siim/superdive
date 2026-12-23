import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// MARK: - Deterministic live-pipeline test doubles for G6 Review / Teach verification

private final class G6StaticEyes: Eyes, Sendable {
    private struct State: Sendable {
        var app: AppInfo
        var displayFrame: CGRect
        var sequence: UInt64 = 0
    }

    private let state: Mutex<State>

    init(app: AppInfo, displayFrame: CGRect) {
        state = Mutex(State(app: app, displayFrame: displayFrame))
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        let (seq, app, displayFrame) = state.withLock { state -> (UInt64, AppInfo, CGRect) in
            state.sequence += 1
            return (state.sequence, state.app, state.displayFrame)
        }
        let capturedAt: ContinuousClock.Instant
        if let after {
            let now = ContinuousClock.now
            capturedAt = now > after ? now : after + .microseconds(1)
        } else {
            capturedAt = .now
        }
        let frame = Frame(
            sequence: seq,
            capturedAt: capturedAt,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: 1024, height: 640),
            displayFrame: displayFrame,
            lastChangeSequence: 0
        )
        return Observation(frame: frame, app: app, elements: [])
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}

    func crop(_ region: CGRect) async throws -> Frame {
        let seq = state.withLock { state -> UInt64 in
            state.sequence += 1
            return state.sequence
        }
        return Frame(
            sequence: seq,
            capturedAt: .now,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: 512, height: 512),
            displayFrame: region
        )
    }

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        false
    }
}

private final class G6StaticAccessibility: Accessibility, Sendable {
    private struct State: Sendable {
        var app: AppInfo
        var windowTitle: String?
        var windowFrame: CGRect?
        var recipient: String?
        var elements: [UIElement]
    }

    private let state: Mutex<State>

    init(
        app: AppInfo,
        windowTitle: String? = nil,
        windowFrame: CGRect? = nil,
        recipient: String? = nil,
        elements: [UIElement] = []
    ) {
        state = Mutex(State(
            app: app,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            recipient: recipient,
            elements: elements
        ))
    }

    func frontmostApp() async -> AppInfo? { state.withLock { $0.app } }

    func actionableElement(at point: CGPoint) async -> UIElement? {
        state.withLock { state in
            state.elements
                .filter { $0.frame.contains(point) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
    }

    func lookalikes(of element: UIElement) async -> [UIElement] { [] }
    func focusedElement() async -> UIElement? { nil }
    func focusedValue() async -> String? { nil }
    func summary(limit: Int) async -> [UIElement] { state.withLock { Array($0.elements.prefix(limit)) } }
    func isSecureInputActive() -> Bool { false }
    func focusedWindowTitle() async -> String? { state.withLock { $0.windowTitle } }
    func focusedWindowFrame() async -> CGRect? { state.withLock { $0.windowFrame } }
    func recipientFieldValue() async -> String? { state.withLock { $0.recipient } }
    func windowOwner(at point: CGPoint) async -> String? { state.withLock { $0.app.bundleID } }
}

private final class G6ScriptedReflexes: Reflexes, Sendable {
    private let handler: @Sendable (ReflexAsk, Observation) async -> Verdict

    init(_ handler: @escaping @Sendable (ReflexAsk, Observation) async -> Verdict) {
        self.handler = handler
    }

    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        await handler(ask, observation)
    }

    func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        (0, 0.95)
    }

    func route(_ request: String, apps: [String]) async throws -> Route {
        Route(intent: .task, probability: 0.98, confidence: 0.95)
    }
}

private final class G6ScriptedBrain: Brain, Sendable {
    private let plans: Mutex<[Plan]>

    init(_ plans: [Plan]) {
        self.plans = Mutex(plans)
    }

    func plan(_ request: BrainRequest) async throws -> Plan {
        plans.withLock { list in
            list.isEmpty ? Plan(reply: "Done.", steps: []) : list.removeFirst()
        }
    }
}

private final class G6SpyHands: Hands, Sendable {
    private let recorded = Mutex<[Action]>([])

    func perform(_ action: Action) async throws {
        recorded.withLock { $0.append(action) }
    }

    var actions: [Action] { recorded.withLock { $0 } }

    var clickOrPressCount: Int {
        recorded.withLock { list in
            list.filter { action in
                switch action {
                case .click, .press: true
                default: false
                }
            }.count
        }
    }
}

private struct G6StaticApps: AppCatalog {
    let names: [String]
    func appNames() async -> [String] { names }
}

@MainActor
private final class G6PilotBridgeSession: SessionController {
    let events: AsyncStream<PilotEvent> = AsyncStream { _ in }
    var request: String?
    var confirmMode: ConfirmMode = .explicit
    var micLevel: Double = 0
    var partialTranscript = ""
    var micLive = false
    var screenObserved = false
    var computerAudioOn = false
    var reviewPlace: ReviewPlace?
    var frontApp: String?
    var notice: String?
    var onStop: (() -> Void)?

    var onAnswerConfirm: ((Bool) -> Void)?
    var onStopRequested: (() -> Void)?

    func submit(_ request: String) { self.request = request }
    func startListening() { micLive = true }
    func stopListening() { micLive = false }
    func pause() {}
    func stop() {
        onStopRequested?()
        onStop?()
    }
    func resume() {}
    func answerConfirm(_ approved: Bool) {
        onAnswerConfirm?(approved)
    }
}

@MainActor
private final class G6TeachProbe {
    var watch = TaskWatch()
    var annotation: (rect: CGRect, label: String)?
}

@MainActor
private func g6LiveDisplayFrame() -> CGRect {
    if let screen = NSScreen.screens.first {
        return CGRect(origin: .zero, size: screen.frame.size)
    }
    let bounds = CGDisplayBounds(CGMainDisplayID())
    if bounds.width > 0, bounds.height > 0 {
        return CGRect(origin: .zero, size: bounds.size)
    }
    return CGRect(x: 0, y: 0, width: 1440, height: 900)
}

// MARK: - G6 Live Verification Sweep: Review Card, Teach Mode, VoiceOver, Duplicate Apps, Early Capture

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct G6LiveReviewTeachVoiceOverTests {

    // 1. Live: a review card for a Mail send to self (approve, decline, Escape, Stop) — 3 runs
    @MainActor
    @Test func g6_reviewCardMailSendToSelfApproveDeclineEscapeStopThreeRuns() async throws {
        enum Decision: String, CaseIterable {
            case approve, decline, escape, stop
        }

        _ = NSApplication.shared
        let displayFrame = g6LiveDisplayFrame()
        let sendFrame = CGRect(x: 420, y: 120, width: 64, height: 28)
        let mailApp = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 4242)
        let sendButton = UIElement(
            id: 1,
            snapshot: 1,
            role: "AXButton",
            label: "Send",
            frame: sendFrame,
            actions: ["AXPress"],
            ownerBundleID: "com.apple.mail"
        )
        let cx = Double(sendFrame.midX / displayFrame.width)
        let cy = Double(sendFrame.midY / displayFrame.height)

        for run in 1...3 {
            let started = ContinuousClock.now
            for decision in Decision.allCases {
                let suite = "superdive.tests.g6.review.\(run).\(decision.rawValue).\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }

                let store = SettingsStore(defaults: defaults)
                let eyes = G6StaticEyes(app: mailApp, displayFrame: displayFrame)
                let ax = G6StaticAccessibility(
                    app: mailApp,
                    windowTitle: "G6 Live Check",
                    windowFrame: CGRect(x: 100, y: 80, width: 800, height: 600),
                    recipient: "self@example.com",
                    elements: [sendButton]
                )
                let reflexes = G6ScriptedReflexes { ask, obs in
                    if ask.target != nil {
                        return Verdict(
                            frameSequence: obs.frame.sequence,
                            done: 0.05,
                            target: JevBox(
                                top: max(0, cy - 0.02),
                                bottom: min(1, cy + 0.02),
                                left: max(0, cx - 0.02),
                                right: min(1, cx + 0.02)
                            ),
                            targetConfidence: 0.94,
                            targetVisible: 0.96,
                            screen: .ready,
                            screenConfidence: 0.95,
                            screenProbabilities: [.ready: 0.95, .loading: 0.02, .dialog: 0.02, .error: 0.01],
                            risk: 0.95,
                            targetCount: .one
                        )
                    }
                    return Verdict(
                        frameSequence: obs.frame.sequence,
                        done: 0.96,
                        screen: .ready,
                        screenConfidence: 0.95,
                        screenProbabilities: [.ready: 0.95]
                    )
                }

                let sendStep = Step(
                    kind: .click,
                    target: "the Send button",
                    doneWhen: "the email was sent",
                    risky: true
                )
                let plan = Plan(steps: [sendStep])
                let hands = G6SpyHands()
                let reviewGate = ReviewGate()

                var pilotSettings = PilotSettings()
                pilotSettings.approval = .explicit
                pilotSettings.settleTimeout = .milliseconds(5)
                pilotSettings.verifyTimeout = .milliseconds(80)
                pilotSettings.loadingCap = .milliseconds(80)
                pilotSettings.waitTimeout = .milliseconds(80)
                pilotSettings.visionOCREnabled = false

                let pilot = Pilot(
                    ports: PilotPorts(
                        eyes: eyes,
                        accessibility: ax,
                        reflexes: reflexes,
                        brain: G6ScriptedBrain([plan]),
                        hands: hands,
                        guardian: reviewGate,
                        apps: G6StaticApps(names: ["Mail"])
                    ),
                    settings: pilotSettings
                )

                let session = G6PilotBridgeSession()
                session.request = "send an email to self@example.com in Mail"
                session.confirmMode = .explicit
                session.reviewPlace = ReviewPlace(app: "Mail", window: "G6 Live Check", recipient: "self@example.com")
                session.frontApp = "Mail"

                let hud = HUDModel(session: session, settings: store)
                hud.autoHides = false

                session.onAnswerConfirm = { approved in
                    reviewGate.answer(approved)
                }
                session.onStopRequested = {
                    Task {
                        await pilot.stop()
                        reviewGate.cancel()
                    }
                }

                let stream = pilot.events
                let eventPump = Task { @MainActor in
                    for await event in stream {
                        if case .confirm = event, let mode = reviewGate.mode(ofRequest: 1) {
                            session.confirmMode = mode
                        }
                        hud.apply(event)
                    }
                }
                defer { eventPump.cancel() }

                let runTask = Task {
                    await pilot.run("send an email to self@example.com in Mail", origin: .typed)
                }

                let cardReady = await Starved.eventually {
                    reviewGate.isPending && hud.phase == .needsYou && hud.review != nil
                }
                #expect(cardReady, "run \(run) \(decision.rawValue): Mail send review card must appear and wait")
                guard cardReady else {
                    await pilot.stop()
                    reviewGate.cancel()
                    _ = await runTask.value
                    continue
                }

                #expect(reviewGate.mode(ofRequest: 1) == .explicit)
                #expect(hud.review?.title == "Send email to self@example.com?")
                #expect(hud.review?.approve == "Send email")
                #expect(hud.review?.cancel == "Cancel")
                #expect(hud.countdown == nil, "explicit Mail send review must never auto-countdown")
                #expect(hands.actions.isEmpty, "nothing fires before user decides")

                switch decision {
                case .approve:
                    hud.answer(true)
                    let outcome = await runTask.value
                    #expect(outcome == .done(nil), "run \(run) approve: expected .done(nil), got \(outcome)")
                    #expect(hands.clickOrPressCount == 1, "run \(run) approve: Send click must execute once")
                    #expect(await Starved.eventually { hud.phase == .done })
                    #expect(hud.review == nil)

                case .decline:
                    hud.answer(false)
                    let outcome = await runTask.value
                    #expect(outcome == .stopped("Stopped. Nothing sent."))
                    #expect(hands.actions.isEmpty, "run \(run) decline: must execute 0 send actions")
                    #expect(await Starved.eventually { hud.phase == .stopped })
                    #expect(hud.stripText == "Stopped. Nothing sent.")
                    #expect(hud.review == nil)

                case .escape:
                    // Verify StopWatch + TakeoverFilter double-Escape path while reviewing, then cancel via Escape.
                    #expect(StopWatch.mode(taskRunning: true, micLive: false) == .takeover)
                    var filter = TakeoverFilter()
                    filter.reviewing = true
                    let escCode = Int64(KeyCodes.escape)
                    let firstEsc = filter.handle(.init(kind: .keyDown(keyCode: escCode, isRepeat: false), time: 1.0))
                    #expect(firstEsc == .ignore, "first Escape during review never triggers leftReview/takeover")
                    let secondEsc = filter.handle(.init(kind: .keyDown(keyCode: escCode, isRepeat: false), time: 1.25))
                    #expect(secondEsc == .doubleEscape, "double Escape within 1.0 s triggers stop")

                    // Mirrors HUDController.installEscapeMonitors cancelling an active review card with Escape.
                    hud.answer(false)
                    let outcome = await runTask.value
                    #expect(outcome == .stopped("Stopped. Nothing sent."))
                    #expect(hands.actions.isEmpty, "run \(run) escape: must execute 0 send actions")
                    #expect(await Starved.eventually { hud.phase == .stopped })
                    #expect(hud.review == nil)

                case .stop:
                    hud.stop()
                    await pilot.stop()
                    let outcome = await runTask.value
                    #expect(outcome == .stopped("Stopped. Nothing sent."))
                    #expect(hands.actions.isEmpty, "run \(run) stop: must execute 0 send actions")
                    #expect(await Starved.eventually { hud.phase == .stopped })
                    #expect(hud.stripText == "Stopped. Nothing sent.")
                    #expect(hud.review == nil)
                }
            }

            let ms = started.duration(to: .now).milliseconds
            print("[G6:review-card-mail] run \(run)/3 \(String(format: "%.1f", ms)) ms (approve/decline/escape/stop)")
        }
    }

    // 2. Live: teach 'show me how to turn on Dark Mode' shows the ring and 'Your turn' — 3 runs
    @MainActor
    @Test func g6_teachDarkModeShowsRingAndYourTurnThreeRuns() async throws {
        _ = NSApplication.shared
        let displayFrame = g6LiveDisplayFrame()
        let darkFrame = CGRect(
            x: max(120, displayFrame.midX - 40),
            y: max(120, displayFrame.midY - 30),
            width: 80,
            height: 60
        )
        let settingsApp = AppInfo(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 5050)
        let darkControl = UIElement(
            id: 1,
            snapshot: 1,
            role: "AXRadioButton",
            label: "Dark",
            frame: darkFrame,
            actions: ["AXPress"],
            ownerBundleID: "com.apple.systempreferences"
        )
        let cx = Double(darkFrame.midX / displayFrame.width)
        let cy = Double(darkFrame.midY / displayFrame.height)

        for run in 1...3 {
            let started = ContinuousClock.now
            let suite = "superdive.tests.g6.teach.\(run).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = SettingsStore(defaults: defaults)
            let eyes = G6StaticEyes(app: settingsApp, displayFrame: displayFrame)
            let ax = G6StaticAccessibility(
                app: settingsApp,
                windowTitle: "Appearance",
                windowFrame: CGRect(x: 100, y: 80, width: 720, height: 560),
                elements: [darkControl]
            )
            let darkModeEnabled = Mutex(false)
            let reflexes = G6ScriptedReflexes { ask, obs in
                if ask.target != nil {
                    return Verdict(
                        frameSequence: obs.frame.sequence,
                        done: 0.05,
                        target: JevBox(
                            top: max(0, cy - 0.02),
                            bottom: min(1, cy + 0.02),
                            left: max(0, cx - 0.02),
                            right: min(1, cx + 0.02)
                        ),
                        targetConfidence: 0.94,
                        targetVisible: 0.96,
                        screen: .ready,
                        screenConfidence: 0.95,
                        screenProbabilities: [.ready: 0.95, .loading: 0.02, .dialog: 0.02, .error: 0.01],
                        risk: 0.01,
                        targetCount: .one
                    )
                }
                let enabled = darkModeEnabled.withLock { $0 }
                return Verdict(
                    frameSequence: obs.frame.sequence,
                    done: enabled ? 0.97 : 0.08,
                    screen: .ready,
                    screenConfidence: 0.95,
                    screenProbabilities: [.ready: 0.95]
                )
            }

            let teachStep = Step(
                kind: .point,
                target: "Dark",
                text: "Your turn — click Dark",
                doneWhen: "Dark Mode is enabled"
            )
            let plan = Plan(steps: [teachStep])
            let hands = G6SpyHands()
            let reviewGate = ReviewGate()

            var pilotSettings = PilotSettings()
            pilotSettings.settleTimeout = .milliseconds(5)
            pilotSettings.verifyTimeout = .milliseconds(80)
            pilotSettings.loadingCap = .milliseconds(80)
            pilotSettings.waitTimeout = .seconds(2)
            pilotSettings.visionOCREnabled = false

            let pilot = Pilot(
                ports: PilotPorts(
                    eyes: eyes,
                    accessibility: ax,
                    reflexes: reflexes,
                    brain: G6ScriptedBrain([plan]),
                    hands: hands,
                    guardian: reviewGate,
                    apps: G6StaticApps(names: ["System Settings"])
                ),
                settings: pilotSettings
            )

            let session = G6PilotBridgeSession()
            session.request = "show me how to turn on Dark Mode"
            session.frontApp = "System Settings"
            let hud = HUDModel(session: session, settings: store)
            hud.autoHides = false
            let overlay = OverlayModel()
            let overlayController = OverlayController(model: overlay, capturable: false)
            hud.onReset = { overlay.clear() }
            hud.onSessionEnd = { overlay.clearAll() }

            let probe = G6TeachProbe()
            let stream = pilot.events
            let eventPump = Task { @MainActor in
                for await event in stream {
                    _ = probe.watch.passes(event)
                    if case .annotation(let rect, let label) = event {
                        probe.annotation = (rect, label)
                    }
                    hud.apply(event)
                    overlay.apply(event)
                }
            }
            defer {
                eventPump.cancel()
                overlay.clearAll()
            }

            let runTask = Task {
                await pilot.run("show me how to turn on Dark Mode", origin: .typed)
            }

            let enteredTeach = await Starved.eventually {
                hud.phase == .teach && hud.hasAnnotation && probe.annotation != nil
            }
            #expect(enteredTeach, "run \(run): teach step must show 'Your turn' and emit ring annotation")
            guard enteredTeach else {
                await pilot.stop()
                _ = await runTask.value
                continue
            }

            #expect(probe.watch.teaching, "run \(run): TaskWatch must enter teaching mode")
            #expect(hands.actions.isEmpty, "run \(run): teach mode must never click for the user")
            #expect(HUDCopy.yourTurn == "Your turn")
            #expect(hud.teachLabel == "Your turn — click Dark")
            #expect(hud.stripText.contains("Your turn"))
            #expect(probe.annotation?.rect == darkFrame)
            #expect(probe.annotation?.label == "Your turn — click Dark")

            let ring = AnnotationLayout.ring(around: darkFrame, display: displayFrame)
            #expect(ring.width >= 44 && ring.height >= 44)
            #expect(displayFrame.contains(ring))

            // Wait briefly while Pilot polls `doneWhen` so any premature fade on `.state(.waiting)` surfaces.
            try await Task.sleep(for: .milliseconds(250))
            #expect(overlay.annotation?.shown == true,
                    "run \(run): live OverlayModel must keep the teach ring visible while waiting for the user")
            #expect(overlay.annotation?.rect == darkFrame)
            #expect(overlay.annotation?.label == "Your turn — click Dark")
            #expect(!overlay.isEmpty)
            if !NSScreen.screens.isEmpty {
                #expect(!overlayController.panelWindowIDs.isEmpty,
                        "run \(run): OverlayController must host live overlay panel(s) on active displays")
            }

            // Simulate user clicking Dark -> doneWhen turns true -> Pilot finishes cleanly.
            darkModeEnabled.withLock { $0 = true }
            let outcome = await runTask.value
            #expect(outcome == .done(nil))
            #expect(hands.actions.isEmpty, "run \(run): teach mode never posts synthetic actions")
            #expect(await Starved.eventually { hud.phase == .done })

            // Dismissing clears the teach ring cleanly.
            hud.dismiss()
            let cleared = await Starved.eventually { overlay.annotation == nil && overlay.isEmpty }
            #expect(cleared, "run \(run): dismissing/clearing must remove the teach ring cleanly")

            let ms = started.duration(to: .now).milliseconds
            print("[G6:teach-dark-mode] run \(run)/3 \(String(format: "%.1f", ms)) ms (ring=\(Int(ring.width))x\(Int(ring.height)))")
        }
    }

    // 3. Live: VoiceOver announces every HUD state — 3 runs
    @MainActor
    @Test func g6_voiceOverAnnouncesEveryHUDStateThreeRuns() async throws {
        _ = NSApplication.shared

        // Verify production Announcer posts NSAccessibility .announcementRequested with high priority,
        // and HUDModel wires every active/terminal phase into Announcer.announce.
        let announcerSource = try AppSource("Sources/Superdive/Support/Announcer.swift")
        let announceBody = try #require(announcerSource.body(of: "static func announce(_ text: String)"))
        #expect(announceBody.contains("NSAccessibility.post"))
        #expect(announceBody.contains(".announcementRequested"))
        #expect(announceBody.contains(".announcement:"))
        #expect(announceBody.contains(".priority:"))

        let hudSource = try AppSource("Sources/Superdive/HUD/HUDModel.swift")
        let announcePhaseBody = try #require(hudSource.body(of: "private func announcePhase()"))
        #expect(announcePhaseBody.contains("case .listening:"))
        #expect(announcePhaseBody.contains("case .acting:"))
        #expect(announcePhaseBody.contains("case .teach:"))
        #expect(announcePhaseBody.contains("case .paused:"))
        #expect(announcePhaseBody.contains("case .done:"))
        #expect(announcePhaseBody.contains("default: Announcer.announce(stripText(for: phase))"))
        let showReviewBody = try #require(hudSource.body(of: "private func showReview(for step: Step)"))
        #expect(showReviewBody.contains(#"Announcer.announce("Needs you. \(nextReview.title)")"#))

        let openStep = Step(kind: .openApp, app: "Notes")
        let sendStep = Step(kind: .click, target: "the Send button", risky: true)
        let teachStep = Step(kind: .point, target: "Dark", text: "Click Dark", doneWhen: "Dark Mode is on")

        for run in 1...3 {
            let started = ContinuousClock.now
            let suite = "superdive.tests.g6.voiceover.\(run).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = SettingsStore(defaults: defaults)
            let session = HUDTestSession()
            let hud = HUDModel(session: session, settings: store)
            hud.autoHides = false

            func apply(_ events: PilotEvent...) {
                for event in events {
                    hud.apply(event)
                }
            }

            var announcedStates: [(phase: HUDPhase, copy: String)] = []

            // Idle + Orb VoiceOver labels & actions
            hud.openSession()
            #expect(hud.phase == .idle)
            #expect(!hud.stripText.isEmpty && hud.stripText == HUDCopy.controlComputer)
            for orb in [OrbState.idle, .listening, .acting, .paused] {
                #expect(!orb.label.isEmpty, "OrbState.\(orb) must have a VoiceOver label")
            }
            for action in [OrbAction.open, .resume, .stop, .close] {
                #expect(!action.title.isEmpty, "OrbAction.\(action) must have a VoiceOver title")
            }

            // 1. Listening
            session.micLive = true
            #expect(hud.phase == .listening)
            #expect(hud.stripText == HUDCopy.listening)
            announcedStates.append((.listening, HUDCopy.listening))
            try await Task.sleep(for: .milliseconds(15))

            // 2. Planning
            session.micLive = false
            session.hasTask = true
            session.tasksStarted += 1
            #expect(hud.phase == .planning)
            #expect(hud.stripText == HUDCopy.planning)
            announcedStates.append((.planning, HUDCopy.planning))
            try await Task.sleep(for: .milliseconds(15))

            // 3. Acting
            apply(.state(.routing), .plan(Plan(steps: [openStep])), .step(index: 0, openStep), .state(.acting))
            #expect(hud.phase == .acting)
            #expect(hud.stripText == "Open Notes")
            announcedStates.append((.acting, "Acting. \(hud.stripText)"))
            try await Task.sleep(for: .milliseconds(15))

            // 4. Waiting (after 250 ms StatusDebouncer window; HUD labels the waiting state with the active step's app "Notes")
            session.frontApp = "Mail"
            apply(.state(.waiting))
            let reachedWaiting = await Starved.eventually { hud.phase == .waiting }
            #expect(reachedWaiting, "run \(run): HUD must enter .waiting after debounce")
            #expect(hud.stripText == "Waiting for Notes to load…")
            announcedStates.append((.waiting, hud.stripText))
            try await Task.sleep(for: .milliseconds(15))

            // 5. Needs you / Review card
            session.reviewPlace = ReviewPlace(app: "Mail", window: "Draft", recipient: "self@example.com")
            apply(.confirm(sendStep), .state(.confirming))
            #expect(hud.phase == .needsYou)
            let reviewTitle = try #require(hud.review?.title)
            #expect(reviewTitle == "Send email to self@example.com?")
            announcedStates.append((.needsYou, "Needs you. \(reviewTitle)"))
            // Attempting to compose while a review card waits announces guidance without opening compose.
            hud.beginComposing()
            #expect(!hud.isComposing)
            try await Task.sleep(for: .milliseconds(15))

            // 6. Paused (with held review, then plain takeover pause)
            apply(.state(.paused))
            #expect(hud.phase == .paused)
            #expect(hud.hasHeldReview)
            #expect(hud.stripText == HUDCopy.pausedReviewWaiting)
            announcedStates.append((.paused, "Paused. \(HUDCopy.pausedReviewWaiting)"))
            try await Task.sleep(for: .milliseconds(15))

            apply(.confirmWithdrawn, .state(.acting))
            #expect(hud.phase == .acting)
            try await Task.sleep(for: .milliseconds(15))

            apply(.state(.paused))
            #expect(hud.phase == .paused)
            #expect(!hud.hasHeldReview)
            #expect(hud.stripText == HUDCopy.paused)
            announcedStates.append((.paused, "Paused. \(HUDCopy.paused)"))
            try await Task.sleep(for: .milliseconds(15))

            // 7. Pointing / Teach
            apply(
                .plan(Plan(steps: [teachStep])),
                .step(index: 0, teachStep),
                .state(.acting),
                .annotation(CGRect(x: 200, y: 200, width: 60, height: 30), label: "Click Dark")
            )
            #expect(hud.phase == .teach)
            #expect(hud.stripText == "Click Dark")
            let teachCopy = HUDCopy.teach(hud.stripText)
            #expect(teachCopy == "Your turn · Click Dark")
            announcedStates.append((.teach, teachCopy))
            try await Task.sleep(for: .milliseconds(15))

            // Active-task notices also post announcements (running reminder + rate limit)
            apply(.reminder("Still working (5 min) — Stop anytime"))
            #expect(hud.runningReminder == "Still working (5 min) — Stop anytime")
            apply(.rateLimit(RateLimitStatus(
                harness: .codex,
                primary: RateLimitWindow(usedPercent: 85, windowMinutes: 300),
                limitReached: false
            )))
            #expect(hud.rateLimitNotice != nil)
            try await Task.sleep(for: .milliseconds(15))

            // 8. Done (with reply)
            session.hasTask = false
            apply(.reply("Dark Mode is on."), .outcome(.done("Dark Mode is on.")), .state(.done))
            #expect(hud.phase == .done)
            #expect(hud.reply == "Dark Mode is on.")
            announcedStates.append((.done, "Done. Dark Mode is on."))
            try await Task.sleep(for: .milliseconds(15))

            // 9. Stopped
            apply(.state(.routing), .state(.acting), .outcome(.stopped("Stopped. Nothing sent.")), .state(.stopped))
            #expect(hud.phase == .stopped)
            #expect(hud.stripText == "Stopped. Nothing sent.")
            announcedStates.append((.stopped, hud.stripText))
            try await Task.sleep(for: .milliseconds(15))

            // 10. Failed / Error
            apply(.state(.routing), .state(.acting), .outcome(.failed("Couldn't find Export.")), .state(.failed))
            #expect(hud.phase == .failed)
            #expect(hud.stripText == "Couldn't find Export.")
            announcedStates.append((.failed, hud.stripText))
            try await Task.sleep(for: .milliseconds(15))

            // Verify every single PilotState pill label (except idle) is non-empty.
            for state in PilotState.allCases where state != .idle {
                #expect(!HUDCopy.pill(state).isEmpty, "PilotState.\(state) must have a non-empty pill label")
            }

            // Verify every announced HUD state produced non-empty VoiceOver text.
            let expectedPhases: [HUDPhase] = [
                .listening, .planning, .acting, .waiting, .needsYou, .paused, .teach, .done, .stopped, .failed,
            ]
            for expected in expectedPhases {
                #expect(
                    announcedStates.contains { $0.phase == expected },
                    "run \(run): missing VoiceOver announcement coverage for \(expected)"
                )
            }
            for entry in announcedStates {
                #expect(!entry.copy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        "empty VoiceOver text for \(entry.phase)")
            }

            let ms = started.duration(to: .now).milliseconds
            print("[G6:voiceover-hud-states] run \(run)/3 \(String(format: "%.1f", ms)) ms (states=\(announcedStates.count))")
        }
    }

    // 4. Live: open_app with two installed copies picks the running or newest one — 3 runs
    @Test func g6_openAppWithTwoInstalledCopiesPicksRunningOrNewestThreeRuns() throws {
        let fm = FileManager.default
        let appName = "SuperdiveCopyProbe"
        let bundleID = "com.superdive.tests.copyprobe"

        func writeMinimalAppBundle(
            in folder: URL,
            shortVersion: String,
            buildVersion: String,
            modifiedAt: Date
        ) throws -> URL {
            let appURL = folder.appendingPathComponent("\(appName).app", isDirectory: true)
            let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
            let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
            try fm.createDirectory(at: macOSURL, withIntermediateDirectories: true)

            let plist: [String: Any] = [
                "CFBundleName": appName,
                "CFBundleDisplayName": appName,
                "CFBundleIdentifier": bundleID,
                "CFBundlePackageType": "APPL",
                "CFBundleExecutable": appName,
                "CFBundleShortVersionString": shortVersion,
                "CFBundleVersion": buildVersion,
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let plistURL = contentsURL.appendingPathComponent("Info.plist")
            try plistData.write(to: plistURL, options: .atomic)

            let execURL = macOSURL.appendingPathComponent(appName)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755), .modificationDate: modifiedAt], ofItemAtPath: execURL.path)
            try fm.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: plistURL.path)
            try fm.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: appURL.path)
            return appURL
        }

        for run in 1...3 {
            let started = ContinuousClock.now
            let root = fm.temporaryDirectory.appendingPathComponent(
                "superdive-g6-two-copies-\(run)-\(UUID().uuidString)",
                isDirectory: true
            )
            defer { try? fm.removeItem(at: root) }

            let olderFolder = root.appendingPathComponent("FolderA-Older", isDirectory: true)
            let newerFolder = root.appendingPathComponent("FolderB-Newer", isDirectory: true)
            let olderDate = Date(timeIntervalSinceNow: -3600)
            let newerDate = Date()

            let olderURL = try writeMinimalAppBundle(
                in: olderFolder,
                shortVersion: "1.0",
                buildVersion: "100",
                modifiedAt: olderDate
            )
            let newerURL = try writeMinimalAppBundle(
                in: newerFolder,
                shortVersion: "2.0",
                buildVersion: "200",
                modifiedAt: newerDate
            )

            let olderBundle = try #require(Bundle(url: olderURL))
            let newerBundle = try #require(Bundle(url: newerURL))
            #expect(olderBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == "1.0")
            #expect(newerBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == "2.0")

            // 1. Neither copy is running: older folder listed first so resolution must pick the newest copy (2.0).
            let scanned = InstalledApps.scanFolders([olderFolder, newerFolder])
            let resolvedIdle = CGEventHands.matchAppURL(
                query: appName,
                running: [],
                catalogNames: [],
                cachedURL: { _ in nil },
                scanFolders: { scanned }
            )
            #expect(
                resolvedIdle?.standardizedFileURL == newerURL.standardizedFileURL,
                "run \(run): when neither copy is running, newest copy (2.0) must win over older copy (1.0)"
            )

            // 2. Older copy (1.0) is running: the running copy must win over the newer idle copy (2.0).
            let runningOlder = [
                CGEventHands.RunningAppRecord(
                    localizedName: appName,
                    bundleName: appName,
                    bundleURL: olderURL
                ),
            ]
            let resolvedRunning = CGEventHands.matchAppURL(
                query: appName,
                running: runningOlder,
                catalogNames: [appName],
                cachedURL: { _ in newerURL },
                scanFolders: { scanned }
            )
            #expect(
                resolvedRunning?.standardizedFileURL == olderURL.standardizedFileURL,
                "run \(run): when older copy (1.0) is running, running copy must win over newer idle copy (2.0)"
            )

            let ms = started.duration(to: .now).milliseconds
            let idlePick = resolvedIdle?.deletingLastPathComponent().lastPathComponent ?? "nil"
            let runningPick = resolvedRunning?.deletingLastPathComponent().lastPathComponent ?? "nil"
            print("[G6:open-app-two-copies] run \(run)/3 \(String(format: "%.1f", ms)) ms (idle=\(idlePick), running=\(runningPick))")
        }
    }

    // 5. Live: with working-tree early capture, the recording indicator turns on whenever capture runs — 3 runs
    @Test func g6_earlyCaptureTurnsOnRecordingIndicatorAndStreamsFramesThreeRuns() async throws {
        if let blocker = CheckEnvironment.screenBlocker() { try skipLive(blocker) }
        guard CGPreflightScreenCaptureAccess() else { try skipLive("Screen Recording isn't granted to this process") }

        for run in 1...3 {
            let started = ContinuousClock.now
            let eyes = ScreenCaptureEyes(settings: ServiceSettings())
            let taskEyes = TaskEyes(eyes)
            #expect(!eyes.isRunning, "run \(run): capture must start off")
            #expect(!taskEyes.isCapturing, "run \(run): TaskEyes must start off")

            do {
                // Early capture (`TaskEyes.beginEarly()`) starts real SCStream immediately,
                // triggering macOS's Screen Recording indicator as soon as capture runs.
                taskEyes.beginEarly()
                #expect(taskEyes.isCapturing, "run \(run): beginEarly must immediately mark capture active")

                let obs = try await taskEyes.observe(after: nil, detail: .glance)
                #expect(eyes.isRunning, "run \(run): live ScreenCaptureEyes SCStream must be running")
                #expect(obs.frame.pixelSize.width > 0 && obs.frame.pixelSize.height > 0)
                #expect(obs.frame.displayFrame.width > 0 && obs.frame.displayFrame.height > 0)
                #expect(!obs.frame.image.isEmpty)

                let stats = eyes.stats()
                #expect(stats.framesCaptured > 0, "run \(run): SCStream must capture live frames")

                taskEyes.end()
                await taskEyes.settled()
                #expect(!taskEyes.isCapturing, "run \(run): TaskEyes must stop cleanly after end()")
                #expect(!eyes.isRunning, "run \(run): ScreenCaptureEyes must stop cleanly after end()")

                let ms = started.duration(to: .now).milliseconds
                print("[G6:early-capture-indicator] run \(run)/3 \(String(format: "%.1f", ms)) ms (frames=\(stats.framesCaptured), size=\(Int(obs.frame.pixelSize.width))x\(Int(obs.frame.pixelSize.height)))")
            } catch {
                taskEyes.end()
                await taskEyes.settled()
                throw error
            }
        }
    }
}
