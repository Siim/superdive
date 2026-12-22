import Foundation
import Testing

/// Every place that reads the screen, the windows or the running apps straight from macOS, and how it keeps the apps the
/// user hides out of it (`HiddenApps`).
///
/// This fails when a new one appears. To add one: don't read there if a type below can do it for you (it leaves hidden
/// apps out already). If you must, ask `HiddenApps` (`hides(pid:)`, `hides(_:)`) right where you read, test that a hidden
/// app's window, text and name don't come out, and then list the file here with what it asks. A read whose result never
/// leaves the Mac, reaches no model and decides nothing about a hidden app may say so instead.
@Suite struct HiddenAppsReadersTests {
    enum Rule {
        /// It asks: this code must stay in the file.
        case asks([String])
        /// It needn't, for this reason.
        case local(String)
    }

    struct Reader {
        var file: String
        /// How many raw reads are in it.
        var reads: Int
        var rule: Rule
        init(_ file: String, _ reads: Int, _ rule: Rule) { (self.file, self.reads, self.rule) = (file, reads, rule) }
    }

    /// The macOS calls that see windows, pictures, controls, sound or running apps, and that open apps.
    static let raw = [
        "CGWindowListCopyWindowInfo", "CGWindowListCreate", "CGDisplayCreateImage", "CGDisplayStream",
        "SCShareableContent.excluding", "SCShareableContent.current", "SCContentFilter(", "SCScreenshotManager.", "SCStream(",
        "AXUIElementCreateApplication", "AXUIElementCreateSystemWide", "AXUIElementCopyElementAtPosition", "AXObserverCreate",
        "LiveAXReader(", ".runningApplications", ".frontmostApplication", ".menuBarOwningApplication", ".openApplication(",
        "/usr/sbin/screencapture",
    ]

