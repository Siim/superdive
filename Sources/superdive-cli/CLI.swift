import CoreGraphics
import Foundation
import SuperdiveCore
import SuperdiveMac

@main
struct CLI {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else { usage() }
        let rest = Array(arguments.dropFirst())
        if asksForHelp(command, rest) { usage(status: 0) }
        // The apps hidden in the app's Settings are hidden here too, for every command that looks at the screen.
        HiddenApps.shared.set(HiddenApps.saved(
            in: UserDefaults(suiteName: "com.haugas.superdive")?.data(forKey: "superdive.appPreferences")))
        do {
            switch command {
            case "point": try await PointCommand.run(Options(rest))
            case "run": ProcessEnd.now(try await RunCommand.run(Options(rest)))
            case "bench": try await BenchCommand.run(Options(rest))
            case "benchmark": try await BenchmarkCommand.run(args: rest)
            case "listen": ProcessEnd.now(try await ListenCommand.run(Options(rest)))
            case "bgcheck": ProcessEnd.now(await BGCheckCommand.run(rest))
            case "eval": ProcessEnd.now(try await EvalCommand.run(rest))
            case "mcp": await MCPCommand.serve()
            case "-h", "--help", "help": usage(status: 0)
            default: usage()
            }
        } catch {
            fputs("superdive: \(error)\n", stderr)
            ProcessEnd.now(1)
        }
        ProcessEnd.now(0)
    }

    /// "bench --help" only says how: it used to look at the screen and click. `eval` and `benchmark` have help of their own.
    static func asksForHelp(_ command: String, _ rest: [String]) -> Bool {
        command != "eval" && command != "benchmark" && rest.contains { $0 == "-h" || $0 == "--help" }
    }

    static func usage(status: Int32 = 2) -> Never {
        print("""
        usage: superdive <command> [options]

          point "<thing>" [--repeat N]       Find a target on the live screen and show the control it snaps to
          run "<request>" [--brain claude-code|codex|antigravity|none] [--speed default|fastest|custom]
              [--model M] [--effort E] [--fast|--ultrafast] [--action-speed deliberate|balanced|fast]
              [--background] [--takeover off]
                                             Do a task end to end; asks y/N before risky steps
          listen [--brain …] [--fast|--ultrafast] [--language en|auto] [--audio-file f]
                                             The open mic: each committed sentence runs as a task; say "stop" to stop it
          bench [--samples N] [--click off]  Capture fps, then encode and Jev round trip at 768 and 1024 px, hit-test
                                             and click times (clicks only a pad of its own under the pointer)
          mcp                                The MCP server a coding agent starts; it passes requests to the running app
        \(BGCheckCommand.usage)
        \(EvalCommand.usage)
        \(BenchmarkCommand.usage)

        Keys: JEV_API_KEY, GROQ_API_KEY, and ELEVENLABS_API_KEY, or ~/.config/superdive/dev.env
        """)
        ProcessEnd.now(status)
    }
}

/// `--flag value` options, boolean switches (`--background`, `--fast`, `--ultrafast`), plus the remaining words.
struct Options {
    static let booleanFlags: Set<String> = ["background", "fast", "ultrafast"]

    var flags: [String: String] = [:]
    var switches: Set<String> = []
    var words: [String] = []

