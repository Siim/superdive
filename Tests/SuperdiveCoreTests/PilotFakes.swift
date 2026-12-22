import CoreGraphics
import Foundation
@testable import SuperdiveCore

/// A lock-guarded box for test state shared with fakes.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    @discardableResult func mutate<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

let testDisplay = CGRect(x: 0, y: 0, width: 1000, height: 1000)
let testApp = AppInfo(name: "TestApp", bundleID: "com.example.test", pid: 42)

/// A deterministic clock for unit tests.
final class FakeClock: Sendable {
    private let current: Locked<ContinuousClock.Instant>

    init(start: ContinuousClock.Instant = .now) {
        current = Locked(start)
    }

    func now() -> ContinuousClock.Instant { current.get() }

    func advance(by duration: Duration) {
        current.mutate { $0 += duration }
    }
}

final class FakeEyes: Eyes, @unchecked Sendable {
    let sequence = Locked<UInt64>(0)
    let observeCount = Locked(0)
    /// Answers `changed(_:since:)`; receives the call number (1-based).
    let changedAnswers = Locked<[Bool]>([])
    let app = Locked<AppInfo?>(testApp)
    /// The detail asked for each frame, by sequence.
    let details = Locked<[UInt64: FrameDetail]>([:])
    /// Monotonically bumped by `markScreenChanged()` to simulate pixels changing between observations.
    let screenChangeSequence = Locked<UInt64>(0)
    let now: @Sendable () -> ContinuousClock.Instant

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Simulates a visual change on screen so subsequent observations report a newer `Frame.lastChangeSequence`.
    func markScreenChanged() {
        screenChangeSequence.mutate { $0 += 1 }
    }

    /// While set, every look throws it, as capture that isn't running does.
    let failure = Locked<SuperdiveError?>(nil)
    /// The cutoff (`after`) of every look, in order.
    let afters = Locked<[ContinuousClock.Instant?]>([])
    /// The display each frame shows, by sequence.
    let display = Locked<@Sendable (UInt64) -> CGRect>({ _ in testDisplay })
    /// Optional per-display override for multi-display tests (given target display selector and frame sequence).
    let displayTargetHandler = Locked<(@Sendable (Int?, UInt64) -> (frame: CGRect, displayID: UInt32?, displays: [DisplayInfo]))?>(nil)
    /// Every explicit/auto `display` argument passed to `observe(after:detail:display:)`, in order.
    let observedDisplays = Locked<[Int?]>([])
    /// Every `display` passed to `switchDisplay(to:)`, in order.
    let switchedDisplays = Locked<[Int?]>([])
    /// The currently active pinned display selector (when using `switchDisplay(to:)` + 2-arg `observe`).
    let activeDisplay = Locked<Int?>(nil)

    /// Runs at the start of every look.
    let onObserve = Locked<@Sendable () async -> Void>({})

    func switchDisplay(to display: Int?) async throws {
        switchedDisplays.mutate { $0.append(display) }
        activeDisplay.set(display)
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        try await observe(after: after, detail: detail, display: activeDisplay.get())
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail, display targetDisplay: Int?) async throws -> Observation {
        await onObserve.get()()
        if let failure = failure.get() { throw failure }
        activeDisplay.set(targetDisplay)
        observedDisplays.mutate { $0.append(targetDisplay) }
        afters.mutate { $0.append(after) }
        observeCount.mutate { $0 += 1 }
        let next = sequence.mutate { value -> UInt64 in value += 1; return value }
        details.mutate { $0[next] = detail }
        let displayFrame: CGRect
        let displayID: UInt32?
        let displays: [DisplayInfo]
        if let handler = displayTargetHandler.get() {
            let resolved = handler(targetDisplay, next)
            displayFrame = resolved.frame
            displayID = resolved.displayID
            displays = resolved.displays
        } else {
            displayFrame = display.get()(next)
            displayID = nil
            displays = []
        }
        let frame = Frame(sequence: next, capturedAt: now(), image: Data([0xFF, 0xD8]), format: .jpeg,
                          pixelSize: CGSize(width: 1000, height: 1000), displayFrame: displayFrame, displayID: displayID,
                          lastChangeSequence: screenChangeSequence.get())
        return Observation(frame: frame, app: app.get(), displays: displays)
    }

