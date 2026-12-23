import AppKit
import ApplicationServices
import SuperdiveCore
import Testing
@testable import SuperdiveMac
@testable import superdive_cli

@Suite struct MacEvalScreenTests {
    private func screen(_ tree: FakeAXTree, hidden: HiddenApps = HiddenApps(), pid: pid_t? = FakeCalculator.pid) -> MacEvalScreen {
        MacEvalScreen(reader: tree, writer: tree, hidden: hidden, running: { _ in pid })
    }

    @Test func readsOnlyCalculatorsDisplay() async {
        let calculator = FakeCalculator()
        // The history beside the keypad has numbers too.
        calculator.tree.add("AXStaticText", parent: calculator.window, value: "84")
        #expect(await screen(calculator.tree).calculatorDisplay() == ["127"])
        #expect(await screen(calculator.tree, pid: nil).calculatorDisplay() == nil)
        let hidden = HiddenApps([HiddenApp(bundleID: "com.apple.calculator", name: "Calculator")])
        #expect(await screen(calculator.tree, hidden: hidden).calculatorDisplay() == nil)
    }

    @Test func clearIsPressedAsAButtonWithoutAKey() async {
        let calculator = FakeCalculator()
        #expect(await !screen(calculator.tree).pressCalculatorClear(), "there is no such button")
        let frame = CGRect(x: 163, y: 600, width: 57, height: 47)
        let clear = calculator.tree.add("AXButton", parent: calculator.keypad, frame: frame, identifier: "AllClear", actions: ["AXPress"])
        var pressed: [AXUIElement] = []
        calculator.tree.onAction = { element, action in
            if action == "AXPress" { pressed.append(element) }
            return .success
        }
        #expect(await screen(calculator.tree).pressCalculatorClear())
        #expect(pressed == [clear])
        #expect(await screen(calculator.tree).calculatorClearButton() == frame)
    }

    /// Safari's find field lies a few groups down in its window, and the page has fields of its own.
    @Test func findsAFieldAnywhereInTheWindowButNotOnThePage() async throws {
        let tree = FakeAXTree()
        let window = tree.add("AXWindow", parent: tree.app)
        tree.set(tree.app, AX.windows, [window] as NSArray)
        let bar = tree.add("AXGroup", parent: tree.add("AXToolbar", parent: window))
        tree.add("AXTextField", parent: bar, identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", value: "file:///x.html")
        let find = tree.add("AXGroup", parent: tree.add("AXGroup", parent: tree.add("AXSplitGroup", parent: window)))
        tree.add("AXTextField", parent: find, subrole: "AXSearchField", value: "SuperdiveMarker")
        let page = tree.add("AXWebArea", parent: tree.add("AXScrollArea", parent: window))
        tree.add("AXTextField", parent: page, value: "typed on the page")
        tree.add("AXTextField", parent: window, subrole: "AXSecureTextField", value: "secret")
        #expect(await screen(tree).textFields(of: "com.apple.Safari") == [
            EvalField(identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", value: "file:///x.html"), EvalField(value: "SuperdiveMarker"),
        ])
    }

    @Test func aWindowInTheDockIsNone() async {
        let tree = FakeAXTree()
        #expect(await screen(tree).hasWindow("com.apple.calculator") == nil, "nothing can be read, which is not the same as none")
        let window = tree.add("AXWindow", parent: tree.app)
        tree.set(tree.app, AX.windows, [] as NSArray)
        #expect(await screen(tree).hasWindow("com.apple.calculator") == false)
        tree.set(tree.app, AX.windows, [window] as NSArray)
        #expect(await screen(tree).hasWindow("com.apple.calculator") == true)
        tree.set(window, AX.minimized, true as NSNumber)
        #expect(await screen(tree).hasWindow("com.apple.calculator") == false)
    }

    /// By its place, as its name depends on the language of the Mac.
    @Test func findsTheFileMenuAndTheButtons() async {
        let tree = FakeAXTree()
        #expect(await screen(tree).fileMenu(of: "com.apple.TextEdit") == nil)
        let bar = tree.add("AXMenuBar", parent: tree.app)
        tree.set(tree.app, AX.menuBar, bar)
        let file = CGRect(x: 110, y: 0, width: 44, height: 24)
        for (title, frame) in [("Apple", CGRect(x: 10, y: 0, width: 30, height: 24)), ("TextEdit", CGRect(x: 40, y: 0, width: 70, height: 24)),
                               ("Fail", file), ("Redigeerimine", CGRect(x: 154, y: 0, width: 90, height: 24))] {
            tree.add("AXMenuBarItem", parent: bar, frame: frame, title: title)
        }
        #expect(await screen(tree).fileMenu(of: "com.apple.TextEdit") == file)

        let panel = tree.add("AXWindow", parent: tree.app), new = CGRect(x: 300, y: 600, width: 110, height: 24)
        tree.set(tree.app, AX.windows, [panel] as NSArray)
        tree.add("AXButton", parent: tree.add("AXGroup", parent: panel), frame: new, title: "Uus dokument")
        #expect(await screen(tree).buttons(of: "com.apple.TextEdit") == [new])
    }

