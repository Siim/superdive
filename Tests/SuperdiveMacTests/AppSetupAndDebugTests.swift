import AppKit
import Foundation
import SuperdiveCore
import SuperdiveMac
import Synchronization
import Testing

// Setup's key path (KeyCenter, compiled in through AppUISharedKeyCenter.swift), its first task, and the debug strip's
// stats. KeyCenter's tests use a Keychain service of their own, so the user's real items are never read or touched.

/// Answers every key test with `status`, and remembers the requests.
private final class Endpoint: KeyTestTransport {
    private let requests = Mutex<[URLRequest]>([])
    private let status: Int

    init(status: Int) {
        self.status = status
    }

    var seen: [URLRequest] { requests.withLock { $0 } }

    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data("{}".utf8), response)
    }
}

@MainActor
@Suite(.serialized) struct AppSetupKeyTests {
    let service = "com.haugas.superdive.tests.\(UUID().uuidString)"
    let key = "jev-test-0123456789abcdef"

    /// The CLI's lookup (`KeyStore()`), pointed at this test's service and blind to the environment and dev files.
    var cli: KeyStore { KeyStore(secrets: KeychainSecretStore(service: service), environment: [:], devFiles: []) }

    fileprivate func setup(_ endpoint: Endpoint) -> KeyCenter {
        KeyCenter(store: KeyStore(secrets: KeychainSecretStore(service: service), environment: [:], devFiles: [],
                                  transport: endpoint))
    }

    func removeTestItems() {
        for kind in KeyKind.allCases { try? KeychainSecretStore(service: service).delete(account: kind.account) }
    }