    /// Runs on every `settle`, as the Pilot waits for the screen to settle (after an action, before a look).
    let onSettle = Locked<@Sendable () async -> Void>({})

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        await onSettle.get()()
    }

    func crop(_ region: CGRect) async throws -> Frame {
        Frame(sequence: sequence.get(), capturedAt: now(), image: Data([0xFF, 0xD8]), format: .jpeg,
              pixelSize: CGSize(width: 600, height: 600), displayFrame: region,
              lastChangeSequence: screenChangeSequence.get())
    }

    /// Runs whenever `changed` answers true.
    let onChanged = Locked<@Sendable () -> Void>({})
    /// The region of every `changed` call, in order.
    let changedRegions = Locked<[CGRect?]>([])

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        changedRegions.mutate { $0.append(region) }
        let answer = changedAnswers.mutate { answers in answers.isEmpty ? false : answers.removeFirst() }
        if answer { onChanged.get()() }
        return answer
    }
}

final class FakeAccessibility: Accessibility, @unchecked Sendable {
    let elements = Locked<[UIElement]>([])
    let twins = Locked<[UIElement]>([])
    let focused = Locked<UIElement?>(nil)
    let value = Locked<String?>(nil)
    let secureInput = Locked(false)
    let front = Locked<AppInfo?>(testApp)
    /// Controls on screen that only hit-testing finds, outside the focused window's `summary` (menu-bar items).
    let onScreen = Locked<[UIElement]>([])
    /// Answers `labelled(_:near:)` from the target and `near`. Every call is recorded in `labelledCalls`.
    let labelledAnswer = Locked<@Sendable (String, CGPoint?) async -> [UIElement]>({ _, _ in [] })
    let labelledCalls = Locked<[LabelledCall]>([])

    struct LabelledCall: Equatable {
        var target: String
        var near: CGPoint?
    }

    func labelled(_ target: String, near: CGPoint?) async -> [UIElement] {
        labelledCalls.mutate { $0.append(LabelledCall(target: target, near: near)) }
        return await labelledAnswer.get()(target, near)
    }

    /// Answers `menuCommand(path:)`.
    let menuAnswer = Locked<@Sendable ([String]) -> FoundMenuCommand?>({ _ in nil })
    func menuCommand(path: [String]) async -> FoundMenuCommand? { menuAnswer.get()(path) }

    /// How many items the focused list has selected.
    let selectedCount = Locked<Int?>(nil)
    func selectedItemCount() async -> Int? { selectedCount.get() }

    /// Answers `windowOwner(at:)`: the bundle ID of the app whose window is on top at a point. Every point asked is
    /// recorded in `windowOwnerCalls`.
    let windowOwnerAnswer = Locked<@Sendable (CGPoint) -> String?>({ _ in nil })
    let windowOwnerCalls = Locked<[CGPoint]>([])

    func windowOwner(at point: CGPoint) async -> String? {
        windowOwnerCalls.mutate { $0.append(point) }
        return windowOwnerAnswer.get()(point)
    }

    /// Answers `ownersOnTop()`: whose windows lie over the front app's.
    let onTop = Locked<[String]>([])
    func ownersOnTop() async -> [String] { onTop.get() }

