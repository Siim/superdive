import Foundation
import SuperdiveCore
import Synchronization

/// `--trace` (debug): one line on stderr per Pilot event, HUD phase and sensor change, with the time since launch, so
/// proof runs leave evidence. Keys, frames and audio never reach it, and text the Pilot types shows as its length only.
enum EventTrace {
    static let launch = ContinuousClock.now

    /// Memoizes `MemoryStore.redactionTerms(from:)` across consecutive events with unchanged stored facts.
    private static let memoryTermsCache = Mutex<(facts: [String], terms: [String])>(([], []))

    static func write(_ line: String) {
        let elapsed = launch.duration(to: .now)
        let msValue = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        let elapsedMs = Int64(msValue.rounded(.toNearestOrEven))
        // Format "[trace %7.0f ms] " + line + "\n" into a single pre-reserved UTF-8 buffer without String(format:).
        var bytes = Data()
        bytes.reserveCapacity(20 + line.utf8.count)
        bytes.append(contentsOf: "[trace ".utf8)
        appendRightAligned(elapsedMs, width: 7, to: &bytes)
        bytes.append(contentsOf: " ms] ".utf8)
        bytes.append(contentsOf: line.utf8)
        bytes.append(0x0A) // '\n'
        FileHandle.standardError.write(bytes)
    }

    private static func cachedMemoryTerms(for memories: [String]) -> [String] {
        memoryTermsCache.withLock { cache in
            if cache.facts == memories { return cache.terms }
            let terms = MemoryStore.redactionTerms(from: memories)
            cache = (memories, terms)
            return terms
        }
    }

    private static func combinedRedactionTerms(typed: Set<String>, memories: [String]) -> [String] {
        let memoryTerms = cachedMemoryTerms(for: memories)
        guard !typed.isEmpty else { return memoryTerms }
        var combined: [String] = []
        combined.reserveCapacity(typed.count + memoryTerms.count)
        combined.append(contentsOf: typed)
        combined.append(contentsOf: memoryTerms)
        return combined
    }

    private static func clean(_ text: String, typed: Set<String>, memories: [String]) -> String {
        if memories.isEmpty {
            return SensitiveDataScanner.redact(in: Step.redacting(typed, in: text))
        }
        return SensitiveDataScanner.redact(in: Step.redacting(combinedRedactionTerms(typed: typed, memories: memories), in: text))
    }

    private static func redactedSummary(_ step: Step, typed: Set<String>, memories: [String]) -> String {
        if memories.isEmpty {
            return step.redactedSummary(typed: typed)
        }
        return step.redactedSummary(typed: combinedRedactionTerms(typed: typed, memories: memories))
    }

    private static func formatPlan(_ plan: Plan, typed: some Collection<String>) -> String {
        var result = String()
        result.reserveCapacity(16 + plan.steps.count * 40)
        result.append("plan: ")
        for (index, step) in plan.steps.enumerated() {
            if index > 0 { result.append("  ") }
            result.append(String(index + 1))
            result.append(". ")
            result.append(step.redactedSummary(typed: typed))
        }
        if plan.more { result.append(" (more)") }
        return result
    }