    /// Waits for the key test Setup starts after a save.
    func tested(_ keys: KeyCenter, _ kind: KeyKind) async -> KeyCenter.Entry {
        for _ in 0..<400 {
            guard keys.entry(kind).isTesting else { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return keys.entry(kind)
    }

    @Test func aKeyPastedInSetupIsTheKeyTheCLIUses() async {
        defer { removeTestItems() }
        let endpoint = Endpoint(status: 200)
        let keys = setup(endpoint)

        keys.save("  \(key)\n", for: .jev)

        #expect(cli.key(.jev) == key)
        #expect(cli.resolve(.jev)?.source == .keychain)
        #expect(cli.key(.elevenLabs) == nil)
        #expect(keys.hasRequiredKeys)
        #expect(keys.entry(.jev).masked == "••••••••cdef")
        // Saving tests the key against Jev's real endpoint at once.
        let entry = await tested(keys, .jev)
        #expect(entry.verified)
        #expect(entry.message == "Jev key works.")
        #expect(endpoint.seen.map(\.url?.absoluteString) == ["https://api.typesafe.ai/v1/models"])
        #expect(endpoint.seen.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
    }

    @Test func anElevenLabsKeyIsTestedAgainstElevenLabs() async {
        defer { removeTestItems() }
        let endpoint = Endpoint(status: 200)
        let keys = setup(endpoint)

        keys.save(key, for: .elevenLabs)

        #expect(cli.key(.elevenLabs) == key)
        let entry = await tested(keys, .elevenLabs)
        #expect(entry.verified)
        #expect(endpoint.seen.map(\.url?.absoluteString) == ["https://api.elevenlabs.io/v1/models"])
        #expect(endpoint.seen.first?.value(forHTTPHeaderField: "xi-api-key") == key)
        // ElevenLabs is for voice only: the Jev key is still what Setup needs.
        #expect(!keys.hasRequiredKeys)
    }

    @Test func aRejectedKeyStaysSavedAndSaysWhy() async {
        defer { removeTestItems() }
        let keys = setup(Endpoint(status: 401))

        keys.save(key, for: .jev)

        let entry = await tested(keys, .jev)
        #expect(!entry.verified)
        #expect(entry.isError)
        #expect(entry.message == "Jev rejected this key. Copy it again from your Jev account.")
        #expect(cli.key(.jev) == key)
    }

    @Test func textThatIsNotAKeyIsNeverSaved() async {
        defer { removeTestItems() }
        let endpoint = Endpoint(status: 200)
        let keys = setup(endpoint)

        keys.save("copy the key from your dashboard", for: .jev)

        #expect(cli.key(.jev) == nil)
        #expect(keys.entry(.jev).isError)
        #expect(keys.entry(.jev).message == KeyFormatError.spaces.description)
        #expect(endpoint.seen.isEmpty)
    }

    @Test func setupNeverShowsTheKey() async {
        defer { removeTestItems() }
        let keys = setup(Endpoint(status: 200))

        keys.save(key, for: .jev)
        let entry = await tested(keys, .jev)

        for text in [entry.masked, entry.message, String(describing: entry)].compactMap(\.self) {
            #expect(!text.contains(key))
            #expect(!text.contains(String(key.prefix(12))))
        }
    }
}

@Suite struct AppSetupFirstTaskTests {
    @Test func theFirstTaskOnlyPointsAtTheAppleMenu() {
        let command = Grammar.parse(FirstTask.request, apps: ["Safari", "Music", "Calculator", "System Settings"])
        #expect(command == .point("the Apple menu"))
        // A point step circles its target and never clicks; the Grammar reads it, so no Brain is needed.
        #expect(command?.step.kind == .point)
    }

    @Test func tryItRunsOnlyFromIdle() {
        #expect(FirstTask.blocker(ready: true, taskRunning: false) == nil)
        // During a task (running, paused or starting) it would be a correction that carries the task on.
        #expect(FirstTask.blocker(ready: true, taskRunning: true) == FirstTask.busy)
        #expect(FirstTask.blocker(ready: false, taskRunning: true) == FirstTask.busy)
        #expect(FirstTask.blocker(ready: false, taskRunning: false) == FirstTask.notSetUp)
    }
}

@Suite struct AppReturnTests {
    let own: pid_t = 1, messages: pid_t = 10, slack: pid_t = 20

    @Test func onlyTheTasksOwnAppInFrontLetsItGoOn() {
        #expect(AppReturn.inFront(target: messages, front: messages, own: own))
        // The user went to Slack and Messages couldn't be brought back: a key meant for Messages would land in Slack.
        #expect(!AppReturn.inFront(target: messages, front: slack, own: own))
        #expect(!AppReturn.inFront(target: messages, front: own, own: own))
        #expect(!AppReturn.inFront(target: messages, targetQuit: true, front: messages, own: own), "it quit")
    }

    @Test func withoutATargetAnythingButSuperdiveWillDo() {
        #expect(AppReturn.inFront(target: nil, front: slack, own: own))
        #expect(!AppReturn.inFront(target: nil, front: own, own: own))
    }
}

extension TaskStats {
    mutating func receive(_ event: PilotEvent, at now: ContinuousClock.Instant) { receive(event, now: { now }) }
}

@Suite struct TaskStatsTests {
    let start = ContinuousClock.now

    func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    @Test func everyDecisionUpdatesTheTimesAndTheCount() {
        var stats = TaskStats()
        let first = Timing(observe: .milliseconds(40), reflex: .milliseconds(250), act: .milliseconds(12))
        stats.receive(.timing(first), at: at(0))
        #expect(stats.decision == first)
        #expect(stats.decisions == 1)

        stats.receive(.timing(first), at: at(300))
        #expect(stats.decisions == 2)
        #expect(HUDCopy.decision(stats) == "#2 click · obs 40 jev 250 act 12 ms")
    }

    @Test func theStripMovesOnEveryKindOfDecision() {
        // Setup's first task: the Grammar's point step, found and circled. Before, only a click moved the strip.
        var stats = TaskStats()
        let apple = Step(kind: .point, target: "the Apple menu", text: "the Apple menu")
        stats.receive(.state(.routing), at: at(0))
        stats.receive(.plan(Plan(steps: [apple])), at: at(1))
        stats.receive(.step(index: 0, apple), at: at(2))
        stats.receive(.timing(Timing(.point, observe: .milliseconds(30), reflex: .milliseconds(280),
                                     ground: .milliseconds(6), usage: Usage(input: 1_100, output: 20))), at: at(320))
        #expect(HUDCopy.decision(stats) == "#1 point · obs 30 jev 280 hit 6 ms")
        #expect(HUDCopy.jevUsage(stats.usage) == "jev \(HUDCopy.usage(Usage(input: 1_100, output: 20)))",
                "usage shows while the task runs, not only once it ends")

        // A typed text, a key, a verify loop, a teach step's waits, a Router call and a Brain turn each move it.
        let decisions: [(Timing, String)] = [
            (Timing(.type, act: .milliseconds(140)), "#2 type · act 140 ms"),
            (Timing(.key, act: .milliseconds(3)), "#3 key · act 3 ms"),
            (Timing(.verify, observe: .milliseconds(20), reflex: .milliseconds(240)), "#4 verify · obs 20 jev 240 ms"),
            (Timing(.wait, observe: .milliseconds(18), reflex: .milliseconds(230)), "#5 wait · obs 18 jev 230 ms"),
            (Timing(.unless, observe: .milliseconds(25), reflex: .milliseconds(260)), "#6 unless · obs 25 jev 260 ms"),
            (Timing(.route, reflex: .milliseconds(190)), "#7 route · jev 190 ms"),
            (Timing(.brain, firstStep: .milliseconds(2_900), turn: .milliseconds(5_200)), "#8 brain · first 2900 end 5200 ms"),
            (Timing(.openApp, act: .milliseconds(90)), "#9 open app · act 90 ms"),
            (Timing(.scroll, act: .milliseconds(8)), "#10 scroll · act 8 ms"),
            (Timing(.look, observe: .milliseconds(22), reflex: .milliseconds(250)), "#11 look · obs 22 jev 250 ms"),
        ]
        for (index, (timing, shown)) in decisions.enumerated() {
            stats.receive(.timing(timing), at: at(400 + index * 100))
            #expect(HUDCopy.decision(stats) == shown)
        }
        // A Brain turn reports no Jev usage: the running count stays.
        #expect(stats.usage == Usage(input: 1_100, output: 20))
    }

    @Test func runningUsageGivesWayToTheRunsTotalAndCorrectionsAddUp() {
        var stats = TaskStats()
        stats.receive(.timing(Timing(.click, usage: Usage(input: 500, output: 10))), at: at(0))
        stats.receive(.timing(Timing(.verify, usage: Usage(input: 900, output: 14))), at: at(100))
        #expect(stats.usage == Usage(input: 900, output: 14))
        // The run ends: its total replaces the running count.
        stats.receive(.usage(Usage(input: 1_000, output: 15)), at: at(200))
        #expect(stats.usage == Usage(input: 1_000, output: 15))
        // A corrected run counts from zero; the task's total adds both.
        stats.receive(.timing(Timing(.key, usage: Usage(input: 300, output: 5))), at: at(300))
        #expect(stats.usage == Usage(input: 1_300, output: 20))
        stats.receive(.usage(Usage(input: 300, output: 5)), at: at(400))
        #expect(stats.usage == Usage(input: 1_300, output: 20))
    }

    @Test func theBrainWaitEndsWithItsFirstStep() {
        var stats = TaskStats()
        let first = Plan(steps: [Step(kind: .openApp, app: "Mail")])
        let more = Plan(steps: [Step(kind: .openApp, app: "Mail"), Step(kind: .click, target: "the New Message button")])
        stats.receive(.state(.routing), at: at(0))
        stats.receive(.state(.planning), at: at(10))
        stats.receive(.plan(first), at: at(2_410))
        // The plan grows as steps stream in; that isn't the Brain's wait.
        stats.receive(.plan(more), at: at(3_000))
        #expect(stats.brain == .milliseconds(2_400))

        // A re-plan is a new turn with its own wait.
        stats.receive(.state(.planning), at: at(5_000))
        stats.receive(.plan(first), at: at(5_900))
        #expect(stats.brain == .milliseconds(900))
    }

    @Test func fastPathsHaveNoBrainWait() {
        var stats = TaskStats()
        stats.receive(.state(.routing), at: at(0))
        stats.receive(.plan(Plan(steps: [Step(kind: .point, target: "the Apple menu")])), at: at(2))
        #expect(stats.brain == nil)
        #expect(HUDCopy.waits(stats) == "brain – · step – ms")
    }

    @Test func theStripsRowsFitTheTaskHUDOnOneLine() {
        // The row is cut off past the task HUD's width less its padding: the act time at its end must still show for a
        // long task's decisions (every verify poll counts) with slow stages.
        let font = NSFont.monospacedSystemFont(ofSize: HUDMetrics.debugFontSize, weight: .regular)
        let room = HUDMetrics.taskWidth - 2 * HUDMetrics.debugPadding
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        var stats = TaskStats()
        let slow = Duration.milliseconds(9_999)
        for kind in Timing.Kind.allCases {
            for _ in stats.decisions..<(kind == .click ? 999 : stats.decisions + 1) {
                stats.receive(.timing(Timing(kind, observe: slow, reflex: slow, ground: slow, act: slow,
                                             firstStep: .milliseconds(99_999), turn: .milliseconds(99_999))), at: at(0))
            }
            let row = HUDCopy.decision(stats)
            #expect(width(row) <= room, "\(row): \(width(row)) pt in \(room)")
            #expect(row.hasSuffix(kind == .brain ? "end 99999 ms" : "act 9999 ms"))
        }
        // The second row with a long task's waits (a Brain that thought for half a minute, a teach step the user took
        // their time over) and Jev usage, its two parts 8 + 4 + 8 pt apart.
        stats.receive(.state(.planning), at: at(0))
        stats.receive(.plan(Plan(steps: [Step(kind: .type, text: "a")])), at: at(30_000))
        stats.receive(.step(index: 0, Step(kind: .type, text: "a")), at: at(30_001))
        stats.receive(.stepFinished(index: 0), at: at(130_000))
        stats.receive(.usage(Usage(input: 250_000, output: 5_000)), at: at(130_001))
        let second = width(HUDCopy.waits(stats)) + 20 + width(HUDCopy.jevUsage(stats.usage))
        #expect(second <= room, "\(HUDCopy.waits(stats)) \(HUDCopy.jevUsage(stats.usage)): \(second) pt in \(room)")
    }

    @Test func stepsWithoutADecisionStillShowTheirTime() {
        var stats = TaskStats()
        stats.receive(.step(index: 0, Step(kind: .type, text: "84")), at: at(100))
        stats.receive(.stepFinished(index: 0), at: at(340))
        #expect(stats.step == .milliseconds(240))
        #expect(stats.decision == nil)
        #expect(HUDCopy.decision(stats) == "obs – jev – act – ms")
    }

    @Test func usageArrivesAsRunsEndAndAddsUpAcrossCorrections() {
        var stats = TaskStats()
        #expect(stats.usage == nil)
        #expect(HUDCopy.jevUsage(stats.usage) == "jev –")

        stats.receive(.usage(Usage(input: 1_000, output: 30)), at: at(0))
        stats.receive(.usage(Usage(input: 204, output: 6)), at: at(10))
        #expect(stats.usage == Usage(input: 1_204, output: 36))
        #expect(HUDCopy.jevUsage(stats.usage) == "jev \(HUDCopy.usage(Usage(input: 1_204, output: 36)))")
    }

    @Test func aTaskWithoutJevCallsReportsZeroRatherThanNothing() {
        var stats = TaskStats()
        stats.receive(.usage(Usage()), at: at(0))
        #expect(stats.usage == Usage())
    }

    @Test func warmBrainTurnsMarkStatsAndFitTheDebugStrip() {
        let font = NSFont.monospacedSystemFont(ofSize: HUDMetrics.debugFontSize, weight: .regular)
        let room = HUDMetrics.taskWidth - 2 * HUDMetrics.debugPadding
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        var stats = TaskStats()
        stats.receive(.timing(Timing(.brain, firstStep: .milliseconds(350), turn: .milliseconds(900),
                                     carriedSession: true)), at: at(0))
        #expect(stats.brainCarriedSession == true)
        #expect(stats.brainFirstStep == .milliseconds(350))
        let row = HUDCopy.decision(stats)
        #expect(row == "#1 brain · warm first 350 end 900 ms")
        #expect(width(row) <= room)

        // Even with long numbers and decision count, warm tag stays on one line.
        for _ in 1..<999 {
            stats.receive(.timing(Timing(.brain, firstStep: .milliseconds(99_999), turn: .milliseconds(99_999),
                                         carriedSession: true)), at: at(10))
        }
        let maxRow = HUDCopy.decision(stats)
        #expect(width(maxRow) <= room, "\(maxRow): \(width(maxRow)) pt in \(room)")
    }
}

// AppPreferences comes from AppUISharedSettingsStore.swift. SettingsStore saves it as this JSON in UserDefaults; the
// tests stay off the disk, since a test defaults suite leaves its plist behind.
@Suite struct DebugStripSettingTests {
    @Test func theDebugStripIsHiddenByDefault() throws {
        #expect(!AppPreferences().showDebugStrip)
        // Preferences saved before the strip existed still read as hidden.
        let older = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"listenToComputerAudio": true}"#.utf8))
        #expect(!older.showDebugStrip)
        #expect(older.listenToComputerAudio)
    }

    @Test func turningItOnIsRemembered() throws {
        var preferences = AppPreferences()
        preferences.showDebugStrip = true
        let saved = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(AppPreferences.self, from: saved).showDebugStrip)
    }
}
