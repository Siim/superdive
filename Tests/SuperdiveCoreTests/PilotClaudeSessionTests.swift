import Foundation
import Testing
@testable import SuperdiveCore

/// The real Pilot over a real `ClaudeSession`, whose Claude Code process is a scripted `SessionProcess`: what each
/// turn writes to stdin, and which process it goes to.

/// Compound requests skip the Grammar and the Router, so they go straight to the Brain.
private let request = "select everything and then bold it"

private let archive = Step(kind: .click, target: "the Archive button")
private let dialogLine = "Problem at \"\(archive.summary)\": An unexpected dialog appeared."

/// The Archive button is always behind a dialog; every other condition holds.
private func dialogReflexes() -> ScriptedReflexes {
    ScriptedReflexes { ask, obs, _ in ask.target == archive.target ? .screen(obs, .dialog, visible: 0.1) : .done(obs) }
}

// MARK: Plan lines, as Claude writes them

private func key(_ keys: String) -> String { #"{"kind":"key","keys":"\#(keys)"}"# + "\n" }
private let archiveLine = #"{"kind":"click","target":"the Archive button"}"# + "\n"
private func end(_ reply: String? = nil) -> String {
    #"{"end":true,"reply":\#(reply.map { "\"\($0)\"" } ?? "null"),"more":false}"#
}

/// The history lines a message carries: under "History (oldest first…" in a first message, or "New history since
/// your last answer (oldest first…" in a follow-up. Verifies each line carries an elapsed timestamp `[+N.Ns] ` and
/// returns the text after it.
private func historyLines(_ prompt: String?) -> [String] {
    guard let prompt else { return [] }
    var lines: [String] = []
    var inside = false
    for line in prompt.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("History (oldest first") || line.hasPrefix("New history since your last answer (oldest first") {
            inside = true
            continue
        }
        guard inside else { continue }
        guard line.hasPrefix("- ") else { break }
        let body = String(line.dropFirst(2))
        if let match = body.firstMatch(of: #/^\[\+\d+\.\ds\] /#) {
            lines.append(String(body[match.range.upperBound...]))
        } else {
            lines.append("[missing timestamp] " + body)
        }
    }
    return lines
}

/// Runs `request`, stopping the Pilot if it hasn't finished within `limit`, so a hang fails the test instead of
/// hanging it.
private func run(_ rig: PilotRig, within limit: Duration = Starved.patience) async -> Outcome {
    let pilot = rig.pilot
    let watchdog = Task {
        try await Task.sleep(for: limit)
        await pilot.stop()
    }
    defer { watchdog.cancel() }
    return await rig.run(request)
}

/// Polls `condition` until it holds or `limit` passes. Waits for something to happen; never decides an outcome.
private func eventually(within limit: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    return condition()
}

/// A Brain whose sessions are real `ClaudeSession`s, wired as `ClaudeCodeBrain.openSession` wires them, each over
/// the next of `processes`. It holds every session it opened, so a session's process ends only when the session is
/// closed, never because it was released.
final class ClaudeProcessBrain: Brain, @unchecked Sendable {
    var supportsStreaming: Bool { true }
    let processes: [SessionProcess]
    let sessions = Locked<[ClaudeSession]>([])
    /// `open()` calls, including any with no process left.
    let opens = Locked(0)
    /// The effort passed to each `open(effort:)` call, in order.
    let openedEfforts = Locked<[String?]>([])
    /// For each `open()`, whether each earlier process had been terminated by then.
    let terminatedAtOpen = Locked<[[Bool]]>([])
    private let timeout: Duration

    init(_ processes: [SessionProcess], timeout: Duration = .seconds(10)) {
        self.processes = processes
        self.timeout = timeout
    }

    func plan(_ request: BrainRequest) async throws -> Plan {
        throw SuperdiveError.brain("ClaudeProcessBrain only opens sessions")
    }

    func open() async -> any BrainSession {
        await open(effort: nil)
    }

