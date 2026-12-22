import AppKit
import Foundation
import SwiftUI
import Testing

/// Settings › Updates: when a downloaded update may close Superdive, and how it comes back (`UpdateLogic`).
@Suite struct AppUpdateTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func quietMoment(_ change: (inout UpdateMoment) -> Void = { _ in }) -> UpdateMoment {
        var moment = UpdateMoment(idleSeconds: 10_000)
        change(&moment)
        return moment
    }

    @Test func waitsForFiveQuietMinutes() {
        var clock = UpdateClock(now: start)
        let look1 = clock.mayInstall(quietMoment(), now: start.addingTimeInterval(299), asked: false)
        #expect(!look1)
        let look2 = clock.mayInstall(quietMoment(), now: start.addingTimeInterval(300), asked: false)
        #expect(look2)
    }

    @Test func aRecentTouchHoldsItBack() {
        var clock = UpdateClock(now: start)
        let look3 = clock.mayInstall(quietMoment { $0.idleSeconds = 20 }, now: start.addingTimeInterval(900), asked: false)
        #expect(!look3)
    }

    /// A user who sits back and talks touches nothing, so the last task counts as much as the last key.
    @Test func aUserWhoOnlyTalksIsNotInterrupted() {
        var clock = UpdateClock(now: start)
        let look4 = clock.mayInstall(quietMoment { $0.hasTask = true }, now: start.addingTimeInterval(600), asked: false)
        #expect(!look4)
        let look5 = clock.mayInstall(quietMoment(), now: start.addingTimeInterval(610), asked: false)
        #expect(!look5)
        let look6 = clock.mayInstall(quietMoment(), now: start.addingTimeInterval(899), asked: false)
        #expect(!look6)
        let look7 = clock.mayInstall(quietMoment(), now: start.addingTimeInterval(900), asked: false)
        #expect(look7)
    }

    /// "Open Notes" takes 200 ms and is looked at every 5 s: only the count of started tasks gives it away.
    @Test func aTaskBetweenTwoLooksCounts() {
        var clock = UpdateClock(now: start)
        let look8 = clock.mayInstall(quietMoment { $0.tasksStarted = 3 }, now: start.addingTimeInterval(100), asked: false)
        #expect(!look8)
        let look9 = clock.mayInstall(quietMoment { $0.tasksStarted = 4 }, now: start.addingTimeInterval(400), asked: false)
        #expect(!look9)
        let look10 = clock.mayInstall(quietMoment { $0.tasksStarted = 4 }, now: start.addingTimeInterval(699), asked: false)
        #expect(!look10)
        let look11 = clock.mayInstall(quietMoment { $0.tasksStarted = 4 }, now: start.addingTimeInterval(700), asked: false)
        #expect(look11)
    }

    @Test(arguments: [\UpdateMoment.hasTask, \.hearing, \.composing, \.speaking, \.downloading, \.unsavedText])
    func neverInTheMiddleOfAnything(_ busy: WritableKeyPath<UpdateMoment, Bool> & Sendable) {
        for asked in [false, true] {
            var clock = UpdateClock(now: start)
            var moment = quietMoment()
            moment[keyPath: busy] = true
            let look12 = clock.mayInstall(moment, now: start.addingTimeInterval(86_400), asked: asked)
            #expect(!look12)
        }
    }

    /// The update button is in Settings: Settings being open must not hold back what it was pressed for.
    @Test func openWindowsHoldBackOnlyAnUpdateNobodyAskedFor() {
        for asked in [false, true] {
            var clock = UpdateClock(now: start)
            let goes = clock.mayInstall(quietMoment { $0.windowOpen = true }, now: start.addingTimeInterval(86_400), asked: asked)
            #expect(goes == asked)
        }
        #expect(quietMoment { $0.windowOpen = true }.isBusy)
    }

    @Test func aHeldUpdateSaysWhatItWaitsFor() {
        #expect(quietMoment().hold == nil)
        #expect(quietMoment { $0.windowOpen = true }.hold == nil)
        #expect(quietMoment { $0.hasTask = true }.hold == .busy)
        #expect(quietMoment { $0.downloading = true; $0.hasTask = true }.hold == .downloading)
        // What only the user can do something about comes first.
        #expect(quietMoment { $0.unsavedText = true; $0.hasTask = true }.hold == .unsavedText)
        #expect(UpdateCopy.waiting(.unsavedText).contains("Save or clear it"))
        #expect(UpdateCopy.waiting(.downloading).contains("once the model has downloaded"))
        #expect(UpdateCopy.waiting(.busy).contains("as soon as Superdive isn't busy"))
        #expect(UpdateCopy.footer.contains("closes Settings and Setup for it"))
    }

    @Test func theWindowsCloseForItAndTheReasonShows() throws {
        let app = try AppSource("Sources/Superdive/AppModel.swift")
        let updates = try #require(app.body(of: "private func startUpdates(after note: UpdateHandoff?)"))
        #expect(updates.contains("for window in [self.settingsWindow, self.setupWindow] { window?.close() }"))
        #expect(try #require(app.body(of: "func checkForUpdates()")).contains("tell(UpdateCopy.waiting(hold))"))
        let updater = try AppSource("Sources/Superdive/Support/Updater.swift")
        // Sparkle's own "Install and Relaunch" asks for it too.
        #expect(try #require(updater.body(of: "shouldPostponeRelaunchForUpdate item: SUAppcastItem")).contains("guard owner.holdsAsked else"))
        let section = try #require(try AppSource("Sources/Superdive/Settings/SettingsView.swift").body(of: "struct UpdatesSection: View"))
        #expect(section.contains("Text(UpdateCopy.waiting(hold))"))
    }

    // MARK: Text that isn't saved yet

    @MainActor @Observable final class DraftModel {
        var text = ""
        var shown = true
    }

    private struct DraftView: View {
        let form: DraftModel
        var body: some View {
            VStack { if form.shown { Text("Name").unsaved(form.text) } }
        }
    }

    /// The window is never shown.
    @MainActor @Test func aDraftCountsUntilItIsSavedClearedOrGone() async {
        let drafts = UnsavedText(), form = DraftModel()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DraftView(form: form).environment(\.unsavedText, drafts))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(!drafts.exists)
        form.text = "wiki"
        #expect(await Starved.eventually { host.layoutSubtreeIfNeeded(); return drafts.exists })
        form.text = "  "
        #expect(await Starved.eventually { host.layoutSubtreeIfNeeded(); return !drafts.exists })
        form.text = "wiki"
        #expect(await Starved.eventually { host.layoutSubtreeIfNeeded(); return drafts.exists })
        form.shown = false
        #expect(await Starved.eventually { host.layoutSubtreeIfNeeded(); return !drafts.exists })
    }

    /// Every field in Settings and Setup that keeps its text to itself until a button is pressed is one an update waits for.
    @Test func everyDraftFieldIsWatched() throws {
        // Written back to the settings on every change.
        let saved = ["slowTyping", "portText"]
        var drafts = 0
        for (path, text) in try AppSettingsCopyTests.sources(in: ["Settings", "Setup"]) {
            let own = text.matches(of: /@State private var (\w+)(: String)? = ""/).map { String($0.output.1) }
            for name in own where !saved.contains(name) && text.contains("text: $\(name)") {
                drafts += 1
                #expect(text.contains(try Regex("\\.unsaved\\([^)]*\\b\(name)\\b")), "\(path): \(name)")
            }
        }
        #expect(drafts >= 7)
    }

    @Test func askedForItInstallsAsSoonAsNothingRuns() {
        var clock = UpdateClock(now: start)
        let look13 = clock.mayInstall(quietMoment { $0.idleSeconds = 0 }, now: start, asked: true)
        #expect(look13)
    }

    // MARK: The way back

    private func defaults() -> UserDefaults { MemoryDefaults(suiteName: "superdive.tests.update.\(UUID().uuidString)")! }

    private func note(_ version: String = "0.3.0") -> UpdateHandoff {
        UpdateHandoff(version: version, sessionOpen: true, minimized: true, micOpen: true, savedAt: start)
    }

    @Test func theNewVersionOpensAsTheOldOneClosed() {
        let store = defaults()
        note().save(to: store)
        #expect(UpdateHandoff.take(from: store, version: "0.3.0", now: start.addingTimeInterval(8)) == note())
        #expect(UpdateHandoff.take(from: store, version: "0.3.0", now: start.addingTimeInterval(9)) == nil, "read once")
    }

    /// The microphone must not open by itself days later, or when the update didn't happen.
    @Test func anOldNoteOrAnotherVersionOpensNothing() {
        let store = defaults()
        note().save(to: store)
        #expect(UpdateHandoff.take(from: store, version: "0.3.0", now: start.addingTimeInterval(301)) == nil)
        note().save(to: store)
        #expect(UpdateHandoff.take(from: store, version: "0.2.1", now: start.addingTimeInterval(8)) == nil)
        #expect(store.data(forKey: UpdateHandoff.defaultsKey) == nil)
    }

    @Test func theMenuSaysWhatAClickDoes() {
        #expect(UpdateCopy.menuTitle(ready: nil, available: nil) == "Check for Updates…")
        #expect(UpdateCopy.menuTitle(ready: nil, available: "0.3.0") == "Superdive 0.3.0 Is Available…")
        #expect(UpdateCopy.menuTitle(ready: "0.3.0", available: nil) == "Update to 0.3.0 and Reopen")
    }

    // MARK: What ships

    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// A key, feed or check lost from Info.plist strands every installed copy, or lets an unsigned one in.
    @Test func infoPlistDemandsSignedUpdates() throws {
        let data = try Data(contentsOf: root.appending(path: "Sources/Superdive/Info.plist"))
        let info = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(info["SUFeedURL"] as? String == "https://github.com/Siim/superdive/releases/latest/download/appcast.xml")
        #expect(info["SUPublicEDKey"] as? String == "YLx2gGTrFvCw7C5Tgc+lX3TkBOOgfqIPvhJfSaEF5iE=")
        for key in ["SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "SUVerifyUpdateBeforeExtraction",
                    "SURequireSignedFeed", "SURequireFeedBundleIdentifier"] {
            #expect(info[key] as? Bool == true, "\(key)")
        }
        #expect(info["SUAllowsPackageUpdates"] as? Bool == false)
        #expect(info["SUEnableSystemProfiling"] == nil, "nothing about the Mac is sent")
    }

    /// `CFBundleVersion` decides what is newer, and the CLI prints the same version as the app.
    @Test func versionsAgree() throws {
        let data = try Data(contentsOf: root.appending(path: "Sources/Superdive/Info.plist"))
        let info = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let source = try String(contentsOf: root.appending(path: "Sources/SuperdiveMac/SuperdiveMac.swift"), encoding: .utf8)
        let version = try #require(info["CFBundleShortVersionString"] as? String)
        #expect(source.contains("\"\(version)\""))
        #expect(Int(info["CFBundleVersion"] as? String ?? "") != nil)
    }
}