    /// Runs on every read of the frontmost app.
    let onFrontmost = Locked<@Sendable () async -> Void>({})
    func frontmostApp() async -> AppInfo? {
        await onFrontmost.get()()
        return front.get()
    }
    /// The smallest control containing `point`, of `elements` and `onScreen`.
    func actionableElement(at point: CGPoint) async -> UIElement? {
        (elements.get() + onScreen.get()).filter { $0.frame.contains(point) }
            .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// The label lookup answers `items`, each on screen where it says: a hit-test at its centre finds it.
    func find(_ items: [UIElement]) {
        labelledAnswer.set { _, _ in items }
        onScreen.set(items)
    }
    func lookalikes(of element: UIElement) async -> [UIElement] { twins.get().filter { $0.id != element.id } }
    func focusedElement() async -> UIElement? { focused.get() }
    /// Answers `focusedWindowTitle()`.
    let windowTitle = Locked<String?>(nil)
    func focusedWindowTitle() async -> String? { windowTitle.get() }
    /// Answers `recipientFieldValue()`.
    let recipient = Locked<String?>(nil)
    func recipientFieldValue() async -> String? { recipient.get() }
    /// Answers `focusedWindowFrame()`.
    let windowFrame = Locked<CGRect?>(nil)
    func focusedWindowFrame() async -> CGRect? { windowFrame.get() }
    /// Answers `pointerLocation()`.
    let pointer = Locked<CGPoint?>(nil)
    func pointerLocation() async -> CGPoint? { pointer.get() }
    /// Answers `elementUnderPointer(at:)`; when nil, falls back to `actionableElement(at:)`.
    let hovered = Locked<UIElement?>(nil)
    func elementUnderPointer(at point: CGPoint) async -> UIElement? {
        if let override = hovered.get() { return override }
        return await actionableElement(at: point)
    }
    /// Answers `selectedText()`.
    let selected = Locked<String?>(nil)
    func selectedText() async -> String? { selected.get() }
    func focusedValue() async -> String? { value.get() }
    func summary(limit: Int) async -> [UIElement] { Array(elements.get().prefix(limit)) }
    func isSecureInputActive() -> Bool { secureInput.get() }
}

final class ScriptedReflexes: Reflexes, @unchecked Sendable {
    let asks = Locked<[ReflexAsk]>([])
    let verdictHandler: Locked<@Sendable (ReflexAsk, Observation, Int) async -> Verdict>
    let pickResult = Locked<(index: Int, probability: Double)>((0, 0.9))
    let pickCalls = Locked(0)
    let routeResult = Locked<Route?>(nil)
    let routeHandler = Locked<(@Sendable (String, [String]) async throws -> Route)?>(nil)
    let routeCalls = Locked(0)
    let followUpHandler = Locked<(@Sendable (String, RecentTaskRecord) async throws -> FollowUpClassification?)?>(nil)
    let followUpCalls = Locked<[(request: String, recent: RecentTaskRecord)]>([])

    init(_ handler: @escaping @Sendable (ReflexAsk, Observation, Int) async -> Verdict = { _, obs, _ in
        Verdict(frameSequence: obs.frame.sequence)
    }) {
        verdictHandler = Locked(handler)
    }

    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        let call = asks.mutate { list -> Int in list.append(ask); return list.count }
        return await verdictHandler.get()(ask, observation, call)
    }

    func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        pickCalls.mutate { $0 += 1 }
        return pickResult.get()
    }

    func route(_ request: String, apps: [String]) async throws -> Route {
        routeCalls.mutate { $0 += 1 }
        if let handler = routeHandler.get() { return try await handler(request, apps) }
        guard let route = routeResult.get() else { throw SuperdiveError.missingKey("Jev") }
        return route
    }

    func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
        followUpCalls.mutate { $0.append((request: request, recent: recent)) }
        guard let handler = followUpHandler.get() else { return nil }
        return try await handler(request, recent)
    }
}

/// A one-shot Brain. The Pilot reaches it through `open()`, which wraps it in a `OneShotSession`.
final class ScriptedBrain: Brain, @unchecked Sendable {
    let plans: Locked<[Plan]>
    let requests = Locked<[BrainRequest]>([])
    let opened = Locked(0)

    init(_ plans: [Plan]) { self.plans = Locked(plans) }

    func plan(_ request: BrainRequest) async throws -> Plan {
        requests.mutate { $0.append(request) }
        return plans.mutate { list in list.isEmpty ? Plan(reply: "Nothing left to do.", steps: []) : list.removeFirst() }
    }

    func open() async -> any BrainSession {
        opened.mutate { $0 += 1 }
        return OneShotSession(brain: self)
    }
}

final class RecordingHands: Hands, @unchecked Sendable {
    let actions = Locked<[Action]>([])
    let onPerform = Locked<@Sendable (Action) -> Void>({ _ in })
    /// The next this many actions are held back (`ActionHeld`) instead of performed, as TaskHands does when the user was
    /// busy after the Pilot last looked.
    let holds = Locked(0)
    /// What holds them back: true for a nudge of the mouse.
    let holdsForHand = Locked(false)
    /// Every action held back, in order.
    let held = Locked<[Action]>([])
    /// The next actions are cut off with these after they are recorded, as `CGEventHands` does when the user takes over
    /// mid-action.
    let cuts = Locked<[ActionInterrupted]>([])

