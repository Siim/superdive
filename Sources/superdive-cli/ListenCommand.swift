import Foundation
import SuperdiveCore
import SuperdiveMac

/// `superdive listen`: the mic stays open; each committed sentence runs as a task. Partials are shown, and one that
/// stays the same for 250 ms is planned ahead (`Pilot.prepare`), never acted on.
enum ListenCommand {
    static func run(_ options: Options) async throws -> Int32 {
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
        let keys = KeyStore()
        let services = Services(service: service, jevKey: keys.key(.jev), groqKey: keys.key(.groq), actionSpeed: actionSpeed)
        let lines = TerminalLines()
        let monitor = TakeoverMonitor()
        let diagnostics = DiagnosticLog.shared
        let pilot = services.pilot(brain: BrainChoice.make(options.flags["brain"] == "none" ? nil : service),
                                   guardian: TerminalGuard(lines: lines, monitor: monitor),
                                   diagnostics: diagnostics)
        // The open mic: a local speech gate sends only speech, turn prediction with a 1.15 s silence threshold, and the
        // language given (`--language auto` lets Scribe detect it).
        let language = options.flags["language"].map { $0 == "auto" ? nil : $0 } ?? "en"
        let ears: Ears
        if let file = options.flags["audio-file"] {
            // Speech from a file instead of the mic, for checks without speakers (e.g. `say -o cmd.aiff "open calculator"`),
            // through the same gate.
            ears = Ears.live(keys: keys, settings: service, languageCode: language,
                             microphone: FileAudioSource(url: URL(fileURLWithPath: file)))
        } else {
            ears = Ears.live(keys: keys, settings: service, languageCode: language)
        }

        let start = ContinuousClock.now
        let printer = Task {
            var typed = TypedTexts()
            for await event in pilot.events {
                if let text = EventText.line(event, typed: &typed) { print("\r+\(f(ms(start.duration(to: .now)) / 1000, 3))  \(text)") }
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
        // Nothing acts on a locked Mac: a running task stops at its next event and pauses until Enter.
        let lockWatch = ScreenLockWatch.start {
            // Whoever unlocks starts afresh: the next sentence's Brain hears of no earlier tasks.
            await pilot.forgetRecentTasks()
            guard await pilot.isRunning else { return }
            brake.engage()
            await pilot.pause(cause: .locked)
            print("\r  \(ScreenLock.pausedMessage)")
        }
        signal(SIGINT, SIG_IGN)
        let quit = AsyncStream<Void>.makeStream()
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler {
            brake.stopped()
            quit.continuation.yield()
        }
        interrupt.resume()

        try await services.eyes.start()
        await services.warmUp()
        if options.flags["takeover"] != "off" { try? monitor.start() }
        let transcript = try await ears.listen(keyterms: await services.apps.appNames())
        print("Listening. Say a command, \"stop\" to stop a task, Ctrl-C to quit.")

        let loop = Task {
            var running: Task<Void, Never>?
            var spokenAt = ContinuousClock.now
            // Planning starts on a partial that has stayed the same for 250 ms. Each new text restarts the wait.
            var pending: (text: String, debounce: Task<Void, Never>)?
            for await event in transcript {
                switch event {
                case .partial(let text):
                    spokenAt = .now
                    print("\r  … \(text)", terminator: "")
                    fflush(stdout)
                    guard text != pending?.text else { continue }
                    pending?.debounce.cancel()
                    pending = (text, Task {
                        // A newer partial, a commit or quitting cancels the wait.
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        guard await !pilot.isRunning, !Task.isCancelled else { return }
                        await pilot.prepare(text)
                    })
                case .committed(let text):
                    pending?.debounce.cancel()
                    pending = nil
                    let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !heard.isEmpty else { continue }
                    let lag = ms(spokenAt.duration(to: .now))
                    print("\r» \(heard)   (commit \(f(lag)) ms after the last partial)")
                    let word = heard.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
                    if ["stop", "cancel", "stop it", "never mind"].contains(word) {
                        brake.stopped()
                        await pilot.stop()
                    } else if running != nil, await pilot.isRunning {
                        print("  (busy: say \"stop\" first)")
                    } else if ScreenLock.isLocked() {
                        print("  \(ScreenLock.lockedMessage)")
                    } else {
                        // A takeover during the last task braked it; this one starts free, and is measured on its own.
                        brake.runStarted()
                        running = Task {
                            _ = await pilot.run(heard, origin: .openMic, sessionKind: .cliListen)
                            // For the takeover and stop checks (G2, G3).
                            for line in brake.measurements { print("\r  \(line)") }
                        }
                    }
                case .error(_, let message):
                    print("\r  speech error: \(message)")
                case .warning(let message):
                    print("\r  speech: \(message)")
                default:
                    break
                }
            }
            // Cancelling stops a debounce that is still waiting; one already past its wait may be inside `prepare`, so
            // the loop lets it finish.
            if let debounce = pending?.debounce {
                debounce.cancel()
                await debounce.value
            }
        }
        for await _ in quit.stream { break }
        loop.cancel()
        // Once the loop has ended, no `prepare` is running or can start, so `stop` drops any speculation it stored.
        await loop.value
        await pilot.stop()
        await ears.stopListening(flush: false)
        lockWatch.cancel()
        monitor.stop()
        await services.eyes.stop()
        printer.cancel()
        diagnostics.flushSync()
        return 0
    }
}