    init(_ arguments: [String], switches booleanFlags: Set<String> = Options.booleanFlags) {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("--") {
                let raw = String(argument.dropFirst(2))
                if let eq = raw.firstIndex(of: "=") {
                    let name = String(raw[..<eq])
                    let value = String(raw[raw.index(after: eq)...])
                    if booleanFlags.contains(name) {
                        if !["false", "0", "no", "off"].contains(value.lowercased()) { switches.insert(name) }
                    } else {
                        flags[name] = value
                    }
                    index += 1
                    continue
                }
                if booleanFlags.contains(raw) {
                    switches.insert(raw)
                    index += 1
                    continue
                }
                if index + 1 < arguments.count {
                    flags[raw] = arguments[index + 1]
                    index += 2
                    continue
                }
            }
            words.append(argument)
            index += 1
        }
    }

    var text: String { words.joined(separator: " ") }
    var background: Bool { switches.contains("background") }
    var fast: Bool { switches.contains("fast") }
    var ultrafast: Bool { switches.contains("ultrafast") }
    var speedTierOverride: BrainSpeedTier? {
        if ultrafast { return .ultrafast }
        if fast { return .fast }
        return flags["speed-tier"].flatMap { BrainSpeedTier(rawValue: $0.lowercased()) }
    }
    func int(_ name: String, default value: Int) -> Int { flags[name].flatMap(Int.init) ?? value }
}

/// Keys from the Keychain, the environment or the private dev file (KeyStore's order). Never printed.
enum DevKeys {
    static var jev: String? { KeyStore().key(.jev) }
    static var groq: String? { KeyStore().key(.groq) }
}

func ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

func f(_ value: Double, _ digits: Int = 0) -> String { String(format: "%.\(digits)f", value) }

func describe(_ rect: CGRect) -> String {
    "(\(f(rect.minX)), \(f(rect.minY)) \(f(rect.width))×\(f(rect.height)))"
}

// MARK: - point

enum PointCommand {
    static func run(_ options: Options) async throws {
        let target = options.text
        guard !target.isEmpty else { CLI.usage() }
        let runs = max(1, options.int("repeat", default: 1))
        var service = ServiceSettings()
        if let look = options.flags["look"].flatMap(Int.init) {
            service.speedPreset = .custom
            service.lookPixels = look
        }
        let services = Services(service: service, jevKey: DevKeys.jev, groqKey: DevKeys.groq)
        async let warmed = services.warmUp()
        try await services.eyes.start()
        _ = await warmed
        var totals: [Double] = []
        var found = false
        for run in 1...runs {
            let start = ContinuousClock.now
            let observation = try await services.eyes.observe(after: nil, detail: .look)
            let observed = ContinuousClock.now
            let verdict = try await services.reflexes.verdict(ReflexAsk(target: target, screen: true, count: true), in: observation)
            let answered = ContinuousClock.now
            guard let box = verdict.target, (verdict.targetVisible ?? 0) >= 0.6 else {
                print("[\(run)] not visible: \(target) (visible \(f(verdict.targetVisible ?? 0, 2)), jev \(f(ms(observed.duration(to: answered)))) ms)")
                continue
            }
            let rect = Grounding.rect(of: box, in: observation.frame)
            var point = rect.center
            var element = await services.accessibility.actionableElement(at: point)
            var refined = false
            if let candidate = element, Grounding.accepts(candidate, for: rect, display: observation.frame.displayFrame) {
                point = candidate.frame.center
            } else {
                element = nil
                if Grounding.needsRefine(box, below: 0.03),
                   let crop = try? await services.eyes.crop(Grounding.refineRegion(around: rect, display: observation.frame.displayFrame)) {
                    let second = try await services.reflexes.verdict(ReflexAsk(target: target, screen: false),
                                                                     in: Observation(frame: crop, app: observation.app))
                    if let refinedBox = second.target {
                        let center = Grounding.rect(of: refinedBox, in: crop).center
                        if Grounding.agrees(refined: center, with: rect, frame: observation.frame) {
                            point = center
                            refined = true
                        }
                    }
                }
            }
            let snapped = ContinuousClock.now
            let total = ms(start.duration(to: snapped))
            totals.append(total)
            found = true
            print("[\(run)] \(target)")
            print("    box \(describe(rect)) confidence \(f(verdict.targetConfidence ?? 0, 2)) visible \(f(verdict.targetVisible ?? 0, 2)) count \(verdict.targetCount?.rawValue ?? "-") screen \(verdict.screen?.rawValue ?? "-")")
            if let element {
                print("    snaps to \(element.role) \"\(element.label ?? "")\" \(describe(element.frame))\(element.inWebArea ? " in web content" : "")")
            } else {
                print("    no matching control; would click \(refined ? "the refined crop centre" : "the box centre")")
            }
            print("    point (\(f(point.x)), \(f(point.y)))  frame \(Int(observation.frame.pixelSize.width))×\(Int(observation.frame.pixelSize.height)) \(observation.frame.image.count / 1024) KB")
            print("    observe \(f(ms(start.duration(to: observed)), 1)) ms · jev \(f(ms(observed.duration(to: answered)))) ms · snap \(f(ms(answered.duration(to: snapped)), 1)) ms · total \(f(total)) ms")
        }
        await services.eyes.stop()
        if runs > 1, !totals.isEmpty {
            print("settled frame → snapped point: p50 \(f(percentile(totals, 0.5))) ms, p95 \(f(percentile(totals, 0.95))) ms over \(totals.count) runs")
        }
        if !found { ProcessEnd.now(3) }
    }
}

