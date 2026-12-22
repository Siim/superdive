import Foundation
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

    @Test(arguments: [\UpdateMoment.hasTask, \.hearing, \.composing, \.speaking, \.downloading, \.windowOpen])
    func neverInTheMiddleOfAnything(_ busy: WritableKeyPath<UpdateMoment, Bool> & Sendable) {
        for asked in [false, true] {
            var clock = UpdateClock(now: start)
            var moment = quietMoment()
            moment[keyPath: busy] = true
            let look12 = clock.mayInstall(moment, now: start.addingTimeInterval(86_400), asked: asked)
            #expect(!look12)
        }
    }

    @Test func askedForItInstallsAsSoonAsNothingRuns() {
        var clock = UpdateClock(now: start)
        let look13 = clock.mayInstall(quietMoment { $0.idleSeconds = 0 }, now: start, asked: true)
        #expect(look13)
    }

    // MARK: The way back

    private func defaults() -> UserDefaults { UserDefaults(suiteName: "superdive.tests.update.\(UUID().uuidString)")! }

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
