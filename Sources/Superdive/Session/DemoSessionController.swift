import AppKit
import Observation
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.ConfirmMode
import enum SuperdiveCore.ApprovalMode
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Step
import enum SuperdiveCore.StepKind
import struct SuperdiveCore.Usage
import struct SuperdiveCore.Timing
import struct SuperdiveCore.TypedTexts
import enum SuperdiveCore.Outcome

/// Plays a scripted session through every HUD state, so the UI can be seen and checked without the engine.
///
/// `--demo` loops the whole script. `--demo-scene <name>` plays up to that scene and holds it there,
/// which is how the proof screenshots are taken. Buttons work: Stop, Resume, the review card, Talk and Type.
/// Where a real session would wait on the user forever (review, Paused), the looping demo moves on by
/// itself after a few seconds so it keeps playing unattended; a held scene waits.
@MainActor
@Observable
final class DemoSessionController: SessionController {
    enum Scene: String, CaseIterable, Sendable {
        case listening, planning, acting, waiting, review, paused, failed, done, point, teach, stopped, answer
    }

    @ObservationIgnored let events: AsyncStream<PilotEvent>
    @ObservationIgnored private let continuation: AsyncStream<PilotEvent>.Continuation

    private(set) var request: String?
    private(set) var confirmMode: ConfirmMode = .explicit
    private(set) var micLevel: Double = 0
    private(set) var partialTranscript = ""
    private(set) var micLive = false
    private(set) var screenObserved = false
    private(set) var computerAudioOn = false
    private(set) var scribeSeconds: Double = 0
    private(set) var notice: String?

    @ObservationIgnored private let hold: Scene?
    @ObservationIgnored private let approvalMode: @MainActor () -> ApprovalMode
    @ObservationIgnored private let listensToComputer: @MainActor () -> Bool
    @ObservationIgnored private var script: Task<Void, Never>?
    @ObservationIgnored private var meter: Task<Void, Never>?
    @ObservationIgnored private var noticeTimer: Task<Void, Never>?
    @ObservationIgnored private var answer: Bool?
    @ObservationIgnored private var resumed = false
    /// Set by pause() (a correction): the script freezes in `wait` until resume().
    @ObservationIgnored private var heldByUser = false
    /// The transcript Scribe would have committed; partial text is never submitted.
    @ObservationIgnored private var committed = ""
    @ObservationIgnored private var state: PilotState = .idle

    init(hold: Scene?, approvalMode: @escaping @MainActor () -> ApprovalMode,
         listensToComputer: @escaping @MainActor () -> Bool) {
        self.hold = hold
        self.approvalMode = approvalMode
        self.listensToComputer = listensToComputer
        (events, continuation) = AsyncStream.makeStream(of: PilotEvent.self)
    }

