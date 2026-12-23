import Foundation
import Synchronization
import Testing
import struct SuperdiveCore.HiddenApp
import struct SuperdiveCore.HiddenAppInTheWay
import class SuperdiveCore.HiddenApps
import struct SuperdiveCore.MacOutcome
import enum SuperdiveCore.SuperdiveError
import struct SuperdiveCore.WebCommand
@testable import SuperdiveMac

/// A Mac with a few apps on it, which opens nothing and notes what it was handed.
private final class FakeDesk: WebDesk {
    struct State {
        var front: WebDeskApp?
        var usual: WebDeskApp?
        var opened: [String] = []
        /// The looks at the app in front before the one that took the page is there. Nil: it never comes.
        var looksUntilFront: Int? = 0
        var failure: (any Error)?
        var answers = true
    }

    static func app(_ name: String, _ id: String, pid: Int32? = nil) -> WebDeskApp {
        WebDeskApp(name: name, bundleID: id, url: URL(filePath: "/Applications/\(name).app"), pid: pid)
    }

    static let safari = app("Safari", "com.apple.Safari"), chrome = app("Google Chrome", "com.google.Chrome")
    static let notes = app("Notes", "com.apple.Notes"), database = app("DB Browser for SQLite", "net.sourceforge.sqlitebrowser")
    static let archive = app("Archive Utility", "com.apple.archiveutility"), finder = app("Finder", "com.apple.finder")
    static let niche = app("Niche", "com.example.niche")

    let state: Mutex<State>

    init(front: WebDeskApp? = notes, usual: WebDeskApp? = safari) { state = Mutex(State(front: front, usual: usual)) }

    var opened: [String] { state.withLock { $0.opened } }

    let hidden = HiddenApps()
    func hiddenApp(named name: String) -> HiddenApp? { hidden.apps.first { $0.name == name && hidden.hides($0.bundleID) } }
    func frontApp() -> WebDeskApp? { state.withLock { $0.front } }
    func isFront(_ app: WebDeskApp) -> Bool {
        state.withLock { state in
            guard let looks = state.looksUntilFront else { return false }
            state.looksUntilFront = max(0, looks - 1)
            return looks == 0
        }
    }
    func app(named name: String) -> WebDeskApp? {
        ["Safari": Self.safari, "Google Chrome": Self.chrome, "Arc": Self.archive][name]
    }
    func defaultBrowser() -> WebDeskApp? { state.withLock { $0.usual } }
    func opensPages(_ app: WebDeskApp) -> Bool { [Self.safari, Self.chrome, Self.niche].contains(app) }
    func folder(at url: URL) -> WebDeskItem {
        switch url.lastPathComponent {
        case "Gone": .missing
        case "Tool.app", "notes.txt": .notAFolder
        default: .folder
        }
    }
    func open(_ url: URL, in app: WebDeskApp?) async throws -> WebDeskApp {
        let (failure, answers) = state.withLock { state in
            state.opened.append("\(app?.name ?? "-") \(url.isFileURL ? url.path(percentEncoded: false) : url.absoluteString)")
            return (state.failure, state.answers)
        }
        if !answers { try await Task.sleep(for: Starved.never) }
        if let failure { throw failure }
        return app ?? Self.finder
    }
}

@Suite struct WebOpenerTests {
    /// The limits are long where nothing should run into them: the tests share a busy Mac.
    private func open(_ spec: String, on desk: FakeDesk, openTimeout: Duration = .seconds(60),
                      frontTimeout: Duration = .seconds(60)) async throws -> MacOutcome {
        let command = try #require(WebCommand(spec: spec))
        return try await WebOpener(desk: desk, openTimeout: openTimeout, frontTimeout: frontTimeout).perform(command)
    }

    private func refusal(_ spec: String, on desk: FakeDesk, openTimeout: Duration = .seconds(60)) async -> String? {
        do {
            _ = try await open(spec, on: desk, openTimeout: openTimeout)
            return nil
        } catch {
            return (error as? SuperdiveError)?.description ?? "\(error)"
        }
    }