// MARK: - run

/// Lines typed in the terminal: answers for the Guard, or Enter to resume after a takeover.
actor TerminalLines {
    private var pending: CheckedContinuation<String, Never>?
    private var onIdle: (@Sendable (String) async -> Void)?
    /// Stdin reached its end (e.g. `< /dev/null`): every question gets an empty answer, which declines.
    private var closed = false

    func start(onIdle: @escaping @Sendable (String) async -> Void) {
        self.onIdle = onIdle
        let thread = Thread { [self] in
            while let line = readLine() {
                Task { await self.deliver(line) }
            }
            Task { await self.close() }
        }
        thread.start()
    }

    /// The next line, or "" once stdin ends or the caller is cancelled (Ctrl-C or Esc×2 stopping the task).
    func next() async -> String {
        if closed { return "" }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pending = $0 }
        } onCancel: {
            Task { await self.endPending() }
        }
    }

    private func close() {
        closed = true
        endPending()
    }

    private func endPending() {
        pending?.resume(returning: "")
        pending = nil
    }

    private func deliver(_ line: String) async {
        if let pending {
            self.pending = nil
            pending.resume(returning: line)
        } else {
            await onIdle?(line)
        }
    }
}

/// Asks y/N in the terminal. While the user answers, which means typing, takeover is passive: only Esc×2 counts, and it
/// still stops the task. A task stopped meanwhile (Esc×2, Ctrl-C) ends the question, declined.
///
/// The question names the step as it is only on a terminal (`interactive`), where the user reading it decides. Stdout
/// sent to a file or a pipe, which may be kept, gets only the kind of step, with each of its texts as its length only
/// (`Step.redacted`): any may quote a text the task types (a PIN), and which do is known only once the printer has
/// followed the plan, which may be after the question.
final class TerminalGuard: ActionGuard, @unchecked Sendable {
    let lines: TerminalLines
    let monitor: TakeoverMonitor
    let interactive: Bool

    init(lines: TerminalLines, monitor: TakeoverMonitor, interactive: Bool = isatty(STDOUT_FILENO) == 1) {
        self.lines = lines
        self.monitor = monitor
        self.interactive = interactive
    }

