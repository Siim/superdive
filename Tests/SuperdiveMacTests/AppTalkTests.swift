import AppKit
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// Talk, Type and Dictate while a task runs: what they do to it, and what it does after. LiveSessionController is compiled
// in through AppUISharedLiveSessionController.swift.

private struct NoSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct NoNetwork: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
}

private final class NoBrain: Brain {
    func plan(_ request: BrainRequest) async throws -> Plan { throw SuperdiveError.brain("no plans here") }
}

private actor NoMicrophone: AudioCaptureSource {
    func start() async throws -> AudioCapture { throw SuperdiveError.permission("Microphone") }
    func stop() {}
}

@MainActor
@Suite struct TalkDuringATaskTests {
    private func run(_ body: (LiveSessionController, SettingsStore) async throws -> Void) async throws {
        let suite = "superdive.tests.talk.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.app.voiceMode = .pushToTalk
        let controller = LiveSessionController(
            settings: settings, keys: KeyStore(secrets: NoSecrets(), environment: ["JEV_API_KEY": "test-key"], devFiles: []),
            makeBrain: { _ in NoBrain() }, jevTransport: NoNetwork(),
            mlxManager: MLXModelManager(modelsRootURL: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())")),
            warmUpServices: { _ in }, diagnostics: nil, t3CodeTokens: .inMemory(), hiddenApps: HiddenApps(),
            forgetSavedSteps: { _ in }, screenIsLocked: { false },
            ears: Ears(microphone: NoMicrophone(), computer: NoMicrophone()) { _ in throw SuperdiveError.missingKey("ElevenLabs") }, signals: .quiet)
        try await body(controller, settings)
        controller.stop()
        #expect(await Starved.eventually { controller.noTask })
        controller.shutdown()
    }

    /// A task that has only just been asked for: `body` does all it does before the task gets to do anything, and it is
    /// stopped then. (Even let go, it would only clear Superdive's own drawings.)
    private func duringATask(_ body: (LiveSessionController, SettingsStore) -> Void) async throws {
        try await run { controller, settings in
            controller.prewarm()
            controller.submit("clear the drawings")
            let running = controller.taskRunning
            #expect(running)
            body(controller, settings)
            controller.stop()
        }
    }

    /// Everything that is settled at once and isn't about the task, as far as it can be said here without acting on the Mac.
    /// Schedules are in `LaterSessionTests`.
    private nonisolated static let asides = [
        "add Haugas to my words", "Lisa Haugas minu sõnadesse.", "remove Haugas from my words", "Dictate in English.",
        "Dikteeri inglise keeles.", "turn off voice replies", "Lülita häälvastused välja.", "Hide Calculator from Superdive.",
        "Peida Calculator Superdive'i eest", "list T3 threads", "Mida T3 ütles?",
    ]

    @Test(arguments: asides) func aTaskPausedToSpeakGoesOnWhenItWasNotAboutIt(_ sentence: String) async throws {
        for typed in [false, true] {
            try await duringATask { controller, _ in
                controller.pauseToCorrect()
                let waits = controller.taskPaused
                #expect(waits)
                if typed { controller.submit(sentence) } else { controller.runSpoken(.correct(sentence), origin: .pushToTalk) }
                let goesOn = !controller.taskPaused && controller.taskRunning
                #expect(goesOn, "\(sentence)")
                #expect(controller.request == "clear the drawings" && controller.tasksStarted == 1)
            }
        }
    }

    /// What it answered stays on the HUD as the task goes on.
    @Test func theAnswerIsStillThereToRead() async throws {
        try await duringATask { controller, settings in
            controller.pauseToCorrect()
            controller.runSpoken(.correct("add Haugas to my words"), origin: .pushToTalk)
            #expect(controller.notice == "Added “Haugas” to your words." && settings.app.vocabulary.words == ["Haugas"])
        }
    }

