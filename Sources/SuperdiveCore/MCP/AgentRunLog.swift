import Foundation

/// How a coding agent's task ended, as the app tells it.
public enum AgentEnd: Sendable, Equatable {
    /// It ran to its end, or couldn't start (`.failed` with why).
    case ended(Outcome)
    /// Stop, or Escape twice.
    case userStopped
    /// The user pressed Cancel on the review card of this step.
    case declined(String)
    /// The user asked Superdive for something of their own, which always goes first.
    case userTookOver
    /// The agent (or Superdive for it) called it off.
    case cancelled
    /// It never started: the user has Superdive now.
    case busy
}

/// What an agent's task did, step by step, put together from the Pilot's events. It claims a result only where the
/// screen was checked for it: the same rule the Pilot has for its own replies (`Pilot.confirms`).
struct AgentRunLog: Sendable {
    struct Line: Sendable, Equatable {
        enum Result: String { case done, failed, notRun = "not run", replanned = "tried, then planned again" }
        var step: String
        var result: Result
        /// The screen was looked at after it, and showed what the step says it should.
        var checked = false

        var fields: MCPValue { ["step": .string(step), "result": .string(result.rawValue), "checked": .bool(checked)] }
    }

    private(set) var lines: [Line] = []
    /// Whether the last step that acted was seen to work; nil while nothing acted.
    private(set) var verified: Bool?
    private var current: (index: Int, step: Step)?
    /// Every step of the exact list, for `steps`: what didn't run is said too.
    private let planned: [Step]
    /// Waiting for the user since then: paused, a review card is up, or they have Superdive's text field open.
    private(set) var waiting: Waiting?
    /// They still have the text field open, whatever else came and went meanwhile (a pause they ended with Resume).
    private var typing = false

    enum Waiting: Sendable, Equatable {
        case paused
        case review(String)
        case typing

        var message: String {
            switch self {
            case .paused: "Paused: the user is using the Mac. It goes on when they press Resume."
            case .review(let step): "Waiting for the user's OK on this Mac: \(step)"
            case .typing: "Waiting: the user is typing to Superdive. It goes on when they are done."
            }
        }
    }

    init(planned: [Step] = []) { self.planned = planned }

    /// Takes in an event. Returns what to tell a client that follows along, if anything.
    mutating func note(_ event: PilotEvent) -> String? {
        switch event {
        case .step(let index, let step):
            current = (index, step)
            return "Step \(lines.filter { $0.result == .done }.count + 1): \(step.summary)"
        case .stepFinished(let index):
            guard let done = current, done.index == index else { return nil }
            current = nil
            // Words the Brain says aren't something it did.
            guard done.step.kind != .say else { return nil }
            let confirmed = Pilot.confirms(done.step)
            lines.append(Line(step: done.step.summary, result: .done, checked: confirmed == true))
            if let confirmed { verified = confirmed } else if verified == nil, done.step.kind != .point { verified = false }
            return nil
        case .note(let note) where note.hasPrefix("Re-planning: "):
            if let failed = current {
                lines.append(Line(step: failed.step.summary, result: .replanned))
                current = nil
            }
            return "Planning again: \(note.dropFirst("Re-planning: ".count))"
        case .note(Pilot.heldForTypingNote):
            typing = true
            waiting = .typing
            return waiting?.message
        case .note(Pilot.typingOverNote):
            typing = false
            // A pause that came meanwhile goes on.
            if waiting == .typing { waiting = nil }
            return nil
        case .confirm(let step):
            waiting = .review(step.summary)
            return waiting?.message
        case .state(.confirming):
            // A card to bring the app to the front has no `.confirm` of its own.
            guard waiting == nil else { return nil }
            waiting = .review("bring the app to the front")
            return waiting?.message
        case .state(.paused):
            waiting = .paused
            return waiting?.message
        case .state(.planning):
            waiting = typing ? .typing : nil
            return waiting?.message ?? "Planning"
        case .state(.acting), .state(.waiting), .state(.routing), .confirmWithdrawn:
            waiting = typing ? .typing : nil
            return waiting?.message
        default:
            return nil
        }
    }

    /// The step that was under way when it ended without finishing it.
    var unfinished: String? { current?.step.summary }