    func start() {
        script?.cancel()
        script = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            while !Task.isCancelled {
                guard let self else { return }
                await self.play()
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: SessionController

    func submit(_ request: String) {
        // A typed request interrupts the script and runs the short "Apple menu" pointing task.
        script?.cancel()
        script = Task { [weak self] in
            guard let self else { return }
            if self.heldByUser || self.state == .paused || self.state == .acting {
                self.heldByUser = false
                await self.correction(request)
            } else {
                await self.pointAtAppleMenu(request: request)
            }
            if self.hold == nil {
                try? await Task.sleep(for: .seconds(6))
                if !Task.isCancelled { self.start() }
            }
        }
    }

    func startListening() {
        script?.cancel()
        setMic(true)
        partialTranscript = ""
        script = Task { [weak self] in
            guard let self else { return }
            let partials = ["show", "show me", "show me the", "show me the apple menu"]
            for partial in partials {
                try? await Task.sleep(for: .milliseconds(450))
                if Task.isCancelled { return }
                self.partialTranscript = partial
            }
            // End of speech: the last phrase is committed and submitted, as Scribe's VAD commit would.
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
            self.committed = partials.last ?? ""
            self.stopListening()
        }
    }

    func stopListening() {
        let text = committed
        committed = ""
        setMic(false)
        partialTranscript = ""
        if heldByUser {
            // A spoken correction during a paused task.
            if !text.isEmpty { submit(text) }
            return
        }
        script?.cancel()
        if !text.isEmpty { submit(text) }
    }

    func pause() {
        guard state == .acting || state == .waiting || state == .planning || state == .routing else { return }
        heldByUser = true
        emit(.state(.paused))
    }

    func stop() {
        script?.cancel()
        heldByUser = false
        committed = ""
        setMic(false)
        partialTranscript = ""
        screenObserved = false
        computerAudioOn = false
        emit(.state(.stopped))
        emit(.outcome(.stopped("Stopped. Nothing sent.")))
        emit(.state(.idle))
        if hold == nil {
            script = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { self?.start() }
            }
        }
    }

    func resume() {
        resumed = true
        if heldByUser {
            heldByUser = false
            emit(.state(.acting))
        }
    }

    func answerConfirm(_ approved: Bool) { answer = approved }

    func forgetRecentTasks(confirm: Bool) {
        guard confirm else { return }
        notice = HUDCopy.forgotRecentTasks
        Announcer.announce(HUDCopy.forgotRecentTasks)
        noticeTimer?.cancel()
        noticeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: Script

    /// Each scene runs in order; `checkpoint` holds the scene named by --demo-scene.
    private func play() async {
        do {
            try await listeningScene()
            try await emailTask()
            try await noteTask()
            try await questionTask()
            try await teachTask()
            try await stoppedTask()
        } catch {
            // Cancelled: Stop, a typed request, or the app quitting.
        }
    }

    private func listeningScene() async throws {
        setMic(true)
        let words = ["email", "email anna", "email anna that i'm", "email anna that i'm running", "email anna that i'm running late"]
        for partial in words {
            partialTranscript = partial
            scribeSeconds += 0.42
            try await wait(0.42)
        }
        try await checkpoint(.listening)
        try await wait(0.4)
        setMic(false)
        partialTranscript = ""
    }

    private func emailTask() async throws {
        begin("Email Anna that I'm running late")
        emit(.state(.routing))
        try await wait(0.12)
        emit(.state(.planning))
        try await checkpoint(.planning)
        try await wait(1.3)
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Mail", doneWhen: "a Mail window is frontmost"),
            Step(kind: .click, target: "the New Message button (pencil icon) in the Mail toolbar",
                 doneWhen: "a New Message window is open"),
            Step(kind: .type, target: "the To field", text: "Anna Kask"),
            Step(kind: .type, target: "the Subject field", text: "Running late"),
            Step(kind: .type, target: "the message body",
                 text: "Hi Anna, I'm running about 15 minutes late. Start without me and I'll catch up as soon as I'm in."),
            Step(kind: .click, target: "the blue Send button in the Mail toolbar", doneWhen: "the message window closed",
                 risky: true),
        ])
        emit(.plan(plan))
        emit(.state(.acting))
        emit(.usage(Usage(input: 2_480, output: 46)))

        try await run(plan, index: 0, target: nil)
        emit(.state(.waiting))
        try await checkpoint(.waiting)
        try await wait(1.1)
        emit(.state(.acting))
        try await run(plan, index: 1, target: toolbarButton(offset: -220))
        try await run(plan, index: 2, target: field(row: 0))
        try await run(plan, index: 3, target: field(row: 1))
        try await run(plan, index: 4, target: field(row: 2, height: 120))

        emit(.step(index: 5, plan.steps[5]))
        emit(.target(toolbarButton(offset: 0), label: "Send"))
        try await checkpoint(.acting)
        try await wait(0.6)
        let approved = try await review(plan.steps[5])
        guard approved else {
            finish(.stopped("Cancelled. Nothing sent."), state: .stopped)
            return
        }
        emit(.state(.acting))
        try await wait(0.5)
        emit(.stepFinished(index: 5))
        finish(.done("Sent to Anna Kask."), state: .done)
        try await checkpoint(.done)
        try await wait(3)
    }

