import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// A clock that only moves when somebody sleeps.
private final class WatchClock: Sendable {
    let time = Locked(LaterFixture.now)
    private let sleeps = Locked(0)
    @Sendable func now() -> Date { time.get() }
    @Sendable func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        time.mutate { $0 += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
        // Two hours are thousands of sleeps: the other tests get a turn now and then, not at each one.
        sleeps.mutate { $0 += 1 }
        if sleeps.get() % 100 == 0 { await Task.yield() }
    }
    var elapsed: TimeInterval { time.get().timeIntervalSince(LaterFixture.now) }
}

private struct Scene {
    var cells: Set<Int> = []
    var text: [String] = ["Exporting film", "Cancel"]
}

/// A window whose looks are drawn from the time that passed.
private final class DrawnWindow: WatchEyes, @unchecked Sendable {
    let clock: WatchClock
    let draw: @Sendable (TimeInterval) throws -> Scene
    let looks = Locked(0)
    let stopped = Locked(false)

    init(_ clock: WatchClock, _ draw: @escaping @Sendable (TimeInterval) throws -> Scene) {
        self.clock = clock
        self.draw = draw
    }

    func glance() async throws -> LumaGrid {
        looks.mutate { $0 += 1 }
        var grid = LumaGrid(repeating: 40)
        for cell in try draw(clock.elapsed).cells { grid.cells[cell] = 200 }
        return grid
    }
    func look() async throws -> Observation { Observation(frame: makeFrame(), app: AppInfo(name: "Xcode", pid: 5), elements: []) }
    func text(in observation: Observation) async -> [String] { (try? draw(clock.elapsed).text) ?? [] }
    func stop() async { stopped.set(true) }
}

private struct Rig {
    let clock = WatchClock()
    let asks = Locked<[TimeInterval]>([])
    let news = Locked<[WatchNews]>([])

    func run(minutes: Double = 120, condition: String = "the export finishes", draw: @escaping @Sendable (TimeInterval) throws -> Scene,
             locked: @escaping @Sendable (TimeInterval) -> Bool = { _ in false },
             answer: @escaping @Sendable (TimeInterval) throws -> (Double, Double)) async -> (end: WatchEnd?, window: DrawnWindow) {
        let window = DrawnWindow(clock, draw)
        let loop = WatchLoop(question: WatchQuestion(condition: condition), until: LaterFixture.now + minutes * 60, eyes: window,
                             ask: { [clock, asks] _, _ in
                                 asks.mutate { $0.append(clock.elapsed) }
                                 let (isTrue, isStuck) = try answer(clock.elapsed)
                                 return (isTrue, isStuck)
                             }, isLocked: { [clock] in locked(clock.elapsed) }, now: clock.now, sleep: clock.sleep)
        let end = await loop.run { [news] item in news.mutate { $0.append(item) } }
        return (end, window)
    }
}

@Suite struct WatchLoopTests {
    /// Done after three minutes, with a caret blinking all along: said within five seconds, and hardly any questions before.
    @Test func itFiresSoonAfterItHappened() async {
        for offset in stride(from: 0.0, to: 1.5, by: 0.15) {
            let rig = Rig(), done = 180 + offset
            let run = await rig.run { time in
                Scene(cells: Set((time >= done ? Array(300..<420) : []) + (Int(time / 0.53) % 2 == 0 ? [77] : [])),
                      text: time >= done ? ["Export finished", "Show in Finder"] : ["Exporting film", "Cancel"])
            } answer: { time in (time >= done ? 0.95 : 0.03, 0.02) }
            #expect(run.end == .happened(already: false))
            #expect(rig.clock.elapsed - done < 5, "took \(rig.clock.elapsed - done) s")
            #expect(rig.asks.get().filter { $0 < done }.count <= 6)
            #expect(run.window.stopped.get())
        }
    }

    /// A picture that is all movement, two cells in five at a time.
    private static let video: [Set<Int>] = (0..<5).map { shift in Set((0..<LumaGrid.cellCount).filter { ($0 * 7 + shift) % 5 < 2 }) }