    @Test func pagesOpenInTheNamedBrowserElseTheOneInFrontElseTheDefault() async throws {
        let cases: [(front: WebDeskApp?, spec: String, opened: String)] = [
            (FakeDesk.notes, "open https://example.com", "Safari https://example.com"),
            (nil, "open https://example.com", "Safari https://example.com"),
            (FakeDesk.chrome, "open https://example.com", "Google Chrome https://example.com"),
            (FakeDesk.chrome, "open https://example.com | in Safari", "Safari https://example.com"),
            (FakeDesk.notes, "search youtube: lo-fi | in Google Chrome", "Google Chrome https://www.youtube.com/results?search_query=lo-fi"),
            // A browser by name only: it opens databases.
            (FakeDesk.database, "open https://example.com", "Safari https://example.com"),
            // It opens web addresses, but nobody browses in it.
            (FakeDesk.niche, "open https://example.com", "Safari https://example.com"),
        ]
        for (front, spec, expected) in cases {
            let desk = FakeDesk(front: front)
            #expect(try await open(spec, on: desk) == MacOutcome())
            #expect(desk.opened == [expected], "\(front?.name ?? "nothing") in front")
        }
        // A default browser nobody has heard of still counts when it is in front.
        let desk = FakeDesk(front: FakeDesk.niche, usual: FakeDesk.niche)
        _ = try await open("open https://example.com", on: desk)
        #expect(desk.opened == ["Niche https://example.com"])
    }

