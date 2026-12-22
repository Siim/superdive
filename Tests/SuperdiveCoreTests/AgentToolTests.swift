import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct AgentToolTests {
    // MARK: Reading a call

    @Test func readsEachKindOfStep() throws {
        let call = try AgentCall(tool: .steps, arguments: ["app": "MyApp", "steps": [
            ["action": "click", "target": " the Save button ", "expect": "the sheet is open"],
            ["action": "double-click", "target": "the row"], ["action": "RIGHT_CLICK", "target": "the row"],
            ["action": "type", "target": "the name field", "text": " a b "], ["action": "type", "text": "x"],
            ["action": "key", "keys": "⌘⇧z"], ["action": "scroll"], ["action": "scroll", "target": "the list", "direction": "Bottom"],
            ["action": "wait", "expect": "the list has 3 rows"],
        ], "expect": ["all is saved"]])
        guard case .run(let task) = call else { Issue.record("not a task"); return }
        #expect(task.plan?.steps == [
            Step(kind: .click, target: "the Save button", doneWhen: "the sheet is open"), Step(kind: .doubleClick, target: "the row"),
            Step(kind: .rightClick, target: "the row"), Step(kind: .type, target: "the name field", text: " a b "),
            Step(kind: .type, text: "x"), Step(kind: .key, keys: "shift+cmd+z"),
            Step(kind: .scroll, direction: .down), Step(kind: .scroll, target: "the list", direction: .bottom),
            Step(kind: .wait, doneWhen: "the list has 3 rows"),
        ])
        #expect(task.expect == ["all is saved"] && task.app == "MyApp")
        #expect(task.words.hasPrefix("Click the Save button. Double-click the row."))
        #expect(task.plan?.steps.allSatisfy { !$0.risky } == true, "Superdive judges the risk itself, whatever the agent says")
    }

    @Test(arguments: [
        ("steps", ["app": "A"], "`steps` must be a list"), ("steps", ["app": "A", "steps": []], "`steps` must be a list"),
        ("steps", ["steps": [["action": "click", "target": "x"]]], "`app` is missing"),
        ("steps", ["app": "A", "steps": [["action": "click", "target": "x"], ["action": "click"]]], "Step 2: `target` is missing"),
        ("steps", ["app": "A", "steps": [["action": "explode"]]], "no action \"explode\" (use one of click"),
        ("steps", ["app": "A", "steps": [["target": "x"]]], "Step 1: `action` is missing"),
        ("steps", ["app": "A", "steps": ["click"]], "Step 1: `action` is missing"),
        ("steps", ["app": "A", "steps": [["action": "key", "keys": "cmd+banana"]]], "can't press \"cmd+banana\""),
        ("steps", ["app": "A", "steps": [["action": "type"]]], "Step 1: `text` is missing"),
        ("steps", ["app": "A", "steps": [["action": "type", "text": 5]]], "Step 1: `text` must be text"),
        ("steps", ["app": "A", "steps": [["action": "wait"]]], "say what to wait for"),
        // Blank is missing too, and steps are counted from 1 as everywhere.
        ("steps", ["app": "A", "steps": [["action": "scroll"], ["action": "wait", "expect": " "]]], "Step 2: `expect` is missing"),
        ("steps", ["app": "A", "steps": [["action": "click", "target": "\n"]]], "Step 1: `target` is missing"),
        ("steps", ["app": "A", "steps": [["action": "scroll", "direction": "sideways"]]], "up, down, top or bottom"),
        ("do", [:], "`task` is missing"), ("do", ["task": "  "], "`task` is missing"), ("do", ["task": 5], "`task` must be text"),
        ("do", ["task": "x", "expect": ["y"]], "`expect` needs `app`"),
        ("check", ["app": "A"], "`statements` is missing"), ("check", ["app": "A", "statements": [1]], "plain statement"),
        ("check", ["app": "A", "statements": [""]], "plain statement"), ("check", ["app": "A", "statements": ["a": 1]], "must be a list"),
        ("see", [:], "`app` is missing"),
    ] as [(String, [String: MCPValue], String)])
    func saysWhatIsWrong(tool: String, arguments: [String: MCPValue], words: String) throws {
        let tool = try #require(AgentTool(rawValue: tool))
        let problem = #expect(throws: AgentProblem.self) { try AgentCall(tool: tool, arguments: arguments) }
        #expect(problem?.message.contains(words) == true, "\(problem?.message ?? "")")
    }

    @Test func tooMuchIsRefused() {
        let step: MCPValue = ["action": "key", "keys": "a"]
        for (tool, arguments) in [
            (AgentTool.steps, ["app": "A", "steps": .array(Array(repeating: step, count: 51))]),
            (.check, ["app": "A", "statements": .array(Array(repeating: "a", count: 21))]),
            (.check, ["app": "A", "statements": [.string(String(repeating: "a", count: 401))]]),
            (.do, ["task": .string(String(repeating: "a", count: 4001))]),
        ] as [(AgentTool, [String: MCPValue])] {
            #expect(throws: AgentProblem.self) { try AgentCall(tool: tool, arguments: arguments) }
        }
    }

    @Test func aWaitIsKeptWithinReason() throws {
        for (asked, kept) in [(MCPValue.int(5), 5), (.int(-3), 0), (.int(9999), 60), (.null, 0), (.number(4), 4), (.number(1.2), 2),
                              (.number(1e300), 60)] {
            #expect(try AgentCall(tool: .check, arguments: ["app": "A", "statements": "a", "within": asked])
                    == .check(app: "A", window: nil, statements: ["a"], within: kept))
        }
        #expect(throws: AgentProblem.self) { try AgentCall(tool: .check, arguments: ["app": "A", "statements": "a", "within": "soon"]) }
    }

    // MARK: Finding the app

    static let installed = RunningApp(name: "MyApp", bundleID: "com.example.myapp", path: "/Applications/MyApp.app", pid: 1,
                                      launched: Date(timeIntervalSince1970: 1))
    static let built = RunningApp(name: "MyApp", bundleID: "com.example.myapp",
                                  path: "/Users/dev/Library/Developer/Xcode/DerivedData/MyApp-abc/Build/Products/Debug/MyApp.app",
                                  pid: 2, launched: Date(timeIntervalSince1970: 9))
    static let tool = RunningApp(name: "swift-gui", path: "/Users/dev/gui/.build/arm64-apple-macosx/debug/swift-gui", pid: 3)
    static let helper = RunningApp(name: "MyApp", bundleID: "com.example.myapp.helper",
                                   path: "/Applications/MyApp.app/Contents/Library/Helper.app", pid: 4, launched: .now, isRegular: false)
    static let notes = RunningApp(name: "Märkmed", bundleID: "com.apple.Notes", path: "/System/Applications/Notes.app", pid: 5)
    static let running = [installed, built, tool, helper, notes, RunningApp(name: "Xcode", bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", pid: 6),
                          RunningApp(name: "Xcode Helper Tool", path: "/opt/helper", pid: 7)]

    @Test(arguments: [
        ("MyApp", 2), ("myapp.app", 2), ("com.example.myapp", 2), ("pid:1", 1), ("1", 1), ("PID: 3", 3),
        ("/Applications/MyApp.app", 1), ("/Applications/MyApp.app/", 1), ("/Applications/MyApp.app/Contents/MacOS/MyApp", 1),
        ("/Users/dev/Library/Developer/Xcode/DerivedData/MyApp-abc/Build/Products/Debug", 2), ("Debug/MyApp.app", 2),
        ("/Users/dev/gui", 3), (".build/arm64-apple-macosx/debug/swift-gui", 3), ("./debug/swift-gui", 3), ("swift-gui", 3),
        ("Products/Debug", 2), ("Debug/MyApp.app/Contents/MacOS/MyApp", 2), (".build/arm64-apple-macosx/debug/", 3),
        ("markmed", 5), ("Notes", 5), ("COM.APPLE.NOTES", 5), ("swift", 3), ("\"Xcode\"", 6),
    ] as [(String, Int32)])
    func findsTheAppMeant(query: String, pid: Int32) throws {
        #expect(try AgentAppMatch.find(query, in: Self.running).app.pid == pid)
    }

    @Test func ofTwoCopiesTheNewestIsTakenAndSaid() throws {
        let note = try #require(try AgentAppMatch.find("MyApp", in: Self.running).note)
        #expect(note.contains("2 copies") && note.contains("pid:2") && note.contains("DerivedData"))
        #expect(try AgentAppMatch.find("/Applications/MyApp.app", in: Self.running).note == nil)
    }

    @Test(arguments: ["Safari", "/Users/dev/other/Other.app", "pid:99", "pid:x", "", "  ", "xy", "../MyApp.app", "com.example"])
    func anAppThatIsNotRunningIsNotGuessed(query: String) {
        #expect(throws: AgentProblem.self) { try AgentAppMatch.find(query, in: Self.running) }
    }

    /// The whole sentence: an agent acts on it, and "is running" for one that isn't sends it the wrong way.
    @Test(arguments: [
        ("Safari", "\"Safari\" isn't running. Start it first, for example `open -g -a Safari`, then try again."),
        ("My Other App", "\"My Other App\" isn't running. Start it first, for example `open -g -a 'My Other App'`, then try again."),
        ("com.example.other", "\"com.example.other\" isn't running. Start it first, for example `open -g -b com.example.other`, then try again."),
        ("/tmp/my build/Other.app", "Nothing from /tmp/my build/Other.app is running. Start it first, for example `open -g '/tmp/my build/Other.app'`, then try again."),
        ("build/Other.app/Contents/MacOS/Other", "Nothing from build/Other.app/Contents/MacOS/Other is running. Start it first, for example `open -g build/Other.app`, then try again."),
        // `open` shows a folder in Finder and runs a program in Terminal: neither is how to start these.
        ("/tmp/other/.build/debug", "Nothing from /tmp/other/.build/debug is running. Start it first, then try again."),
    ])
    func saysThatItIsNotRunningAndHowToStartIt(query: String, sentence: String) {
        let problem = #expect(throws: AgentProblem.self) { try AgentAppMatch.find(query, in: Self.running) }
        #expect(problem?.message == "\(sentence) Running now: MyApp, MyApp, Märkmed, Xcode, Xcode Helper Tool, swift-gui.")
    }

    @Test func aHomeFolderIsWrittenOutSoTheShellFindsIt() {
        let problem = #expect(throws: AgentProblem.self) { try AgentAppMatch.find("~/build/Other.app", in: []) }
        #expect(problem?.message == "Nothing from ~/build/Other.app is running. Start it first, for example "
                + "`open -g \(CodingAgentSetup.shellQuoted(NSHomeDirectory() + "/build/Other.app"))`, then try again. Running now: no apps.")
    }

    @Test func aNameOfSeveralAppsAsksWhich() {
        let vague = #expect(throws: AgentProblem.self) { try AgentAppMatch.find("/Applications", in: Self.running) }
        #expect(vague?.message == "\"/Applications\" could be several apps: MyApp (pid:1), Xcode (pid:6). Say which.")
    }

    // MARK: Checks

    @Test func theMiddleIsUnsure() {
        for (probability, answer) in [(1.0, "true"), (0.8, "true"), (0.79, "unsure"), (0.5, "unsure"), (0.21, "unsure"), (0.2, "false"),
                                      (0, "false"), (.nan, "unsure"), (7, "true")] {
            #expect(AgentCheck.Result(statement: "a", probability: probability).answer.rawValue == answer)
        }
    }

    @Test func aStatementCarriesWhatMacOSSaysOfTheControlItNames() {
        func control(_ role: String, _ label: String, enabled: Bool = true, secure: Bool = false) -> UIElement {
            UIElement(id: 0, role: role, label: label, frame: .zero, isEnabled: enabled, isSecure: secure)
        }
        let elements = [control("AXButton", "Save…", enabled: false), control("AXButton", "Save As"), control("AXStaticText", "disabled"),
                        control("AXTextField", "Password", secure: true), control("AXButton", "X")]
        #expect(AgentCheck.question("the Save button is disabled", elements: elements)
                == "the Save button is disabled (macOS reports these controls: button \"Save…\", disabled)")
        #expect(AgentCheck.question("the saved list is empty", elements: elements) == "the saved list is empty")
        #expect(AgentCheck.question("the password field is empty", elements: elements) == "the password field is empty")
    }

    @Test func allStatementsAreAskedInOneCall() async throws {
        let transport = Locked<[[String]]>([])
        struct Batched: ConditionReflexes {
            let asked: Locked<[[String]]>
            func conditions(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage) {
                asked.mutate { $0.append(conditions) }
                return (conditions.map { $0.contains("one") ? 0.9 : 0.1 }, Usage())
            }
            func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict { throw SuperdiveError.refused("one at a time") }
            func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) { (0, 1) }
            func route(_ request: String, apps: [String]) async throws -> Route { throw SuperdiveError.refused("no") }
        }
        let observation = try await FakeEyes().observe(after: nil, detail: .look)
        let results = try await AgentCheck.judge(["one", "two", "one more"], in: observation, by: Batched(asked: transport))
        #expect(results.map(\.answer) == [.yes, .no, .yes])
        #expect(transport.get() == [["one", "two", "one more"]])
    }

    // MARK: The run log

    @Test func aPlanThatChangedIsToldAsItWas() {
        var log = AgentRunLog()
        for event in [PilotEvent.step(index: 0, Step(kind: .openApp, app: "MyApp")), .stepFinished(index: 0),
                      .step(index: 1, Step(kind: .click, target: "Export")), .note("Re-planning: Couldn't find Export"), .note("Plan updated"),
                      .step(index: 0, Step(kind: .click, target: "File", doneWhen: "the menu is open")), .stepFinished(index: 0)] {
            _ = log.note(event)
        }
        #expect(log.finished(failed: false).map(\.result) == [.done, .replanned, .done])
        #expect(log.verified == true)
        _ = log.note(.step(index: 1, Step(kind: .click, target: "PNG")))
        _ = log.note(.stepFinished(index: 1))
        #expect(log.verified == false, "the last step that acted wasn't checked")
    }

    @Test func waitingEndsWhenTheTaskGoesOn() {
        var log = AgentRunLog()
        #expect(log.note(.confirm(Step(kind: .click, target: "Send")))?.contains("Click Send") == true)
        #expect(log.note(.state(.confirming)) == nil, "said once")
        #expect(log.waiting == .review("Click Send"))
        _ = log.note(.state(.acting))
        #expect(log.waiting == nil)
        #expect(log.note(.state(.confirming))?.contains("front") == true)
        _ = log.note(.state(.paused))
        #expect(log.waiting == .paused)
    }

    // MARK: Settings

    @Test func theSettingIsOffUnlessTheAppSavedItOn() throws {
        #expect(!CodingAgentSettings().enabled)
        for text in ["", "{}", "[]", "nonsense", "{\"codingAgents\":{}}", "{\"codingAgents\":5}", "{\"codingAgents\":{\"enabled\":\"yes\"}}"] {
            #expect(!CodingAgentSettings.saved(in: Data(text.utf8)).enabled, "\(text)")
        }
        #expect(!CodingAgentSettings.saved(in: nil).enabled)
        #expect(CodingAgentSettings.saved(in: Data("{\"other\":1,\"codingAgents\":{\"enabled\":true}}".utf8)).enabled)
    }

    @Test func whatSettingsCopiesFitsEachAgent() throws {
        let plain = "/Applications/Superdive.app/Contents/MacOS/Superdive", odd = "/Users/o'neil/My \"Apps\"/Superdive"
        #expect(CodingAgentSetup.claudeCode.text(program: plain) == "claude mcp add --scope user superdive -- \(plain) mcp")
        #expect(CodingAgentSetup.claudeCode.text(program: odd).contains("-- '/Users/o'\\''neil/My \"Apps\"/Superdive' mcp"))
        #expect(CodingAgentSetup.codex.text(program: plain) == """
        [mcp_servers.superdive]
        command = "\(plain)"
        args = ["mcp"]
        tool_timeout_sec = 900
        """)
        for program in [plain, odd] {
            let config = try #require(MCPValue(line: Data(CodingAgentSetup.json.text(program: program).utf8)))
            #expect(config["mcpServers"]?["superdive"]?["command"]?.string == program)
            #expect(config["mcpServers"]?["superdive"]?["args"] == ["mcp"])
        }
        #expect(CodingAgentSetup.isTemporary(program: "/private/var/folders/x/AppTranslocation/1/d/Superdive.app/Contents/MacOS/Superdive"))
        #expect(!CodingAgentSetup.isTemporary(program: plain))
        #expect(CodingAgentSettings.socketURL.path.utf8.count < 104, "longer than a socket's address can hold")
    }

    @Test func onePlaceDecidesWhichAppsAnAgentMayLookAt() {
        for id in PilotSettings.builtInSensitiveApps + ["com.apple.Passwords.MenuBarExtra", "com.haugas.superdive", "com.example.secret"] {
            #expect(AgentAccess.refusal(for: AppInfo(name: "X", bundleID: id), sensitiveApps: ["com.example.secret"]) != nil, "\(id)")
        }
        #expect(AgentAccess.refusal(for: AppInfo(name: "MyApp", bundleID: "com.example.myapp"), sensitiveApps: []) == nil)
        #expect(AgentAccess.refusal(for: AppInfo(name: "swift-gui"), sensitiveApps: []) == nil)
        #expect(AgentAccess.refusal(for: AppInfo(name: "MyApp", bundleID: "com.example.myapp"), owners: [nil, "com.1password.1password"],
                                    sensitiveApps: []) != nil)
    }
}