    /// Never done: no alarm, however busy the window, few questions, and it says that the time is up.
    @Test func aWindowThatNeverFinishesIsNeverAnAlarm() async {
        let scenes: [(String, Int, @Sendable (TimeInterval) -> Scene)] = [
            ("still", 1, { _ in Scene() }),
            ("clock", 30, { time in Scene(cells: [Int(time / 60) % 5 + 60], text: ["Exporting film", "12:\(Int(time / 60) % 60)"]) }),
            ("spinner", 30, { time in Scene(cells: Set((0..<6).map { 900 + ($0 + Int(time * 4)) % 12 })) }),
            ("progress bar", 30, { time in Scene(cells: Set(1000..<1000 + min(60, Int(time / 120))), text: ["Exporting film \(Int(time / 72))%"]) }),
            ("video", 30, { time in Scene(cells: Self.video[Int(time * 2) * 13 % 5]) }),
            ("chat", 100, { time in Scene(cells: Set(Int(time / 20) % 40 * 10..<Int(time / 20) % 40 * 10 + 8), text: ["message \(String(repeating: "x", count: Int(time / 20) % 50))"]) }),
        ]
        for (name, most, draw) in scenes {
            let rig = Rig()
            let run = await rig.run(minutes: 40, draw: draw) { _ in (0.05, 0.05) }
            #expect(run.end == .expired, "\(name)")
            #expect(rig.asks.get().count <= most, "\(name) asked \(rig.asks.get().count) times")
            #expect(rig.news.get().isEmpty, "\(name)")
        }
    }

    /// All of the window moves all the time, so only its text can tell.
    @Test func newWordsAreFoundInAWindowThatNeverHoldsStill() async {
        let rig = Rig()
        let run = await rig.run(minutes: 20) { time in
            Scene(cells: Self.video[Int(time * 2) * 13 % 5], text: time >= 300 ? ["Stream ended"] : ["Live"])
        } answer: { time in (time >= 300 ? 0.95 : 0.05, 0) }
        #expect(run.end == .happened(already: false))
        #expect(rig.clock.elapsed < 300 + 60 + 5)
    }

    @Test func whatIsSoAlreadyIsSaidAtOnce() async {
        let rig = Rig()
        let run = await rig.run { _ in Scene() } answer: { _ in (0.9, 0) }
        #expect(run.end == .happened(already: true))
        #expect(rig.asks.get().count == 2 && rig.clock.elapsed < 3, "two looks")
    }

    /// One sure answer that the next look doesn't confirm is a mistake, not news.
    @Test func oneAnswerAloneIsNotEnough() async {
        let rig = Rig(), count = Locked(0)
        let run = await rig.run(minutes: 10) { time in Scene(cells: time > 60 ? [5, 6, 7] : [], text: time > 60 ? ["Almost done"] : []) } answer: { _ in
            count.mutate { $0 += 1; return $0 == 2 ? (0.95, 0) : (0.1, 0) }
        }
        #expect(run.end == .expired)
    }

    @Test func anErrorIsToldOnceAndItKeepsWatching() async {
        let rig = Rig()
        let run = await rig.run { time in
            Scene(cells: time > 300 ? [1, 2, 3] : time > 60 ? [8, 9] : [], text: time > 300 ? ["Export finished"] : time > 60 ? ["Disk full"] : [])
        } answer: { time in time > 300 ? (0.9, 0) : time > 60 ? (0.05, 0.9) : (0.05, 0.05) }
        #expect(rig.news.get() == [.stuck])
        #expect(run.end == .happened(already: false))
    }

    @Test func aMinimizedWindowIsToldOnceAndWaitedFor() async {
        let rig = Rig()
        let run = await rig.run { time in
            if (30..<90).contains(time) { throw WatchBlind.minimized }
            return Scene(cells: time >= 90 ? [1, 2, 3] : [], text: time >= 90 ? ["Export finished"] : [])
        } answer: { time in (time >= 90 ? 0.9 : 0.1, 0) }
        #expect(rig.news.get() == [.hidden])
        #expect(run.end == .happened(already: false))
    }

    @Test func aClosedWindowEndsItAloud() async {
        let run = await Rig().run { time in
            if time > 30 { throw WatchBlind.closed }
            return Scene()
        } answer: { _ in (0.1, 0) }
        #expect(run.end == .closed)
    }

    @Test func hidingItsAppEndsItWithoutNamingTheApp() async {
        let run = await Rig().run { time in
            if time > 30 { throw WatchBlind.appHidden }
            return Scene()
        } answer: { _ in (0.1, 0) }
        #expect(run.end == .appHidden)
    }

    /// Nothing is looked at while the screen is locked, and what happened meanwhile is seen right after.
    @Test func aLockedScreenIsNotLookedAt() async {
        let rig = Rig()
        let run = await rig.run { time in
            #expect(!(60..<600).contains(time), "looked while locked")
            return Scene(cells: time >= 300 ? [1, 2, 3] : [], text: time >= 300 ? ["Export finished"] : [])
        } locked: { (60..<600).contains($0) } answer: { time in (time >= 300 ? 0.9 : 0.1, 0) }
        #expect(run.end == .happened(already: false))
        #expect(rig.clock.elapsed < 610)
    }