    func perform(_ action: Action) async throws {
        if holds.mutate({ count -> Bool in
            guard count > 0 else { return false }
            count -= 1
            return true
        }) {
            held.mutate { $0.append(action) }
            throw ActionHeld(handMoved: holdsForHand.get())
        }
        actions.mutate { $0.append(action) }
        onPerform.get()(action)
        if let cut = cuts.mutate({ list -> ActionInterrupted? in list.isEmpty ? nil : list.removeFirst() }) { throw cut }
    }
}

final class FakeGuard: ActionGuard, @unchecked Sendable {
    let answer = Locked(true)
    let modes = Locked<[ConfirmMode]>([])
    let steps = Locked<[Step]>([])
    /// Why each card's OK had to be a click (`ReviewHand`), nil for one voice may give too.
    let reviewHands = Locked<[ReviewHand?]>([])
    let onConfirm = Locked<@Sendable (Step) -> Void>({ _ in })
    let waitBeforeConfirm = Locked<(@Sendable (Step) async -> Void)?>(nil)
    /// Optional async handler for tests that hold a review card open or observe cancellation.
    let handler = Locked<(@Sendable (Step, ConfirmMode) async -> Bool)?>(nil)

    func confirm(_ step: Step, mode: ConfirmMode, hand: ReviewHand?) async -> Bool {
        reviewHands.mutate { $0.append(hand) }
        return await confirm(step, mode: mode)
    }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        modes.mutate { $0.append(mode) }
        steps.mutate { $0.append(step) }
        onConfirm.get()(step)
        if let wait = waitBeforeConfirm.get() { await wait(step) }
        if let custom = handler.get() { return await custom(step, mode) }
        return answer.get()
    }
}

struct FakeApps: AppCatalog {
    var names = ["Notes", "Numbers", "Safari", "Mail", "Calculator", "Google Chrome"]
    /// The app each name opens, where a test cares.
    var opens: [String: AppInfo] = [:]
    func appNames() async -> [String] { names }
    func app(toOpen name: String) async -> AppInfo? { opens[name] }
}

/// The Pilot's events, read off its stream by another task: a test that looks at them waits until the run's last one is in.
extension Locked where Value == [PilotEvent] {
    /// Waits for the end of a run that started when `before` events were there: its outcome, and the state after it.
    func ended(after before: Int) async {
        _ = await Starved.eventually {
            let events = self.get().dropFirst(before)
            guard let outcome = events.lastIndex(where: { if case .outcome = $0 { true } else { false } }) else { return false }
            return events[outcome...].contains { [.state(.done), .state(.failed), .state(.stopped)].contains($0) }
        }
    }
}

/// Builds a Pilot over fakes with fast timeouts.
struct PilotRig {
    let eyes: FakeEyes
    let ax = FakeAccessibility()
    let reflexes: ScriptedReflexes
    let brain: ScriptedBrain
    let hands = RecordingHands()
    let guardian = FakeGuard()
    let clockOffset: Locked<Duration>
    let pilot: Pilot
    let events = Locked<[PilotEvent]>([])

    init(reflexes: ScriptedReflexes = ScriptedReflexes(), reflexesPort: (any Reflexes)? = nil,
         plans: [Plan] = [], brain: (any Brain)? = nil,
         memory: (any MemoryStoring)? = nil, clock: FakeClock? = nil,
         warmPool: WarmBrainSessionPool = WarmBrainSessionPool(),
         configure: (inout PilotSettings) -> Void = { _ in }) {
        let offset = Locked<Duration>(.zero)
        let now: @Sendable () -> ContinuousClock.Instant = if let clock {
            { clock.now() }
        } else {
            { ContinuousClock.now.advanced(by: offset.get()) }
        }
        self.init(reflexes: reflexes, reflexesPort: reflexesPort, plans: plans, brain: brain,
                  memory: memory, warmPool: warmPool, clockOffset: offset, now: now, configure: configure)
    }

    init(reflexes: ScriptedReflexes = ScriptedReflexes(), reflexesPort: (any Reflexes)? = nil,
         plans: [Plan] = [], brain: (any Brain)? = nil,
         memory: (any MemoryStoring)? = nil, warmPool: WarmBrainSessionPool = WarmBrainSessionPool(),
         now: @escaping @Sendable () -> ContinuousClock.Instant,
         configure: (inout PilotSettings) -> Void = { _ in }) {
        self.init(reflexes: reflexes, reflexesPort: reflexesPort, plans: plans, brain: brain,
                  memory: memory, warmPool: warmPool, clockOffset: Locked<Duration>(.zero), now: now, configure: configure)
    }

