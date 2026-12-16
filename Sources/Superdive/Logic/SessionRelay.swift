import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Step

/// Decides which Pilot events reach the HUD, and how.
///
/// A correction stops the run in progress and starts a new one that keeps the original request as context. The stopped
/// run's outcome and closing state are held back, so the HUD goes from the old plan to the corrected one ("Plan
/// updated") without showing "Stopped" in between. Runs are matched to outcomes by count: every `Pilot.run` emits
/// exactly one outcome, in order. Whatever else the replaced run still says comes from a run the HUD has left behind
/// (`fromReplacedRun`).
///
/// Each run tells only of itself, so a corrected run that stops says "Stopped. Nothing sent." even when an earlier run
/// of the task had a risky step approved. Such an outcome reaches the HUD as plain "Stopped." (`outgoing`).
struct SessionRelay {
    private var runs = 0
    private var outcomes = 0
    private var replaced: Set<Int> = []
    private var holdingClose = false
    /// `.confirm` events so far. The nth goes with the Guard's nth request.
    private(set) var reviews = 0
    /// A risky step was approved in an earlier run of this task, or in the current run.
    private var approvedEarlier = false
    private var approvedNow = false
    /// The steps this task's runs finished, oldest first (what a correction's run is told not to repeat).
    private(set) var done: [String] = []
    /// The step under way, to name it when it finishes.
    private var current: (index: Int, step: Step)?

    static let nothingSent = "Stopped. Nothing sent."

    /// A new task (not a correction) starts: approvals and steps of the last one don't count. `done`: the steps a task
    /// it carries on already did, which its corrections are told too.
    mutating func taskStarted(done carried: [String] = []) {
        approvedEarlier = false
        approvedNow = false
        done = carried
        current = nil
    }

    /// Call right before `Pilot.run`.
    mutating func runStarted() {
        runs += 1
        approvedEarlier = approvedEarlier || approvedNow
        approvedNow = false
        current = nil
    }

    /// The user (or a countdown) approved a risky step of the current run.
    mutating func approved() {
        approvedNow = true
    }

    /// A correction replaces the run in progress. Nothing is held when that run has already reported.
    mutating func replaceRun() {
        if runs > outcomes { replaced.insert(runs) }
    }

    /// Read before `passes`: the next event comes from a run a correction replaced. The HUD has moved on to the corrected
    /// run, so of such a run's events only its usage (and timing) still count.
    var fromReplacedRun: Bool { replaced.contains(outcomes + 1) || holdingClose }

    /// Whether `event` goes on to the HUD.
    mutating func passes(_ event: PilotEvent) -> Bool {
        switch event {
        case .step(let index, let step):
            current = (index, step)
        case .stepFinished(let index):
            // Said lines aren't actions: nothing to keep from repeating.
            if let current, current.index == index, current.step.kind != .say { done.append(current.step.summary) }
            current = nil
        default:
            break
        }
        switch event {
        case .outcome:
            outcomes += 1
            guard replaced.remove(outcomes) != nil else { return true }
            holdingClose = true
            return false
        case .state(let state) where holdingClose && [.done, .failed, .stopped].contains(state):
            holdingClose = false
            return false
        case .confirm:
            reviews += 1
            return true
        default:
            return true
        }
    }

    /// `event` as the HUD should see it: a stop never claims nothing was sent once an earlier run had a risky step
    /// approved.
    func outgoing(_ event: PilotEvent) -> PilotEvent {
        guard approvedEarlier, case .outcome(.stopped(Self.nothingSent)) = event else { return event }
        return .outcome(.stopped("Stopped."))
    }
}

/// The request a correction runs as. The original stays as context, then what the task's runs have already done (the
/// corrected run starts from the screen as it is, and must not do those steps a second time), then the corrections,
/// newest last, which say what changes.
///
/// It starts with "Task:", which no Grammar command starts with, so "type …" in the original is never typed literally
/// with the correction appended.
enum Correction {
    /// At most this many done steps are listed, the newest ones.
    static let doneLimit = 15

    static func request(original: String, corrections: [String], done: [String] = []) -> String {
        guard !corrections.isEmpty else { return original }
        var lines = ["Task: \(original)"]
        if !done.isEmpty {
            lines.append("Already done (don't do these again unless a correction asks): "
                + done.suffix(doneLimit).joined(separator: "; "))
        }
        lines += corrections.map { "Correction (follow this where it differs from the task): \($0)" }
        return lines.joined(separator: "\n")
    }

    /// What the user asked, in their words only, as the next tasks hear of it (`Pilot.run`'s `asked`): never the done
    /// steps `request` lists, which may quote what was typed.
    static func asked(original: String, corrections: [String]) -> String {
        corrections.isEmpty ? original : original + " (then: " + corrections.joined(separator: "; ") + ")"
    }
}