    /// The time ran out while the screen was locked: it still looks once before it says that it didn't happen.
    @Test func theTimeUpBehindALockIsNotAnEndUnseen() async {
        let done = Rig()
        #expect(await done.run(minutes: 10) { time in Scene(cells: time >= 300 ? [1, 2, 3] : []) } locked: { (60..<3600).contains($0) } answer: { time in
            (time >= 300 ? 0.9 : 0.1, 0)
        }.end == .happened(already: false))
        #expect(await Rig().run(minutes: 10) { _ in Scene() } locked: { (60..<3600).contains($0) } answer: { _ in (0.1, 0) }.end == .expired)
    }

    /// The time ran out behind a lid that was closed, and Wi-Fi takes a moment after it opens: it tries again.
    @Test func theLastLookWaitsForTheNetwork() async {
        let rig = Rig()
        #expect(await rig.run(minutes: 10) { time in Scene(cells: time >= 300 ? [1, 2, 3] : []) } locked: { (60..<3600).contains($0) } answer: { time in
            if (3600..<3615).contains(time) { throw SuperdiveError.timeout("Jev") }
            return (time >= 300 ? 0.9 : 0.1, 0)
        }.end == .happened(already: false))
        #expect(rig.clock.elapsed < 3660)
        // A picture that fails right after waking is no answer either.
        #expect(await Rig().run(minutes: 10) { time in
            if (3600..<3612).contains(time) { throw WatchBlind.failed }
            return Scene(cells: time >= 300 ? [1, 2, 3] : [])
        } locked: { (60..<3600).contains($0) } answer: { time in (time >= 300 ? 0.9 : 0.1, 0) }.end == .happened(already: false))
    }

    /// It never comes back: the watch ends soon, and says that it couldn't look rather than that nothing happened.
    @Test func aLastLookThatFailsIsNotANo() async {
        let locked: @Sendable (TimeInterval) -> Bool = { (60..<3600).contains($0) }
        let offline = Rig()
        #expect(await offline.run(minutes: 10) { _ in Scene() } locked: { locked($0) } answer: { time in
            if time >= 3600 { throw SuperdiveError.timeout("Jev") }
            return (0.1, 0)
        }.end == .unseen)
        #expect(offline.clock.elapsed < 3600 + 120)
        for blind in [WatchBlind.failed, .minimized] {
            let rig = Rig()
            #expect(await rig.run(minutes: 10) { time in
                if time >= 3600 { throw blind }
                return Scene()
            } locked: { locked($0) } answer: { _ in (0.1, 0) }.end == .unseen, "\(blind)")
            #expect(rig.clock.elapsed < 3600 + 60)
        }
        // Without a lock too: the service was gone, or the window minimized, as the time ran out.
        #expect(await Rig().run(minutes: 10) { time in Scene(cells: time >= 60 ? [1, 2, 3] : [], text: time >= 60 ? ["Almost"] : []) } answer: { time in
            if time >= 30 { throw SuperdiveError.timeout("Jev") }
            return (0.1, 0)
        }.end == .unseen)
        #expect(await Rig().run(minutes: 10) { time in
            if time >= 300 { throw WatchBlind.minimized }
            return Scene()
        } answer: { _ in (0.1, 0) }.end == .unseen)
    }

    /// Superdive was closed until the time was up: it looks once before it says anything.
    @Test func aWatchWhoseTimeIsUpAtTheStartLooksOnce() async {
        let done = Rig()
        #expect(await done.run(minutes: -5) { _ in Scene() } answer: { _ in (0.9, 0) }.end == .happened(already: true))
        let not = Rig()
        #expect(await not.run(minutes: -5) { _ in Scene() } answer: { _ in (0.1, 0) }.end == .expired)
        #expect(not.asks.get().count == 1)
    }

    /// A model that can't make up its mind doesn't keep a watch going whose time is up.
    @Test func theLastLooksEnd() async {
        let rig = Rig(), count = Locked(0)
        let run = await rig.run(minutes: -5) { _ in Scene() } answer: { _ in count.mutate { $0 += 1; return $0 % 2 == 0 ? (0.1, 0.9) : (0.9, 0.1) } }
        #expect(run.end == .unseen && rig.asks.get().count <= WatchLoop.lastLooks)
    }

    @Test func anAppMadeSensitiveEndsItAndAsksNothingMore() async {
        let rig = Rig()
        let run = await rig.run { time in
            if time > 30 { throw WatchBlind.appSensitive }
            return Scene(cells: [Int(time) % 40])
        } answer: { _ in (0.1, 0) }
        #expect(run.end == .appSensitive)
        #expect(rig.asks.get().allSatisfy { $0 <= 30 })
    }

    /// Set back five hours, the clock doesn't keep a change from being asked about for five hours.
    @Test func aClockSetBackDoesNotHoldQuestionsUp() {
        var pace = WatchPace()
        pace.asked(now: LaterFixture.now)
        #expect(!pace.mayAsk(now: LaterFixture.now + 1, news: true))
        #expect(pace.mayAsk(now: LaterFixture.now - 5 * 3600, news: true))
    }

    /// No network for ten minutes: it says so once, keeps trying, and doesn't miss what happened.
    @Test func aServiceThatDoesNotAnswerIsToldOnce() async {
        let rig = Rig()
        let run = await rig.run { time in Scene(cells: time >= 60 ? [1, 2, 3] : [], text: time >= 60 ? ["Export finished"] : []) } answer: { time in
            if (30..<600).contains(time) { throw SuperdiveError.timeout("Jev") }
            return (time >= 60 ? 0.9 : 0.1, 0)
        }
        #expect(rig.news.get() == [.unanswered])
        #expect(run.end == .happened(already: false))
    }

    @Test func aCancelledWatchSaysNothing() async {
        let rig = Rig()
        let task = Task { await rig.run { _ in Scene() } answer: { _ in (0.1, 0) }.end }
        task.cancel()
        #expect(await task.value == nil)
    }

    @Test func numbersAreNotNewsButAHundredPercentIs() {
        var sense = WatchSense()
        sense.didAnswer(LumaGrid(repeating: 0), text: ["Exporting 42%", "00:12:31 left"])
        #expect(sense.newText(["Exporting 43%", "00:12:30 left"]).isEmpty)
        #expect(!sense.newText(["Exporting 100%", "00:00:00 left"]).isEmpty)
        #expect(!sense.newText(["Exporting 43%", "Export failed"]).isEmpty)
    }
}