    static let readers: [Reader] = [
        // Pictures and sound
        Reader("SuperdiveMac/Eyes/DisplayRouter.swift", 7, .asks([
            "|| isHidden(pid: $0.processID, bundleID: $0.bundleIdentifier, by: hidden)",
        ])),
        Reader("SuperdiveMac/Eyes/ScreenCaptureEyes.swift", 1, .asks([
            "let stored = try await clearFrame(after: after)", "let stored = try await clearFrame(after: nil)",
            "hides(pid: $0.pid) ? .hiddenApp(pid: $0.pid) : $0",
        ])),
        Reader("SuperdiveMac/Eyes/WindowCapture.swift", 4, .local("captures the one window `WindowEyes` was made for, which asks")),
        Reader("SuperdiveMac/T3Code/QRCodeScanner.swift", 1, .asks(["DisplayRouter.shareableContent()", "DisplayRouter.makeContentFilter("])),
        Reader("SuperdiveMac/Ears/SystemAudioSource.swift", 1, .asks(["DisplayRouter.makeContentFilter(", "gate.admit("])),
        // Accessibility
        Reader("SuperdiveMac/Accessibility/AXAccessibility.swift", 9, .asks([
            "(!forDictation && hidden.hides(pid: pid))", "!isCircuitOpen(for: hit), !isHidden(hit)",
            "return .hiddenApp(pid: running.processIdentifier)",
        ])),
        Reader("SuperdiveMac/Accessibility/AXLabelled.swift", 3, .asks([
            "self.hidden.hides(pid: owner.pid)", ".filter { !hidden.hides(pid: $0.pid) }", "guard !isHidden(element)",
        ])),
        Reader("SuperdiveMac/Accessibility/AXReader.swift", 3, .local("the raw reads of `ScopedAccessibility` and `TargetFinder`, which ask")),
        Reader("SuperdiveMac/Accessibility/ScopedAccessibility.swift", 2, .asks([
            "guard !isTargetHidden else { return nil }", "guard hidden.app(for: app) == nil else { return nil }",
            "guard hidden.app(for: app) == nil else { return [] }",
        ])),
        Reader("SuperdiveMac/Accessibility/RecipientField.swift", 1, .asks(["!hidden.hides(pid: pid)"])),
        Reader("SuperdiveMac/Accessibility/MacEvalScreen.swift", 2, .asks([
            "!hidden.hides(pid: app.processIdentifier)", "guard hidden.app(for: bundleID) == nil, let pid = running(bundleID)",
        ])),
        // Windows and apps
        Reader("SuperdiveMac/Background/WindowServer.swift", 6, .asks(["unnamed.name = \"\"", "unnamed.ownerName = \"\""])),
        Reader("SuperdiveMac/System/InstalledApps.swift", 4, .asks([
            "return withoutHidden(snapshot)?.names ?? snapshot.names", "!hidden.hides(pid: app.processIdentifier)",
        ])),
        Reader("SuperdiveMac/System/SessionDialog.swift", 2, .local("the buttons of macOS's own question before a restart, in loginwindow and nowhere else")),
        Reader("SuperdiveMac/Later/WatchWindow.swift", 1, .asks([
            "hidden.hides(app.bundleID) || hidden.hides(pid: app.pid) { return .failure(.hidden) }", "if isHidden() { throw WatchBlind.appHidden }",
        ])),
        Reader("SuperdiveMac/MCP/AgentSight.swift", 1, .asks(["!HiddenApps.shared.outsideTask.hides(pid: app.processIdentifier)"])),
        Reader("SuperdiveMac/MCP/MCPCommand.swift", 1, .local("looks for Superdive itself")),
        Reader("SuperdiveMac/MacCommands/WindowSystem.swift", 2, .local("moves and reads the frames of windows `WindowArranger` asks about first")),
        Reader("SuperdiveMac/MacCommands/WebOpener.swift", 2, .asks([
            "desk.hidden.app(for: front.bundleID) == nil", "desk.hidden.app(for: usual.bundleID)", "desk.hiddenApp(named: name)",
        ])),
        // Hands
        Reader("SuperdiveMac/Hands/CGEventHands.swift", 1, .asks([
            "try refuseHidden(at: point)", "try refuseHidden(at: location)", "try await refuseHiddenKeyboard()",
            "Self.hiddenApp(at: url, hidden: hidden)",
        ])),
        Reader("SuperdiveMac/Hands/BackgroundSafety.swift", 2, .local("the front app's pid, and the launch `BackgroundHands` asks about first")),
        Reader("SuperdiveMac/Hands/SimulatedBackgroundClick.swift", 2, .local("which app has the keyboard, by pid")),
        // The app
        Reader("Superdive/AppModel.swift", 1, .asks([
            "HiddenApps.shared.outsideTask.shownName(of: NSWorkspace.shared.frontmostApplication)",
            ".leavingOut(settings.app.hiddenApps, showedHiddenApp: session.showedHiddenApp)",
        ])),
        Reader("Superdive/Session/LiveSessionController.swift", 9, .asks([
            "hiddenApps.outsideTask.shownName(of: userApp)", "hiddenApps.outsideTask.shownName(of: front) == nil",
        ])),
        Reader("Superdive/Session/Listener.swift", 1, .local("the app filter of sound triggers, matched on this Mac")),
        Reader("Superdive/HUD/HUDController.swift", 2, .local("gives the keyboard back to the app that had it")),
        // Tools
        Reader("SuperdiveMac/Background/Check/BGCheck.swift", 2, .local("`superdive bgcheck` measures its own fixture")),
        Reader("SuperdiveMac/Background/Check/BGCheckApps.swift", 4, .local("`superdive bgcheck` measures its own fixture")),
        Reader("SuperdiveMac/Background/Check/Fixture.swift", 1, .local("`superdive bgcheck` measures its own fixture")),
        Reader("SuperdiveMac/Background/Check/Measure.swift", 3, .local("`superdive bgcheck` measures its own fixture")),
        Reader("SuperdiveMac/Background/Check/UserImpact.swift", 1, .local("`superdive bgcheck` measures its own fixture")),
        Reader("BackgroundFixture/main.swift", 1, .local("the fixture app")),
        Reader("superdive-cli/ClickPad.swift", 1, .local("finds the click test's own window")),
    ]

    private static let sources = DocsTests.root.appending(path: "Sources")

