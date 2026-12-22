import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// The texts promise "password managers": every one Superdive knows is a sensitive app, by its bundle ID and its name.
@Suite struct PasswordManagersTests {
    private static let names = [
        "Passwords", "Keychain Access", "1Password", "Bitwarden", "Dashlane", "LastPass", "Proton Pass", "KeePassXC", "Enpass",
        "Keeper Password Manager", "NordPass", "Strongbox", "Strongbox Pro", "RoboForm",
    ]

    /// An ID missing from the scope check's own list would let a step drift into the app without a word.
    @Test func everyBuiltInAppIsKnownToTheScopeCheck() {
        #expect(Set(PilotSettings.passwordManagers).isSubset(of: PilotSettings.builtInSensitiveApps))
        for bundleID in PilotSettings.builtInSensitiveApps {
            #expect(ScopeGuard.sensitiveCanonical(forBundleID: bundleID, sensitiveApps: []) != nil, "\(bundleID)")
        }
    }

    @Test func openingOneIsOffScopeUnlessTheRequestNamesIt() {
        for name in Self.names {
            let step = Step(kind: .openApp, app: name)
            #expect(ScopeGuard.check(step, scope: ScopeGuard.scope(for: "summarise this page")) != nil, "\(name)")
            let named = ScopeGuard.scope(for: "open \(name) and look up the wifi login")
            #expect(ScopeGuard.check(step, scope: named) == nil, "\(name)")
        }
    }

    /// Settings saved before the app was built in don't list it: it counts all the same, for the cards and for who plans.
    @Test func anOlderSavedListDoesNotLeaveOneOut() async {
        let dashlane = AppInfo(name: "Dashlane", bundleID: "com.dashlane.dashlanephonefinal", pid: 9)
        let unsure = ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.2, y: 0.5, visible: 0.3) : .done(obs) }
        let rig = PilotRig(reflexes: unsure, plans: []) {
            $0.approval = .countdown(seconds: 3)
            $0.sensitiveApps = ["com.apple.Terminal"]
        }
        rig.eyes.app.set(dashlane)
        rig.ax.front.set(dashlane)
        rig.ax.find([UIElement(id: 1, role: "AXButton", label: "Copy", frame: CGRect(x: 470, y: 480, width: 80, height: 40),
                               actions: ["AXPress"], ownerBundleID: dashlane.bundleID)])
        rig.guardian.answer.set(false)
        #expect(await rig.run("click Copy") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)

        var settings = LocalVisionSettings()
        settings.backend = .localMLX
        settings.fastPlannerEnabled = true
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data([0xFF, 0xD8, 0xFF, 0xD9]), format: .jpeg,
                          pixelSize: CGSize(width: 1024, height: 640), displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        func request(in app: AppInfo) -> BrainRequest {
            BrainRequest(task: "click Copy", observation: Observation(frame: frame, app: app))
        }
        #expect(LocalFastPlannerPolicy.isEligible(request: request(in: AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 1)),
                                                  settings: settings, sensitiveApps: ["com.apple.Terminal"]))
        #expect(!LocalFastPlannerPolicy.isEligible(request: request(in: dashlane), settings: settings,
                                                   sensitiveApps: ["com.apple.Terminal"]))
    }
}