@Suite struct WatchQuestionTests {
    @Test(arguments: [
        ("the export finishes", "the export has finished, and isn't still under way"),
        ("all tests pass", "all tests have passed, and isn't still under way"),
        ("the build is done", "this has happened, and isn't still under way: “the build is done”"),
        ("Anna replies", "the newest message in the conversation on screen is from Anna, not from the user"),
        ("Anna vastab", "the newest message in the conversation on screen is from Anna, not from the user"),
        ("eksport on valmis", "this has happened, and isn't still under way: “eksport on valmis”"),
    ])
    func whatIsAskedIsLiteral(condition: String, question: String) { #expect(WatchQuestion(condition: condition).isTrue == question) }

    /// Waiting for a failure, a failure isn't in the way.
    @Test func aFailureWaitedForIsNotStuck() {
        #expect(WatchQuestion(condition: "the build fails").isStuck == nil)
        #expect(WatchQuestion(condition: "the build is done").isStuck != nil)
    }

    /// Both questions go in one request, on whichever engine the user chose.
    @Test func bothQuestionsAreAskedAtOnce() async throws {
        let reflexes = ScriptedReflexes { ask, observation, _ in
            var verdict = Verdict(frameSequence: observation.frame.sequence)
            verdict.done = ask.doneWhen?.hasPrefix("the export has finished") == true ? 0.9 : 0.2
            return verdict
        }
        let answer = try await WatchLoop.asking { reflexes }(WatchQuestion(condition: "the export finishes"), Observation(frame: makeFrame(), app: nil, elements: []))
        #expect(answer.isTrue == 0.9 && answer.isStuck == 0.2)
        await #expect(throws: SuperdiveError.self) {
            _ = try await WatchLoop.asking { nil }(WatchQuestion(condition: "x is done"), Observation(frame: makeFrame(), app: nil, elements: []))
        }
    }
}

private final class FakeFolder: DownloadsListing, Sendable {
    let clock: WatchClock
    let list: @Sendable (TimeInterval) throws -> [DownloadedFile]
    init(_ clock: WatchClock, _ list: @escaping @Sendable (TimeInterval) throws -> [DownloadedFile]) {
        self.clock = clock
        self.list = list
    }
    func files() async throws -> [DownloadedFile] { try list(clock.elapsed) }
}

@Suite struct DownloadsWatchTests {
    private static func file(_ name: String, _ size: Int64 = 100, age: TimeInterval = 86400) -> DownloadedFile {
        DownloadedFile(name: name, size: size, changed: LaterFixture.now - age)
    }

