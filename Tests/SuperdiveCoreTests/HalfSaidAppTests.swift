import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// An app opens while the user still speaks only when the rest of the sentence can't make its name mean something else:
/// "ava sõnumid" goes on "Slackis", "open messages" "in Slack". The finished sentence opens it as ever.
@Suite struct HalfSaidAppTests {
    private static let apps = ["Notes", "Numbers", "Safari", "Safari Technology Preview", "Mail", "Messages", "Music", "Photos", "Maps", "Calendar", "Contacts", "Reminders",
                               "Calculator", "Google Chrome", "Google Docs", "Slack", "Affinity Designer 2", "Finder", "System Settings", "Terminal",
                               "Adobe Photoshop 2026", "Microsoft Outlook", "QuickTime Player"]

    private struct Rig {
        let hands = RecordingHands()
        let ax = FakeAccessibility()
        let eyes = FakeEyes()
        let brain: ScriptedBrain
        let pilot: Pilot

        init(plans: [Plan] = []) {
            brain = ScriptedBrain(plans)
            var settings = PilotSettings()
            settings.settleTimeout = .milliseconds(5)
            settings.verifyTimeout = .milliseconds(60)
            pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: ScriptedReflexes { _, obs, _ in .done(obs) }, brain: brain, hands: hands,
                                            guardian: FakeGuard(), apps: FakeApps(names: HalfSaidAppTests.apps)), settings: settings)
            hands.onPerform.set { [ax, eyes] action in
                guard case .openApp(let name) = action else { return }
                let app = AppInfo(name: name, bundleID: "com.example.\(name.lowercased())", pid: 77)
                ax.front.set(app)
                eyes.app.set(app)
            }
        }

        var opened: [String] { hands.actions.get().compactMap { if case .openApp(let app) = $0 { app } else { nil } } }

        /// What opens while `partial` is all that is heard.
        func openedAhead(_ partial: String) async -> [String] {
            await pilot.prepare(partial)
            await pilot.waitForSpeculativeActions()
            try? await Task.sleep(for: .milliseconds(10))
            return opened
        }
    }

    @Test(arguments: [
        "ava sõnumid", "ava muusika", "ava fotod", "ava kalender", "ava märkmed", "ava kaardid", "ava kontaktid", "ava meeldetuletused", "käivita muusika", "ava Muusika",
        "open messages", "open music", "open photos", "open calendar", "open notes", "open maps", "open the calendar", "open contacts", "launch music",
        "open Google", "open Safari", "open terminal", "ava mail",
        // Several apps and sites have these, so a capital letter doesn't make them this Mac's app.
        "open Messages", "open Calendar", "open Mail", "switch to Music",
    ])
    func wordsThatMayGoOnOpenNothing(partial: String) async {
        #expect(await Rig().openedAhead(partial).isEmpty)
    }

    @Test(arguments: [
        ("open Numbers", "Numbers"), ("open Notes", "Notes"), ("open Terminal", "Terminal"), ("ava Notes", "Notes"), ("ava Kalkulaator", "Calculator"), ("ava kalkulaator", "Calculator"),
        ("open calculator", "Calculator"), ("open Google Chrome", "Google Chrome"), ("open Slack", "Slack"), ("open slack", "Slack"), ("open Affinity Designer", "Affinity Designer 2"),
        ("open Safari Technology Preview", "Safari Technology Preview"),
        // What people call them, without the maker, the year and the kind.
        ("open photoshop", "Adobe Photoshop 2026"), ("open outlook", "Microsoft Outlook"), ("open quicktime", "QuickTime Player"), ("ava photoshop", "Adobe Photoshop 2026"),
        // Everyday words, and still nothing else.
        ("open the notes app", "Notes"), ("open calendar app", "Calendar"), ("open system settings", "System Settings"),
    ])
    func aNameOpensAhead(partial: String, app: String) async {
        #expect(await Rig().openedAhead(partial) == [app])
    }

    /// The name is over once something else is to be done, and the wait for it was all there was to gain.
    @Test(arguments: [("open notes and write", "Notes"), ("open music and play", "Music"), ("ava muusika ja mängi", "Music"), ("ava märkmed ja kirjuta", "Notes")])
    func anEverydayNameWithTheNextThingOpensAhead(partial: String, app: String) async {
        #expect(await Rig().openedAhead(partial) == [app])
    }

    @Test(arguments: [("ava muusika", "Music"), ("ava sõnumid", "Messages"), ("open messages", "Messages"), ("open music", "Music"), ("ava kalender", "Calendar"), ("open Safari", "Safari")])
    func theFinishedSentenceOpensItAtOnce(request: String, app: String) async {
        let rig = Rig()
        #expect(await rig.openedAhead(request).isEmpty)
        #expect(await rig.pilot.run(request) == .done(nil))
        #expect(rig.opened == [app])
        #expect(rig.brain.requests.get().isEmpty)
    }

    /// The Brain plans on half a sentence too, and names Messages as readily.
    @Test(arguments: ["open messages in", "ava sõnumid Slackis Annale", "show my messages from", "kirjuta märkmed koosolekust", "write some notes about"])
    func thePlanMadeAheadOpensNothingTheWordsDontName(partial: String) async {
        for app in ["Messages", "Notes"] {
            let rig = Rig(plans: [Plan(steps: [Step(kind: .openApp, app: app), Step(kind: .key, keys: "cmd+n")])])
            #expect(await rig.openedAhead(partial).isEmpty, "\(app)")
        }
    }

    @Test func aNameFurtherOnInTheWordsOpensAheadToo() async {
        let rig = Rig(plans: [Plan(steps: [Step(kind: .openApp, app: "Numbers"), Step(kind: .key, keys: "cmd+n")])])
        #expect(await rig.openedAhead("make a table of my spending in Numbers") == ["Numbers"])
    }
}
