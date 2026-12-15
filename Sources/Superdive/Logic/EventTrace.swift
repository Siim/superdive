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

    static func line(_ event: PilotEvent) -> String {
        switch event {
        case .state(let state): return "state \(state.rawValue)"
        case .route(let route): return "route \(route.intent.rawValue)\(route.app.map { " app=\($0)" } ?? "")"
        case .plan(let plan):
            return "plan: " + plan.steps.enumerated().map { "\($0.offset + 1). \(summary($0.element))" }
                .joined(separator: "  ") + (plan.more ? " (more)" : "")
        case .step(let index, let step): return "step \(index + 1): \(summary(step))"
        case .stepFinished(let index): return "step \(index + 1) finished"
        case .target(let rect, let label): return "target \(label ?? "-") \(describe(rect))"
        case .annotation(let rect, let label): return "annotation \"\(label)\" \(describe(rect))"
        case .reply(let text): return "reply: \(text)"
        case .confirm(let step): return "confirm: \(summary(step))"
        case .timing(let timing):
            if timing.kind == .brain {
                func shown(_ duration: Duration?) -> String { duration.map { "\(ms($0)) ms" } ?? "-" }
                return "timing brain first step \(shown(timing.firstStep)), end \(shown(timing.turn))"
            }
            return "timing \(timing.kind.rawValue) observe \(ms(timing.observe)) ms, decide \(ms(timing.reflex)) ms, "
                + "ground \(ms(timing.ground)) ms, act \(ms(timing.act)) ms"
                + (timing.usage.map { ", jev \($0.input) in / \($0.output) out" } ?? "")
        case .usage(let usage): return "usage \(usage.input) in / \(usage.output) out"
        case .note(let note): return "note: \(note)"
        case .outcome(let outcome):
            switch outcome {
            case .done(let reply): return "outcome DONE" + (reply.map { ": \($0)" } ?? "")
            case .failed(let message): return "outcome FAILED: \(message)"
            case .stopped(let message): return "outcome STOPPED: \(message)"
            }
        }
    }

    /// A step as the CLI shows it, but without the text a typing step types.
    static func summary(_ step: Step) -> String {
        guard step.kind == .type else { return step.summary }
        var redacted = step
        redacted.text = "<\(step.text?.count ?? 0) characters>"
        return redacted.summary
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }

    private static func describe(_ rect: CGRect) -> String {
        "(\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.width))x\(Int(rect.height)))"
    }
}
