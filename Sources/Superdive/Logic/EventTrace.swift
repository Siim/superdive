import Foundation
import SuperdiveCore

/// `--trace` (debug): one line on stderr per Pilot event, HUD phase and sensor change, with the time since launch, so
/// proof runs leave evidence. Keys, frames and audio never reach it, and text the Pilot types shows as its length only.
enum EventTrace {
    static let launch = ContinuousClock.now

    static func write(_ line: String) {
        let elapsed = launch.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        FileHandle.standardError.write(Data((String(format: "[trace %7.0f ms] ", ms) + line + "\n").utf8))
    }

    private static func clean(_ text: String, typed: some Collection<String>) -> String {
        SensitiveDataScanner.redact(in: Step.redacting(typed, in: text))
    }

    /// `tracker` follows the texts the task so far types (`TypedTexts`), which every line shows as their length only,
    /// wherever it quotes one: a step's done condition or target, a failure reason, a note, the reply, a label.
    /// `memories` are stored cross-session facts (`MemoryStore.currentFacts`), redacted in the same way so traces never
    /// leak saved memory text. Any remaining sensitive data read from screen is masked (`SensitiveDataScanner.redact(in:)`).
    static func line(_ event: PilotEvent, typed tracker: inout TypedTexts, memories: [String] = []) -> String {
        tracker.follow(event)
        let redacted: [String] = memories.isEmpty
            ? Array(tracker.texts)
            : Array(tracker.texts) + MemoryStore.redactionTerms(from: memories)
        switch event {
        case .state(let state): return "state \(state.rawValue)"
        case .route(let route): return "route \(route.intent.rawValue)\(route.app.map { " app=\($0)" } ?? "")"
        case .plan(let plan):
            let steps = plan.steps.enumerated().map { "\($0.offset + 1). \($0.element.redactedSummary(typed: redacted))" }
            return "plan: " + steps.joined(separator: "  ") + (plan.more ? " (more)" : "")
        case .step(let index, let step): return "step \(index + 1): \(step.redactedSummary(typed: redacted))"
        case .stepFinished(let index): return "step \(index + 1) finished"
        case .target(let rect, let label):
            return "target \(label.map { clean($0, typed: redacted) } ?? "-") \(describe(rect))"
        case .annotation(let rect, let label):
            return "annotation \"\(clean(label, typed: redacted))\" \(describe(rect))"
        case .drawing(let drawing):
            let badge = drawing.stepNumber.map { " #\($0)" } ?? ""
            let caption = drawing.label.map { " \"\(Step.redacted($0))\"" } ?? ""
            return "drawing \(drawing.shape.rawValue)\(badge)\(caption) \(describe(drawing.bounds))"
        case .clearDrawings:
            return "clear drawings"
        case .reply(let text): return "reply: \(clean(text, typed: redacted))"
        case .confirm(let step): return "confirm: \(step.redactedSummary(typed: redacted))"
        case .confirmWithdrawn: return "confirm withdrawn"
        case .timing(let timing):
            if timing.kind == .brain {
                func shown(_ duration: Duration?) -> String { duration.map { "\(ms($0)) ms" } ?? "-" }
                let tag = timing.carriedSession.map { $0 ? " (warm)" : " (cold)" } ?? ""
                return "timing brain\(tag) first step \(shown(timing.firstStep)), end \(shown(timing.turn))"
            }
            return "timing \(timing.kind.rawValue) observe \(ms(timing.observe)) ms, decide \(ms(timing.reflex)) ms, "
                + "ground \(ms(timing.ground)) ms, act \(ms(timing.act)) ms"
                + (timing.usage.map { ", jev \($0.input) in / \($0.output) out" } ?? "")
        case .usage(let usage): return "usage \(usage.input) in / \(usage.output) out"
        case .brainUsage(let usage):
            return "brain usage \(usage.inputTokens) in / \(usage.outputTokens) out"
                + (usage.cachedInputTokens > 0 ? " (\(usage.cachedInputTokens) cached)" : "")
        case .rateLimit(let status):
            var parts = ["rate limit", status.harness.rawValue]
            if let primary = status.primary {
                parts.append("primary \(primary.usedPercent)%" + (primary.windowMinutes.map { " (\($0)m)" } ?? ""))
            }
            if let secondary = status.secondary {
                parts.append("secondary \(secondary.usedPercent)%" + (secondary.windowMinutes.map { " (\($0)m)" } ?? ""))
            }
            if status.limitReached { parts.append("reached") }
            return parts.joined(separator: " ")
        case .note(let note): return "note: \(clean(note, typed: redacted))"
        case .reminder(let message): return "reminder: \(clean(message, typed: redacted))"
        case .outcome(let outcome):
            switch outcome {
            case .done(let reply): return "outcome DONE" + (reply.map { ": \(clean($0, typed: redacted))" } ?? "")
            case .failed(let message): return "outcome FAILED: \(clean(message, typed: redacted))"
            case .stopped(let message): return "outcome STOPPED: \(clean(message, typed: redacted))"
            }
        case .venue(.foreground): return "venue front"
        case .venue(.background(let target)): return "venue background \(target.app.name) window \(target.windowID)"
        case .agentCursor(let point, let gesture): return "agent cursor \(gesture.rawValue) (\(Int(point.x)), \(Int(point.y)))"
        case .preview(let frame): return "preview \(describe(frame.displayFrame))"
        case .textStyle(let style): return "text style: \(style.summary)"
        }
    }

    /// The HUD's phase (with "(orb)" while minimized to it), the request and each sensor. The request (which may hold
    /// text to type) and the live transcript show as their lengths.
    @MainActor
    static func sensors(hud: HUDModel, session: any SessionController) -> String {
        var line = "hud \(hud.phase)" + (hud.showsOrb ? " (orb)" : "")
            + (hud.phase == .paused ? " (\(session.notice ?? "You're in control."))" : "")
            + " | request \(session.request.map(Step.redacted) ?? "-")"
            + " | screen \(session.screenObserved ? "observed" : "off")"
            + " | mic \(session.micLive ? "live" : "off")"
            + " | computer audio \(session.computerAudioOn ? "on" : "off")"
            + " | transcript \(session.partialTranscript.count) characters"
        if session.scribeSeconds > 0 {
            line += " | scribe \(HUDCopy.formatSeconds(session.scribeSeconds))"
        }
        if let reminder = hud.sessionReminder {
            line += " | reminder \(reminder.kind.rawValue)"
        }
        if let rateLimit = hud.rateLimitNotice {
            line += " | rate limit \(rateLimit.status.harness.rawValue) \(rateLimit.status.maxUsedPercent.map { "\($0)%" } ?? "-")"
        }
        return line
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }

    private static func describe(_ rect: CGRect) -> String {
        "(\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.width))x\(Int(rect.height)))"
    }
}
