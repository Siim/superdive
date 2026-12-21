import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import SwiftUI
import Synchronization
import Testing
@testable import SuperdiveMac

// Issue #33 (G6 Live Verification Sweep of Parity Features):
// - Deterministic Grammar fast path: 'open Notes' takes < 1.0 s from commit to Notes frontmost (3× live).
// - Option-Shift-Space compose -> type Calculator task -> Return -> AppReturn restores previous app ->
//   task computes 12 × 7 = 84 in real Calculator.app and HUD displays answer card "84" (3× live).
// - Same typed Calculator flow with Microphone permission denied and no ElevenLabs key (3× live).
//
// Run with: `SUPERDIVE_LIVE=1 swift test --filter G6LiveTypingAndGrammarTests`.

// MARK: - Private Test Doubles & Live Helpers

private final class G6MemorySecrets: SecretStore {
    private let items: Mutex<[String: String]>

    init(_ initial: [String: String] = [:]) {
        items = Mutex(initial)
    }

    func read(account: String) throws -> String? {
        items.withLock { $0[account] }
    }

    func write(_ secret: String, account: String) throws {
        items.withLock { $0[account] = secret }
    }

    func delete(account: String) throws {
        _ = items.withLock { $0.removeValue(forKey: account) }
    }
}

private final class G6ZeroCallBrain: Brain {
    private let callCount = Mutex(0)
    var calls: Int { callCount.withLock { $0 } }

    func plan(_ request: BrainRequest) async throws -> Plan {
        callCount.withLock { $0 += 1 }
        throw SuperdiveError.brain("Grammar fast path must never invoke the Brain (got: \(request.task))")
    }
}

private final class G6ZeroCallReflexes: Reflexes {
    private let callCount = Mutex(0)
    var calls: Int { callCount.withLock { $0 } }

    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        callCount.withLock { $0 += 1 }
        throw SuperdiveError.refused("Grammar fast path must never invoke Reflexes.verdict")
    }

    func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        callCount.withLock { $0 += 1 }
        throw SuperdiveError.refused("Grammar fast path must never invoke Reflexes.pick")
    }

    func route(_ request: String, apps: [String]) async throws -> Route {
        callCount.withLock { $0 += 1 }
        throw SuperdiveError.refused("Grammar fast path must never invoke Reflexes.route")
    }

    func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
        callCount.withLock { $0 += 1 }
        throw SuperdiveError.refused("Grammar fast path must never invoke Reflexes.followUp")
    }
}

private final class G6ZeroObserveEyes: Eyes {
    private struct Counts {
        var observe = 0
        var crop = 0
        var settle = 0
    }

    private let counts = Mutex(Counts())

    var observeCalls: Int { counts.withLock { $0.observe } }
    var cropCalls: Int { counts.withLock { $0.crop } }
    var settleCalls: Int { counts.withLock { $0.settle } }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        counts.withLock { $0.observe += 1 }
        throw SuperdiveError.refused("Grammar open_app must never capture a frame")
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        counts.withLock { $0.settle += 1 }
    }

    func crop(_ region: CGRect) async throws -> Frame {
        counts.withLock { $0.crop += 1 }
        throw SuperdiveError.refused("Grammar open_app must never crop a frame")
    }

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        false
    }
}

private final class G6SpyActionGuard: ActionGuard {
    private let count = Mutex(0)
    var confirmCalls: Int { count.withLock { $0 } }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        count.withLock { $0 += 1 }
        return true
    }
}

private final class G6SpyHTTPTransport: HTTPTransport {
    private let seen = Mutex<[URLRequest]>([])
    var requests: [URLRequest] { seen.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        seen.withLock { $0.append(request) }
        throw URLError(.cannotConnectToHost)
    }
}

private final class G6SpyTTSTransport: TTSStreamTransport {
    private let seen = Mutex<[URLRequest]>([])
    var requests: [URLRequest] { seen.withLock { $0 } }

    func stream(_ request: URLRequest) async throws -> TTSResponseStream {
        seen.withLock { $0.append(request) }
        throw URLError(.cannotConnectToHost)
    }
}