    func open(effort: String?) async -> any BrainSession {
        openedEfforts.mutate { $0.append(effort) }
        let index = opens.mutate { count -> Int in
            defer { count += 1 }
            return count
        }
        terminatedAtOpen.mutate { $0.append(processes.prefix(index).map(\.terminated)) }
        guard index < processes.count, let workspace = try? HarnessWorkspace.make() else {
            return FailedBrainSession(error: .brain("No Claude Code process left for session \(index + 1)."))
        }
        let session = ClaudeSession(process: processes[index], workspace: workspace, model: "claude-sonnet-5-5",
                                    effort: effort ?? "low", usedWarmSpare: false, timeout: timeout, maxSteps: PlanSchema.maxSteps)
        sessions.mutate { $0.append(session) }
        return session
    }
}

@Suite struct PilotClaudeSessionTests {
    /// Two re-plans on one process: Claude already has what it was sent, so each message carries only the lines it
    /// hasn't seen, and across the three messages every line goes exactly once.
    @Test func everyHistoryLineReachesClaudeExactlyOnceOverThreeTurns() async {
        let process = SessionProcess(turns: [
            ClaudeStream.turn([key("cmd+a"), key("cmd+b"), archiveLine, end()]),
            ClaudeStream.turn([key("cmd+c"), key("cmd+d"), key("cmd+e"), archiveLine, end()]),
            ClaudeStream.turn([end("ok")]),
        ])
        let brain = ClaudeProcessBrain([process])
        let rig = PilotRig(reflexes: dialogReflexes(), brain: brain)
        #expect(await run(rig) == .done("ok"))
        #expect(rig.hands.actions.get() == ["cmd+a", "cmd+b", "cmd+c", "cmd+d", "cmd+e"].map(pressed))
        #expect(brain.opens.get() == 1)
        #expect(process.messages.count == 3)
        let first = ["Done: Press cmd+a", "Done: Press cmd+b", dialogLine]
        let second = ["Done: Press cmd+c", "Done: Press cmd+d", "Done: Press cmd+e", dialogLine]
        #expect((0..<3).map { historyLines(process.prompt($0)) } == [[], first, second])
        #expect(process.prompt(2)?.hasPrefix("Re-plan reason: An unexpected dialog appeared.") == true)
    }

    /// Step 2 of turn 1 hits a dialog while step 3 is already buffered and more is still being written. The Pilot
    /// re-plans on the same process: turn 1 is interrupted once, before turn 2's message, and nothing it sent or
    /// still sends runs.
    @Test func aReplanWhileTheTurnStillStreamsInterruptsItOnceAndStaysOnTheProcess() async throws {
        let process = SessionProcess(
            turns: [
                ClaudeStream.preamble + [ClaudeStream.delta(key("cmd+a") + archiveLine)],
                ClaudeStream.turn([key("cmd+n"), end("ok")]),
            ],
            interruptReply: { id, _ in
                // What was already on its way when the interrupt landed, then the interrupted tail and its result.
                [ClaudeStream.delta(key("cmd+z"))]
                    + ClaudeStream.interrupted(key("cmd+a") + archiveLine + key("cmd+b") + key("cmd+z"))
                    + [ClaudeStream.controlResponse(id)]
            })
        let brain = ClaudeProcessBrain([process])
        let events = Locked<Locked<[PilotEvent]>?>(nil)
        let wrote = Locked(false)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            guard ask.target == archive.target else { return .done(obs) }
            // Step 3 arrives while step 2 is being located; it is buffered before step 2 re-plans.
            if !wrote.mutate({ done in defer { done = true }; return done }) {
                process.emit([ClaudeStream.delta(key("cmd+b"))])
                _ = await eventually {
                    events.get()?.get().contains { event in
                        if case .plan(let plan) = event { plan.steps.count == 3 } else { false }
                    } ?? false
                }
            }
            return .screen(obs, .dialog, visible: 0.1)
        }
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        events.set(rig.events)
        #expect(await run(rig) == .done(nil))
        #expect(rig.plans.contains { $0.steps.count == 3 })