    /// The question about `step`, which names it as the type's doc says. Raw secrets are always masked.
    func question(_ step: Step, mode: ConfirmMode) -> String {
        var shown = step
        if !interactive {
            shown.target = step.target.map(Step.redacted)
            shown.toTarget = step.toTarget.map(Step.redacted)
            shown.label = step.label.map(Step.redacted)
            shown.text = step.text.map(Step.redacted)
            shown.app = step.app.map(Step.redacted)
            shown.doneWhen = step.doneWhen.map(Step.redacted)
        } else {
            shown.text = step.text.map(SensitiveDataScanner.redact(in:))
            shown.target = step.target.map(SensitiveDataScanner.redact(in:))
        }
        switch mode {
        case .explicit: return "\n  ⚠︎ Needs you: \(shown.summary)\n    Allow? [y/N] "
        case .countdown(let duration):
            return "\n  ⚠︎ Going ahead in \(f(ms(duration) / 1000)) s: \(shown.summary)\n    Allow? [Y/n] "
        }
    }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        monitor.passive = true
        defer { monitor.passive = false }
        print(question(step, mode: mode), terminator: "")
        fflush(stdout)
        let answer = await lines.next().trimmingCharacters(in: .whitespaces).lowercased()
        if Task.isCancelled { return false }
        if case .countdown = mode { return answer != "n" && answer != "no" }
        return answer == "y" || answer == "yes"
    }

    /// The bring-forward prompt for a background step that needs its app in front.
    func foregroundQuestion(app: String, reason: String) -> String {
        let shownApp = interactive ? app : Step.redacted(app)
        let shownReason = interactive ? reason : Step.redacted(reason)
        return "\n  ⚠︎ This step needs \(shownApp) in front: \(shownReason).\n    Bring forward? [y/N] "
    }

    func allowForeground(_ step: Step, app: String, reason: String) async -> Bool {
        monitor.passive = true
        defer { monitor.passive = false }
        print(foregroundQuestion(app: app, reason: reason), terminator: "")
        fflush(stdout)
        let answer = await lines.next().trimmingCharacters(in: .whitespaces).lowercased()
        if Task.isCancelled { return false }
        return answer == "y" || answer == "yes"
    }

    /// The question when a step needs an app the user hides from Superdive, or ran into its window.
    func hiddenQuestion(_ hidden: HiddenAppInTheWay) -> String {
        let app = interactive ? hidden.app.name : Step.redacted(hidden.app.name)
        return "\n  ⚠︎ \(app) is \(hidden.wanted ? "" : "in the way, and it is ")hidden from Superdive.\n    Allow it for this task? [y/N] "
    }

    func allowHidden(_ step: Step, _ hidden: HiddenAppInTheWay) async -> Bool {
        monitor.passive = true
        defer { monitor.passive = false }
        print(hiddenQuestion(hidden), terminator: "")
        fflush(stdout)
        let answer = await lines.next().trimmingCharacters(in: .whitespaces).lowercased()
        if Task.isCancelled { return false }
        return answer == "y" || answer == "yes"
    }
}

