import Foundation
import SkycloneCore
import SkycloneMac

/// `superdive listen`: the mic stays open; each committed sentence runs as a task. Partials are shown, never acted on.
enum ListenCommand {
    static func run(_ options: Options) async throws -> Int32 {
        var service = ServiceSettings()
        if let brain = options.flags["brain"].flatMap(HarnessKind.init(rawValue:)) {
            service.brain = brain
            service.brainModel = BrainFactory.defaultModel(for: brain)
        }
        if let model = options.flags["model"] { service.brainModel = model }
        let keys = KeyStore()
        let services = Services(service: service, jevKey: keys.key(.jev))
        let lines = TerminalLines()
        let monitor = TakeoverMonitor()
        let pilot = services.pilot(brain: BrainChoice.make(options.flags["brain"] == "none" ? nil : service),
                                   guardian: TerminalGuard(lines: lines, monitor: monitor))
        let ears: Ears
        if let file = options.flags["audio-file"] {
            // Speech from a file instead of the mic, for checks without speakers (e.g. `say -o cmd.aiff "open calculator"`).
            ears = Ears(microphone: FileAudioSource(url: URL(fileURLWithPath: file)), computer: SystemAudioSource(),
                        listenConfig: ScribeConfig(model: service.scribeModel)) { config in
                ScribeSession(config: config, apiKey: try keys.require(.elevenLabs))
            }
        } else {
            ears = Ears.live(keys: keys, settings: service)
        }

        let start = ContinuousClock.now
        let printer = Task {
            for await event in pilot.events {
                if let text = EventText.line(event) { print("\r+\(f(ms(start.duration(to: .now)) / 1000, 3))  \(text)") }
            }
        }
        await lines.start { _ in if await pilot.isPaused { await pilot.resume() } }
        monitor.onTakeover = { Task { await pilot.pause() } }
        monitor.onDoubleEscape = { Task { await pilot.stop() } }
        signal(SIGINT, SIG_IGN)
        let quit = AsyncStream<Void>.makeStream()
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { quit.continuation.yield() }
        interrupt.resume()

        try await services.eyes.start()
        _ = await services.jev.prewarm()
        if options.flags["takeover"] != "off" { try? monitor.start() }
        let transcript = try await ears.listen(keyterms: await services.apps.appNames())
        print("Listening. Say a command, \"stop\" to stop a task, Ctrl-C to quit.")

        let loop = Task {
            var running: Task<Void, Never>?
            var spokenAt = ContinuousClock.now
            for await event in transcript {
                switch event {
                case .partial(let text):
                    spokenAt = .now
                    print("\r  … \(text)", terminator: "")
                    fflush(stdout)
                case .committed(let text):
                    let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !heard.isEmpty else { continue }
                    let lag = ms(spokenAt.duration(to: .now))
                    print("\r» \(heard)   (commit \(f(lag)) ms after the last partial)")
                    let word = heard.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
                    if ["stop", "cancel", "stop it", "never mind"].contains(word) {
                        await pilot.stop()
                    } else if running != nil, await pilot.isRunning {
                        print("  (busy: say \"stop\" first)")
                    } else {
                        running = Task { _ = await pilot.run(heard) }
                    }
                case .error(_, let message):
                    print("\r  speech error: \(message)")
                case .warning(let message):
                    print("\r  speech: \(message)")
                default:
                    break
                }
            }
        }
        for await _ in quit.stream { break }
        loop.cancel()
        await pilot.stop()
        await ears.stopListening(flush: false)
        monitor.stop()
        await services.eyes.stop()
        printer.cancel()
        return 0
    }
}