private final class G6DeniedMicrophoneSource: AudioCaptureSource {
    private let starts = Mutex(0)
    var startCalls: Int { starts.withLock { $0 } }

    func start() async throws -> AudioCapture {
        starts.withLock { $0 += 1 }
        throw SuperdiveError.permission("Microphone")
    }

    func stop() async {}
}

/// Non-activating compose panel mirroring `HUDPanel` so `CommandField` / `GrowingTextField` can take key status and
/// exercise `HUDModel.beginTyping` / `HUDModel.endTyping` without activating the test host process.
private final class G6ComposePanel: NSPanel {
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class G6ComposeReturnState {
    var previousApp: NSRunningApplication?
    var restoredPID: pid_t?
    var restoreCount = 0
}

/// Reads real `Calculator.app` display text and keypad mode through `LiveAXReader` on a dedicated serial queue.
private enum G6CalculatorAX {
    struct Snapshot: Sendable {
        var pid: pid_t
        var buttonCount: Int
        var isRPN: Bool
        var staticTexts: [String]
    }

    static let bundleID = "com.apple.calculator"
    private static let queue = DispatchQueue(label: "com.superdive.tests.g6.calculator.ax", qos: .userInitiated)

    static func readSnapshot(reader: any AXReader = LiveAXReader()) async -> Snapshot? {
        guard let pid = await MainActor.run(body: {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        }) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: readOnQueue(pid: pid, reader: reader))
            }
        }
    }

    private static func readOnQueue(pid: pid_t, reader: any AXReader) -> Snapshot {
        let appElement = reader.application(pid)
        let window = AX.element(reader.attribute(appElement, AX.focusedWindow))
            ?? AX.element(reader.attribute(appElement, AX.mainWindow))
            ?? (reader.attribute(appElement, AX.windows) as? [AnyObject])?.compactMap(AX.element).first
        let root = window ?? appElement

        var frontier: [AXUIElement] = [root]
        var index = 0
        var buttonCount = 0
        var isRPN = false
        var staticTexts: [String] = []

        while index < frontier.count, index < 400 {
            let node = frontier[index]
            index += 1
            let values = reader.values(node, [AX.role, AX.value, AX.title, AX.description, AX.identifier])
            guard values.count >= 5 else { continue }
            let role = values[0] as? String ?? ""
            if role == "AXMenuBar" || role == "AXExtrasMenuBar" { continue }
            if role == "AXButton" {
                buttonCount += 1
                let title = values[2] as? String
                let desc = values[3] as? String
                let ident = values[4] as? String
                if ident == "Enter" || title == "Enter" || desc == "Enter" {
                    isRPN = true
                }
                continue
            }
            if role == "AXStaticText" {
                if let raw = axString(values[1]) ?? (values[2] as? String) {
                    let cleaned = stripIgnorable(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { staticTexts.append(cleaned) }
                }
            }
            frontier.append(contentsOf: reader.children(node, limit: 60))
        }

        return Snapshot(pid: pid, buttonCount: buttonCount, isRPN: isRPN, staticTexts: staticTexts)
    }

    static func waitForReady(
        reader: any AXReader = LiveAXReader(),
        timeout: Duration = .milliseconds(1500)
    ) async -> Snapshot? {
        let deadline = ContinuousClock.now + timeout
        var latest: Snapshot?
        while ContinuousClock.now < deadline {
            if let snapshot = await readSnapshot(reader: reader) {
                latest = snapshot
                if snapshot.buttonCount > 0 || !snapshot.staticTexts.isEmpty {
                    return snapshot
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return latest
    }

    static func waitForResult(
        _ expected: String,
        reader: any AXReader = LiveAXReader(),
        timeout: Duration = .milliseconds(1200)
    ) async -> (result: String?, rawTexts: [String]) {
        let deadline = ContinuousClock.now + timeout
        var latestResult: String?
        var latestTexts: [String] = []
        while ContinuousClock.now < deadline {
            if let snapshot = await readSnapshot(reader: reader) {
                latestTexts = snapshot.staticTexts
                latestResult = extractNumericResult(from: snapshot.staticTexts)
                if latestResult == expected {
                    return (latestResult, latestTexts)
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return (latestResult, latestTexts)
    }

    static func extractNumericResult(from texts: [String]) -> String? {
        var numbers: [String] = []
        for raw in texts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Skip expression tape lines such as "12×7" or "12 * 7 =".
            if trimmed.contains(where: { "×*+÷/=".contains($0) }) { continue }
            let compact = trimmed
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\u{00A0}", with: "")
                .replacingOccurrences(of: "\u{2212}", with: "-")
            var body = compact
            if body.hasPrefix("-") { body.removeFirst() }
            guard !body.isEmpty,
                  body.allSatisfy({ ($0 >= "0" && $0 <= "9") || $0 == "." || $0 == "," }) else {
                continue
            }
            numbers.append(compact)
        }
        // Prefer the last non-zero display reading (handles RPN stack registers showing 0 alongside 84).
        if let nonZero = numbers.last(where: { $0 != "0" && $0 != "0.0" && $0 != "0,0" }) {
            return nonZero
        }
        return numbers.last
    }

    private static func axString(_ value: AnyObject?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func stripIgnorable(_ text: String) -> String {
        String(text.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
    }
}

/// Deterministic multi-turn Brain driving real `Calculator.app` through `Pilot` + `CGEventHands` and reading the live
/// calculated display back through `LiveAXReader` into the HUD's answer card (never hardcoding the reply).
private final class G6CalculatorLiveBrain: Brain {
    private let reader: any AXReader
    private let turnsStorage = Mutex(0)

    init(reader: any AXReader = LiveAXReader()) {
        self.reader = reader
    }

    var totalTurns: Int { turnsStorage.withLock { $0 } }

    func plan(_ request: BrainRequest) async throws -> Plan {
        turnsStorage.withLock { $0 += 1 }
        let openedCalculator = request.history.contains { $0.text.contains("Open Calculator") }
        if !openedCalculator {
            return Plan(steps: [Step(kind: .openApp, app: "Calculator")], more: true)
        }

        let typedFormula = request.history.contains { $0.text.hasPrefix("Done: Type ") }
        if !typedFormula {
            let snapshot = await G6CalculatorAX.waitForReady(reader: reader)
            let isRPN = snapshot?.isRPN ?? false
            // Uses `slowTypingApps = ["com.apple.calculator"]` (20 ms per character) + layout-independent Unicode
            // typing for `*` and hardware Return so both Basic/Scientific and RPN modes compute 12 × 7 live.
            return Plan(
                steps: [
                    Step(kind: .key, keys: "escape"),
                    Step(kind: .key, keys: "escape"),
                    Step(kind: .type, text: isRPN ? "12\n7*" : "12*7\n"),
                ],
                more: true
            )
        }

        let read = await G6CalculatorAX.waitForResult("84", reader: reader, timeout: .milliseconds(1000))
        if let result = read.result, result == "84" {
            return Plan(reply: result, steps: [], more: false)
        }

        // Fallback if Calculator ignored Unicode `*`: click the live Multiply button via Tier 0 AX label grounding.
        let clickedFallback = request.history.contains { $0.text.hasPrefix("Done: Click ") }
        if !clickedFallback,
           let displayFrame = request.observation?.frame.displayFrame,
           displayFrame.width > 0, displayFrame.height > 0 {
            let summary = await AXAccessibility.shared.summary(limit: 120)
            let isRPN = summary.contains { $0.role == "AXButton" && $0.label == "Enter" }
            if let times = summary.first(where: {
                $0.role == "AXButton" && ["×", "Multiply", "multiply"].contains($0.label ?? "")
            }), let timesLabel = times.label {
                let fx = min(max(Double((times.frame.midX - displayFrame.minX) / displayFrame.width), 0.01), 0.99)
                let fy = min(max(Double((times.frame.midY - displayFrame.minY) / displayFrame.height), 0.01), 0.99)
                let multiplyClick = Step(kind: .click, target: timesLabel, at: [fx, fy])
                let steps: [Step] = isRPN
                    ? [
                        Step(kind: .key, keys: "escape"),
                        Step(kind: .key, keys: "escape"),
                        Step(kind: .key, keys: "1"),
                        Step(kind: .key, keys: "2"),
                        Step(kind: .key, keys: "return"),
                        Step(kind: .key, keys: "7"),
                        multiplyClick,
                    ]
                    : [
                        Step(kind: .key, keys: "escape"),
                        Step(kind: .key, keys: "escape"),
                        Step(kind: .key, keys: "1"),
                        Step(kind: .key, keys: "2"),
                        multiplyClick,
                        Step(kind: .key, keys: "7"),
                        Step(kind: .key, keys: "return"),
                    ]
                return Plan(steps: steps, more: true)
            }
        }

        let finalRead = await G6CalculatorAX.waitForResult("84", reader: reader, timeout: .milliseconds(800))
        let answer = finalRead.result ?? finalRead.rawTexts.joined(separator: " | ")
        return Plan(reply: answer.isEmpty ? "unreadable" : answer, steps: [], more: false)
    }
}

// MARK: - Live Suite (G6)

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct G6LiveTypingAndGrammarTests {
    private static let notesBundleID = "com.apple.Notes"
    private static let finderBundleID = "com.apple.finder"
    private static let calculatorBundleID = "com.apple.calculator"
    private static let calculatorTask = "open Calculator and compute 12 times 7"

    // MARK: 1. Grammar 'open Notes' < 1.0 s (3 runs)

    @MainActor @Test func g6_openNotesViaGrammarUnderOneSecondThreeRuns() async throws {
        _ = NSApplication.shared
        let blocker = CheckEnvironment.screenBlocker()
        #expect(blocker == nil, "Live checks require an unlocked screen (blocker: \(blocker ?? "none"))")
        #expect(AXIsProcessTrusted(), "Live checks require Accessibility permission")
        guard blocker == nil, AXIsProcessTrusted() else { return }

        let ax = AXAccessibility()
        let hands = CGEventHands(accessibility: ax, apps: InstalledApps.shared, actionSpeed: .fast)
        let originalApp = NSWorkspace.shared.frontmostApplication
        let notesWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.notesBundleID).isEmpty
        defer {
            if !notesWasRunning {
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: Self.notesBundleID) {
                    app.terminate()
                }
            }
            if let originalApp, !originalApp.isTerminated {
                originalApp.activate()
            }
        }

        // Warm InstalledApps and ensure Notes finishes cold startup before timing Grammar runs.
        if !notesWasRunning {
            try await hands.perform(.openApp("Notes"))
            _ = await Self.waitForFrontmost(bundleID: Self.notesBundleID, timeout: .seconds(2))
            try await Task.sleep(for: .milliseconds(800))
        }
        let appNames = await InstalledApps.shared.appNames()
        #expect(
            Grammar.parse("open Notes", apps: appNames) == .openApp("Notes"),
            "Grammar must resolve 'open Notes' deterministically without Router or Brain"
        )

        let brain = G6ZeroCallBrain()
        let reflexes = G6ZeroCallReflexes()
        let eyes = G6ZeroObserveEyes()
        let guardian = G6SpyActionGuard()
        let pilot = Pilot(
            ports: PilotPorts(
                eyes: eyes,
                accessibility: ax,
                reflexes: reflexes,
                brain: brain,
                hands: hands,
                guardian: guardian,
                apps: InstalledApps.shared
            ),
            settings: PilotSettings()
        )

        for run in 1...3 {
            try await Self.activateFinder(ax: ax)
            try await Task.sleep(for: .milliseconds(80))
            let beforeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            try #require(beforeBundleID != Self.notesBundleID, "Notes must not already be frontmost before run \(run)")

            let started = ContinuousClock.now
            let outcome = await pilot.run("open Notes", origin: .typed)
            let frontReached = await Self.waitForFrontmost(bundleID: Self.notesBundleID, timeout: .milliseconds(500))
            let elapsed = started.duration(to: .now)
            let elapsedMs = elapsed.milliseconds
            let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"

            print(String(format: "[G6:grammar-open-notes] run %d/3 %.1f ms (frontmost=%@)", run, elapsedMs, frontBundleID))

            #expect(outcome == .done(nil), "run \(run): expected .done(nil), got \(outcome)")
            #expect(frontReached, "run \(run): Notes did not become frontmost (frontmost=\(frontBundleID))")
            #expect(frontBundleID == Self.notesBundleID)
            #expect(await ax.frontmostApp()?.bundleID == Self.notesBundleID)
            #expect(elapsed < .seconds(1), "run \(run): 'open Notes' via Grammar took \(String(format: "%.1f", elapsedMs)) ms (must be < 1000 ms)")
            #expect(brain.calls == 0, "run \(run): Grammar path must make zero Brain calls")
            #expect(reflexes.calls == 0, "run \(run): Grammar path must make zero Reflexes calls")
            #expect(eyes.observeCalls == 0, "run \(run): Grammar open_app must make zero Eyes.observe calls")
            #expect(eyes.cropCalls == 0, "run \(run): Grammar open_app must make zero Eyes.crop calls")
            #expect(guardian.confirmCalls == 0, "run \(run): Grammar open_app must make zero Guard confirmations")
        }

        if let originalApp, !originalApp.isTerminated {
            await Self.activate(app: originalApp, ax: ax)
        }
    }

    // MARK: 2. Option-Shift-Space compose -> Calculator 12 × 7 -> AppReturn + answer card "84" (3 runs)

    @MainActor @Test func g6_optionShiftSpaceComposeCalculatorTaskRestoresPreviousAppThreeRuns() async throws {
        let secrets = G6MemorySecrets([KeyKind.jev.account: "jev-test-g6-compose-calculator"])
        let keys = KeyStore(secrets: secrets, environment: [:], devFiles: [])
        try await runComposeCalculatorFlow(
            logTag: "G6:compose-calculator",
            keyStore: keys,
            noMicNoElevenLabsDetails: false
        )
    }

    // MARK: 3. Same typed Calculator flow with Microphone permission denied & no ElevenLabs key (3 runs)

    @MainActor @Test func g6_typedCalculatorTaskWithNoMicAndNoElevenLabsKeyThreeRuns() async throws {
        // Isolated KeyStore + KeyCenter with NO ElevenLabs key (never reads Keychain, env, or dev.env).
        let secrets = G6MemorySecrets([KeyKind.jev.account: "jev-test-g6-no-mic-no-elevenlabs"])
        let keys = KeyStore(secrets: secrets, environment: [:], devFiles: [])
        let keyCenter = KeyCenter(store: keys)

        #expect(keys.key(.elevenLabs) == nil)
        #expect(keys.resolve(.elevenLabs) == nil)
        #expect(keyCenter.entry(.elevenLabs).masked == nil)
        #expect(keyCenter.hasRequiredKeys, "Jev key alone satisfies required keys; ElevenLabs is optional")
        #expect(!KeyKind.elevenLabs.isRequired)

        // Verify Microphone permission is optional and typing stays ready even when Microphone is `.denied`.
        #expect(!Permission.microphone.isRequired)
        let deniedMicStatuses: [Permission: PermissionStatus] = [
            .screenRecording: .granted,
            .accessibility: .granted,
            .inputMonitoring: .granted,
            .microphone: .denied,
        ]
        #expect(
            Permission.setupRows.filter(\.isRequired).allSatisfy { deniedMicStatuses[$0] == .granted },
            "Required permissions for typed tasks must remain satisfied when Microphone is denied"
        )

        // Verify an isolated Listener + Ears backed by a denied microphone and no ElevenLabs key refuses voice cleanly
        // without opening the mic, while typing never touches either.
        let checkSuite = "superdive.tests.g6.nomic.check.\(UUID().uuidString)"
        let checkDefaults = try #require(UserDefaults(suiteName: checkSuite))
        defer { checkDefaults.removePersistentDomain(forName: checkSuite) }
        let checkTempDir = FileManager.default.temporaryDirectory
            .appending(path: "superdive-g6-nomic-check-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: checkTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: checkTempDir) }

        let checkSettings = SettingsStore(
            defaults: checkDefaults,
            memoryStore: MemoryStore(fileURL: checkTempDir.appending(path: "memory.json"))
        )
        let deniedMic = G6DeniedMicrophoneSource()
        let deniedEars = Ears(
            microphone: deniedMic,
            computer: deniedMic,
            makeSession: { _ in throw SuperdiveError.missingKey("ElevenLabs") }
        )
        let listener = Listener(
            ears: deniedEars,
            keys: keys,
            settings: checkSettings,
            localModels: LocalSpeechModelManager(root: checkTempDir)
        )
        #expect(listener.start() == .missingKey)
        #expect(deniedMic.startCalls == 0)
        #expect(VoiceProblem(SuperdiveError.permission("Microphone")).needsSetup)

        try await runComposeCalculatorFlow(
            logTag: "G6:compose-no-mic-no-key",
            keyStore: keys,
            noMicNoElevenLabsDetails: true
        )
        #expect(deniedMic.startCalls == 0)
    }

    // MARK: - Shared Compose + AppReturn + Live Calculator Runner

    @MainActor
    private func runComposeCalculatorFlow(
        logTag: String,
        keyStore: KeyStore,
        noMicNoElevenLabsDetails: Bool
    ) async throws {
        _ = NSApplication.shared

        let blocker = CheckEnvironment.screenBlocker()
        #expect(blocker == nil, "Live checks require an unlocked screen (blocker: \(blocker ?? "none"))")
        #expect(AXIsProcessTrusted(), "Live checks require Accessibility permission")
        #expect(Permissions.status(.screenRecording) == .granted, "Live session checks require Screen Recording permission")
        #expect(Permissions.status(.inputMonitoring) == .granted, "Live session checks require Input Monitoring permission")
        guard blocker == nil,
              AXIsProcessTrusted(),
              Permissions.status(.screenRecording) == .granted,
              Permissions.status(.inputMonitoring) == .granted else {
            return
        }

        // Verify Option-Shift-Space default compose shortcut contract.
        #expect(Shortcut.type == Shortcut(
            keyCode: Shortcut.spaceKeyCode,
            modifiers: Shortcut.Modifier.option | Shortcut.Modifier.shift,
            key: "Space"
        ))
        #expect(Shortcut.type.display == "⌥⇧Space")
        #expect(Shortcut.type.spoken == "Option Shift Space")

        let ax = AXAccessibility()
        let reader = LiveAXReader()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let originalApp = NSWorkspace.shared.frontmostApplication
        let calculatorWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.calculatorBundleID).isEmpty

        let suiteName = "superdive.tests.g6.compose.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "superdive-g6-compose-\(UUID().uuidString)", directoryHint: .isDirectory)
        let mlxDir = tempDir.appending(path: "mlx", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mlxDir, withIntermediateDirectories: true)

        let settings = SettingsStore(
            defaults: defaults,
            memoryStore: MemoryStore(fileURL: tempDir.appending(path: "memory.json"))
        )
        settings.service.localVision.backend = .jev
        settings.service.localVision.fastPlannerEnabled = false
        settings.service.localVision.visionOCREnabled = true
        settings.app.actionSpeed = .fast
        settings.app.voiceReply.enabled = false
        settings.app.listenToComputerAudio = false
        settings.pilot.backgroundModeEnabled = false
        settings.pilot.slowTypingApps = [Self.calculatorBundleID]
        #expect(settings.app.typeShortcut == .type)

        let brain = G6CalculatorLiveBrain(reader: reader)
        let spyHTTP = G6SpyHTTPTransport()
        let spyTTS = G6SpyTTSTransport()
        let speaker = ElevenLabsSpeaker(transport: spyTTS)

        let controller = LiveSessionController(
            settings: settings,
            keys: keyStore,
            makeBrain: { _ in brain },
            jevTransport: spyHTTP,
            mlxManager: MLXModelManager(modelsRootURL: mlxDir),
            warmUpServices: { _ in },
            diagnostics: nil,
            speaker: speaker
        )
        let hud = HUDModel(session: controller, settings: settings)
        hud.autoHides = false
        controller.hud = hud

        var needsSetupCalls = 0
        controller.onNeedsSetup = { needsSetupCalls += 1 }

        let frameBox = HUDFrameBox()
        controller.start(hudFrame: frameBox)

        let events = controller.events
        let eventsTask = Task { @MainActor in
            for await event in events {
                hud.apply(event)
            }
        }

        // Real borderless non-activating compose panel + CommandField / GrowingTextField wired into HUDModel.
        let panel = G6ComposePanel(
            contentRect: NSRect(x: 0, y: 0, width: HUDMetrics.stripWidth, height: HUDMetrics.stripHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isReleasedWhenClosed = false

        let command = CommandField(
            text: Binding(get: { hud.draft }, set: { hud.draft = $0 }),
            placeholder: "What should I do?",
            accessibilityLabel: "Request",
            focusToken: 0,
            onSubmit: { hud.submitDraft() },
            onCancel: { _ = hud.escapeComposing() },
            onActivity: { hud.disarmEscape() }
        )
        let coordinator = command.makeCoordinator()
        let field = GrowingTextField()
        field.delegate = coordinator
        panel.contentView?.addSubview(field)

        let composeState = G6ComposeReturnState()

        hud.beginTyping = { [weak panel, weak frameBox] in
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID {
                composeState.previousApp = front
            }
            frameBox?.setFocused(true)
            panel?.allowsKey = true
            _ = panel?.makeFirstResponder(field)
        }
        hud.endTyping = { [weak panel, weak frameBox] restore in
            panel?.allowsKey = false
            panel?.makeFirstResponder(nil)
            panel?.orderOut(nil)
            frameBox?.setFocused(false)
            guard let app = composeState.previousApp else { return }
            composeState.previousApp = nil
            guard restore, !app.isTerminated else { return }
            app.activate()
            let deadline = ContinuousClock.now + .seconds(1)
            while ContinuousClock.now < deadline {
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if AppReturn.inFront(
                    target: app.processIdentifier,
                    targetQuit: app.isTerminated,
                    front: frontPID,
                    own: ownPID
                ), panel?.isKeyWindow != true {
                    break
                }
                if frontPID != app.processIdentifier {
                    await ax.raise(pid: app.processIdentifier)
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            composeState.restoredPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            composeState.restoreCount += 1
        }

        defer {
            eventsTask.cancel()
            hud.beginTyping = {}
            hud.endTyping = { _ in }
            controller.shutdown()
            panel.orderOut(nil)
            panel.close()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
            if !calculatorWasRunning {
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: Self.calculatorBundleID) {
                    app.terminate()
                }
            }
            if let originalApp, !originalApp.isTerminated {
                originalApp.activate()
            }
        }

        for run in 1...3 {
            // Make Finder the previous frontmost app before opening Option-Shift-Space compose.
            let finder = try await Self.activateFinder(ax: ax)
            try await Task.sleep(for: .milliseconds(80))
            let beforeFront = try #require(NSWorkspace.shared.frontmostApplication)
            #expect(beforeFront.bundleIdentifier == Self.finderBundleID, "run \(run): Finder must be frontmost before compose")

            // Verify AppReturn contract: own process frontmost is never ready; previous app frontmost is ready.
            #expect(!AppReturn.inFront(target: finder.processIdentifier, front: ownPID, own: ownPID))
            #expect(!AppReturn.inFront(target: nil, front: ownPID, own: ownPID))
            #expect(AppReturn.inFront(target: finder.processIdentifier, front: beforeFront.processIdentifier, own: ownPID))

            let runStart = ContinuousClock.now

            // Trigger Option-Shift-Space compose flow (matching AppModel.type()).
            controller.prewarm()
            hud.beginComposing()
            #expect(hud.isComposing, "run \(run): HUD should enter composing")
            #expect(hud.phase == .composing, "run \(run): HUD phase should be .composing")
            #expect(composeState.previousApp?.processIdentifier == finder.processIdentifier)
            #expect(frameBox.isFocused)

            // Enter the Calculator task into CommandField / GrowingTextField and submit with Return.
            #expect(panel.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView, "run \(run): expected active NSTextView field editor")
            field.stringValue = Self.calculatorTask
            editor.string = Self.calculatorTask
            hud.draft = Self.calculatorTask

            let handledReturn = coordinator.control(
                field,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
            #expect(handledReturn, "run \(run): CommandField must handle Return to submit")
            #expect(!hud.isComposing, "run \(run): composing must close on Return")
            #expect(hud.draft.isEmpty, "run \(run): draft must clear on submit")
            #expect(hud.phase == .planning, "run \(run): HUD should transition smoothly to .planning")

            // Wait for endTyping AppReturn restoration + live Calculator task execution + final HUD events.
            let completed = await Self.waitUntil(timeout: .seconds(25)) {
                controller.tasksStarted == run
                    && !controller.hasTask
                    && (hud.phase == .done || hud.phase == .failed || hud.phase == .stopped)
            }
            let elapsedMs = runStart.duration(to: .now).milliseconds

            if noMicNoElevenLabsDetails {
                print(String(
                    format: "[%@] run %d/3 %.1f ms (mic=denied, elevenLabs=nil, restored=Finder, reply=%@)",
                    logTag, run, elapsedMs, hud.reply ?? "nil"
                ))
            } else {
                print(String(
                    format: "[%@] run %d/3 %.1f ms (restored=Finder, reply=%@)",
                    logTag, run, elapsedMs, hud.reply ?? "nil"
                ))
            }

            #expect(completed, "run \(run): task timed out (phase=\(hud.phase), hasTask=\(controller.hasTask), outcome=\(hud.outcomeText))")
            #expect(composeState.restoreCount == run, "run \(run): endTyping must restore the previous app")
            #expect(composeState.restoredPID == finder.processIdentifier, "run \(run): AppReturn must restore Finder before task runs")
            #expect(
                AppReturn.inFront(target: finder.processIdentifier, front: composeState.restoredPID, own: ownPID),
                "run \(run): restored app must satisfy AppReturn.inFront"
            )
            #expect(hud.phase == .done, "run \(run): expected .done, got \(hud.phase) (\(hud.outcomeText))")
            #expect(hud.card == .answer, "run \(run): expected HUD answer card")
            #expect(hud.reply == "84", "run \(run): expected answer card '84', got '\(hud.reply ?? "nil")'")
            #expect(hud.outcome == .done("84"), "run \(run): expected outcome .done(\"84\"), got \(String(describing: hud.outcome))")
            #expect(hud.stripText == "Answer")

            // Confirm live Calculator display via LiveAXReader matches the HUD answer card.
            let liveDisplay = await G6CalculatorAX.waitForResult("84", reader: reader, timeout: .milliseconds(500))
            #expect(
                liveDisplay.result == "84",
                "run \(run): expected live Calculator display '84' via LiveAXReader, saw \(liveDisplay.rawTexts)"
            )

            // Confirm neither voice/microphone nor ElevenLabs TTS/Scribe was touched.
            #expect(!controller.micLive, "run \(run): typed task must never open the microphone")
            #expect(!controller.micStreaming, "run \(run): typed task must never stream to Scribe")
            #expect(controller.scribeSeconds == 0, "run \(run): typed task must transmit zero Scribe audio")
            #expect(!controller.isSpeakingReply && !hud.isSpeakingReply)
            #expect(spyTTS.requests.isEmpty, "run \(run): typed task must make zero ElevenLabs TTS requests")
            #expect(spyHTTP.requests.isEmpty, "run \(run): deterministic Calculator task must make zero cloud Jev HTTP requests")
            #expect(needsSetupCalls == 0, "run \(run): typed task must never block on Setup")
        }

        if let originalApp, !originalApp.isTerminated {
            await Self.activate(app: originalApp, ax: ax)
        }
    }

    // MARK: - App Activation & Polling Helpers

    @MainActor
    @discardableResult
    private static func activateFinder(ax: AXAccessibility) async throws -> NSRunningApplication {
        let finder = try #require(
            NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID).first,
            "Finder must be running"
        )
        await activate(app: finder, ax: ax)
        let reached = await waitForFrontmost(bundleID: finderBundleID, timeout: .seconds(2))
        try #require(reached, "Failed to bring Finder to front (frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"))")
        return finder
    }

    @MainActor
    private static func activate(app: NSRunningApplication, ax: AXAccessibility) async {
        app.activate()
        let deadline = ContinuousClock.now + .milliseconds(300)
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                return
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            await ax.raise(pid: app.processIdentifier)
            app.activate()
        }
    }

    @MainActor
    private static func waitForFrontmost(bundleID: String, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    @MainActor
    private static func waitUntil(timeout: Duration, condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }
}