enum RunCommand {
    static func run(_ options: Options) async throws -> Int32 {
        let request = options.text
        guard !request.isEmpty else { CLI.usage() }
        // Nothing acts on a locked Mac.
        if ScreenLock.isLocked() {
            print(ScreenLock.lockedMessage)
            return 1
        }
        var service = ServiceSettings()
        if let brain = options.flags["brain"].flatMap(HarnessKind.init(rawValue:)) {
            service.brain = brain
            service.brainModel = BrainFactory.defaultModel(for: brain)
        }
        if let speed = options.flags["speed"].flatMap(SpeedPreset.init(rawValue:)) {
            service.speedPreset = speed
        }
        if let model = options.flags["model"] {
            service.brainModel = model
            service.speedPreset = .custom
        }
        if let effort = options.flags["effort"] {
            service.brainEffort = effort
            service.speedPreset = .custom
        }
        if let tier = options.speedTierOverride {
            if service.speedPreset != .custom {
                service.brainModel = service.effectiveBrainModel
                let effectiveEffort = service.effectiveBrainEffort
                if !effectiveEffort.isEmpty { service.brainEffort = effectiveEffort }
            }
            service.brainSpeedTier = tier.effective(for: service.brain)
            service.speedPreset = .custom
        }
        let actionSpeed: ActionSpeed
        if let configured = options.flags["action-speed"].flatMap(ActionSpeed.init(rawValue:)) {
            actionSpeed = configured
        } else if let cursor = options.flags["cursor"].flatMap(CursorSpeed.init(rawValue:)) {
            actionSpeed = ActionSpeed(cursorSpeed: cursor)
        } else {
            actionSpeed = .balanced
        }
        let services = Services(service: service, jevKey: DevKeys.jev, groqKey: DevKeys.groq, actionSpeed: actionSpeed)
        let brain = BrainChoice.make(options.flags["brain"] == "none" ? nil : service)

        let lines = TerminalLines()
        let monitor = TakeoverMonitor()
        let diagnostics = DiagnosticLog.shared
        var pilotSettings = PilotSettings()
        pilotSettings.backgroundMode = options.background
        let frozenPilotSettings = pilotSettings
        let stage: (any Stage)? = options.background ? services.stage(settings: { frozenPilotSettings }) : nil
        let pilot = services.pilot(brain: brain, guardian: TerminalGuard(lines: lines, monitor: monitor),
                                   settings: pilotSettings, diagnostics: diagnostics, stage: stage)

        let start = ContinuousClock.now
        let printer = Task {
            var typed = TypedTexts()
            for await event in pilot.events {
                if case .venue(let venue) = event { monitor.scope = TakeoverScope(venue: venue) }
                if let text = EventText.line(event, typed: &typed) {
                    print("+\(f(ms(start.duration(to: .now)) / 1000, 3))  \(text)")
                }
            }
        }
        let brake = services.brake
        await lines.start { _ in
            guard await pilot.isPaused else { return }
            brake.release()
            await pilot.resume()
        }
        // User input wins: a takeover engages the brake on the tap's thread, so the action in flight stops at its next
        // event, then the Pilot pauses.
        monitor.brake = brake
        monitor.onTakeover = { [weak monitor] in
            let cause = monitor?.lastTakeover?.cause
            Task { await pilot.pause(cause: cause) }
        }
        monitor.onDoubleEscape = {
            brake.stopped()
            Task { await pilot.stop() }
        }
        // Nothing acts on a locked Mac: the action in flight stops and the task pauses until Enter.
        let lockWatch = ScreenLockWatch.start {
            await pilot.forgetRecentTasks()
            brake.engage()
            await pilot.pause(cause: .locked)
            print(ScreenLock.pausedMessage)
        }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler {
            brake.stopped()
            Task { await pilot.stop() }
        }
        interrupt.resume()

        async let warmed = services.warmUp()
        try await services.eyes.start()
        _ = await warmed
        if options.flags["takeover"] == "off" {
            print("note: takeover is off for this run")
        } else {
            do { try monitor.start() } catch { print("note: takeover is off (\(error))") }
        }

        let outcome = await pilot.run(request, origin: .cli, sessionKind: .cliRun)
        monitor.stop()
        lockWatch.cancel()
        // For the takeover and stop checks: how long synthetic input went on after each takeover, and after Stop.
        for line in brake.measurements { print(line) }
        await services.eyes.stop()
        interrupt.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        printer.cancel()
        diagnostics.flushSync()
        print("took \(f(ms(start.duration(to: .now)) / 1000, 2)) s")
        switch outcome {
        case .done: return 0
        case .failed: return 1
        case .stopped: return 130
        }
    }
}

/// One line per Pilot event for the terminal. `tracker` follows the texts the task so far types (`TypedTexts`), which
/// every line shows as their length only, as `--trace` does, wherever it quotes one: a step's done condition or target,
/// a failure reason, a note, the reply, a label.
enum EventText {
    private static func clean(_ text: String, typed: some Collection<String>) -> String {
        SensitiveDataScanner.redact(in: Step.redacting(typed, in: text))
    }