    private func noteTask() async throws {
        begin("Make a note called Groceries with milk and eggs")
        emit(.state(.planning))
        try await wait(0.9)
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes"),
            Step(kind: .click, target: "the New Note button (compose icon, top of Notes)", doneWhen: "an empty note is open"),
            Step(kind: .type, target: "the note body", text: "Groceries\nmilk\neggs"),
        ])
        emit(.plan(plan))
        emit(.state(.acting))
        try await run(plan, index: 0, target: nil)
        emit(.step(index: 1, plan.steps[1]))
        emit(.target(toolbarButton(offset: -160), label: "New Note"))
        try await wait(0.5)
        // The user moved the mouse: takeover pauses the run.
        emit(.state(.paused))
        screenObserved = false
        try await checkpoint(.paused)
        resumed = false
        for _ in 0..<60 where !resumed { try await wait(0.1) }
        screenObserved = true
        emit(.state(.acting))
        emit(.note("Looking at the screen again"))
        try await wait(0.8)
        // A re-plan after the screen changed.
        let replan = Plan(steps: [
            Step(kind: .openApp, app: "Notes"),
            Step(kind: .key, keys: "cmd+n", doneWhen: "an empty note is open"),
            Step(kind: .type, target: "the note body", text: "Groceries\nmilk\neggs"),
        ])
        emit(.plan(replan))
        emit(.stepFinished(index: 0))
        emit(.step(index: 1, replan.steps[1]))
        try await wait(1.2)
        emit(.state(.failed))
        emit(.outcome(.failed("Couldn't find the New Note button.")))
        emit(.state(.idle))
        screenObserved = false
        try await checkpoint(.failed)
        try await wait(3.5)
    }

    private func questionTask() async throws {
        begin("What's the capital of Estonia?")
        emit(.state(.planning))
        try await wait(1.0)
        emit(.reply("Tallinn. It's on the north coast, about 80 km across the Gulf of Finland from Helsinki."))
        emit(.usage(Usage(input: 310, output: 28)))
        emit(.state(.done))
        emit(.outcome(.done(nil)))
        screenObserved = false
        try await checkpoint(.answer)
        try await wait(4)
        try await pointAtAppleMenuScript(request: "Where's the Apple menu?")
        try await checkpoint(.point)
        try await wait(3.5)
    }

    private func teachTask() async throws {
        begin("Show me how to turn on Dark Mode")
        emit(.state(.planning))
        try await wait(0.8)
        let plan = Plan(steps: [
            Step(kind: .point, target: "the Apple menu", text: "Click the Apple menu"),
            Step(kind: .point, target: "System Settings… in the Apple menu", text: "Choose System Settings…"),
            Step(kind: .point, target: "Appearance in the sidebar", text: "Click Appearance"),
        ])
        emit(.plan(plan))
        emit(.state(.acting))
        emit(.step(index: 0, plan.steps[0]))
        emit(.annotation(appleMenu(), label: "Click the Apple menu"))
        try await checkpoint(.teach)
        try await wait(3)
        emit(.stepFinished(index: 0))
        emit(.step(index: 1, plan.steps[1]))
        emit(.annotation(appleMenuItem(row: 6), label: "Choose System Settings…"))
        try await wait(3)
        emit(.stepFinished(index: 1))
        finish(.done("You're all set."), state: .done)
        try await wait(2.5)
    }

    private func stoppedTask() async throws {
        begin("Archive every newsletter in my inbox")
        emit(.state(.planning))
        try await wait(0.9)
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Mail"),
            Step(kind: .click, target: "the Newsletters smart mailbox"),
            Step(kind: .key, keys: "cmd+a"),
            Step(kind: .click, target: "the Archive button in the toolbar", risky: false),
        ])
        emit(.plan(plan))
        emit(.state(.acting))
        try await run(plan, index: 0, target: nil)
        emit(.step(index: 1, plan.steps[1]))
        emit(.target(field(row: 3), label: "Newsletters"))
        try await wait(0.6)
        if hold == .stopped {
            stop()
            FileHandle.standardError.write(Data("demo: holding stopped\n".utf8))
            return
        }
        try await wait(0.6)
        emit(.state(.stopped))
        emit(.outcome(.stopped("Stopped. Nothing sent.")))
        emit(.state(.idle))
        screenObserved = false
        try await wait(3)
    }

    private func correction(_ text: String) async {
        emit(.note(TypedTexts.correctionNote(text)))
        emit(.state(.planning))
        try? await Task.sleep(for: .milliseconds(900))
        emit(.state(.done))
        emit(.outcome(.done("Updated the plan with your correction.")))
        emit(.state(.idle))
        screenObserved = false
    }

    private func pointAtAppleMenu(request: String) async {
        try? await pointAtAppleMenuScript(request: request)
    }

    private func pointAtAppleMenuScript(request: String) async throws {
        begin(request)
        emit(.state(.routing))
        try await wait(0.3)
        let plan = Plan(steps: [Step(kind: .point, target: "the Apple menu at the top-left", text: "This is the Apple menu")])
        emit(.plan(plan))
        emit(.state(.acting))
        emit(.step(index: 0, plan.steps[0]))
        emit(.timing(Timing(observe: .milliseconds(38), reflex: .milliseconds(284), act: .milliseconds(4))))
        emit(.usage(Usage(input: 1_204, output: 36)))
        emit(.annotation(appleMenu(), label: "This is the Apple menu. Click it for About This Mac, Settings and Sleep."))
        try await wait(0.2)
        emit(.stepFinished(index: 0))
        finish(.done("That's the Apple menu, at the top-left."), state: .done)
    }

    // MARK: Helpers

    private func begin(_ text: String) {
        request = text
        screenObserved = true
        computerAudioOn = listensToComputer()
    }

    private func finish(_ outcome: Outcome, state: PilotState) {
        emit(.state(state))
        emit(.outcome(outcome))
        emit(.state(.idle))
        screenObserved = false
        computerAudioOn = false
    }

    private func run(_ plan: Plan, index: Int, target: CGRect?) async throws {
        emit(.step(index: index, plan.steps[index]))
        if let target {
            emit(.target(target, label: plan.steps[index].target))
            emit(.timing(Timing(observe: .milliseconds(31 + index * 3), reflex: .milliseconds(240 + index * 17),
                                act: .milliseconds(12 + index))))
        }
        try await wait(target == nil ? 0.9 : 1.1)
        emit(.stepFinished(index: index))
        emit(.usage(Usage(input: 1_180, output: 22)))
        try await wait(0.2)
    }

    private func review(_ step: Step) async throws -> Bool {
        confirmMode = switch approvalMode() {
        case .explicit: .explicit
        case .countdown(let seconds): .countdown(.seconds(seconds))
        case .automatic: .countdown(.seconds(ApprovalMode.defaultCountdownSeconds))
        }
        answer = nil
        emit(.state(.confirming))
        emit(.confirm(step))
        try await checkpoint(.review)
        // The looping demo approves on its own after 7 s so it keeps playing; a held scene waits.
        for _ in 0..<70 where answer == nil { try await wait(0.1) }
        return answer ?? true
    }

    private func emit(_ event: PilotEvent) {
        if case .state(let state) = event { self.state = state }
        continuation.yield(event)
    }

    private func wait(_ seconds: Double) async throws {
        try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        while heldByUser { try await Task.sleep(for: .milliseconds(100)) }
    }

    /// Holds forever at the scene named by --demo-scene.
    private func checkpoint(_ scene: Scene) async throws {
        guard scene == hold else { return }
        // Tells a screenshot script the scene is on screen.
        FileHandle.standardError.write(Data("demo: holding \(scene.rawValue)\n".utf8))
        while true { try await Task.sleep(for: .seconds(3600)) }
    }

    private func setMic(_ live: Bool) {
        micLive = live
        meter?.cancel()
        guard live else {
            micLevel = 0
            return
        }
        meter = Task { [weak self] in
            var phase = 0.0
            while !Task.isCancelled {
                phase += 0.55
                let level = 0.35 + 0.3 * sin(phase) + 0.25 * sin(phase * 2.7 + 1)
                self?.micLevel = min(1, max(0.05, level))
                try? await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    // MARK: Demo geometry, in global CG points (origin top-left of the main display, y down)

    private var mainFrame: CGRect {
        NSScreen.screens.first.map { CGRect(origin: .zero, size: $0.frame.size) } ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private var menuBarHeight: CGFloat {
        guard let screen = NSScreen.screens.first else { return 24 }
        return max(24, screen.frame.maxY - screen.visibleFrame.maxY)
    }

    /// A toolbar button in an imaginary window centred on the main display.
    private func toolbarButton(offset: CGFloat) -> CGRect {
        let frame = mainFrame
        return CGRect(x: frame.midX + 180 + offset, y: frame.minY + menuBarHeight + 120, width: 62, height: 28)
    }

    private func field(row: Int, height: CGFloat = 26) -> CGRect {
        let frame = mainFrame
        return CGRect(x: frame.midX - 280, y: frame.minY + menuBarHeight + 170 + CGFloat(row) * 38, width: 520, height: height)
    }

    private func appleMenu() -> CGRect {
        CGRect(x: 10, y: 0, width: 30, height: menuBarHeight)
    }

    private func appleMenuItem(row: Int) -> CGRect {
        CGRect(x: 14, y: menuBarHeight + 8 + CGFloat(row) * 22, width: 230, height: 22)
    }
}
