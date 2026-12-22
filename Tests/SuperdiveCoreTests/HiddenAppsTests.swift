import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
private let onePassword = HiddenApp(bundleID: "com.1password.1password", name: "1Password")

/// The one rule: is this app hidden from Superdive?
@Suite struct HiddenAppsTests {
    @Test func anAppIsHiddenWithEverythingShippedInIt() {
        let hidden = HiddenApps([onePassword])
        #expect(hidden.hides("com.1password.1password"))
        #expect(hidden.hides("COM.1Password.1Password"))
        #expect(hidden.hides("com.1password.1password.helper"))
        #expect(!hidden.hides("com.1password.1password8"))
        #expect(!hidden.hides("com.1password"))
        #expect(!hidden.hides(nil))
        #expect(!hidden.hides(""))
        #expect(!HiddenApps([HiddenApp(bundleID: "", name: "")]).hides("com.apple.mail"))
        #expect(hidden.app(among: [nil, "com.apple.mail", "com.1password.1password.helper"]) == onePassword)
    }

    @Test func withNothingHiddenItSaysSoAndNeverAsks() {
        let hidden = HiddenApps()
        #expect(!hidden.isActive)
        #expect(hidden.hiddenNow.isEmpty)
        #expect(!hidden.hides("com.apple.mail"))
        #expect(hidden.revision == 0)
    }

    /// A capture filter made before a change must know it is out of date, and one made after nothing changed must not.
    @Test func theRevisionMovesOnlyWhenWhatIsHiddenChanges() {
        let hidden = HiddenApps()
        #expect(hidden.set([signal]) == [signal])
        let first = hidden.revision
        #expect(first > 0)
        #expect(hidden.set([signal]) == [])
        #expect(hidden.revision == first)
        #expect(hidden.set([signal, onePassword]) == [onePassword])
        #expect(hidden.revision > first)
        let second = hidden.revision
        #expect(hidden.set([]) == [])
        #expect(hidden.revision > second)
        #expect(!hidden.isActive)
    }

    @Test func anAllowanceShowsOneAppUntilTheTaskEnds() {
        let hidden = HiddenApps([signal, onePassword])
        hidden.allow(signal)
        #expect(!hidden.hides(signal.bundleID))
        #expect(hidden.hides(onePassword.bundleID))
        #expect(hidden.hiddenNow == [onePassword])
        #expect(hidden.apps == [signal, onePassword])
        // Changing the list in Settings meanwhile doesn't take back what the task may see, or give it more.
        hidden.set([signal])
        #expect(!hidden.isActive)
        #expect(hidden.endAllowances() == [signal])
        #expect(hidden.hides(signal.bundleID))
        #expect(hidden.endAllowances() == [])
        // Taken off the list, there is nothing left to allow.
        hidden.allow(signal)
        hidden.set([])
        hidden.set([signal])
        #expect(hidden.hides(signal.bundleID))
    }

    /// A yes is for one task. What goes on beside it or after it (computer audio, watches, agents, the phone) goes by the
    /// user's list alone, and notices nothing.
    @Test func anAllowanceIsForTheTaskOnly() {
        let hidden = HiddenApps([signal], ownersOf: { $0 == 7 ? [signal.bundleID] : [] })
        let outside = hidden.outsideTask
        let revision = outside.revision
        hidden.allow(signal)
        #expect(!hidden.isActive && !hidden.hides(signal.bundleID))
        #expect(outside.isActive && outside.hides(signal.bundleID))
        #expect(outside.hiddenNow == [signal])
        #expect(outside.ownersOf?(7) == [signal.bundleID])
        #expect(outside.revision == revision, "no new sound filter for it")
        hidden.endAllowances()
        #expect(outside.revision == revision)
        // It follows the list itself.
        hidden.set([signal, onePassword])
        #expect(outside.apps == [signal, onePassword])
        hidden.set([])
        #expect(!outside.isActive)
        #expect(outside.outsideTask === outside)
        #expect(HiddenApps([signal]).outsideTask.hides(signal.bundleID))
    }

    @Test func aHiddenAppInFrontHasNoName() {
        let hidden = HiddenApps([signal])
        let front = AppInfo(name: "Signal", bundleID: signal.bundleID, pid: 7)
        let masked = hidden.masked(front)
        #expect(masked.isHiddenApp)
        #expect(masked.name == "the hidden app")
        #expect(masked.bundleID == nil)
        #expect(masked.pid == 7)
        let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 8)
        #expect(hidden.masked(notes) == notes)
    }

    @Test func theSavedListIsReadEntryByEntry() {
        let data = Data("""
            {"voiceMode":"openMic","hiddenApps":[{"bundleID":"org.whispersystems.signal-desktop","name":"Signal","later":1},
            7, null, {"name":"No ID"}, {"bundleID":""}, {"bundleID":"com.1password.1password"}]}
            """.utf8)
        #expect(HiddenApps.saved(in: data) == [signal, HiddenApp(bundleID: "com.1password.1password",
                                                                 name: "com.1password.1password")])
        #expect(HiddenApps.saved(in: Data("{}".utf8)) == [])
        #expect(HiddenApps.saved(in: Data("nonsense".utf8)) == [])
        #expect(HiddenApps.saved(in: nil) == [])
    }

    @Test func hidingAnAppForgetsTheStepsSavedInIt() async {
        let store = RecipeStore(fileURL: nil)
        let key = Step(kind: .key, keys: "cmd+a")
        await store.save(Recipe(key: "in signal", app: signal.bundleID, steps: [key]))
        await store.save(Recipe(key: "opens signal", app: Recipe.anyApp, steps: [Step(kind: .openApp, app: "signal"), key]))
        await store.save(Recipe(key: "in notes", app: "com.apple.Notes", steps: [key]))
        await store.remove(about: [signal])
        #expect(await store.recipe(key: "in signal", app: signal.bundleID) == nil)
        #expect(await store.recipe(key: "opens signal", app: "com.apple.Notes") == nil)
        #expect(await store.recipe(key: "in notes", app: "com.apple.Notes") != nil)
        #expect(Recipe.appKey(for: .hiddenApp(pid: 3)) == nil)
    }
}