    /// Every line, with the step it ended at and, for an exact list, the steps that never ran.
    func finished(failed: Bool) -> [Line] {
        var all = lines
        var next = lines.count
        if let current {
            all.append(Line(step: current.step.summary, result: failed ? .failed : .notRun))
            next = current.index + 1
        }
        for step in planned.dropFirst(next) { all.append(Line(step: step.summary, result: .notRun)) }
        return all
    }
}

/// The answer to `do` and `steps`.
struct AgentReport: Sendable, Equatable {
    var outcome: String
    var reason: String?
    var reply: String?
    /// Whether the end was seen on screen. Nil when nothing was done.
    var verified: Bool?
    var lines: [AgentRunLog.Line]
    var expected: [AgentCheck.Result] = []
    var app: String?
    var note: String?

    var isError: Bool { outcome != "done" || expected.contains { $0.answer != .yes } }

    init(_ end: AgentEnd, log: AgentRunLog, app: String?, note: String?, waitedOut: AgentRunLog.Waiting? = nil) {
        self.app = app
        self.note = note
        var failed = false
        switch end {
        case .ended(.done(let reply)):
            outcome = "done"
            self.reply = reply
            verified = log.verified
        case .ended(.failed(let why)):
            outcome = "failed"
            reason = why
            failed = true
        case .ended(.stopped(let message)):
            outcome = "stopped"
            reason = message
        case .userStopped:
            outcome = "stopped"
            reason = "The user stopped it. Ask them before you try again."
        case .declined(let step):
            outcome = "stopped"
            reason = "The user said no to this step: \(step). Ask them before you try again."
        case .userTookOver:
            outcome = "stopped"
            reason = "The user started a task of their own, which goes first. Look at the app before you go on: some steps may have run."
        case .cancelled:
            outcome = "stopped"
            reason = switch waitedOut {
            case .paused?: "The user took over the Mac and didn't press Resume in time, so Superdive stopped."
            case .review(let step)?: "Nobody answered the review card for this step in time: \(step). It wasn't done."
            case .typing?: "The user had Superdive's text field open and didn't finish in time, so Superdive stopped."
            case nil: "Stopped, as you asked."
            }
        case .busy:
            outcome = "busy"
            reason = "The user is using Superdive right now."
        }
        lines = log.finished(failed: failed)
        if outcome != "done", !lines.isEmpty { verified = false }
    }

    var answer: AgentAnswer {
        var text: [String] = []
        let place = app.map { " in \($0)" } ?? ""
        switch outcome {
        case "done": text.append("DONE\(place).")
        case "failed":
            let number = lines.firstIndex { $0.result == .failed }.map { " at step \($0 + 1)" } ?? ""
            text.append("FAILED\(place)\(number): \(reason ?? "")")
        default: text.append("\(outcome.uppercased())\(place): \(reason ?? "")")
        }
        if let reply { text.append("Reply: \(reply)") }
        if !expected.isEmpty {
            text.append(expected.allSatisfy { $0.answer == .yes } ? "Final check passed:" : "Final check NOT passed:")
            text += expected.map(\.line)
        } else if outcome == "done" {
            switch verified {
            case true?: text.append("Verified: the last step's result was seen on screen.")
            case false?: text.append("Not verified: the steps ran, but nothing looked at the result. Use `check`.")
            case nil: text.append("Nothing was clicked or typed.")
            }
        }
        if !lines.isEmpty {
            text.append("Steps:")
            text += lines.enumerated().map { index, line in
                "\(index + 1). \(line.step) [\(line.result.rawValue)\(line.checked ? ", seen on screen" : "")]"
            }
        }
        if let note { text.append(note) }
        var fields: [String: MCPValue] = [
            "outcome": .string(outcome), "verified": verified.map { .bool($0) } ?? .null, "steps": .array(lines.map(\.fields)),
        ]
        if let reason { fields["reason"] = .string(reason) }
        if let reply { fields["reply"] = .string(reply) }
        if let app { fields["app"] = .string(app) }
        if let note { fields["note"] = .string(note) }
        if !expected.isEmpty { fields["expect"] = .array(expected.map(\.fields)) }
        return AgentAnswer(text.joined(separator: "\n"), fields: .object(fields), isError: isError)
    }
}
