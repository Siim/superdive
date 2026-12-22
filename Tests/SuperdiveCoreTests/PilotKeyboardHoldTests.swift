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

    /// With Keep focus off, opening the field pauses the task instead.
    @Test func keepFocusOffHoldsNothing() async {
        let rig = WebRig(open: "https://www.youtube.com/") { $0.keepFocus = .off }
        await rig.pilot.setHUDFocused(true)
        _ = await rig.pilot.run("play jazz on youtube", origin: .typed)
        #expect(rig.mac.specs.count == 1)
    }
}
