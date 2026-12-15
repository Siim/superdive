import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import SkycloneCore

@Suite struct BrainClaudeSessionTests {
    static let claude = URL(fileURLWithPath: "/opt/fake/bin/claude")

    static func brain(_ runner: FakeRunner, spare: Bool = false, timeout: Duration = .seconds(5)) -> ClaudeCodeBrain {
        ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: claude, timeout: timeout,
                        keepsWarmSpare: spare)
    }

    /// A brain whose every process is `process`, and a session on it.
    static func session(_ process: SessionProcess, timeout: Duration = .seconds(5)) async throws -> (ClaudeSession, SessionRunner) {
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: claude,
                                    timeout: timeout, keepsWarmSpare: false)
        return (try await brain.openSession(), runner)
    }

    static let calculatorLines = [
        #"{"kind":"open_app","app":"Calculator","doneWhen":"a Calculator window is in front"}"#,
        #"{"kind":"type","text":"12*7="}"#,
        #"{"end":true,"reply":"12 × 7 = 84","more":false}"#,
    ]

    static let calculatorEvents: [PlanEvent] = [
        .step(Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front")),
        .step(Step(kind: .type, text: "12*7=")),
        .end(reply: "12 × 7 = 84", more: false),
    ]

    // MARK: Assembly

    @Test func deltasSplitMidLineAndMidCharacterStillAssemble() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.preamble + [
                ClaudeStream.delta("```json\n"),
                ClaudeStream.delta(#"{"kind":"open_a"#),
                ClaudeStream.delta(#"pp","app":"Calcu"#),
                ClaudeStream.delta("lator\"}\n\n{\"kind\":\"say\",\"text\":\"12 × 7 = 84 "),
                ClaudeStream.rawDelta(#"\ud83d"#), // half of 😀 …
                ClaudeStream.rawDelta(#"\ude00 caf"#), // … and the other half
                ClaudeStream.delta("e\u{301}\"}\r"),
                ClaudeStream.delta("\n{\"end\":true,\"reply\":null,"),
                ClaudeStream.delta("\"more\":false}\n```"),
            ] + ClaudeStream.closing("") + [ClaudeStream.success()],
        ])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(error == nil)
        #expect(events == [
            .step(Step(kind: .openApp, app: "Calculator")),
            .step(Step(kind: .say, text: "12 × 7 = 84 😀 café")),
            .end(reply: nil, more: false),
        ])
        await session.close()
    }

    @Test func assemblerKeepsPartialLinesAndRepairsSplitSurrogates() throws {
        var assembler = PlanLineAssembler()
        #expect(assembler.append("ab").isEmpty)
        #expect(assembler.append("c\nd") == ["abc"])
        let sentinel = String(Character(HarnessJSON.surrogateSentinel))
        #expect(assembler.append("x" + sentinel + "D83D").isEmpty)
        #expect(assembler.append(sentinel + "DE00y\n") == ["dx😀y"])
        #expect(assembler.append(sentinel + "D83Dz") == [])
        #expect(assembler.flush() == "\u{FFFD}z")
        #expect(assembler.flush() == nil)
        let object = try #require(HarnessJSON.objectAllowingLoneSurrogates(#"{"t":"a\ud83d","u":"\\ud83d 😀"}"#))
        #expect(object["t"] as? String == "a" + sentinel + "D83D")
        #expect(object["u"] as? String == "\\ud83d 😀") // an escaped backslash and a whole pair stay as they are
    }

    @Test func streamsEachStepBeforeTheTurnEnds() async throws {
        let process = SessionProcess()
        let (session, _) = try await Self.session(process)
        var iterator = session.turn(BrainRequest(task: "x")).makeAsyncIterator()
        #expect(await brainEventually { process.writes.count == 1 })
        process.emit(ClaudeStream.preamble + [ClaudeStream.delta(Self.calculatorLines[0] + "\n{\"kind\":")])
        #expect(try await iterator.next() == Self.calculatorEvents[0])
        process.emit([ClaudeStream.delta(#""type","text":"12*7="}"# + "\n" + Self.calculatorLines[2])])
        #expect(try await iterator.next() == Self.calculatorEvents[1])
        // The end line has no newline yet: it completes when the text block stops.
        process.emit([ClaudeStream.event(["type": "content_block_stop", "index": 1])])
        #expect(try await iterator.next() == Self.calculatorEvents[2])
        #expect(try await iterator.next() == nil)
        await session.close()
    }

    // MARK: Turns

    @Test func twoTurnsShareOneProcessAndTheSecondSendsOnlyWhatChanged() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([Self.calculatorLines[0] + "\n", Self.calculatorLines[1] + "\n", Self.calculatorLines[2]]),
            ClaudeStream.turn([#"{"kind":"key","keys":"escape"}"# + "\n", #"{"end":true,"reply":null,"more":true}"#]),
        ])
        let (session, runner) = try await Self.session(process)
        let first = BrainRequest(
            task: "open Calculator and compute 12 times 7",
            observation: Observation(frame: brainTestFrame(), app: AppInfo(name: "Finder", bundleID: "com.apple.finder"),
                                     elements: [UIElement(id: 0, role: "AXButton", label: "Back", frame: CGRect(x: 1, y: 2, width: 3, height: 4))]),
            history: ["Opened Finder"], heard: "the weather is nice")
        #expect(await brainCollect(session.turn(first)).events == Self.calculatorEvents)

        let big = Self.pngFrame(width: 1600, height: 1000)
        let second = BrainRequest(
            task: first.task,
            observation: Observation(frame: big, app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator")),
            history: ["Opened Finder", "Opened Calculator", "Typed 12*7= (no change on screen)"],
            replanReason: "an unexpected dialog appeared", heard: "the weather is nice", effort: "high")
        let (events, error) = await brainCollect(session.turn(second))
        #expect(error == nil)
        #expect(events == [.step(Step(kind: .key, keys: "escape")), .end(reply: nil, more: true)])

        #expect(runner.starts == 1) // one process for both turns
        #expect(process.writes.count == 2)
        #expect(!process.stdinClosed)
        let one = try #require(process.prompt(0))
        #expect(one.hasPrefix("Task: open Calculator and compute 12 times 7"))
        #expect(one.contains("- Opened Finder"))
        #expect(one.contains("<heard>"))
        #expect(one.hasSuffix("Reply with the step lines and the end line only."))
        #expect(process.image(0)?["data"] as? String == brainTestFrame().image.base64EncodedString())

        let two = try #require(process.prompt(1))
        #expect(two.hasPrefix("Re-plan reason: an unexpected dialog appeared"))
        #expect(!two.contains("Task:"))
        #expect(!two.contains("Opened Finder"))
        #expect(two.contains("New history since your last answer (oldest first):\n- Opened Calculator\n- Typed 12*7= (no change on screen)"))
        #expect(two.contains("Frontmost app: Calculator (com.apple.calculator)"))
        #expect(!two.contains("<heard>")) // unchanged
        #expect(!two.contains("THE PILOT'S EYES ARE JEV"))
        #expect(two.hasSuffix("Reply with the step lines and the end line only."))
        // Re-plan screenshots go as a 768 px JPEG.
        let image = try #require(process.image(1))
        #expect(image["media_type"] as? String == "image/jpeg")
        let data = try #require(Data(base64Encoded: image["data"] as? String ?? ""))
        #expect(Self.pixelSize(data) == CGSize(width: 768, height: 480))
        // Higher effort is noted, not applied: same process, same flags.
        #expect(await session.ignoredEffort == "high")
        #expect(await session.turnsSent == 2)
        await session.close()
    }

    @Test func aContinuationWithoutReasonSaysContinueAndSendsChangedHeard() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([#"{"end":true,"reply":null,"more":true}"#]),
            ClaudeStream.turn([#"{"end":true,"reply":"done","more":false}"#]),
        ])
        let (session, _) = try await Self.session(process)
        _ = await brainCollect(session.turn(BrainRequest(task: "t", heard: "one")))
        let (events, _) = await brainCollect(session.turn(BrainRequest(task: "t2", heard: "one two")))
        #expect(events == [.end(reply: "done", more: false)])
        let two = try #require(process.prompt(1))
        #expect(two.hasPrefix("Task: t2\n\nContinue: the steps from your last answer ran."))
        #expect(two.contains("<heard>\none two\n</heard>"))
        #expect(two.contains("No new observation of the screen is available."))
        await session.close()
    }

    @Test func turnsAreWrittenInCallOrderAndALaterTurnSupersedesAnEarlierOne() async throws {
        let process = SessionProcess()
        let (session, _) = try await Self.session(process)
        let a = session.turn(BrainRequest(task: "first"))
        let b = session.turn(BrainRequest(task: "first", replanReason: "second"))
        #expect(await brainEventually { process.writes.count == 2 })
        #expect(process.prompt(0)?.hasPrefix("Task: first") == true)
        #expect(process.prompt(1)?.hasPrefix("Re-plan reason: second") == true)
        // Claude answers in order: A's answer is absorbed, B's reaches B.
        process.emit(ClaudeStream.turn([#"{"kind":"key","keys":"a"}"# + "\n", #"{"end":true,"more":false}"#]))
        process.emit(ClaudeStream.turn([#"{"kind":"key","keys":"b"}"# + "\n", #"{"end":true,"more":false}"#]))
        #expect(await brainCollect(a).error is CancellationError)
        #expect(await brainCollect(b).events == [.step(Step(kind: .key, keys: "b")), .end(reply: nil, more: false)])
        await session.close()
    }

    @Test func aStreamKeepsItsSessionAliveUntilItEnds() async throws {
        let process = SessionProcess(turns: [ClaudeStream.turn(Self.calculatorLines.map { $0 + "\n" })])
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(runner: runner, executable: Self.claude, keepsWarmSpare: false)
        let stream = await brain.open().turn(BrainRequest(task: "x")) // the session itself is dropped here
        #expect(await brainCollect(stream).events == Self.calculatorEvents)
    }

    @Test func stoppingAtTheEndKeepsTheSessionOpen() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn(Self.calculatorLines.map { $0 + "\n" }),
            ClaudeStream.turn(Self.calculatorLines.map { $0 + "\n" }),
        ])
        let (session, _) = try await Self.session(process)
        for round in 0..<2 {
            for try await event in session.turn(BrainRequest(task: "x", replanReason: round == 0 ? nil : "again")) {
                if case .end = event { break }
            }
            try await Task.sleep(for: .milliseconds(20))
            #expect(await session.isOpen)
            #expect(!process.terminated)
        }
        await session.close()
    }

    @Test func unicodeLineSeparatorsInsideAStringDontSplitTheLine() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn(["{\"kind\":\"say\",\"text\":\"a\u{2028}b\u{85}c\"}\n", Self.calculatorLines[2]]),
        ])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(error == nil)
        #expect(events.first == .step(Step(kind: .say, text: "a\u{2028}b\u{85}c")))
        await session.close()
    }

    // MARK: Failures

    @Test func isErrorMidStreamThrows() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.preamble + [ClaudeStream.delta(Self.calculatorLines[0] + "\n{\"kind\":\"ty"), BrainFixtures.claudeRateLimited],
        ])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(events == [Self.calculatorEvents[0]])
        #expect(error as? SkycloneError == .brain("Claude Code hit its usage limit. Try again later or switch the Brain."))
        await session.close()
    }

    @Test func aTurnWithoutTheEndLineThrowsAndTheSessionGoesOn() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([Self.calculatorLines[0] + "\n", Self.calculatorLines[1]]),
            ClaudeStream.turn(Self.calculatorLines.map { $0 + "\n" }),
        ])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(events == Array(Self.calculatorEvents.prefix(2)))
        #expect(error as? SkycloneError == ClaudeSession.missingEndLine)
        #expect(await session.isOpen)
        let again = await brainCollect(session.turn(BrainRequest(task: "x", replanReason: "the answer was cut off")))
        #expect(again.error == nil)
        #expect(again.events == Self.calculatorEvents)
        await session.close()
    }

    @Test(arguments: [
        (#"{"kind":"click","doneWhen":"x"}"#, SkycloneError.invalidOutput("step 2 of the plan has no target")),
        (#"{"kind":"key","keys":"cmd+banana"}"#, SkycloneError.invalidOutput("step 2 of the plan has unknown keys \"cmd+banana\"")),
        (#"{"kind":"type"}"#, SkycloneError.invalidOutput("step 2 of the plan has no text")),
        (#"{"kind":"open_app"}"#, SkycloneError.invalidOutput("step 2 of the plan has no app")),
        (#"{"kind":"fly"}"#, SkycloneError.invalidOutput("step 2 of the plan isn't a step Skyclone can read")),
        (#"{"kind":"click","target":"cut off"#, SkycloneError.invalidOutput("Claude Code wrote a line that isn't a step.")),
        (#"{"reply":"no kind"}"#, SkycloneError.invalidOutput("step 2 of the plan isn't a step Skyclone can read")),
    ])
    func aBadStepLineThrowsAfterTheGoodOnes(line: String, expected: SkycloneError) async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([Self.calculatorLines[0] + "\n", line + "\n", Self.calculatorLines[2]]),
        ])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(events == [Self.calculatorEvents[0]])
        #expect(error as? SkycloneError == expected)
        await session.close()
    }

    @Test func aProcessThatDiesMidTurnThrowsItsStderr() async throws {
        let process = SessionProcess(turns: [ClaudeStream.preamble], stderr: "Not logged in · Please run /login")
        let (session, _) = try await Self.session(process)
        let stream = session.turn(BrainRequest(task: "x"))
        #expect(await brainEventually { process.writes.count == 1 })
        process.endStdout()
        let (events, error) = await brainCollect(stream)
        #expect(events.isEmpty)
        #expect(error as? SkycloneError == .harnessSignedOut("Claude Code"))
        #expect(await !session.isOpen)
        // Later turns fail the same way without writing.
        #expect(await brainCollect(session.turn(BrainRequest(task: "y"))).error as? SkycloneError == .harnessSignedOut("Claude Code"))
        #expect(process.writes.count == 1)
        await session.close()
    }

    @Test func aTimedOutTurnThrowsAndClosesTheSession() async throws {
        let process = SessionProcess(turns: [ClaudeStream.preamble])
        let (session, _) = try await Self.session(process, timeout: .milliseconds(100))
        let (_, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(error as? SkycloneError == .timeout("Claude Code"))
        #expect(await brainEventually { process.terminated })
    }

    // MARK: Format

    @Test func unlessBranchesBecomeContingencies() async throws {
        let line = #"{"kind":"key","keys":"cmd+q","unless":[{"when":" a dialog asks whether to save changes ","steps":[{"kind":"click","target":"the Don't Save button","risky":true}]},{"when":"a sign-in sheet is open","steps":[{"kind":"key","keys":"escape"},{"kind":"wait","doneWhen":"the sheet is gone"}]}]}"#
        let process = SessionProcess(turns: [ClaudeStream.turn([line + "\n", #"{"end":true,"reply":null,"more":false}"#])])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "quit")))
        #expect(error == nil)
        #expect(events.first == .step(Step(kind: .key, keys: "cmd+q", unless: [
            Contingency(when: "a dialog asks whether to save changes",
                        steps: [Step(kind: .click, target: "the Don't Save button", risky: true)]),
            Contingency(when: "a sign-in sheet is open",
                        steps: [Step(kind: .key, keys: "escape"), Step(kind: .wait, doneWhen: "the sheet is gone")]),
        ])))
        await session.close()
    }

    @Test(arguments: [
        (#"{"when":"a","steps":[]}"#, "step 1 of the plan has an unless branch with 0 steps"),
        (#"{"when":" ","steps":[{"kind":"key","keys":"escape"}]}"#, "step 1 of the plan has an unless branch with no condition"),
        (#"{"when":"a","steps":[{"kind":"click"}]}"#, "step 1 of the plan has an unless branch with an incomplete step"),
        (#"{"when":"a","steps":[{"kind":"key","keys":"escape","unless":[{"when":"b","steps":[{"kind":"key","keys":"escape"}]}]}]}"#,
         "step 1 of the plan has nested unless branches"),
        (#"{"when":"a","steps":[{"kind":"key","keys":"escape"}]},{"when":"b","steps":[{"kind":"key","keys":"escape"}]},{"when":"c","steps":[{"kind":"key","keys":"escape"}]}"#,
         "step 1 of the plan has more than 2 unless branches"),
    ])
    func badUnlessBranchesAreBadLines(branches: String, expected: String) throws {
        let line = #"{"kind":"key","keys":"cmd+q","unless":["# + branches + "]}"
        #expect(throws: SkycloneError.invalidOutput(expected)) { try PlanLine.parse(line, index: 0, maxSteps: 25) }
    }

    @Test func proseLinesAreSkippedButTheEndLineIsStillRequired() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn(["Typing didn't register, so I'll click the keys.\n\n", Self.calculatorLines[0] + "\n",
                               "Then type:\n", Self.calculatorLines[1] + "\n", Self.calculatorLines[2]]),
            ClaudeStream.turn(["I can't help with that."]),
        ])
        let (session, _) = try await Self.session(process)
        let first = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(first.error == nil)
        #expect(first.events == Self.calculatorEvents)
        let second = await brainCollect(session.turn(BrainRequest(task: "x", replanReason: "r")))
        #expect(second.events.isEmpty)
        #expect(second.error as? SkycloneError == ClaudeSession.missingEndLine)
        await session.close()
    }

    @Test func moreAndReplyPassThroughTheEndLine() throws {
        #expect(try PlanLine.parse(#"{"end":true,"reply":"  Reading the price first. ","more":true}"#, index: 0, maxSteps: 25)
                == .end(reply: "Reading the price first.", more: true))
        #expect(try PlanLine.parse(#"{"end":true,"reply":"","more":false}"#, index: 0, maxSteps: 25) == .end(reply: nil, more: false))
        #expect(try PlanLine.parse(#"{"end":true}"#, index: 0, maxSteps: 25) == .end(reply: nil, more: false))
        #expect(throws: SkycloneError.self) { try PlanLine.parse(#"{"end":true,"more":"yes"}"#, index: 0, maxSteps: 25) }
        #expect(try PlanLine.parse(#"{"kind":"key","key":"return"}"#, index: 0, maxSteps: 25) == .step(Step(kind: .key, keys: "return")))
        #expect(throws: SkycloneError.invalidOutput("the plan has 26 steps")) {
            try PlanLine.parse(#"{"kind":"key","keys":"return"}"#, index: 25, maxSteps: 25)
        }
    }

    @Test func planCollectsTheMoreFlag() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([Self.calculatorLines[0] + "\n", #"{"end":true,"reply":"then I'll read it","more":true}"#]),
        ])
        let runner = FakeRunner()
        let brain = ClaudeCodeBrain(runner: SessionRunner(runner: runner, process: process), executable: Self.claude,
                                    keepsWarmSpare: false)
        let plan = try await brain.plan(BrainRequest(task: "x"))
        #expect(plan == Plan(reply: "then I'll read it", steps: [Step(kind: .openApp, app: "Calculator",
                                                                       doneWhen: "a Calculator window is in front")], more: true))
        #expect(process.terminated)
        #expect(process.stdinClosed)
    }

    // MARK: Lifecycle

    @Test func closeTerminatesTheProcessAndEndsTheTurn() async throws {
        let process = SessionProcess(turns: [ClaudeStream.preamble])
        let (session, _) = try await Self.session(process)
        let stream = session.turn(BrainRequest(task: "x"))
        #expect(await brainEventually { process.writes.count == 1 })
        await session.close()
        #expect(process.terminated)
        #expect(process.stdinClosed)
        #expect(await brainCollect(stream).error is CancellationError)
        #expect(await !session.isOpen)
        #expect(await brainCollect(session.turn(BrainRequest(task: "y"))).error is CancellationError)
    }

    @Test func cancellingTheConsumerClosesTheSession() async throws {
        let process = SessionProcess(turns: [ClaudeStream.preamble + [ClaudeStream.delta(Self.calculatorLines[0] + "\n")]])
        let (session, _) = try await Self.session(process)
        let stream = session.turn(BrainRequest(task: "x"))
        let consumer = Task {
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }
        #expect(await brainEventually { process.writes.count == 1 })
        consumer.cancel()
        _ = await consumer.result
        #expect(await brainEventually { process.terminated })
        #expect(await !session.isOpen)
    }

    @Test func openUsesTheWarmSpareAndStartsAnother() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: []) })
        let brain = Self.brain(runner, spare: true)
        await brain.prewarm()
        #expect(runner.starts.count == 1)
        let session = try #require(await brain.open() as? ClaudeSession)
        #expect(session.usedWarmSpare)
        #expect(runner.starts.count == 2)
        #expect(runner.starts.allSatisfy { $0.arguments == ClaudeCodeBrain.arguments(model: "claude-sonnet-5-5", effort: "low") })
        await session.close()
        #expect(runner.processes[0].terminated)
        #expect(!runner.processes[1].terminated)
        await brain.shutdown()
        #expect(runner.processes[1].terminated)
    }

    @Test(.enabled(if: !ClaudeCodeBrain.knownPaths.contains { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }))
    func openWithoutTheCLIGivesASessionThatFails() async {
        let home = brainTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let brain = ClaudeCodeBrain(runner: FakeRunner(env: ["PATH": home.path]), keepsWarmSpare: false, home: home)
        let session = await brain.open()
        #expect(await brainCollect(session.turn(BrainRequest(task: "x"))).error as? SkycloneError == .harnessMissing("Claude Code"))
    }

    @Test func oneShotBrainsUseTheBurstWrapper() async throws {
        let codex = CodexBrain(runner: FakeRunner())
        #expect(await codex.open() is OneShotSession)
        #expect(await AntigravityBrain(runner: FakeRunner()).open() is OneShotSession)
    }

    // MARK: Images

    @Test func fittedImagesAreJPEGsWithinTheLongSide() throws {
        let png = Self.pngFrame(width: 1000, height: 1600)
        let fitted = BrainImage.fitted(png, maxSide: 768)
        #expect(fitted.format == .jpeg)
        #expect(Self.pixelSize(fitted.data) == CGSize(width: 480, height: 768))
        let small = brainTestFrame() // a JPEG whose pixelSize says 1280 px: undecodable bytes pass through
        #expect(BrainImage.fitted(small, maxSide: 768).data == small.image)
        let fits = Frame(sequence: 1, capturedAt: .now, image: Data([1, 2]), format: .jpeg,
                         pixelSize: CGSize(width: 768, height: 400), displayFrame: .zero)
        #expect(BrainImage.fitted(fits, maxSide: 768).data == fits.image)
    }

    static func pngFrame(width: Int, height: Int) -> Frame {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return Frame(sequence: 1, capturedAt: .now, image: output as Data, format: .png,
                     pixelSize: CGSize(width: width, height: height), displayFrame: CGRect(x: 0, y: 0, width: width, height: height))
    }

    static func pixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Starts every process as `process` and counts the starts.
final class SessionRunner: ProcessRunner {
    let runner: FakeRunner
    let process: SessionProcess
    private let count = Mutex(0)
    var starts: Int { count.withLock { $0 } }

    init(runner: FakeRunner, process: SessionProcess) {
        self.runner = runner
        self.process = process
    }

    func environment() async -> [String: String] { await runner.environment() }
    func run(_ request: ProcessRequest) async throws -> ProcessResult { try await runner.run(request) }
    func start(_ request: ProcessRequest) async throws -> any RunningProcess {
        count.withLock { $0 += 1 }
        return process
    }
}
