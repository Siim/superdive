import Foundation

/// What a coding agent's call takes: more for each than for the one before.
public enum AgentNeed: Sendable, Equatable {
    /// A picture of a window (`see`).
    case look
    /// Someone to judge that picture (`check`): the vision engine the user chose.
    case judge
    /// Working in an app (`do`, `steps`).
    case act
}

/// What the app does for coding agents. The app's own implementation runs tasks on the user's session and looks at real
/// windows; tests use a fake one.
public protocol AgentHost: Sendable {
    /// What the user is doing with Superdive now ("The user's own task is running"), nil when nothing. An agent waits.
    func userActivity() async -> String?
    /// Why Superdive can't do that now: a locked Mac, a permission, a missing key or model. Nil when it can.
    func problem(for need: AgentNeed) async -> String?
    func runningApps() async -> [RunningApp]
    /// The user's list of private apps (`PilotSettings.sensitiveApps`).
    func sensitiveApps() async -> [String]
    /// Runs a task to its end; cancelling the caller stops it. `.busy` when the user got in first, and nothing was done.
    func run(_ task: AgentTask, in app: AppInfo?, from client: String,
             onEvent: @escaping @Sendable (PilotEvent) -> Void) async -> AgentEnd
    func see(_ app: AppInfo, window: String?) async throws -> AgentView
    /// Judges statements on one picture, and again for up to `within` until all are true.
    func check(_ statements: [String], in app: AppInfo, window: String?,
               within: Duration) async throws -> (results: [AgentCheck.Result], title: String?)
}