    /// `text` without its comments: they may name what they don't call.
    private static func code(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .map { line in line.range(of: " // ").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }

    /// What is wrong with how `file` reads the screen. Nil: it doesn't read it.
    private static func problems(in file: String, _ text: String) -> [String]? {
        guard raw.contains(where: text.contains) else { return nil }
        let code = Self.code(text)
        let reads = raw.reduce(0) { $0 + code.components(separatedBy: $1).count - 1 }
        guard reads > 0 else { return nil }
        guard let reader = readers.first(where: { $0.file == file }) else {
            return ["""
                \(file) reads the screen, windows or running apps from macOS and isn't known to leave hidden apps out. \
                See HiddenAppsReadersTests.
                """]
        }
        var problems: [String] = []
        if reads != reader.reads {
            problems.append("""
                \(file) has \(reads) raw reads, \(reader.reads) are known. If one is new, make it leave hidden apps out, \
                test that, and correct the number here.
                """)
        }
        if case .asks(let rules) = reader.rule {
            problems += rules.filter { !code.contains($0) }.map { "\(file) no longer asks: \($0)" }
        }
        return problems
    }

    @Test func everyReaderOfTheScreenIsKnownAndAsks() throws {
        var found: Set<String> = []
        let files = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        let base = Self.sources.resolvingSymlinksInPath().path + "/"
        for case let url as URL in files where url.pathExtension == "swift" {
            let file = String(url.resolvingSymlinksInPath().path.dropFirst(base.count))
            guard let problems = Self.problems(in: file, try String(contentsOf: url, encoding: .utf8)) else { continue }
            found.insert(file)
            for problem in problems { Issue.record("\(problem)") }
        }
        #expect(Set(Self.readers.map(\.file)).subtracting(found).isEmpty, "listed here, but reads nothing any more")
    }

    /// The check above does catch one that forgets.
    @Test func aReaderThatForgetsIsCaught() throws {
        let new = "let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)"
        #expect(Self.problems(in: "SuperdiveMac/New/Watcher.swift", new)?.count == 1, "a new file")
        let known = "SuperdiveMac/Accessibility/RecipientField.swift"
        let text = try String(contentsOf: Self.sources.appending(path: known), encoding: .utf8)
        #expect(Self.problems(in: known, text) == [])
        #expect(Self.problems(in: known, text + "\n" + new)?.count == 1, "a new read in a known file")
        #expect(Self.problems(in: known, text.replacingOccurrences(of: "!hidden.hides(pid: pid)", with: "true"))?.count == 1,
                "a known read that stops asking")
        #expect(Self.problems(in: "Other.swift", "// \(new)") == nil, "a comment reads nothing")
    }

    /// The user lets one task see a hidden app. Whatever sends something on its own account, beside that task or after it,
    /// goes by the list alone. To add a sender: give it `HiddenApps.outsideTask`, and list it here.
    @Test func whatIsNotTheTaskTakesNoNoticeOfItsAllowance() throws {
        let senders = [
            ("SuperdiveMac/Ears/SystemAudioSource.swift", "self.hidden = hidden.outsideTask", 2),
            ("SuperdiveMac/Later/WatchWindow.swift", "self.hidden = hidden.outsideTask", 1),
            ("SuperdiveMac/Later/WatchWindow.swift", "let hidden = HiddenApps.shared.outsideTask", 1),
            ("Superdive/Session/Listener.swift", "apps: any AppCatalog = InstalledApps.shared.outsideTask", 1),
        ]
        for (file, asks, times) in senders {
            let code = Self.code(try String(contentsOf: Self.sources.appending(path: file), encoding: .utf8))
            #expect(code.components(separatedBy: asks).count - 1 == times, "\(file): \(asks)")
            #expect(!code.contains("HiddenApps.shared.hides"), "\(file)")
        }
    }

    /// The list the user edits reaches the rule in both programs, before anything is looked at.
    @Test func bothProgramsFollowTheUsersList() throws {
        let session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        // The end of `init`'s parameters: some of them have a closure of their own.
        let start = try #require(session.body(of: "dictationField: any DictationTyping = DictatingField())"))
        #expect(AppSource.calls("hiddenApps.set(settings.app.hiddenApps)", before: ["Listener(ears:"], in: start))
        let cli = try AppSource("Sources/superdive-cli/CLI.swift")
        let main = try #require(cli.body(of: "static func main() async"))
        #expect(AppSource.calls("HiddenApps.shared.set(HiddenApps.saved(", before: ["switch command"], in: main))
        let services = try AppSource("Sources/SuperdiveMac/Composition.swift")
        #expect(services.text.contains("hiddenApps: HiddenApps = .shared"))
    }
}