    /// A hidden browser opens nothing by itself: another one does, or the user is asked.
    @Test func aHiddenBrowserIsAskedAboutFirst() async throws {
        let chrome = HiddenApp(bundleID: "com.google.Chrome", name: "Google Chrome")
        let desk = FakeDesk(front: FakeDesk.chrome)
        desk.hidden.set([chrome])
        #expect(try await open("open https://example.com", on: desk) == MacOutcome())
        #expect(desk.opened == ["Safari https://example.com"], "the one in front is hidden, so the default one takes it")
        await #expect(throws: HiddenAppInTheWay(app: chrome, wanted: true)) {
            _ = try await self.open("open https://example.com | in Google Chrome", on: desk)
        }
        let usual = FakeDesk(front: FakeDesk.notes, usual: FakeDesk.chrome)
        usual.hidden.set([chrome, HiddenApp(bundleID: "com.apple.finder", name: "Finder")])
        await #expect(throws: HiddenAppInTheWay(app: chrome, wanted: true)) { _ = try await self.open("open https://example.com", on: usual) }
        await #expect(throws: HiddenAppInTheWay.self) { _ = try await self.open("open folder ~/Downloads", on: usual) }
        #expect(usual.opened.isEmpty)
        usual.hidden.allow(chrome)
        _ = try await open("open https://example.com", on: usual)
        #expect(usual.opened == ["Google Chrome https://example.com"])
    }

    @Test func itSaysWhyNothingOpened() async {
        let desk = FakeDesk(front: FakeDesk.notes, usual: nil)
        #expect(await refusal("open https://example.com", on: desk) == "No app on this Mac opens web pages.")
        #expect(await refusal("open https://example.com | in Firefox", on: desk) == "Firefox isn't on this Mac.")
        #expect(await refusal("open https://example.com | in Arc", on: desk) == "Arc isn't on this Mac.", "not Archive Utility")
        #expect(await refusal("open folder Gone", on: desk) == "There's no folder ~/Gone.")
        #expect(await refusal("open folder Tool.app", on: desk) == "“Tool.app” isn't a folder.", "it would start")
        #expect(await refusal("open folder notes.txt", on: desk) == "“notes.txt” isn't a folder.")
        #expect(desk.opened.isEmpty)

        let failing = FakeDesk()
        failing.state.withLock { $0.failure = CocoaError(.fileNoSuchFile) }
        #expect(await refusal("open https://example.com", on: failing)?.hasPrefix("Safari couldn't open the page: ") == true)
    }

    /// A browser that hangs ends the step with a reason, and isn't waited for.
    @Test func aBrowserThatDoesNotAnswerIsNotWaitedFor() async {
        let desk = FakeDesk()
        desk.state.withLock { $0.answers = false }
        let clock = ContinuousClock(), began = clock.now
        #expect(await refusal("open https://example.com", on: desk, openTimeout: .milliseconds(50))
                == "Safari didn't answer, so the page may not have opened.")
        #expect(clock.now - began < Starved.hang, "the fake takes 90 s")
    }

    /// Asked before a coding agent's page opens: the app that would get it, without opening anything.
    @Test func itSaysWhoWouldOpenIt() async throws {
        for spec in ["open https://example.com", "open https://example.com | in Safari", "open folder Downloads"] {
            let desk = FakeDesk()
            let command = try #require(WebCommand(spec: spec))
            let app = try #require(WebOpener(desk: desk).opener(of: command), "\(spec)")
            #expect(desk.opened.isEmpty)
            let outcome = try await WebOpener(desk: desk, openTimeout: .seconds(60), frontTimeout: .seconds(60)).perform(command)
            #expect(outcome == MacOutcome())
            #expect(app.bundleID == (command.folder == nil ? "com.apple.Safari" : "com.apple.finder"))
        }
    }

    /// Something put around the real thing that doesn't pass the question on answers "can't say", and then a private
    /// browser opens for a coding agent.
    @Test func whateverCarriesOutMacCommandsSaysWhoWouldOpenThem() throws {
        let sources = DocsTests.root.appending(path: "Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains(/(class|struct|actor) \w+: [^\n{]*\bMacControl\b/) else { continue }
            found.append(file.lastPathComponent)
            #expect(text.contains("func opener(of command: MacCommand)"), "\(file.lastPathComponent)")
        }
        #expect(found.contains("MacController.swift"))
    }

    @Test func stoppingTheTaskEndsTheWait() async {
        let desk = FakeDesk()
        desk.state.withLock { $0.looksUntilFront = nil }
        let task = Task { try await WebOpener(desk: desk, frontTimeout: .seconds(60)).perform(#require(WebCommand(spec: "open https://example.com"))) }
        while desk.opened.isEmpty { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func itWaitsForTheBrowserToComeToTheFrontAndSaysWhenItDoesNot() async throws {
        let slow = FakeDesk()
        slow.state.withLock { $0.looksUntilFront = 2 }
        #expect(try await open("open https://example.com", on: slow) == MacOutcome())
        let behind = FakeDesk()
        behind.state.withLock { $0.looksUntilFront = nil }
        #expect(try await open("open https://example.com", on: behind, frontTimeout: .milliseconds(50)).said == "Safari has the page open, behind your other windows.")
    }

    @Test func foldersOpenAtTheirPlace() async throws {
        let desk = FakeDesk(), home = NSHomeDirectory()
        for spec in ["open folder Downloads", "open folder ~", "open folder Applications", "open folder Documents/My taxes"] {
            #expect(try await open(spec, on: desk) == MacOutcome())
        }
        let opened = desk.opened.map { $0.last == "/" ? String($0.dropLast()) : $0 }
        #expect(opened == ["- \(home)/Downloads", "- \(home)", "- /Applications", "- \(home)/Documents/My taxes"])
    }

    /// Only looks: nothing here opens an app, a page or a folder.
    @Test func theRealMacIsReadRight() throws {
        let desk = SystemWebDesk(), files = FileManager.default
        let scratch = files.temporaryDirectory.appending(path: "superdive-web-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: scratch.appending(path: "Tool.app/Contents/MacOS"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }
        try Data().write(to: scratch.appending(path: "notes.txt"))
        try files.createSymbolicLink(at: scratch.appending(path: "Link"), withDestinationURL: scratch.appending(path: "Tool.app"))
        #expect(desk.folder(at: scratch) == .folder)
        #expect(desk.folder(at: scratch.appending(path: "Tool.app")) == .notAFolder)
        #expect(desk.folder(at: scratch.appending(path: "Link")) == .notAFolder)
        #expect(desk.folder(at: scratch.appending(path: "notes.txt")) == .notAFolder)
        #expect(desk.folder(at: scratch.appending(path: "Gone")) == .missing)

        let safari = try #require(desk.app(named: "Safari"))
        #expect(safari.bundleID == "com.apple.Safari" && desk.opensPages(safari))
        #expect(desk.app(named: "Finder").map(desk.opensPages) != true)
        #expect(desk.defaultBrowser().map(desk.opensPages) != false)
    }
}