    @Test func aTaskPausedForItsOwnSakeStaysPaused() async throws {
        let aside = "add Haugas to my words"
        func isPaused(after reason: @escaping (LiveSessionController) -> Void) async throws -> Bool {
            var paused = false
            try await duringATask { controller, _ in
                reason(controller)
                controller.runSpoken(.correct(aside), origin: .pushToTalk)
                paused = controller.taskPaused
            }
            return paused
        }
        #expect(try await !isPaused { $0.pauseToCorrect() })
        #expect(try await isPaused { $0.pause() }, "Pause pressed")
        #expect(try await isPaused { $0.pauseTask() }, "“wait”")
        #expect(try await isPaused { $0.pause(); $0.pauseToCorrect() }, "paused already as Talk was pressed")
        #expect(try await isPaused { $0.pauseToCorrect(); $0.pauseTask() }, "“wait”, said with Talk")
        #expect(try await isPaused { $0.pauseToCorrect(); $0.setComposing(true) }, "the text field for the correction is open")
        #expect(try await !isPaused { $0.pauseToCorrect(); $0.pauseToCorrect() }, "Talk, nothing said, and Talk again")
        #expect(try await isPaused { controller in
            controller.pauseToCorrect()
            // They went on with their own work meanwhile: the Mac is theirs.
            controller.monitor.escapeOnly = false
            guard let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 700, y: 500),
                                      mouseButton: .left) else { return }
            controller.monitor.handle(type: .leftMouseDown, event: click, now: .now)
        }, "clicked elsewhere")
    }

    /// One the open mic took by itself while the user has the Mac leaves the task to them.
    @Test func aSentenceForAPausedTaskLeavesItPaused() async throws {
        try await duringATask { controller, _ in
            controller.pauseToCorrect()
            controller.runSpoken(.correctPaused("add Haugas to my words"), origin: .openMic)
            let paused = controller.taskPaused
            #expect(paused)
        }
    }

    /// Talk pressed while a T3 Code answer is on its way pauses nothing: there is no run to pause, and the next task must
    /// not start paused for it.
    @Test func aPauseThatHadNothingToPauseIsNotKeptForTheNextTask() async throws {
        try await run { controller, _ in
            controller.prewarm()
            controller.submit("list T3 threads")
            controller.pauseToCorrect()
            #expect(await Starved.eventually { controller.noTask })
            let paused = controller.taskPaused
            #expect(!paused)
        }
    }

    // MARK: Superdive's own shortcuts

    /// Whatever the voice mode and the focus setting, and also once they are changed in Settings.
    @Test func talkTypeAndDictateAreNeverTheUserTakingOver() async throws {
        for mode in VoiceMode.allCases {
            try await run { controller, settings in
                settings.app.voiceMode = mode
                settings.pilot.keepFocus = .off
                // ⌃Space for Talk, as many have it: Space with Control is no shortcut of the others.
                settings.app.talkShortcut = Shortcut(keyCode: 49, modifiers: Shortcut.Modifier.control, key: "Space")
                controller.start(hudFrame: HUDFrameBox())
                let own = LiveSessionController.ownShortcuts(in: settings.app)
                #expect(own.count == 3 && own.first?.modifiers == .maskControl)
                let ignored = controller.monitor.ignoredShortcuts
                #expect(ignored == own, "\(mode)")
                for reviewing in [false, true] {
                    for shortcut in own {
                        var filter = TakeoverFilter()
                        filter.ignoredShortcuts = ignored
                        filter.reviewing = reviewing
                        filter.answerShortcut = controller.monitor.answerShortcut
                        func press(_ flags: CGEventFlags, repeats: Bool, at time: Double) -> TakeoverFilter.Decision {
                            filter.handle(.init(kind: .keyDown(keyCode: shortcut.keyCode, isRepeat: repeats), time: time, flags: flags))
                        }
                        #expect(filter.handle(.init(kind: .flagsChanged, time: 1, flags: shortcut.modifiers)) == .ignore)
                        #expect(press(shortcut.modifiers, repeats: false, at: 1.1) == .ignore)
                        for tick in 0..<20 { #expect(press(shortcut.modifiers, repeats: true, at: 1.5 + Double(tick) * 0.03) == .ignore) }
                        #expect(press([], repeats: true, at: 2.2) == .ignore)
                        #expect(press([], repeats: false, at: 3) == (reviewing ? .leftReview : .takeover), "the key alone is the user's")
                    }
                }
                settings.app.dictateShortcut = Shortcut(keyCode: 3, modifiers: Shortcut.Modifier.control, key: "F")
                #expect(await Starved.eventually { controller.monitor.ignoredShortcuts.last?.keyCode == 3 })
            }
        }
    }
}