    /// `tracker` follows the texts the task so far types (`TypedTexts`), which every line shows as their length only,
    /// wherever it quotes one: a step's done condition or target, a failure reason, a note, the reply, a label.
    /// `memories` are stored cross-session facts (`MemoryStore.currentFacts`), redacted in the same way so traces never
    /// leak saved memory text. Any remaining sensitive data read from screen is masked (`SensitiveDataScanner.redact(in:)`).
    static func line(_ event: PilotEvent, typed tracker: inout TypedTexts, memories: [String] = []) -> String {
        tracker.follow(event)
        switch event {
        case .state(let state):
            return "state \(state.rawValue)"
        case .route(let route):
            var result = String()
            result.reserveCapacity(32)
            result.append("route ")
            result.append(route.intent.rawValue)
            if let app = route.app {
                result.append(" app=")
                result.append(app)
            }
            return result
        case .plan(let plan):
            if memories.isEmpty {
                return formatPlan(plan, typed: tracker.texts)
            }
            return formatPlan(plan, typed: combinedRedactionTerms(typed: tracker.texts, memories: memories))
        case .step(let index, let step):
            let summary = redactedSummary(step, typed: tracker.texts, memories: memories)
            var result = String()
            result.reserveCapacity(12 + summary.utf8.count)
            result.append("step ")
            result.append(String(index + 1))
            result.append(": ")
            result.append(summary)
            return result
        case .stepFinished(let index):
            return "step \(index + 1) finished"
        case .target(let rect, let label):
            var result = String()
            result.reserveCapacity(48)
            result.append("target ")
            if let label {
                result.append(clean(label, typed: tracker.texts, memories: memories))
            } else {
                result.append("-")
            }
            result.append(" ")
            appendRect(rect, to: &result)
            return result
        case .annotation(let rect, let label):
            let cleaned = clean(label, typed: tracker.texts, memories: memories)
            var result = String()
            result.reserveCapacity(36 + cleaned.utf8.count)
            result.append("annotation \"")
            result.append(cleaned)
            result.append("\" ")
            appendRect(rect, to: &result)
            return result
        case .drawing(let drawing):
            var result = String()
            result.reserveCapacity(64)
            result.append("drawing ")
            result.append(drawing.shape.rawValue)
            if let number = drawing.stepNumber {
                result.append(" #")
                result.append(String(number))
            }
            if let label = drawing.label {
                result.append(" \"<")
                result.append(String(label.count))
                result.append(" characters>\"")
            }
            result.append(" ")
            appendRect(drawing.bounds, to: &result)
            return result
        case .clearDrawings:
            return "clear drawings"
        case .reply(let text):
            let cleaned = clean(text, typed: tracker.texts, memories: memories)
            var result = String()
            result.reserveCapacity(7 + cleaned.utf8.count)
            result.append("reply: ")
            result.append(cleaned)
            return result
        case .confirm(let step):
            let summary = redactedSummary(step, typed: tracker.texts, memories: memories)
            var result = String()
            result.reserveCapacity(9 + summary.utf8.count)
            result.append("confirm: ")
            result.append(summary)
            return result
        case .confirmWithdrawn:
            return "confirm withdrawn"
        case .timing(let timing):
            var result = String()
            result.reserveCapacity(96)
            if timing.kind == .brain {
                result.append("timing brain")
                if let carried = timing.carriedSession {
                    result.append(carried ? " (warm)" : " (cold)")
                }
                result.append(" first step ")
                if let first = timing.firstStep {
                    result.append(String(ms(first)))
                    result.append(" ms")
                } else {
                    result.append("-")
                }
                result.append(", end ")
                if let turn = timing.turn {
                    result.append(String(ms(turn)))
                    result.append(" ms")
                } else {
                    result.append("-")
                }
                return result
            }
            result.append("timing ")
            result.append(timing.kind.rawValue)
            result.append(" observe ")
            result.append(String(ms(timing.observe)))
            result.append(" ms, decide ")
            result.append(String(ms(timing.reflex)))
            result.append(" ms, ground ")
            result.append(String(ms(timing.ground)))
            result.append(" ms, act ")
            result.append(String(ms(timing.act)))
            result.append(" ms")
            if let usage = timing.usage {
                result.append(", jev ")
                result.append(String(usage.input))
                result.append(" in / ")
                result.append(String(usage.output))
                result.append(" out")
            }
            return result
        case .usage(let usage):
            var result = String()
            result.reserveCapacity(40)
            result.append("usage ")
            result.append(String(usage.input))
            result.append(" in / ")
            result.append(String(usage.output))
            result.append(" out")
            return result
        case .brainUsage(let usage):
            var result = String()
            result.reserveCapacity(64)
            result.append("brain usage ")
            result.append(String(usage.inputTokens))
            result.append(" in / ")
            result.append(String(usage.outputTokens))
            result.append(" out")
            if usage.cachedInputTokens > 0 {
                result.append(" (")
                result.append(String(usage.cachedInputTokens))
                result.append(" cached)")
            }
            return result
        case .rateLimit(let status):
            var result = String()
            result.reserveCapacity(64)
            result.append("rate limit ")
            result.append(status.harness.rawValue)
            if let primary = status.primary {
                result.append(" primary ")
                result.append(String(primary.usedPercent))
                result.append("%")
                if let minutes = primary.windowMinutes {
                    result.append(" (")
                    result.append(String(minutes))
                    result.append("m)")
                }
            }
            if let secondary = status.secondary {
                result.append(" secondary ")
                result.append(String(secondary.usedPercent))
                result.append("%")
                if let minutes = secondary.windowMinutes {
                    result.append(" (")
                    result.append(String(minutes))
                    result.append("m)")
                }
            }
            if status.limitReached { result.append(" reached") }
            return result
        case .note(let note):
            let cleaned = clean(note, typed: tracker.texts, memories: memories)
            var result = String()
            result.reserveCapacity(6 + cleaned.utf8.count)
            result.append("note: ")
            result.append(cleaned)
            return result
        case .reminder(let message):
            let cleaned = clean(message, typed: tracker.texts, memories: memories)
            var result = String()
            result.reserveCapacity(10 + cleaned.utf8.count)
            result.append("reminder: ")
            result.append(cleaned)
            return result
        case .outcome(let outcome):
            switch outcome {
            case .done(nil):
                return "outcome DONE"
            case .done(let reply?):
                let cleaned = clean(reply, typed: tracker.texts, memories: memories)
                var result = String()
                result.reserveCapacity(14 + cleaned.utf8.count)
                result.append("outcome DONE: ")
                result.append(cleaned)
                return result
            case .failed(let message):
                let cleaned = clean(message, typed: tracker.texts, memories: memories)
                var result = String()
                result.reserveCapacity(16 + cleaned.utf8.count)
                result.append("outcome FAILED: ")
                result.append(cleaned)
                return result
            case .stopped(let message):
                let cleaned = clean(message, typed: tracker.texts, memories: memories)
                var result = String()
                result.reserveCapacity(17 + cleaned.utf8.count)
                result.append("outcome STOPPED: ")
                result.append(cleaned)
                return result
            }
        case .venue(.foreground):
            return "venue front"
        case .venue(.background(let target)):
            var result = String()
            result.reserveCapacity(32 + target.app.name.utf8.count)
            result.append("venue background ")
            result.append(target.app.name)
            result.append(" window ")
            result.append(String(target.windowID))
            return result
        case .agentCursor(let point, let gesture):
            var result = String()
            result.reserveCapacity(40)
            result.append("agent cursor ")
            result.append(gesture.rawValue)
            result.append(" (")
            result.append(String(Int(point.x)))
            result.append(", ")
            result.append(String(Int(point.y)))
            result.append(")")
            return result
        case .preview(let frame):
            var result = String()
            result.reserveCapacity(36)
            result.append("preview ")
            appendRect(frame.displayFrame, to: &result)
            return result
        case .textStyle(let style):
            let summary = style.summary
            var result = String()
            result.reserveCapacity(12 + summary.utf8.count)
            result.append("text style: ")
            result.append(summary)
            return result
        }
    }

