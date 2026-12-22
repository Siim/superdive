import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let installer = AppInfo(name: "Installer", bundleID: "com.apple.installer", pid: 7)

private func control(_ label: String, owner: String = "com.apple.installer", id: Int = 1, web: Bool = false) -> UIElement {
    UIElement(id: id, role: "AXButton", label: label, frame: CGRect(x: 450, y: 480, width: 100, height: 40), actions: ["AXPress"], inWebArea: web, ownerBundleID: owner)
}

/// Restarting, shutting down and logging out close every app on the Mac: the card waits for the user's answer, whoever asked
/// for it and however it is done. A countdown would do it to someone who has just turned away.
@Suite struct RestartCardTests {
    private static let origins: [RequestOrigin] = [.typed, .pushToTalk, .openMic, .later]

    private func rig(_ step: Step, label: String? = nil, owner: String = "com.apple.installer", web: Bool = false) -> PilotRig {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [step])])
        rig.ax.front.set(installer)
        rig.eyes.app.set(installer)
        if let label { rig.ax.elements.set([control(label, owner: owner, web: web)]) }
        return rig
    }

    @Test(arguments: [
        ("install the printer driver I just downloaded", "Restart"), ("restart my Mac", "Restart…"), ("shut down the computer", "Shut Down…"), ("log me out", "Log Out Jane Appleseed…"),
        ("tee arvutile taaskäivitus", "Restart…"), ("fix the Wi-Fi", "Restart…"), ("update everything", "Restart Now"), ("update everything", "Install and Restart"),
    ])
    func aClickThatEndsTheSessionWaitsForAnAnswer(request: String, label: String) async {
        for origin in Self.origins {
            for risky in [true, false] {
                let rig = rig(Step(kind: .click, target: "the \(label) button", risky: risky), label: label)
                rig.guardian.answer.set(false)
                #expect(await rig.run(request, origin: origin) == .stopped("Stopped. Nothing sent."))
                #expect(rig.guardian.modes.get() == [.explicit], "\(label), \(origin)")
                #expect(rig.hands.actions.get().isEmpty)
            }
        }
    }

    @Test(arguments: ["cmd+shift+q", "cmd+shift+option+q"])
    func soDoesAKey(keys: String) async {
        for request in ["log me out", "reply to Anna and log out", "logi mind välja", "close everything"] {
            for origin in Self.origins {
                let rig = rig(Step(kind: .key, keys: keys))
                rig.guardian.answer.set(false)
                _ = await rig.run(request, origin: origin)
                #expect(rig.guardian.modes.get() == [.explicit], "\(request), \(origin)")
                #expect(rig.hands.actions.get().isEmpty)
            }
        }
    }

    /// Several in one go are no way round it.
    @Test func soDoesOneOfSeveralClicks() async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [Step(kind: .click, target: "the Continue button"), Step(kind: .click, target: "the Restart button")])])
        rig.ax.elements.set([control("Restart")])
        rig.guardian.answer.set(false)
        _ = await rig.run("install the printer driver")
        #expect(rig.guardian.modes.get().last == .explicit)
    }

    /// It is no sending: the card doesn't say so, and the user's voice may answer it as before.
    @Test(arguments: ["log me out of this Mac", "log out", "logi mind välja", "close everything and log out"])
    func loggingOutByKeyIsNotCalledSending(request: String) async {
        let rig = rig(Step(kind: .key, keys: "cmd+shift+q", risky: true))
        _ = await rig.run(request)
        #expect(!rig.events.get().contains { if case .note(let text) = $0 { text.contains("sending") } else { false } })
        #expect(rig.guardian.reviewHands.get() == [nil])
        for keys in ["cmd+shift+q", "cmd+shift+option+q"] {
            let chord = KeyChord(parsing: keys)!
            #expect(ScopeGuard.checkKey(Step(kind: .key, keys: keys), chord: chord, scope: ScopeGuard.scope(for: request), app: testApp, focused: nil, sends: false, deletes: false) == nil)
        }
    }

    /// Still a card, still the usual one: a delete counts down, and what restarts something else or puts it off isn't this.
    @Test func otherCardsAreAsTheyWere() async {
        let delete = rig(Step(kind: .click, target: "the Delete button"), label: "Delete")
        _ = await delete.run("delete the draft")
        #expect(delete.guardian.modes.get() == [.countdown(.seconds(5))])
        for label in ["Restart Later", "Not Now", "Continue"] {
            let rig = rig(Step(kind: .click, target: "the \(label) button"), label: label)
            _ = await rig.run("install the printer driver")
            #expect(!rig.guardian.modes.get().contains(.explicit), "\(label)")
            #expect(rig.hands.actions.get().count == 1, "\(label)")
        }
        // A site's Log Out closes nothing.
        let site = rig(Step(kind: .click, target: "the Log Out link"), label: "Log Out", web: true)
        _ = await site.run("log out of my account")
        #expect(site.guardian.modes.get() == [.countdown(.seconds(5))])
    }
}