    /// `ago`: the watch began so many seconds ago, and goes on now after Superdive was closed.
    private func run(all: Bool = false, since ago: TimeInterval? = nil, _ list: @escaping @Sendable (TimeInterval) throws -> [DownloadedFile]) async -> (end: WatchEnd, file: String?)? {
        let clock = WatchClock()
        return await DownloadsLoop(until: LaterFixture.now + 7200 - (ago ?? 0), folder: FakeFolder(clock, list), waitsForAll: all, now: clock.now, sleep: clock.sleep)
            .run(since: ago.map { LaterFixture.now - $0 })
    }

    /// The name each browser gives an unfinished file.
    @Test(arguments: ["film.mp4.crdownload", "Unconfirmed 123.crdownload", "film.mp4.download", "film.mp4.part"])
    func aFinishedDownloadIsTheNewFile(partial: String) async {
        let end = await run { time in
            [Self.file("old.pdf")] + (time < 60 ? [Self.file(partial, Int64(time) * 1000 + 1), partial.hasSuffix(".part") ? Self.file("film.mp4", 0) : Self.file("older.zip")]
                : [Self.file("film.mp4", 90_000, age: -60), Self.file("older.zip")])
        }
        #expect(end?.end == .happened(already: false) && end?.file == "film.mp4")
    }

    @Test func oldFilesAreNotADownload() async {
        #expect(await run { _ in [Self.file("old.pdf"), Self.file("notes.txt")] }?.end == .expired)
    }

    @Test func oneThatJustFinishedIsSaidAtOnce() async {
        let end = await run { _ in [Self.file("old.pdf"), Self.file("film.mp4", age: 20)] }
        #expect(end?.end == .happened(already: true) && end?.file == "film.mp4")
    }

    /// It finished while Superdive was closed, long before it opened again: that is the one the user waits for.
    @Test func oneThatFinishedWhileSuperdiveWasClosedIsFound() async {
        let end = await run(since: 600) { _ in [Self.file("old.pdf"), Self.file("film.mp4", age: 540)] }
        #expect(end?.end == .happened(already: false) && end?.file == "film.mp4")
        // Another one is still coming in: this one is done all the same, unless all of them are waited for.
        let both: @Sendable (TimeInterval) -> [DownloadedFile] = { time in
            [Self.file("film.mp4", age: 540), time < 60 ? Self.file("b.zip.crdownload", age: 0) : Self.file("b.zip", age: -60)]
        }
        #expect(await run(since: 600, both)?.file == "film.mp4")
        #expect(await run(all: true, since: 600, both)?.file == "b.zip")
        // The time ran out meanwhile: what came after that isn't it, and what came before still is.
        #expect(await run(since: 90_000) { _ in [Self.file("film.mp4", age: 540)] }?.end == .expired)
        #expect(await run(since: 90_000) { _ in [Self.file("film.mp4", age: 85_000)] }?.file == "film.mp4")
        #expect(await run(since: 600) { _ in [Self.file("old.pdf"), Self.file("film.mp4", age: 660)] }?.end == .expired, "there before the user asked")
    }

    /// macOS took the folder away while it was watched: nobody knows.
    @Test func aFolderThatCannotBeSeenAtTheEndIsSaid() async {
        #expect(await run { time in
            if time > 60 { throw WatchBlind.notAllowed }
            return [Self.file("film.mp4.crdownload")]
        }?.end == .unseen)
    }

    @Test func aCancelledDownloadIsNotAFinishedOne() async {
        #expect(await run { time in [Self.file("old.pdf")] + (time < 60 ? [Self.file("film.mp4.crdownload")] : []) }?.end == .gaveUp)
    }

    @Test func allOfThemWaitsForTheLast() async {
        let end = await run(all: true) { time in
            (time < 60 ? [Self.file("a.zip.crdownload")] : [Self.file("a.zip", age: -60)]) + (time < 600 ? [Self.file("b.zip.crdownload")] : [Self.file("b.zip", age: -600)])
        }
        #expect(end?.end == .happened(already: false) && end?.file == "b.zip")
    }

    @Test func aFolderMacOSKeepsClosedIsSaid() async {
        #expect(await run { _ in throw WatchBlind.notAllowed }?.end == .notAllowed)
    }

    @Test func theWordsSayWhetherItIsADownload() {
        #expect(WatchRequest(condition: "the download finishes").isDownload && !WatchRequest(condition: "the download finishes").waitsForAllDownloads)
        #expect(WatchRequest(condition: "the downloads are done").waitsForAllDownloads)
        #expect(WatchRequest(condition: "allalaadimine lõppeb").isDownload && !WatchRequest(condition: "the export finishes").isDownload)
    }
}
