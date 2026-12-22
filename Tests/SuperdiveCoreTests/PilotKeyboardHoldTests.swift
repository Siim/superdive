import Foundation
import Testing
@testable import SuperdiveCore

/// What the user types in the HUD during a task stays in the HUD (Keep focus: Automatic): a `mac` step that brings an app
/// to the front, and the keyboard with it, waits until they are done, as typing and keys do.
@Suite struct PilotKeyboardHoldTests {
    static let takesTheKeyboard = ["open https://www.youtube.com/", "search youtube: jazz", "open folder ~/Downloads",
                                   "arrange Safari left | Notes right", "arrange swap Safari | Notes"]
    static let leavesTheKeyboard = ["volume 30", "arrange back", "arrange this left", "arrange swap"]

    private func rig(_ specs: String...) -> WebRig {
        WebRig(plans: specs.map { Plan(steps: [Step(kind: .mac, text: $0)]) }) { $0.keepFocus = .automatic }
    }

    private func reachedTheStep(_ rig: WebRig, _ task: Task<Outcome, Never>) async {
        #expect(await Starved.eventually { rig.brain.requests.get().count == 1 })
        try? await Task.sleep(for: .milliseconds(80))
    }

    @Test(arguments: takesTheKeyboard) func aStepThatTakesTheKeyboardWaitsForTheUsersWords(spec: String) async throws {
        try #require(MacCommand(spec: spec) != nil)
        let rig = rig(spec)
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.pilot.run("play jazz on youtube, with my windows side by side", origin: .typed) }
        await reachedTheStep(rig, task)
        #expect(rig.mac.specs.isEmpty, "the browser would take the rest of the sentence, and its Return")
        #expect(await rig.pilot.isPaused == false)
        await rig.pilot.setHUDFocused(false)
        _ = await task.value
        #expect(rig.mac.specs == [spec])
    }

    @Test(arguments: leavesTheKeyboard) func anyOtherGoesOn(spec: String) async throws {
        try #require(MacCommand(spec: spec) != nil)
        let rig = rig(spec)
        await rig.pilot.setHUDFocused(true)
        _ = await rig.pilot.run("play jazz on youtube, with my windows side by side", origin: .typed)
        #expect(rig.mac.specs == [spec])
    }

    @Test func aCorrectionTypedMeanwhileMeansThePageNeverOpens() async {
        let rig = rig("open https://www.youtube.com/", "volume 30")
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.pilot.run("play jazz on youtube", origin: .typed) }
        await reachedTheStep(rig, task)
        #expect(await rig.pilot.steer("no, just turn it down", origin: .typed))
        await rig.pilot.setHUDFocused(false)
        _ = await task.value
        #expect(rig.mac.specs == ["volume 30"])
    }

    /// The user's own "open youtube", and they are typing the next thing already.
    @Test func thePageTheUserAskedForWaitsToo() async {
        let rig = WebRig { $0.keepFocus = .automatic }
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.pilot.run("open youtube", origin: .typed) }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(rig.mac.specs.isEmpty)
        await rig.pilot.setHUDFocused(false)
        #expect(await task.value == .done(nil))
        #expect(rig.mac.specs.count == 1)
    }

    /// Whoever asked for it may be at their phone: they are told that it waits, and that it goes on.
    @Test(arguments: [(KeepFocusMode.automatic, RequestOrigin.typed), (.automatic, .cli), (.off, .cli), (.off, .later)])
    func aTaskOfTheUsersOwnSaysThatItWaits(keep: KeepFocusMode, origin: RequestOrigin) async {
        let rig = WebRig { $0.keepFocus = keep }
        let events = rig.pilot.events, seen = Locked<[PilotEvent]>([])
        let reading = Task { for await event in events { seen.mutate { $0.append(event) } } }
        defer { reading.cancel() }
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.pilot.run("open youtube", origin: origin) }
        #expect(await Starved.eventually { seen.get().contains(.note(Pilot.heldForTypingNote)) })
        #expect(!seen.get().contains(.note(Pilot.typingOverNote)) && rig.mac.specs.isEmpty)
        await rig.pilot.setHUDFocused(false)
        #expect(await task.value == .done(nil))
        #expect(await Starved.eventually { seen.get().contains(.note(Pilot.typingOverNote)) })
    }

    /// Taken over while it waited: the pause holds it from there.
    @Test func aPauseThatComesMeanwhileHoldsItOn() async {
        let rig = rig("open https://www.youtube.com/")
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.pilot.run("play jazz on youtube", origin: .typed) }
        await reachedTheStep(rig, task)
        await rig.pilot.pause()
        await rig.pilot.setHUDFocused(false)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(rig.mac.specs.isEmpty)
        await rig.pilot.resume()
        _ = await task.value
        #expect(rig.mac.specs == ["open https://www.youtube.com/"])
    }

    // MARK: An app that opens, and a click that brings one forward

    private static let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 77)
    private static let goes = CGRect(x: 450, y: 450, width: 100, height: 100)

    /// Notes in front, `label` in the middle of the screen, in a window of `owner`'s.
    private func screenRig(_ steps: [Step], further: [Plan] = [], owner: String = "com.apple.Notes", window: String? = nil, keepFocus: KeepFocusMode = .automatic) -> PilotRig {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: steps)] + further) { $0.keepFocus = keepFocus }
        rig.ax.front.set(Self.notes)
        rig.eyes.app.set(Self.notes)
        rig.ax.elements.set([UIElement(id: 1, role: "AXButton", label: "New", frame: Self.goes, actions: ["AXPress"], ownerBundleID: owner)])
        rig.ax.windowOwnerAnswer.set { _ in window ?? owner }
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] action in
            guard case .openApp(let name) = action else { return }
            let app = AppInfo(name: name, bundleID: "com.apple.\(name)", pid: 78)
            ax.front.set(app)
            eyes.app.set(app)
        }
        return rig
    }

    private static let opens = Step(kind: .openApp, app: "Safari")
    private static let clicks = Step(kind: .click, target: "the New button")

    @Test(arguments: [(opens, "com.apple.Notes"), (clicks, "com.apple.dock"), (clicks, "com.apple.Safari"), (clicks, "com.apple.finder")])
    func whatBringsAnotherAppForwardWaits(step: Step, owner: String) async {
        let rig = screenRig([step], owner: owner)
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.run("compare it with the page", origin: .typed) }
        #expect(await Starved.eventually { rig.brain.requests.get().count == 1 })
        try? await Task.sleep(for: .milliseconds(120))
        #expect(rig.hands.actions.get().isEmpty, "the app would get the rest of the sentence, and its Return")
        #expect(await rig.pilot.isPaused == false)
        await rig.pilot.setHUDFocused(false)
        #expect(await task.value == .done(nil))
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test(arguments: [opens, clicks]) func aCorrectionMeansItNeverComes(step: Step) async {
        let rig = screenRig([step], further: [Plan(steps: [Step(kind: .scroll, direction: .down)])], owner: "com.apple.dock")
        await rig.pilot.setHUDFocused(true)
        let task = Task { await rig.run("compare it with the page", origin: .typed) }
        #expect(await Starved.eventually { rig.brain.requests.get().count == 1 })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await rig.pilot.steer("no, just scroll down", origin: .typed))
        await rig.pilot.setHUDFocused(false)
        _ = await task.value
        #expect(rig.hands.actions.get().allSatisfy { if case .scroll = $0 { true } else { false } })
        #expect(rig.hands.actions.get().count == 1)
    }

    /// Their own "open Safari", with the next thing half typed; also as the first half of a longer request, and while they speak.
    @Test func theUsersOwnOpenWaitsToo() async {
        for request in ["open Safari", "open Safari and compare the prices"] {
            let rig = screenRig([Self.opens])
            await rig.pilot.setHUDFocused(true)
            await rig.pilot.prepare(request)
            await rig.pilot.waitForSpeculativeActions()
            let task = Task { await rig.run(request, origin: .typed) }
            try? await Task.sleep(for: .milliseconds(150))
            #expect(rig.hands.actions.get().isEmpty, "\(request)")
            await rig.pilot.setHUDFocused(false)
            _ = await task.value
            #expect(rig.hands.actions.get().filter { $0 == .openApp("Safari") }.count == 1, "\(request)")
        }
    }

    /// A click in the app in front leaves the keyboard where it is, and nothing waits with Keep focus off.
    @Test func whatStaysInFrontGoesOn() async {
        let own = screenRig([Self.clicks])
        await own.pilot.setHUDFocused(true)
        #expect(await own.run("add a new one", origin: .typed) == .done(nil))
        #expect(own.hands.actions.get().count == 1)
        let off = screenRig([Self.opens], keepFocus: .off)
        await off.pilot.setHUDFocused(true)
        #expect(await off.run("compare it with the page", origin: .typed) == .done(nil))
        #expect(off.hands.actions.get() == [.openApp("Safari")])
    }

    /// Nobody typing: not one more look at the screen than before.
    @Test func withoutTypingNoStepLooksOnceMore() async {
        func looks(typing: Bool) async -> (windows: Int, fronts: Int) {
            let rig = screenRig([Self.clicks])
            let fronts = Locked(0)
            rig.ax.onFrontmost.set { fronts.mutate { $0 += 1 } }
            if typing { await rig.pilot.setHUDFocused(true) }
            _ = await rig.run("add a new one", origin: .typed)
            return (rig.ax.windowOwnerCalls.get().count, fronts.get())
        }
        let usual = await looks(typing: false), typing = await looks(typing: true)
        #expect(typing.windows == usual.windows + 1 && typing.fronts == usual.fronts + 1, "asked only while they type")
    }

    /// With Keep focus off, opening the field pauses the task instead.
    @Test func keepFocusOffHoldsNothing() async {
        let rig = WebRig(open: "https://www.youtube.com/") { $0.keepFocus = .off }
        await rig.pilot.setHUDFocused(true)
        _ = await rig.pilot.run("play jazz on youtube", origin: .typed)
        #expect(rig.mac.specs.count == 1)
    }
}
