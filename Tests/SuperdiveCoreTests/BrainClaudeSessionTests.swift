import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import SuperdiveCore

@Suite struct BrainClaudeSessionTests {
    static let claude = URL(fileURLWithPath: "/opt/fake/bin/claude")

    static func brain(_ runner: FakeRunner, spare: Bool = false, timeout: Duration = Starved.never) -> ClaudeCodeBrain {
        ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: claude, timeout: timeout,
                        keepsWarmSpare: spare)
    }

    /// A brain whose every process is `process`, and a session on it.
    static func session(_ process: SessionProcess, timeout: Duration = Starved.never) async throws -> (ClaudeSession, SessionRunner) {
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: claude,
                                    timeout: timeout, keepsWarmSpare: false)
        return (try await brain.openSession(), runner)
    }

    /// A session on `process` whose interrupted turns' results have their own deadline.
    static func session(_ process: SessionProcess, timeout: Duration, interruptTimeout: Duration) throws -> ClaudeSession {
        ClaudeSession(process: process, workspace: try HarnessWorkspace.make(), model: "claude-sonnet-5-5", effort: "low",
                      usedWarmSpare: false, timeout: timeout, interruptTimeout: interruptTimeout, maxSteps: PlanSchema.maxSteps)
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
        let object = try #require(BrainStreamIO.withUTF8Bytes(#"{"t":"a\ud83d","u":"\\ud83d 😀"}"#, BrainStreamIO.jsonObjectAllowingLoneSurrogates))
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
            history: [HistoryEntry("Opened Finder", elapsed: .milliseconds(400))], heard: "the weather is nice")
        #expect(await brainCollect(session.turn(first)).events == Self.calculatorEvents)

        let big = Self.pngFrame(width: 1600, height: 1000)
        let second = BrainRequest(
            task: first.task,
            observation: Observation(frame: big, app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator")),
            history: [HistoryEntry("Opened Finder", elapsed: .milliseconds(400)),
                      HistoryEntry("Opened Calculator", elapsed: .milliseconds(1200)),
                      HistoryEntry("Typed 12*7= (no change on screen)", elapsed: .milliseconds(2500))],
            replanReason: "an unexpected dialog appeared", heard: "the weather is nice", effort: "high")
        let (events, error) = await brainCollect(session.turn(second))
        #expect(error == nil)
        #expect(events == [.step(Step(kind: .key, keys: "escape")), .end(reply: nil, more: true)])

        #expect(runner.starts == 1) // one process for both turns
        #expect(process.messages.count == 2)
        #expect(!process.stdinClosed)
        let one = try #require(process.prompt(0))
        #expect(one.hasPrefix("Task: open Calculator and compute 12 times 7"))
        #expect(one.contains("- [+0.4s] Opened Finder"))
        #expect(one.contains("<heard>"))
        #expect(one.hasSuffix("Reply with the step lines and the end line only."))
        #expect(process.image(0)?["data"] as? String == brainTestFrame().image.base64EncodedString())

        let two = try #require(process.prompt(1))
        #expect(two.hasPrefix("Re-plan reason: an unexpected dialog appeared"))
        #expect(!two.contains("Task:"))
        #expect(!two.contains("Opened Finder"))
        #expect(two.contains("New history since your last answer (oldest first):\n- [+1.2s] Opened Calculator\n- [+2.5s] Typed 12*7= (no change on screen)"))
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

    /// `at` is in pixels of the image each message attached: the raw frame first, a 768 px JPEG of it after.
    @Test func followUpCoordinatesUseTheFittedImageSize() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([#"{"kind":"click","target":"the Pen tool","at":[512,320]}"# + "\n",
                               #"{"end":true,"reply":null,"more":true}"#]),
            ClaudeStream.turn([#"{"kind":"click","target":"the Pen tool","at":[384,240]}"# + "\n",
                               #"{"end":true,"reply":null,"more":false}"#]),
        ])
        let (session, _) = try await Self.session(process)
        let observation = Observation(frame: Self.pngFrame(width: 1024, height: 640))
        let pen = PlanEvent.step(Step(kind: .click, target: "the Pen tool", at: [0.5, 0.5]))
        let first = await brainCollect(session.turn(BrainRequest(task: "pick the Pen tool", observation: observation)))
        #expect(first.error == nil)
        #expect(first.events == [pen, .end(reply: nil, more: true)])
        let second = await brainCollect(session.turn(BrainRequest(task: "pick the Pen tool", observation: observation,
                                                                  replanReason: "Couldn't find the Pen tool.")))
        #expect(second.error == nil)
        #expect(second.events == [pen, .end(reply: nil, more: false)])
        #expect(process.prompt(0)?.contains("It is 1024×640 px; at and path use its pixels (x to the right, y down).") == true)
        #expect(process.prompt(1)?.contains("It is 768×480 px; at and path use its pixels") == true)
        let sent = try #require(Data(base64Encoded: process.image(1)?["data"] as? String ?? ""))
        #expect(Self.pixelSize(sent) == CGSize(width: 768, height: 480))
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
        #expect(await brainEventually { process.messages.count == 2 })
        // A is interrupted before B's message goes out.
        #expect(process.kinds == ["user", "interrupt", "user"])
        #expect(process.prompt(0)?.hasPrefix("Task: first") == true)
        #expect(process.prompt(1)?.hasPrefix("Re-plan reason: second") == true)
        // Claude answers in order: A's answer (the interrupt came too late to stop it) is absorbed, B's reaches B.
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
            #expect(await brainEventually { await session.unansweredTurns == 0 })
            #expect(await session.isOpen)
            #expect(!process.terminated)
        }
        // A turn that answered isn't interrupted, however soon its consumer stops.
        #expect(process.kinds == ["user", "user"])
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
        #expect(error as? SuperdiveError == .brain("Claude Code hit its usage limit. Try again later or switch the Brain."))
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
        #expect(error as? SuperdiveError == ClaudeSession.missingEndLine)
        #expect(await session.isOpen)
        let again = await brainCollect(session.turn(BrainRequest(task: "x", replanReason: "the answer was cut off")))
        #expect(again.error == nil)
        #expect(again.events == Self.calculatorEvents)
        await session.close()
    }

    @Test(arguments: [
        (#"{"kind":"click","doneWhen":"x"}"#, SuperdiveError.invalidOutput("step 2 of the plan has no target")),
        (#"{"kind":"key","keys":"cmd+banana"}"#, SuperdiveError.invalidOutput("step 2 of the plan has unknown keys \"cmd+banana\"")),
        (#"{"kind":"type"}"#, SuperdiveError.invalidOutput("step 2 of the plan has no text")),
        (#"{"kind":"open_app"}"#, SuperdiveError.invalidOutput("step 2 of the plan has no app")),
        (#"{"kind":"fly"}"#, SuperdiveError.invalidOutput("step 2 of the plan isn't a step Superdive can read")),
        (#"{"kind":"click","target":"cut off"#, SuperdiveError.invalidOutput("Claude Code wrote a line that isn't a step.")),
        (#"{"reply":"no kind"}"#, SuperdiveError.invalidOutput("step 2 of the plan isn't a step Superdive can read")),
    ])
    func aBadStepLineThrowsAfterTheGoodOnes(line: String, expected: SuperdiveError) async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([Self.calculatorLines[0] + "\n", line + "\n", Self.calculatorLines[2]]),
        ])
        let (session, _) = try await Self.session(process)
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(events == [Self.calculatorEvents[0]])
        #expect(error as? SuperdiveError == expected)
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
        #expect(error as? SuperdiveError == .harnessSignedOut("Claude Code"))
        #expect(await !session.isOpen)
        // Later turns fail the same way without writing.
        #expect(await brainCollect(session.turn(BrainRequest(task: "y"))).error as? SuperdiveError == .harnessSignedOut("Claude Code"))
        #expect(process.writes.count == 1)
        await session.close()
    }

    @Test func aTimedOutTurnThrowsAndClosesTheSession() async throws {
        let process = SessionProcess(turns: [ClaudeStream.preamble])
        let (session, _) = try await Self.session(process, timeout: .milliseconds(100))
        let (_, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(error as? SuperdiveError == .timeout("Claude Code"))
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
        #expect(throws: SuperdiveError.invalidOutput(expected)) { try PlanLine.parse(line, index: 0, maxSteps: 25) }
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
        #expect(second.error as? SuperdiveError == ClaudeSession.missingEndLine)
        await session.close()
    }

    @Test func moreAndReplyPassThroughTheEndLine() throws {
        #expect(try PlanLine.parse(#"{"end":true,"reply":"  Reading the price first. ","more":true}"#, index: 0, maxSteps: 25)
                == .end(reply: "Reading the price first.", more: true))
        #expect(try PlanLine.parse(#"{"end":true,"reply":"","more":false}"#, index: 0, maxSteps: 25) == .end(reply: nil, more: false))
        #expect(try PlanLine.parse(#"{"end":true}"#, index: 0, maxSteps: 25) == .end(reply: nil, more: false))
        #expect(throws: SuperdiveError.self) { try PlanLine.parse(#"{"end":true,"more":"yes"}"#, index: 0, maxSteps: 25) }
        #expect(try PlanLine.parse(#"{"kind":"key","key":"return"}"#, index: 0, maxSteps: 25) == .step(Step(kind: .key, keys: "return")))
        #expect(throws: SuperdiveError.invalidOutput("the plan has 26 steps")) {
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

    // MARK: Dropped turns

    static let escapeLines = [#"{"kind":"key","keys":"escape"}"# + "\n", #"{"end":true,"reply":null,"more":false}"#]
    static let escapeEvents: [PlanEvent] = [.step(Step(kind: .key, keys: "escape")), .end(reply: nil, more: false)]
    /// Turn 1 up to its first step line.
    static let firstStepOnly = ClaudeStream.preamble + [ClaudeStream.delta(calculatorLines[0] + "\n")]
    /// The rest of turn 1 once an interrupt cuts it off: output already on its way (a step line and half of the
    /// next), then the interrupted tail and its error result.
    static let cutOff = [ClaudeStream.delta(calculatorLines[1] + "\n{\"kind\":\"say\",\"te")]
        + ClaudeStream.interrupted(calculatorLines[0] + "\n" + calculatorLines[1] + "\n{\"kind\":\"say\",\"te")

    /// Reads a turn in its own task, like TurnFeed, and hands back what it read.
    struct Consumer {
        let task: Task<Void, any Error>
        private var events: AsyncStream<PlanEvent>.Iterator

        init(_ stream: AsyncThrowingStream<PlanEvent, any Error>) {
            let (events, sink) = AsyncStream.makeStream(of: PlanEvent.self)
            task = Task {
                defer { sink.finish() }
                for try await event in stream { sink.yield(event) }
            }
            self.events = events.makeAsyncIterator()
        }

        mutating func next() async -> PlanEvent? { await events.next() }

        /// Cancels the reading task, as `TurnFeed.cancel()` does, and waits for it to stop.
        func cancel() async {
            task.cancel()
            _ = await task.result
        }
    }

    @Test func droppingAStreamMidTurnInterruptsTheTurnAndKeepsTheSession() async throws {
        let process = SessionProcess(turns: [
            Self.firstStepOnly,
            // Claude Code answers in order: the rest of the interrupted turn and its result, then the next turn.
            Self.cutOff + ClaudeStream.turn(Self.escapeLines),
        ])
        let (session, _) = try await Self.session(process)
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await consumer.next() == Self.calculatorEvents[0])
        await consumer.cancel()
        // The interrupt goes out when the stream is dropped, before there is a next turn.
        #expect(await brainEventually { process.interrupts.count == 1 })
        #expect(!process.terminated)
        #expect(await session.isOpen)

        let next = await brainCollect(session.turn(BrainRequest(task: "x", replanReason: "r")))
        #expect(next.error == nil)
        #expect(next.events == Self.escapeEvents) // nothing from the dropped turn's tail or its error result
        #expect(process.kinds == ["user", "interrupt", "user"])
        #expect(await session.interruptsSent == 1)
        #expect(await brainEventually { await session.unansweredTurns == 0 })
        #expect(await session.interruptedResults == ["error_during_execution"])
        #expect(await session.isOpen)
        #expect(!process.terminated)
        await session.close()
    }

    /// Turn 1's message write is held, which keeps the session's command queue busy: the dropped stream and turn 2
    /// are then handled in the order they happened, the drop first or turn 2 first.
    @Test(arguments: [true, false])
    func aTurnStartedWhileAnotherStreamsInterruptsItBeforeItsOwnMessage(dropFirst: Bool) async throws {
        let process = SessionProcess(turns: [[], Self.cutOff + ClaudeStream.turn(Self.escapeLines)], holdingWrite: 0)
        let (session, _) = try await Self.session(process)
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await brainEventually { process.isHoldingWrite })
        process.emit(Self.firstStepOnly)
        #expect(await consumer.next() == Self.calculatorEvents[0])
        var second: AsyncThrowingStream<PlanEvent, any Error>?
        if !dropFirst { second = session.turn(BrainRequest(task: "x", replanReason: "r")) }
        await consumer.cancel()
        if dropFirst { second = session.turn(BrainRequest(task: "x", replanReason: "r")) }
        process.releaseWrite()

        let next = await brainCollect(try #require(second))
        #expect(next.error == nil)
        #expect(next.events == Self.escapeEvents)
        #expect(process.kinds == ["user", "interrupt", "user"]) // one interrupt, before turn 2's message
        #expect(await session.interruptsSent == 1)
        #expect(await brainEventually { await session.unansweredTurns == 0 })
        #expect(process.kinds == ["user", "interrupt", "user"])
        await session.close()
    }

    @Test func droppingAStreamWhoseResultWasReadWritesNoInterrupt() async throws {
        let process = SessionProcess(turns: [[], ClaudeStream.turn(Self.escapeLines)], holdingWrite: 0)
        let (session, _) = try await Self.session(process)
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await brainEventually { process.isHoldingWrite })
        process.emit(Self.firstStepOnly)
        #expect(await consumer.next() == Self.calculatorEvents[0])
        await consumer.cancel()
        // Turn 1's write is still held, so the rest of its answer and its result are read before the drop is handled.
        process.emit([ClaudeStream.delta(Self.calculatorLines[1] + "\n" + Self.calculatorLines[2])]
                     + ClaudeStream.closing(Self.calculatorLines.joined(separator: "\n")) + [ClaudeStream.success()])
        #expect(await brainEventually { await session.unansweredTurns == 0 })
        process.releaseWrite()

        let next = await brainCollect(session.turn(BrainRequest(task: "x", replanReason: "r")))
        #expect(next.events == Self.escapeEvents)
        #expect(process.kinds == ["user", "user"])
        #expect(await session.interruptsSent == 0)
        await session.close()
    }

    @Test func aTurnDroppedBeforeItsMessageIsWrittenIsNeverWritten() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn(Self.calculatorLines.map { $0 + "\n" }),
            ClaudeStream.turn(Self.escapeLines),
        ], holdingWrite: 0)
        let (session, _) = try await Self.session(process)
        let first = session.turn(BrainRequest(task: "x", history: [HistoryEntry("one", elapsed: .seconds(1))]))
        #expect(await brainEventually { process.isHoldingWrite })
        // Turn 2 waits behind turn 1's write, and its consumer gives up before it is written.
        await Consumer(session.turn(BrainRequest(task: "x", history: [HistoryEntry("one", elapsed: .seconds(1)),
                                                                      HistoryEntry("two", elapsed: .seconds(2))],
                                                 replanReason: "second"))).cancel()
        process.releaseWrite()

        #expect(await brainCollect(first).events == Self.calculatorEvents) // not superseded
        #expect(await brainEventually { await session.unansweredTurns == 0 })
        let third = await brainCollect(session.turn(BrainRequest(task: "x",
                                                                 history: [HistoryEntry("one", elapsed: .seconds(1)),
                                                                           HistoryEntry("two", elapsed: .seconds(2)),
                                                                           HistoryEntry("three", elapsed: .seconds(3))],
                                                                 replanReason: "third")))
        #expect(third.events == Self.escapeEvents)
        #expect(process.kinds == ["user", "user"])
        #expect(await session.turnsSent == 2)
        let prompt = try #require(process.prompt(1))
        #expect(prompt.hasPrefix("Re-plan reason: third"))
        #expect(prompt.contains("- [+2.0s] two\n- [+3.0s] three")) // the dropped turn's history goes with the next message
        await session.close()
    }

    @Test func aRefusedInterruptStillLetsTheNextTurnWork() async throws {
        let process = SessionProcess(turns: [Self.firstStepOnly],
                                     interruptReply: { id, _ in [ClaudeStream.controlResponse(id, success: false)] })
        let (session, _) = try await Self.session(process)
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await consumer.next() == Self.calculatorEvents[0])
        await consumer.cancel()
        #expect(await brainEventually { process.interrupts.count == 1 })
        let second = session.turn(BrainRequest(task: "x", replanReason: "r"))
        #expect(await brainEventually { process.messages.count == 2 })
        // The interrupt didn't take: the dropped turn answers in full, then the next turn answers.
        process.emit([ClaudeStream.delta(Self.calculatorLines[1] + "\n" + Self.calculatorLines[2])]
                     + ClaudeStream.closing(Self.calculatorLines.joined(separator: "\n")) + [ClaudeStream.success()]
                     + ClaudeStream.turn(Self.escapeLines))

        let next = await brainCollect(second)
        #expect(next.error == nil)
        #expect(next.events == Self.escapeEvents)
        #expect(await session.isOpen)
        #expect(process.kinds == ["user", "interrupt", "user"])
        #expect(await session.interruptedResults == ["success"])
        await session.close()
    }

    @Test func closeWhileADroppedTurnIsAbsorbedEndsTheProcess() async throws {
        let process = SessionProcess(turns: [Self.firstStepOnly])
        let (session, _) = try await Self.session(process)
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await consumer.next() == Self.calculatorEvents[0])
        await consumer.cancel()
        #expect(await brainEventually { process.interrupts.count == 1 })
        #expect(await session.unansweredTurns == 1) // its result hasn't come
        await session.close()
        #expect(process.terminated)
        #expect(process.stdinClosed)
        #expect(await !session.isOpen)
        #expect(await brainCollect(session.turn(BrainRequest(task: "y"))).error is CancellationError)
    }

    @Test func aSessionReleasedWhileADroppedTurnIsAbsorbedEndsItsProcess() async throws {
        let process = SessionProcess(turns: [Self.firstStepOnly])
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(runner: runner, executable: Self.claude, keepsWarmSpare: false)
        var session: ClaudeSession? = try await brain.openSession()
        var consumer = Consumer(try #require(session).turn(BrainRequest(task: "x")))
        #expect(await consumer.next() == Self.calculatorEvents[0])
        await consumer.cancel()
        #expect(await brainEventually { process.interrupts.count == 1 })
        #expect(!process.terminated)
        // Absorbing: the interrupt is out and the turn's result hasn't come.
        #expect(await session?.unansweredTurns == 1)
        #expect(await session?.isOpen == true)
        session = nil // released without close()
        #expect(await brainEventually { process.terminated })
    }

    @Test func aSessionReleasedWhenItsOnlyStreamDropsEndsItsProcess() async throws {
        let process = SessionProcess(turns: [Self.firstStepOnly])
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(runner: runner, executable: Self.claude, keepsWarmSpare: false)
        var consumer = Consumer(await brain.open().turn(BrainRequest(task: "x"))) // only the stream holds the session
        #expect(await consumer.next() == Self.calculatorEvents[0])
        #expect(!process.terminated)
        // Dropping the stream releases the session, which ends the process (no interrupt needed).
        await consumer.cancel()
        #expect(await brainEventually { process.terminated })
    }

    /// Dropping a turn stops its own deadline: only the interrupt's deadline is left, so an interrupted result that
    /// takes a while doesn't close the session under the turn that re-plans.
    @Test func aDroppedTurnNoLongerTimesOut() async throws {
        let process = SessionProcess(turns: [Self.firstStepOnly, ClaudeStream.turn(Self.escapeLines)])
        // Long enough for a starved runner to read the first step and drop the turn before it.
        let timeout = Starved.lag
        let session = try Self.session(process, timeout: timeout, interruptTimeout: .seconds(30))
        let started = ContinuousClock.now
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await consumer.next() == Self.calculatorEvents[0])
        await consumer.cancel()
        #expect(await brainEventually { process.interrupts.count == 1 })
        // Past the turn's own deadline, its result still to come: nothing happens.
        try await Task.sleep(until: started + timeout + .milliseconds(250))
        #expect(await session.isOpen)
        #expect(!process.terminated)
        #expect(await session.unansweredTurns == 1)

        process.emit(Self.cutOff)
        let next = await brainCollect(session.turn(BrainRequest(task: "x", replanReason: "r")))
        #expect(next.error == nil)
        #expect(next.events == Self.escapeEvents)
        #expect(await session.interruptedResults == ["error_during_execution"])
        #expect(await session.isOpen)
        await session.close()
    }

    /// An interrupted turn's result is due within the interrupt's deadline. When it never comes, every later result
    /// would go to the wrong turn: the turn being read fails with a timeout and the session closes. A result that
    /// comes in time stops the deadline.
    @Test(arguments: [false, true])
    func anInterruptedTurnsResultHasADeadline(resultComes: Bool) async throws {
        let process = SessionProcess(turns: [Self.firstStepOnly, resultComes ? ClaudeStream.turn(Self.escapeLines) : []])
        // Long enough for a starved runner to send the next turn, and read a result that comes, before it.
        let deadline = Starved.lag
        let session = try Self.session(process, timeout: .seconds(30), interruptTimeout: deadline)
        var consumer = Consumer(session.turn(BrainRequest(task: "x")))
        #expect(await consumer.next() == Self.calculatorEvents[0])
        let dropped = ContinuousClock.now
        await consumer.cancel()
        #expect(await brainEventually { process.interrupts.count == 1 })
        if resultComes { process.emit(Self.cutOff) }
        let second = session.turn(BrainRequest(task: "x", replanReason: "r"))
        #expect(await brainEventually { process.messages.count == 2 })
        guard resultComes else {
            let closed = await Starved.eventually { process.terminated }
            #expect(closed)
            if !closed { await session.close() }
            #expect(await brainCollect(second).error as? SuperdiveError == .timeout("Claude Code"))
            #expect(await !session.isOpen)
            return
        }
        #expect(await brainCollect(second).events == Self.escapeEvents)
        try await Task.sleep(until: dropped + deadline + .milliseconds(250)) // past the interrupt's deadline
        #expect(await session.isOpen)
        #expect(!process.terminated)
        await session.close()
    }

    @Test func openUsesTheWarmSpareAndStartsAnother() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: []) })
        let brain = Self.brain(runner, spare: true)
        await brain.prewarm()
        #expect(runner.starts.count == 1)
        let session = try #require(await brain.open() as? ClaudeSession)
        #expect(session.usedWarmSpare)
        #expect(await brainEventually { runner.starts.count == 2 })
        #expect(runner.starts.allSatisfy { $0.arguments == ClaudeCodeBrain.arguments(model: "claude-sonnet-5-5", effort: "low") })
        await session.close()
        #expect(runner.processes[0].terminated)
        #expect(!runner.processes[1].terminated)
        await brain.shutdown()
        #expect(runner.processes[1].terminated)
    }

    @Test func fastModePassesSettingsFlagAndAsyncRefillCanBeCancelledByShutdown() async throws {
        #expect(ClaudeCodeBrain.arguments(model: "claude-sonnet-5-5", effort: "low", fastMode: true)
                == ClaudeCodeBrain.arguments(model: "claude-sonnet-5-5", effort: "low") + ["--settings", #"{"fastMode":true}"#])

        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: []) })
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", speedTier: .ultrafast, runner: runner,
                                    executable: Self.claude, timeout: Starved.never, keepsWarmSpare: true,
                                    spareLifetime: .seconds(30 * 60), sessionLifetime: .seconds(30 * 60),
                                    refillDelay: .seconds(30), maxSteps: PlanSchema.maxSteps,
                                    home: FileManager.default.homeDirectoryForCurrentUser)
        #expect(brain.sessionFingerprint.speedTier == .fast)
        await brain.prewarm()
        #expect(runner.starts.count == 1)
        #expect(runner.starts[0].arguments.suffix(2) == ["--settings", #"{"fastMode":true}"#])

        // `open()` returns immediately without waiting for the 30 s delayed refill, and `shutdown()` cancels it.
        let session = try #require(await brain.open() as? ClaudeSession)
        #expect(session.usedWarmSpare)
        #expect(!session.supportsPerTurnEffort)
        #expect(await session.turnsSentCount == 0)
        #expect(runner.starts.count == 1)
        await brain.shutdown()
        try await Task.sleep(for: .milliseconds(30))
        #expect(runner.starts.count == 1)
        await session.close()
    }

    @Test func prewarmReplacesDeadSpareAndSharpLookFitsTo1024px() async throws {
        let dead = FakeProcess(reply: [], alive: false)
        let alive = FakeProcess(reply: [])
        let count = BrainCounter()
        let runner = FakeRunner(makeProcess: { _ in count.next() == 0 ? dead : alive })
        let brain = Self.brain(runner, spare: true)
        await brain.prewarm()
        #expect(runner.starts.count == 1)
        await brain.prewarm()
        #expect(runner.starts.count == 2)
        #expect(dead.terminated)
        await brain.shutdown()
        #expect(alive.terminated)

        // Turn 1 fits oversized PNG to 1024 px JPEG; follow-up with `sharpLook: true` keeps 1024 px; normal follow-up fits 768 px.
        let process = SessionProcess(turns: [
            ClaudeStream.turn([#"{"end":true,"reply":null,"more":true}"#]),
            ClaudeStream.turn([#"{"end":true,"reply":null,"more":true}"#]),
            ClaudeStream.turn([#"{"end":true,"reply":"done","more":false}"#]),
        ])
        let (session, _) = try await Self.session(process)
        let big = Observation(frame: Self.pngFrame(width: 1600, height: 1000))
        _ = await brainCollect(session.turn(BrainRequest(task: "read small text", observation: big)))
        _ = await brainCollect(session.turn(BrainRequest(task: "read small text", observation: big, replanReason: "zoom", sharpLook: true)))
        _ = await brainCollect(session.turn(BrainRequest(task: "read small text", observation: big, replanReason: "retry", sharpLook: false)))
        #expect(await session.turnsSentCount == 3)
        let img0 = try #require(Data(base64Encoded: process.image(0)?["data"] as? String ?? ""))
        let img1 = try #require(Data(base64Encoded: process.image(1)?["data"] as? String ?? ""))
        let img2 = try #require(Data(base64Encoded: process.image(2)?["data"] as? String ?? ""))
        #expect(Self.pixelSize(img0) == CGSize(width: 1024, height: 640))
        #expect(Self.pixelSize(img1) == CGSize(width: 1024, height: 640))
        #expect(Self.pixelSize(img2) == CGSize(width: 768, height: 480))
        await session.close()
    }

    @Test func resultErrorJoinsAllSourcesAndUsageIncludesCacheWrite() {
        let joined = ClaudeCodeBrain.resultError(
            ["is_error": true, "subtype": "error_during_execution", "result": "API Error", "errors": ["rate_limit_error: slow down"]],
            stderr: Data(),
            model: "claude-sonnet-5-5"
        )
        #expect(joined == .brain("Claude Code hit its usage limit. Try again later or switch the Brain."))

        let model403 = ClaudeCodeBrain.resultError(
            ["is_error": true, "api_error_status": 403, "result": "Request rejected", "errors": ["Your account does not have access to this model"]],
            stderr: Data(),
            model: "claude-opus-5-5"
        )
        #expect(model403 == .brain("Claude Code can't use the model claude-opus-5-5. Pick another in Settings."))

        let usage = ClaudeCodeBrain.usage(in: [
            "usage": [
                "input_tokens": 100,
                "cache_creation_input_tokens": 300,
                "cache_read_input_tokens": 500,
                "output_tokens": 50,
            ],
        ])
        #expect(usage == BrainUsage(inputTokens: 900, outputTokens: 50, cachedInputTokens: 500, cacheWriteInputTokens: 300))
    }

    @Test(.enabled(if: !ClaudeCodeBrain.knownPaths.contains { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }))
    func openWithoutTheCLIGivesASessionThatFails() async {
        let home = brainTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let brain = ClaudeCodeBrain(runner: FakeRunner(env: ["PATH": home.path]), keepsWarmSpare: false, home: home)
        let session = await brain.open()
        #expect(await brainCollect(session.turn(BrainRequest(task: "x"))).error as? SuperdiveError == .harnessMissing("Claude Code"))
    }

    @Test func oneShotBrainsUseTheBurstWrapper() async throws {
        let codex = CodexBrain(runner: FakeRunner(), executable: URL(fileURLWithPath: "/opt/fake/bin/codex"), transport: .exec)
        #expect(await codex.open() is OneShotSession)
        #expect(await !codex.supportsStreaming)
        let antigravity = AntigravityBrain(runner: FakeRunner(), transport: .agentAPI)
        #expect(await antigravity.open() is OneShotSession)
        #expect(await !antigravity.supportsStreaming)
        let claude = Self.brain(FakeRunner())
        #expect(claude.supportsStreaming)
    }

    @Test func openWithHigherEffortSpawnsAtRequestedEffortAndKeepsTheWarmSpare() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: []) })
        let brain = Self.brain(runner, spare: true)
        await brain.prewarm()
        #expect(runner.starts.count == 1)
        let high = try #require(await brain.open(effort: "high") as? ClaudeSession)
        #expect(high.effort == "high")
        #expect(!high.usedWarmSpare)
        #expect(runner.starts.count == 2)
        #expect(runner.starts[1].arguments == ClaudeCodeBrain.arguments(model: "claude-sonnet-5-5", effort: "high"))
        // The low-effort warm spare is still untouched for the next low-effort session.
        let low = try #require(await brain.open(effort: "low") as? ClaudeSession)
        #expect(low.effort == "low")
        #expect(low.usedWarmSpare)
        await high.close()
        await low.close()
        await brain.shutdown()
    }

    @Test func routeContextArrivingAfterTurnOneIsSentOnceOnFollowUp() async throws {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([#"{"end":true,"reply":null,"more":true}"#]),
            ClaudeStream.turn([#"{"end":true,"reply":null,"more":true}"#]),
            ClaudeStream.turn([#"{"end":true,"reply":"done","more":false}"#]),
        ])
        let (session, _) = try await Self.session(process)
        let context = RouteContext(intent: .task, targetApp: "Notes", complexity: .standard)
        _ = await brainCollect(session.turn(BrainRequest(task: "make a note")))
        _ = await brainCollect(session.turn(BrainRequest(task: "make a note", routeContext: context)))
        _ = await brainCollect(session.turn(BrainRequest(task: "make a note", routeContext: context)))
        #expect(process.prompt(0)?.contains("Router context") == false)
        #expect(process.prompt(1)?.contains("Router context (hint from fast classifier): intent: task, target app: Notes, complexity: standard") == true)
        #expect(process.prompt(2)?.contains("Router context") == false)
        await session.close()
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