        // Turn 1's buffered cmd+b and its late cmd+z never ran.
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+n")])
        #expect(process.kinds == ["user", "interrupt", "user"])
        #expect(brain.opens.get() == 1)
        let session = try #require(brain.sessions.get().first)
        #expect(await session.interruptsSent == 1)
        #expect(await session.interruptedResults == ["error_during_execution"])
        #expect(process.prompt(1)?.hasPrefix("Re-plan reason: An unexpected dialog appeared.") == true)
        #expect(historyLines(process.prompt(1)) == ["Done: Press cmd+a", dialogLine])
    }

    /// Turn 2 writes one step and goes quiet. The Pilot gives it up, closes its session (the process ends) and
    /// re-plans on a new process, whose first message carries the whole history, turn 1's lines included.
    @Test func aQuietTurnsProcessIsClosedAndTheReplanRunsOnANewOneWithTheWholeHistory() async {
        let first = SessionProcess(turns: [
            ClaudeStream.turn([key("cmd+a"), archiveLine, end()]),
            ClaudeStream.preamble + [ClaudeStream.delta(key("cmd+b"))],
        ])
        let second = SessionProcess(turns: [ClaudeStream.turn([end("ok")])])
        let brain = ClaudeProcessBrain([first, second])
        // Long enough for a starved runner to get turn 2's step through the process before it.
        let stall = Starved.lag
        let rig = PilotRig(reflexes: dialogReflexes(), brain: brain) { $0.turnStallTimeout = stall }
        #expect(await run(rig) == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])

        #expect(brain.opens.get() == 2)
        // The quiet turn's process ended before the new one started, not when the task did.
        #expect(brain.terminatedAtOpen.get() == [[], [true]])
        #expect(first.messages.count == 2)
        #expect(first.terminated)
        #expect(first.stdinClosed)
        #expect(second.messages.count == 1)
        let prompt = second.prompt(0)
        #expect(prompt?.hasPrefix("Task: \(request)") == true)
        let quiet = "The Brain went quiet for \(Pilot.spoken(stall))."
        #expect(historyLines(prompt)
                == ["Done: Press cmd+a", dialogLine, "Done: Press cmd+b", "The plan broke off: \(quiet)"])
        #expect(prompt?.contains("Re-plan reason: \(quiet)") == true)
    }

    /// Turn 1 ends cleanly, then its process dies while idle (Claude Code crashed, or hit its lifetime cap). The
    /// re-plan runs on a new process with the whole history, without first spending a re-plan on the dead one.
    @Test func aProcessThatDiedBetweenTurnsIsReplacedWithoutSpendingAReplan() async throws {
        let first = SessionProcess(turns: [ClaudeStream.turn([key("cmd+a"), archiveLine, end()])])
        let second = SessionProcess(turns: [ClaudeStream.turn([end("ok")])])
        let brain = ClaudeProcessBrain([first, second])
        let died = Locked(false)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            guard ask.target == archive.target else { return .done(obs) }
            if !died.mutate({ done in defer { done = true }; return done }) {
                // The dialog is found once the process is gone and the session knows it.
                first.endStdout()
                let deadline = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < deadline {
                    if let session = brain.sessions.get().first, await !session.isOpen { break }
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
            return .screen(obs, .dialog, visible: 0.1)
        }
        // One re-plan only: a turn sent to the dead process would use it up and fail the task.
        let rig = PilotRig(reflexes: reflexes, brain: brain) { $0.maxReplans = 1 }
        #expect(await run(rig) == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])

        #expect(brain.opens.get() == 2)
        #expect(brain.terminatedAtOpen.get() == [[], [true]])
        #expect(first.messages.count == 1)
        #expect(second.messages.count == 1)
        let prompt = second.prompt(0)
        #expect(prompt?.hasPrefix("Task: \(request)") == true)
        #expect(prompt?.contains("Re-plan reason: An unexpected dialog appeared.") == true)
        #expect(historyLines(prompt) == ["Done: Press cmd+a", dialogLine])
    }

    @Test func stopMidStreamClosesTheSessionAndEndsTheProcess() async throws {
        let process = SessionProcess(turns: [ClaudeStream.preamble + [ClaudeStream.delta(key("cmd+a"))]])
        let brain = ClaudeProcessBrain([process])
        let rig = PilotRig(brain: brain)
        let pilot = rig.pilot
        rig.hands.onPerform.set { _ in Task { await pilot.stop() } }
        #expect(await run(rig) == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        // Closed, not just released (the Brain still holds it): stdin closed and the process ended.
        let session = try #require(brain.sessions.get().first)
        #expect(await !session.isOpen)
        #expect(process.stdinClosed)
        #expect(process.terminated)
        #expect(process.messages.count == 1)
    }
}