    /// The HUD's phase (with "(orb)" while minimized to it), the request and each sensor. The request (which may hold
    /// text to type) and the live transcript show as their lengths.
    @MainActor
    static func sensors(hud: HUDModel, session: any SessionController) -> String {
        let phase = hud.phase
        var line = String()
        line.reserveCapacity(192)
        line.append("hud ")
        line.append(phaseName(phase))
        if hud.showsOrb { line.append(" (orb)") }
        if phase == .paused {
            line.append(" (")
            line.append(session.notice ?? "You're in control.")
            line.append(")")
        }
        line.append(" | request ")
        if let request = session.request {
            line.append("<")
            line.append(String(request.count))
            line.append(" characters>")
        } else {
            line.append("-")
        }
        line.append(" | screen ")
        line.append(session.screenObserved ? "observed" : "off")
        line.append(" | mic ")
        line.append(session.micLive ? "live" : "off")
        line.append(" | computer audio ")
        line.append(session.computerAudioOn ? "on" : "off")
        line.append(" | transcript ")
        line.append(String(session.partialTranscript.count))
        line.append(" characters")
        let scribeSeconds = session.scribeSeconds
        if scribeSeconds > 0 {
            line.append(" | scribe ")
            line.append(HUDCopy.formatSeconds(scribeSeconds))
        }
        if let reminder = hud.sessionReminder {
            line.append(" | reminder ")
            line.append(reminder.kind.rawValue)
        }
        if let rateLimit = hud.rateLimitNotice {
            line.append(" | rate limit ")
            line.append(rateLimit.status.harness.rawValue)
            line.append(" ")
            if let pct = rateLimit.status.maxUsedPercent {
                line.append(String(pct))
                line.append("%")
            } else {
                line.append("-")
            }
        }
        return line
    }

    private static func phaseName(_ phase: HUDPhase) -> String {
        switch phase {
        case .hidden: "hidden"
        case .idle: "idle"
        case .composing: "composing"
        case .listening: "listening"
        case .planning: "planning"
        case .acting: "acting"
        case .waiting: "waiting"
        case .needsYou: "needsYou"
        case .paused: "paused"
        case .teach: "teach"
        case .done: "done"
        case .failed: "failed"
        case .stopped: "stopped"
        }
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }

    private static func appendRect(_ rect: CGRect, to result: inout String) {
        result.append("(")
        result.append(String(Int(rect.minX)))
        result.append(", ")
        result.append(String(Int(rect.minY)))
        result.append(", ")
        result.append(String(Int(rect.width)))
        result.append("x")
        result.append(String(Int(rect.height)))
        result.append(")")
    }

    private static func appendRightAligned(_ value: Int64, width: Int, to buffer: inout Data) {
        let negative = value < 0
        var magnitude = value.magnitude
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0,
                                                           0, 0, 0, 0, 0, 0, 0, 0,
                                                           0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &digits) { raw in
            var index = 21
            repeat {
                index -= 1
                raw[index] = UInt8(48 + magnitude % 10)
                magnitude /= 10
            } while magnitude > 0
            if negative {
                index -= 1
                raw[index] = 0x2D // '-'
            }
            let count = 21 - index
            if count < width {
                for _ in 0..<(width - count) { buffer.append(0x20) } // ' '
            }
            if let base = raw.baseAddress {
                buffer.append(base.advanced(by: index).assumingMemoryBound(to: UInt8.self), count: count)
            }
        }
    }
}