/// Where every coding agent's calls come in, whichever `superdive mcp` they arrive through. It keeps the promises made
/// to the user: an agent waits while the user has Superdive, one task runs at a time, nobody waits for an answer for
/// ever, and an agent can stop only its own task.
public actor AgentDesk {
    public struct Timing: Sendable {
        /// How long a call waits for the user (or another agent) to finish before it answers "busy". Most of the user's
        /// own tasks take less, and an agent that has to ask again wastes a turn.
        public var patience: Duration = .seconds(30)
        /// How long a task waits, paused or on a review card, for a user who may have walked away.
        public var userLimit: Duration = .seconds(300)
        /// A client that hears nothing may give up on a long call.
        public var heartbeat: Duration = .seconds(15)
        public var poll: Duration = .milliseconds(150)
        /// The final check gives the app this long to show the result.
        public var finalCheck: Duration = .seconds(3)
        public init() {}
    }

    private struct Running {
        var link: UUID
        var client: String
        var words: String
        var log: AgentRunLog
        var run: Task<AgentEnd, Never>
        var progress: @Sendable (String) -> Void
        var lastProgress: ContinuousClock.Instant
        var lastMessage: String
        var waitingSince: ContinuousClock.Instant?
        var waitedOut: AgentRunLog.Waiting?
    }

    private let host: any AgentHost
    private let timing: Timing
    private var current: Running?
    /// Tasks waiting for their turn, first come first served, with the one that runs at the front.
    private var turns: [Int] = []
    private var nextTurn = 0

    public init(host: any AgentHost, timing: Timing = Timing()) {
        self.host = host
        self.timing = timing
    }

    /// Runs one tool call to its answer. `link` is the connection it came through. Cancelling the caller stops what it
    /// started.
    public func handle(_ tool: AgentTool, _ arguments: [String: MCPValue], client: String, link: UUID,
                       progress: @escaping @Sendable (String) -> Void) async -> AgentAnswer {
        let call: AgentCall
        do throws(AgentProblem) {
            call = try AgentCall(tool: tool, arguments: arguments)
        } catch {
            return .problem(error.message, outcome: "invalid")
        }
        switch call {
        case .run(let task):
            return await run(task, client: client, link: link, progress: progress)
        case .check(let app, let window, let statements, let within):
            return await look(at: app, for: .judge, progress: progress) { found in
                let checked = try await self.host.check(statements, in: found.app.info, window: window, within: .seconds(within))
                return AgentCheck.answer(checked.results, place: AgentView.place(app: found.app.name, title: checked.title),
                                         note: found.note)
            }
        case .see(let app, let window):
            return await look(at: app, for: .look, progress: progress) { found in
                try await self.host.see(found.app.info, window: window).answer(app: found.app.name, note: found.note)
            }
        case .status:
            return await status(link: link)
        case .stop:
            return await stop(link: link)
        }
    }

    // MARK: Looking

    private func look(at query: String, for need: AgentNeed, progress: @escaping @Sendable (String) -> Void,
                      _ look: (AgentAppMatch.Found) async throws -> AgentAnswer) async -> AgentAnswer {
        do {
            let found = try await find(query)
            if let busy = await waitForTurn(nil, progress: progress) { return busy }
            if let problem = await host.problem(for: need) { return .problem(problem) }
            return try await look(found)
        } catch {
            return .problem(Self.words(for: error))
        }
    }

    /// The running app an agent means, when it may look at it.
    private func find(_ query: String) async throws(AgentProblem) -> AgentAppMatch.Found {
        let found = try AgentAppMatch.find(query, in: await host.runningApps())
        if let refusal = AgentAccess.refusal(for: found.app.info, sensitiveApps: await host.sensitiveApps()) {
            throw AgentProblem(refusal)
        }
        return found
    }

    private static func words(for error: any Error) -> String {
        switch error {
        case let problem as AgentProblem: problem.message
        case let error as SuperdiveError: error.description
        case is CancellationError: "Cancelled."
        default: "Something went wrong: \(error.localizedDescription)"
        }
    }

    // MARK: Tasks

    private func run(_ task: AgentTask, client: String, link: UUID,
                     progress: @escaping @Sendable (String) -> Void) async -> AgentAnswer {
        var found: AgentAppMatch.Found?
        if let query = task.app {
            do { found = try await find(query) } catch { return .problem(Self.words(for: error)) }
        }
        nextTurn += 1
        let turn = nextTurn
        turns.append(turn)
        defer { turns.removeAll { $0 == turn } }
        let deadline = ContinuousClock.now + timing.patience
        while true {
            if let busy = await waitForTurn(turn, until: deadline, progress: progress) { return busy }
            if let problem = await host.problem(for: .act) { return .problem(problem) }
            if Task.isCancelled { return .problem("Cancelled.", outcome: "stopped") }
            let (end, log, waitedOut) = await start(task, in: found?.app.info, client: client, link: link, progress: progress)
            // The user got in between the look and the start: wait again, as long as there is time.
            if end == .busy, ContinuousClock.now < deadline {
                current = nil
                try? await Task.sleep(for: timing.poll)
                continue
            }
            var report = AgentReport(end, log: log, app: found?.app.name, note: found?.note, waitedOut: waitedOut)
            if case .ended(.done) = end, !task.expect.isEmpty, let app = found?.app.info, !Task.isCancelled {
                progress("Checking the result")
                do {
                    report.expected = try await host.check(task.expect, in: app, window: nil, within: timing.finalCheck).results
                    report.verified = report.expected.allSatisfy { $0.answer == .yes }
                } catch {
                    // Nobody saw the result: that is "unsure", never a pass.
                    report.expected = task.expect.map { AgentCheck.Result(statement: $0, probability: 0.5) }
                    report.verified = false
                    report.note = "The final check couldn't look: \(Self.words(for: error))"
                }
            }
            current = nil
            return report.answer
        }
    }

    /// Hands the task to the app and follows it until it is over. `current` stays set, so the next task waits until
    /// this one's final check is done too.
    private func start(_ task: AgentTask, in app: AppInfo?, client: String, link: UUID,
                       progress: @escaping @Sendable (String) -> Void) async -> (AgentEnd, AgentRunLog, AgentRunLog.Waiting?) {
        let (events, feed) = AsyncStream.makeStream(of: PilotEvent.self)
        let host = host
        let run = Task { await host.run(task, in: app, from: client) { feed.yield($0) } }
        current = Running(link: link, client: client, words: task.words, log: AgentRunLog(planned: task.plan?.steps ?? []),
                          run: run, progress: progress, lastProgress: .now, lastMessage: "Starting")
        // One reader, so the steps are noted in the order they happened.
        let reader = Task { for await event in events { self.note(event) } }
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: min(self.timing.heartbeat, .seconds(1), self.timing.userLimit))
                self.tick()
            }
        }
        let end = await withTaskCancellationHandler {
            await run.value
        } onCancel: {
            run.cancel()
        }
        ticker.cancel()
        feed.finish()
        await reader.value
        return (end, current?.log ?? AgentRunLog(), current?.waitedOut)
    }

    private func note(_ event: PilotEvent) {
        guard let message = current?.log.note(event) else {
            if current?.log.waiting == nil { current?.waitingSince = nil }
            return
        }
        if current?.log.waiting == nil {
            current?.waitingSince = nil
        } else if current?.waitingSince == nil {
            current?.waitingSince = .now
        }
        say(message)
    }

    private func say(_ message: String) {
        current?.lastMessage = message
        current?.lastProgress = .now
        current?.progress(message)
    }

    private func tick() {
        guard let running = current else { return }
        let now = ContinuousClock.now
        if let since = running.waitingSince, let waiting = running.log.waiting, since.duration(to: now) >= timing.userLimit {
            current?.waitedOut = waiting
            running.run.cancel()
        } else if running.lastProgress.duration(to: now) >= timing.heartbeat {
            say(running.lastMessage)
        }
    }

    // MARK: Waiting

    /// Waits until the user (and, with a `turn`, every task before it) is done. Returns the "busy" answer when that
    /// takes too long.
    private func waitForTurn(_ turn: Int?, until deadline: ContinuousClock.Instant? = nil,
                             progress: @Sendable (String) -> Void) async -> AgentAnswer? {
        let deadline = deadline ?? ContinuousClock.now + timing.patience
        var told = false
        while let reason = await busy(turn) {
            if Task.isCancelled { return .problem("Cancelled.", outcome: "stopped") }
            guard ContinuousClock.now < deadline else {
                return .problem("Busy: \(reason) Nothing was done. Try again in a minute, or ask the user.", outcome: "busy")
            }
            if !told {
                told = true
                progress("Waiting. \(reason)")
            }
            try? await Task.sleep(for: timing.poll)
        }
        return nil
    }

    private func busy(_ turn: Int?) async -> String? {
        if let activity = await host.userActivity() { return activity }
        guard let turn, turns.first != turn else { return nil }
        guard let current else { return "Another agent's task goes first." }
        return "\(current.client) has a task running."
    }

    // MARK: Status and stop

    private func status(link: UUID) async -> AgentAnswer {
        let state: String, who: String
        if let activity = await host.userActivity() {
            (state, who) = ("busy", activity)
        } else if let current {
            let mine = current.link == link
            // Another agent's words are not this one's to read.
            who = mine ? "Your task is running: \(Self.sentence(current.words.prefix(200))) \(Self.sentence(current.lastMessage))"
                : "\(current.client) has a task running."
            state = mine ? "yours" : "busy"
        } else {
            (state, who) = ("free", "Superdive is free.")
        }
        var fields: [String: MCPValue] = ["state": .string(state)]
        var text = who
        if let problem = await host.problem(for: .act) {
            fields["problem"] = .string(problem)
            text += " But it can't act yet: \(problem)"
        }
        return AgentAnswer(text, fields: .object(fields))
    }

    private static func sentence(_ text: some StringProtocol) -> String {
        text.last.map { ".!?…".contains($0) } == true ? String(text) : text + "."
    }

    private func stop(link: UUID) async -> AgentAnswer {
        guard let running = current, running.link == link else {
            return AgentAnswer("You have no task running.", fields: ["stopped": false])
        }
        running.run.cancel()
        _ = await running.run.value
        return AgentAnswer("Stopped. Some steps may have run: look before you go on.", fields: ["stopped": true])
    }
}