    private init(reflexes: ScriptedReflexes, reflexesPort: (any Reflexes)?, plans: [Plan], brain: (any Brain)?,
                 memory: (any MemoryStoring)?, warmPool: WarmBrainSessionPool, clockOffset: Locked<Duration>,
                 now: @escaping @Sendable () -> ContinuousClock.Instant,
                 configure: (inout PilotSettings) -> Void) {
        self.clockOffset = clockOffset
        self.eyes = FakeEyes(now: now)
        self.reflexes = reflexes
        self.brain = ScriptedBrain(plans)
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        settings.loadingCap = .milliseconds(80)
        settings.waitTimeout = .milliseconds(80)
        configure(&settings)
        pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexesPort ?? reflexes,
                                        brain: brain ?? self.brain, hands: hands, guardian: guardian,
                                        apps: FakeApps(), memory: memory),
                      settings: settings, warmPool: warmPool, now: now, speculationMaxAge: Starved.never)
        let events = self.events
        let stream = pilot.events
        Task { for await event in stream { events.mutate { $0.append(event) } } }
    }

    func advance(by duration: Duration) {
        clockOffset.mutate { $0 += duration }
    }

    func run(_ request: String, origin: RequestOrigin = .openMic, isContinuation: Bool = false) async -> Outcome {
        let before = events.get().count
        let outcome = await pilot.run(request, origin: origin, isContinuation: isContinuation)
        await events.ended(after: before)
        return outcome
    }

    /// The screen settles only once the whole of the first plan is in. A one-shot Brain's steps come through a stream too, and
    /// the look after step 1 asks about step 2 only when it knows it. An app the request names first is opened before the
    /// Brain is even asked, so that settling has no plan to wait for.
    func settlesOnceThePlanIsIn() {
        let events = self.events, requests = brain.requests, steps = brain.plans.get().first?.steps.count ?? 0
        eyes.onSettle.set {
            guard !requests.get().isEmpty else { return }
            _ = await Starved.eventually {
                events.get().contains { if case .plan(let plan) = $0 { plan.steps.count >= steps } else { false } }
            }
        }
    }

    /// Waits until step `index` is finished, for what comes between two steps: a pause while the step still acts is
    /// something else (its result was never seen, so the Pilot looks and plans again).
    func finished(step index: Int) async {
        let events = self.events
        _ = await Starved.eventually { events.get().contains(.stepFinished(index: index)) }
    }

    /// Every `.plan` the Pilot emitted, in order.
    var plans: [Plan] {
        events.get().compactMap { if case .plan(let plan) = $0 { plan } else { nil } }
    }
}

extension Verdict {
    /// A ready screen with a visible, confident target box centred at (x, y) in fractions.
    static func found(_ observation: Observation, x: Double, y: Double, size: Double = 0.05, done: Double? = 0.1,
                      visible: Double = 0.9, confidence: Double = 0.8, risk: Double? = 0.05) -> Verdict {
        Verdict(frameSequence: observation.frame.sequence, done: done,
                target: JevBox(top: y - size / 2, bottom: y + size / 2, left: x - size / 2, right: x + size / 2),
                targetConfidence: confidence, targetVisible: visible, screen: .ready, screenConfidence: 0.9,
                screenProbabilities: [.ready: 0.9, .loading: 0.05, .dialog: 0.03, .error: 0.02], risk: risk,
                targetCount: .one)
    }

    static func screen(_ observation: Observation, _ state: ScreenState, done: Double? = nil, visible: Double = 0.1) -> Verdict {
        var probabilities: [ScreenState: Double] = [.ready: 0.05, .loading: 0.05, .dialog: 0.05, .error: 0.05]
        probabilities[state] = 0.85
        return Verdict(frameSequence: observation.frame.sequence, done: done, targetVisible: visible, screen: state,
                       screenProbabilities: probabilities)
    }

    static func done(_ observation: Observation, _ probability: Double = 0.95) -> Verdict {
        Verdict(frameSequence: observation.frame.sequence, done: probability, screen: .ready,
                screenProbabilities: [.ready: 0.9])
    }
}

func button(_ id: Int, _ label: String, _ frame: CGRect, web: Bool = false) -> UIElement {
    UIElement(id: id, role: "AXButton", label: label, frame: frame, actions: ["AXPress"], inWebArea: web)
}