    static func line(_ event: PilotEvent, typed tracker: inout TypedTexts, memories: [String] = []) -> String? {
        tracker.follow(event)
        let redacted: [String] = memories.isEmpty
            ? Array(tracker.texts)
            : Array(tracker.texts) + MemoryStore.redactionTerms(from: memories)
        switch event {
        case .state(let state): return state == .paused ? "paused: you're in control. Press Enter to resume, Esc×2 or Ctrl-C to stop" : "· \(state.rawValue)"
        case .route(let route): return "route \(route.intent.rawValue) p=\(f(route.probability, 2))\(route.app.map { " app=\($0)" } ?? "")"
        case .plan(let plan):
            return "plan: " + plan.steps.enumerated().map { "\($0.offset + 1). \($0.element.redactedSummary(typed: redacted))" }
                .joined(separator: "  ")
        case .step(let index, let step): return "step \(index + 1): \(step.redactedSummary(typed: redacted))"
        case .stepFinished(let index): return "  ✓ step \(index + 1)"
        case .target(let rect, let label): return "  target \(clean(label ?? "", typed: redacted)) \(describe(rect))"
        case .annotation(let rect, let label): return "  ◎ \(clean(label, typed: redacted)) \(describe(rect))"
        case .drawing(let drawing):
            let badge = drawing.stepNumber.map { " #\($0)" } ?? ""
            let caption = drawing.label.map { " \"\(Step.redacted($0))\"" } ?? ""
            return "  ✎ \(drawing.shape.rawValue)\(badge)\(caption) \(describe(drawing.bounds))"
        case .clearDrawings: return "  ✎ clear drawings"
        case .reply(let text): return "» \(clean(text, typed: redacted))"
        case .confirm: return nil
        case .confirmWithdrawn: return "  (review withdrawn)"
        case .timing(let timing):
            if timing.kind == .brain {
                let tag = timing.carriedSession.map { $0 ? " (warm)" : " (cold)" } ?? ""
                return "  brain\(tag): first step \(timing.firstStep.map { f(ms($0)) } ?? "–") ms · end \(timing.turn.map { f(ms($0)) } ?? "–") ms"
            }
            return "  \(timing.kind.rawValue): observe \(f(ms(timing.observe), 1)) ms · jev \(f(ms(timing.reflex))) ms · ground \(f(ms(timing.ground), 1)) ms · act \(f(ms(timing.act), 1)) ms"
        case .usage(let usage): return "jev usage: \(usage.input) in / \(usage.output) out tokens"
        case .brainUsage(let usage):
            return "brain usage: \(usage.inputTokens) in / \(usage.outputTokens) out tokens"
                + (usage.cachedInputTokens > 0 ? " (\(usage.cachedInputTokens) cached)" : "")
        case .rateLimit(let status):
            var parts: [String] = []
            if let primary = status.primary {
                parts.append("\(primary.usedPercent)%" + (primary.windowMinutes.map { " (\($0)m)" } ?? ""))
            }
            if let secondary = status.secondary {
                parts.append("\(secondary.usedPercent)%" + (secondary.windowMinutes.map { " (\($0)m)" } ?? ""))
            }
            if status.limitReached { parts.append("limit reached") }
            return "rate limit (\(status.harness.label)): " + (parts.isEmpty ? "updated" : parts.joined(separator: " · "))
        case .note(let note): return "  (\(clean(note, typed: redacted)))"
        case .reminder(let message): return "  (\(clean(message, typed: redacted)))"
        case .outcome(let outcome):
            switch outcome {
            case .done(let reply): return "DONE" + (reply.map { ": \(clean($0, typed: redacted))" } ?? "")
            case .failed(let message): return "FAILED: \(clean(message, typed: redacted))"
            case .stopped(let message): return "STOPPED: \(clean(message, typed: redacted))"
            }
        case .venue(.foreground): return "venue: in front"
        case .venue(.background(let target)): return "venue: \(target.app.name) in the background (window \(target.windowID))"
        case .agentCursor(let point, let gesture): return "  agent cursor \(gesture.rawValue) at (\(f(point.x)), \(f(point.y)))"
        case .preview: return nil
        case .textStyle(let style): return "  style: \(style.summary)"
        }
    }
}