    @Test @MainActor func givesTheClipboardBackOnlyAfterTheRunsOwnCopy() async {
        let name = NSPasteboard.Name("superdive-eval-test-\(UUID().uuidString)"), board = NSPasteboard(name: name)
        defer { board.releaseGlobally() }
        let screen = MacEvalScreen(reader: FakeAXTree(), writer: FakeAXTree(), pasteboard: name, running: { _ in nil })
        func copy(_ text: String) {
            board.clearContents()
            board.setString(text, forType: .string)
        }
        copy("the owner's")
        await screen.keepClipboard()
        copy("payload R7KQ2")
        await screen.giveBackClipboard(ifItHolds: ["R7KQ2", "437"])
        #expect(board.string(forType: .string) == "the owner's")

        await screen.keepClipboard()
        copy("copied by the owner meanwhile")
        await screen.giveBackClipboard(ifItHolds: ["R7KQ2", "437"])
        #expect(board.string(forType: .string) == "copied by the owner meanwhile")

        copy("the owner's")
        await screen.keepClipboard()
        copy("437")
        await screen.giveBackClipboard(ifItHolds: ["R7KQ2", "437"])
        #expect(board.string(forType: .string) == "the owner's", "a result copied out of Calculator has no mark")
    }
}

@Suite struct EvalCommandTests {
    @Test func takingOverOrEscapeTwiceEndsTheRun() {
        let monitor = TakeoverMonitor(), brake = ActionBrake(), escaped = EvalStop()
        EvalCommand.endRun(escaped, on: monitor, brake: brake)
        #expect(monitor.brake === brake, "a takeover brakes on the tap's own thread")
        monitor.onDoubleEscape?()
        #expect(escaped.reason == "Escape twice" && brake.stopOverrun != nil)

        let taken = EvalStop()
        EvalCommand.endRun(taken, on: monitor, brake: brake)
        monitor.onTakeover?()
        #expect(taken.reason == "you took over")
    }

    @Test func theOptionsForKeepingAndNamingARun() throws {
        let options = try EvalOptions.parse(["--out", "/tmp/x.json", "--run-id", "R7KQ2", "--commit=736aa98", "--takeover", "off"])
        #expect(options.out == "/tmp/x.json" && options.runID == "R7KQ2" && options.commit == "736aa98" && !options.takeover)
        #expect(try EvalOptions.parse([]).takeover)
        for value in ["Mari", "12345", "a1", "R7 KQ", "R7KQ2;rm", "ABCDEFGHJKLM1"] {
            #expect(throws: EvalCLIError.invalidRunID(value)) { try EvalOptions.parse(["--run-id", value]) }
        }
        #expect(throws: EvalCLIError.invalidTakeover("maybe")) { try EvalOptions.parse(["--takeover", "maybe"]) }
    }

    /// The report names the model that runs, not one that a preset overrules.
    @Test func theReportNamesWhatReallyRuns() throws {
        let usual = try EvalOptions.parse(["--brain", "codex"])
        #expect(usual.settings.model == usual.service.effectiveBrainModel && usual.settings.brain == "codex")
        let fast = try EvalOptions.parse(["--brain", "codex", "--ultrafast"])
        #expect(fast.service.effectiveBrainModel == usual.service.effectiveBrainModel, "faster, but the same model")
        #expect(fast.service.effectiveBrainEffort == usual.service.effectiveBrainEffort)
        #expect(fast.settings.speedTier == fast.service.effectiveBrainSpeedTier.rawValue)
        let own = try EvalOptions.parse(["--brain", "codex", "--model", "gpt-x", "--effort", "high"]).settings
        #expect(own.model == "gpt-x" && own.effort == "high")
        #expect(try EvalOptions.parse(["--brain", "none"]).settings.model == nil)
        #expect(own.approval == EvalSettings.approvalNote)
    }

    @Test func oneLineForEachResult() throws {
        let task = try #require(EvalSuite.defaultTasks.first)
        var result = EvalTaskResult(taskID: task.id, category: task.category, title: "", mode: .superdive, passed: true, outcome: "done",
                                    verificationDetail: "Calculator shows 84", wallTimeMs: 8210, stepCount: 2, expectedStepsMin: 1,
                                    expectedStepsMax: 2, brainTurns: 1, observations: 1)
        let progress = EvalProgress(total: 26)
        #expect(progress.line(result) == "[1/26] PASS  \(task.id)  8.2 s  Calculator shows 84")
        result.status = .skipped
        result.verificationDetail = "Notes is hidden"
        #expect(progress.line(result) == "[2/26] SKIP  \(task.id)  Notes is hidden")
    }

    @Test func theDryRunKeepsItsResultsInAFile() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "eval-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try await EvalCommand.execute(try EvalOptions.parse(["--dry-run", "--filter", "calculator", "--out", file.path]))
        let kept = try JSONDecoder().decode(EvalReport.self, from: Data(contentsOf: file))
        #expect(kept.superdive?.passedTasks == 3 && kept.checkProof?.letPass == [])
        #expect(result.output.contains("made-up apps") && result.output.contains("3/3 passed"))
    }

    @Test func theBuildIsNamedFromWhereTheProgramLies() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "eval-build-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appending(path: "Superdive.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try (["CFBundleShortVersionString": "9.8.7"] as NSDictionary).write(to: app.appending(path: "Info.plist"))
        let program = folder.appending(path: "superdive")
        #expect(EvalMachineInfo.version(beside: program, checkout: nil) == "9.8.7")
        #expect(EvalMachineInfo.checkout(above: program) == nil)
        let machine = await EvalMachineInfo.current(commit: "736aa98")
        #expect(machine.commit == "736aa98" && !machine.macOS.isEmpty && machine.chip != "unknown chip")
    }
}