// MARK: - bench

/// Where a decision's time goes, stage by stage, for the 768 px (glance) and 1024 px (look) frames the Pilot sends:
/// capture rate, JPEG encode, Jev round trip, the Accessibility hit-test and a click. `--samples N` sets the Jev
/// round trips per size (default 10); `--click off` skips the click, which is timed on a pad of the bench's own under
/// the pointer.
enum BenchCommand {
    static func run(_ options: Options) async throws {
        let samples = max(2, options.int("samples", default: 10))
        let services = Services(jevKey: DevKeys.jev, groqKey: DevKeys.groq)
        async let warmed = services.warmUp()
        try await services.eyes.start()
        _ = await warmed
        try await Task.sleep(for: .seconds(3))
        let capture = services.eyes.stats()
        print("capture  \(f(capture.fps, 1)) fps over 3 s, \(capture.framesDropped) dropped")
        for detail in [FrameDetail.glance, .look] {
            let (size, encodes) = try await services.eyes.encodeTimes(detail: detail, count: 30)
            var observe: [Double] = [], jev: [Double] = []
            for _ in 0..<samples {
                let start = ContinuousClock.now
                let observation = try await services.eyes.observe(after: nil, detail: detail)
                let observed = ContinuousClock.now
                _ = try await services.reflexes.verdict(ReflexAsk(doneWhen: "a menu bar is visible at the top of `screen`", screen: true), in: observation)
                observe.append(ms(start.duration(to: observed)))
                jev.append(ms(observed.duration(to: .now)))
            }
            let pixels = detail == .glance ? services.service.effectiveGlancePixels : services.service.effectiveLookPixels
            print("\("\(pixels) px".padding(toLength: 9, withPad: " ", startingAt: 0))\(Int(size.width))×\(Int(size.height))  "
                  + "encode \(spread(encodes, digits: 2)) · observe p50 \(f(percentile(observe, 0.5), 1)) ms · "
                  + "jev \(spread(jev)) over \(samples)")
        }
        var hits: [Double] = []
        for index in 0..<20 {
            let start = ContinuousClock.now
            _ = await services.accessibility.actionableElement(at: CGPoint(x: 400 + index * 10, y: 12))
            hits.append(ms(start.duration(to: .now)))
        }
        print("hit-test \(spread(hits, digits: 2)) over 20 menu-bar points")
        await services.eyes.stop()
        if options.flags["click"] == "off" {
            print("click    skipped (--click off)")
        } else {
            print(await clickTimes(services.hands))
        }
    }

    /// "p50 231 ms p95 298 ms"
    static func spread(_ values: [Double], digits: Int = 0) -> String {
        "p50 \(f(percentile(values, 0.5), digits)) ms p95 \(f(percentile(values, 0.95), digits)) ms"
    }

    /// Ten real clicks, each from button down to button up, on the bench's own pad. Nothing else is ever clicked: the
    /// pad must be the frontmost window at the pointer before each one.
    @MainActor
    static func clickTimes(_ hands: CGEventHands) async -> String {
        guard Permissions.status(.postEvents) == .granted else {
            return "click    skipped: posting clicks needs Accessibility"
        }
        let (shown, reason) = await ClickPad.show()
        guard let pad = shown else { return "click    skipped: \(reason ?? "no pad")" }
        defer { pad.close() }
        var times: [Double] = []
        for _ in 0..<10 {
            if let blocker = pad.blocker {
                return "click    stopped after \(times.count): \(blocker)"
            }
            let start = ContinuousClock.now
            do {
                try await hands.click(at: pad.point)
            } catch {
                return "click    failed: \(error)"
            }
            times.append(ms(start.duration(to: .now)))
            pad.drain()
            try? await Task.sleep(for: .milliseconds(120))
        }
        return "click    \(spread(times, digits: 1)) over 10, button down to up (\(f(ms(hands.clickHold))) ms held)"
    }
}
