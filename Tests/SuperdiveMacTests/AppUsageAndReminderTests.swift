import AppKit
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac
@testable import superdive_cli

// G31: Transmitted Scribe audio seconds (mic + computer audio), Brain time/tokens in TaskStats & debug strip,
// Codex rate-limit HUD notices, 30-minute session reminders (injectable threshold & clock), and redaction across
// FeedbackReport, EventTrace and CLI output.

// MARK: - Scribe audio seconds metering

private actor TestPCMSource: AudioCaptureSource {
    private var chunks: AsyncStream<Data>.Continuation?

    func start() async throws -> AudioCapture {
        stop()
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        levelSink.finish()
        self.chunks = chunks
        return AudioCapture(chunks: chunkStream, levels: levels)
    }

    func stop() {
        chunks?.finish()
        chunks = nil
    }

    func feed(_ pcm: Data) { chunks?.yield(pcm) }
}

private actor CountingSpeechSession: SpeechSession {
    nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private let dropsWrites: Bool
    private(set) var bytesSeen = 0

    init(dropsWrites: Bool = false) {
        self.dropsWrites = dropsWrites
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
    }

    func connect() async throws {
        continuation.yield(.started)
    }

    func send(pcm: Data) async {
        _ = await transmit(pcm: pcm)
    }

    func transmit(pcm: Data) async -> Int {
        guard !dropsWrites, !pcm.isEmpty else { return 0 }
        bytesSeen += pcm.count
        return pcm.count
    }

    func commit() async {}
    func close() async { continuation.finish() }
}

private final class NoOpSecrets: SecretStore {
    func read(account: String) throws -> String? { nil }
    func write(_ secret: String, account: String) throws {}
    func delete(account: String) throws {}
}

private struct EmptyApps: AppCatalog {
    func appNames() async -> [String] { [] }
}

/// 16 kHz mono Int16 PCM with constant sample `amplitude`.
private func pcmChunk(bytes: Int, amplitude: Int16) -> Data {
    var data = Data(count: bytes)
    data.withUnsafeMutableBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for index in samples.indices { samples[index] = amplitude }
    }
    return data
}

@MainActor
private func waitUntil(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + Starved.patience
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@MainActor
@Suite(.serialized) struct ScribeAudioSecondsTests {
    @Test func earsMetersOnlyTransmittedMicAndComputerAudioBytes() async throws {
        let mic = TestPCMSource()
        let computer = TestPCMSource()
        let ears = Ears(microphone: mic, computer: computer) { _ in CountingSpeechSession() }

        let store = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.scribe.\(UUID().uuidString)")!)
        let keys = KeyStore(secrets: NoOpSecrets(), environment: ["ELEVENLABS_API_KEY": "test-only"], devFiles: [])
        let listener = Listener(ears: ears, keys: keys, settings: store, apps: EmptyApps(), signals: .quiet)

        // Mic: 5 × 1280 bytes = 6400 bytes = 0.2 s. Keep the stream alive so `onTermination` doesn't stop listening.
        let transcript = try await ears.listen()
        let drain = Task { for await _ in transcript {} }
        defer { drain.cancel() }
        let speech = pcmChunk(bytes: 1280, amplitude: 8000)
        for _ in 0..<5 { await mic.feed(speech) }
        #expect(await waitUntil { await ears.stats.micBytesSent == 6400 })
        #expect(abs(await ears.stats.micAudioSeconds - 0.2) < 1e-9)

        // Computer audio: silent chunks are gated out (0 bytes sent); loud chunks are transmitted.
        try await ears.overhear(enabled: true)
        let silence = pcmChunk(bytes: 3200, amplitude: 0)
        let loud = pcmChunk(bytes: 3200, amplitude: 9000) // 0.1 s each
        for _ in 0..<4 { await computer.feed(silence) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(await ears.stats.overhearBytesSent == 0, "gated silence is not transmitted")

        for _ in 0..<3 { await computer.feed(loud) }
        #expect(await waitUntil { await ears.stats.overhearBytesSent == 9600 })
        #expect(abs(await ears.stats.overhearAudioSeconds - 0.3) < 1e-9)
        #expect(abs(await ears.stats.totalAudioSeconds - 0.5) < 1e-9)
        #expect(await waitUntil { abs(listener.scribeSeconds - 0.5) < 1e-6 })

        await ears.stopListening(flush: false)
        try await ears.overhear(enabled: false)
    }

    @Test func droppedOrClosedScribeWritesContributeZeroSeconds() async throws {
        let mic = TestPCMSource()
        let computer = TestPCMSource()
        let ears = Ears(microphone: mic, computer: computer) { _ in CountingSpeechSession(dropsWrites: true) }

        let transcript = try await ears.listen()
        let drain = Task { for await _ in transcript {} }
        defer { drain.cancel() }
        await mic.feed(pcmChunk(bytes: 1280, amplitude: 8000))
        #expect(await waitUntil { await ears.chunksHandled == 1 })
        #expect(await ears.stats.micBytesSent == 0)
        #expect(await ears.stats.chunksSent == 0)
        #expect(await ears.stats.totalAudioSeconds == 0)
        await ears.stopListening(flush: false)

        // Real ScribeSession before connect() drops sends and returns 0 transmitted bytes.
        let closed = ScribeSession(config: ScribeConfig(), apiKey: "unused")
        #expect(await closed.transmit(pcm: pcmChunk(bytes: 1280, amplitude: 8000)) == 0)
    }
}

// MARK: - TaskStats & HUDCopy for Brain time/tokens, Scribe seconds, rate limits and reminders

@Suite struct UsageVisibilityStatsAndCopyTests {
    let start = ContinuousClock.now

    func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }

    @Test func taskStatsAccumulatesBrainTimeAndTokensAcrossTurnsAndCorrections() {
        var stats = TaskStats()
        #expect(stats.brainTime == nil)
        #expect(stats.brainUsage == nil)
        #expect(HUDCopy.brainSummary(stats) == "brain –")
        #expect(HUDCopy.scribeUsage(0) == "scribe –")
        #expect(HUDCopy.answerUsage(stats: stats, scribeSeconds: 0) == nil)

        // Turn 1: first step arrives, then end arrives, then token usage arrives.
        stats.receive(.state(.planning), at: at(0))
        stats.receive(.plan(Plan(steps: [Step(kind: .openApp, app: "Calculator")])), at: at(1_100))
        stats.receive(.timing(Timing(.brain, firstStep: .milliseconds(1_100), turn: nil)), at: at(1_100))
        #expect(stats.brainTime == nil, "turn hasn't ended yet")
        #expect(HUDCopy.brainSummary(stats) == "brain 1.1s", "falls back to first-step wait while streaming")

        stats.receive(.timing(Timing(.brain, firstStep: .milliseconds(1_100), turn: .milliseconds(2_400))), at: at(2_400))
        stats.receive(.brainUsage(BrainUsage(inputTokens: 3_200, outputTokens: 120, cachedInputTokens: 2_000)), at: at(2_410))
        #expect(stats.brainTime == .milliseconds(2_400))
        #expect(stats.brainUsage == BrainUsage(inputTokens: 3_200, outputTokens: 120, cachedInputTokens: 2_000))

        // Turn 2 (re-plan or correction): additive.
        stats.receive(.timing(Timing(.brain, firstStep: .milliseconds(700), turn: .milliseconds(1_600))), at: at(4_000))
        stats.receive(.brainUsage(BrainUsage(inputTokens: 3_800, outputTokens: 80, cachedInputTokens: 3_100)), at: at(4_010))
        #expect(stats.brainTime == .milliseconds(4_000))
        #expect(stats.brainUsage == BrainUsage(inputTokens: 7_000, outputTokens: 200, cachedInputTokens: 5_100))
        #expect(HUDCopy.brainSummary(stats) == "brain 4.0s · \(HUDCopy.brainUsage(BrainUsage(inputTokens: 7_000, outputTokens: 200)))")
        #expect(HUDCopy.scribeUsage(3.24) == "scribe 3.2s")

        stats.receive(.usage(Usage(input: 1_204, output: 36)), at: at(4_100))
        let answer = HUDCopy.answerUsage(stats: stats, scribeSeconds: 3.24)
        #expect(answer == "Brain 4.0s · \(HUDCopy.brainUsage(BrainUsage(inputTokens: 7_000, outputTokens: 200))) · Jev \(HUDCopy.usage(Usage(input: 1_204, output: 36))) · Scribe 3.2s")
    }

    @Test func debugStripThirdRowFitsTaskHUDOnOneLine() {
        let font = NSFont.monospacedSystemFont(ofSize: HUDMetrics.debugFontSize, weight: .regular)
        let room = HUDMetrics.taskWidth - 2 * HUDMetrics.debugPadding
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }

        var stats = TaskStats()
        stats.receive(.timing(Timing(.brain, firstStep: .milliseconds(12_000), turn: .milliseconds(120_500))), at: at(0))
        stats.receive(.brainUsage(BrainUsage(inputTokens: 250_000, outputTokens: 12_500, cachedInputTokens: 200_000)), at: at(1))
        let left = HUDCopy.brainSummary(stats)
        let right = HUDCopy.scribeUsage(1_800.0)
        let total = width(left) + 20 + width(right)
        #expect(total <= room, "\(left)  \(right): \(total) pt in \(room)")
    }

    @Test func rateLimitCopyFormatsWindowsResetsAndLimitReached() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let normal = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 42, windowMinutes: 300, resetsAt: 1_800_005_400),
            secondary: RateLimitWindow(usedPercent: 18, windowMinutes: 10_080, resetsAt: 1_800_500_000),
            limitReached: false
        )
        #expect(HUDCopy.rateLimit(normal, now: now) == "Codex usage: 42% (5h) · 18% (7d)")

        let high = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 85, windowMinutes: 300, resetsAt: 1_800_005_400), // +90 min
            secondary: RateLimitWindow(usedPercent: 20, windowMinutes: 10_080),
            limitReached: false
        )
        #expect(HUDCopy.rateLimit(high, now: now) == "Codex usage: 85% (5h) · 20% (7d) · resets in 1h 30m")

        let reached = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 100, windowMinutes: 300, resetsAt: 1_800_002_700), // +45 min
            limitReached: true
        )
        #expect(HUDCopy.rateLimit(reached, now: now) == "Codex usage limit reached · resets in 45m")

        let reachedPastReset = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 100, windowMinutes: 300, resetsAt: 1_799_999_000),
            limitReached: true
        )
        #expect(HUDCopy.rateLimit(reachedPastReset, now: now) == "Codex usage limit reached.")
    }

    @Test func sessionReminderCopyFormatsMinutesAndTestSeconds() {
        #expect(HUDCopy.sessionReminder(SessionReminder(kind: .computerAudio, elapsed: .seconds(30 * 60)))
                == "Computer audio has been on for 30 minutes.")
        #expect(HUDCopy.sessionReminder(SessionReminder(kind: .microphone, elapsed: .seconds(30 * 60)))
                == "The microphone has been on for 30 minutes.")
        #expect(HUDCopy.sessionReminder(SessionReminder(kind: .both, elapsed: .seconds(45 * 60)))
                == "Mic and computer audio have been on for 45 minutes.")
        #expect(HUDCopy.sessionReminder(SessionReminder(kind: .computerAudio, elapsed: .seconds(60)))
                == "Computer audio has been on for 1 minute.")
        #expect(HUDCopy.sessionReminder(SessionReminder(kind: .computerAudio, elapsed: .seconds(5)))
                == "Computer audio has been on for 5s.")
    }

    @Test func launchOptionsParsesReminderSeconds() {
        #expect(LaunchOptions(arguments: ["Superdive"]).reminderThreshold == nil)
        #expect(LaunchOptions(arguments: ["Superdive", "--reminder-seconds", "10"]).reminderThreshold == .seconds(10))
        #expect(LaunchOptions(arguments: ["Superdive", "--reminder-seconds", "0.5"]).reminderThreshold == .seconds(0.5))
        #expect(LaunchOptions(arguments: ["Superdive", "--reminder-seconds", "0"]).reminderThreshold == nil)
        #expect(LaunchOptions(arguments: ["Superdive", "--reminder-seconds", "-5"]).reminderThreshold == nil)
        #expect(LaunchOptions(arguments: ["Superdive", "--reminder-seconds", "abc"]).reminderThreshold == nil)
    }
}

// MARK: - 30-minute SessionReminderTracker & HUDModel integration

@Suite struct SessionReminderTrackerTests {
    let t0 = ContinuousClock.now

    @Test func defaultThresholdIsThirtyMinutes() {
        #expect(SessionReminderTracker.defaultThreshold == .seconds(30 * 60))
        #expect(SessionReminderTracker(threshold: .zero).threshold == .seconds(30 * 60))
        #expect(SessionReminderTracker(threshold: .seconds(-10)).threshold == .seconds(30 * 60))
    }

    @Test func firesAtThresholdForComputerAudioAndMicAndResetsWhenTurnedOff() {
        var tracker = SessionReminderTracker(threshold: .seconds(30 * 60))
        #expect(tracker.update(micLive: false, computerAudioOn: true, at: t0) == nil)
        #expect(tracker.nextDeadline == t0 + .seconds(30 * 60))

        // 1 second before threshold: still quiet.
        #expect(tracker.check(at: t0 + .seconds(30 * 60 - 1)) == nil)
        // Turning off before threshold resets the timer completely.
        #expect(tracker.update(micLive: false, computerAudioOn: false, at: t0 + .seconds(20 * 60)) == nil)
        #expect(tracker.nextDeadline == nil)

        // Turn computer audio back on at t = 25m -> fires at t = 55m, not t = 30m.
        let restarted = t0 + .seconds(25 * 60)
        #expect(tracker.update(micLive: false, computerAudioOn: true, at: restarted) == nil)
        #expect(tracker.check(at: t0 + .seconds(30 * 60)) == nil)
        let fired = tracker.check(at: restarted + .seconds(30 * 60))
        #expect(fired == SessionReminder(kind: .computerAudio, elapsed: .seconds(30 * 60)))
        #expect(tracker.nextDeadline == nil, "no spin while reminder is already showing")

        // Turning computer audio off clears the active reminder immediately.
        #expect(tracker.update(micLive: false, computerAudioOn: false, at: restarted + .seconds(31 * 60)) == nil)
        #expect(tracker.active == nil)
    }

    @Test func dismissSnoozesWithoutBlockingTheOtherChannelAndBothNarrowsCleanly() {
        var tracker = SessionReminderTracker(threshold: .seconds(30 * 60))
        tracker.update(micLive: false, computerAudioOn: true, at: t0)
        tracker.update(micLive: true, computerAudioOn: true, at: t0 + .seconds(5 * 60))

        // At 30m: computer audio fires; mic still has 5m left.
        let first = tracker.check(at: t0 + .seconds(30 * 60))
        #expect(first?.kind == .computerAudio)
        #expect(tracker.nextDeadline == t0 + .seconds(35 * 60))

        // Dismiss computer audio at 31m -> computer audio snoozed until 61m, mic still due at 35m.
        tracker.dismiss(at: t0 + .seconds(31 * 60))
        #expect(tracker.active == nil)
        #expect(tracker.nextDeadline == t0 + .seconds(35 * 60))

        // At 35m: microphone fires independently!
        let micFired = tracker.check(at: t0 + .seconds(35 * 60))
        #expect(micFired == SessionReminder(kind: .microphone, elapsed: .seconds(30 * 60)))
        #expect(tracker.nextDeadline == t0 + .seconds(61 * 60))

        // At 61m (mic still un-dismissed, computer audio snooze expired): upgrades to `.both`.
        let both = tracker.check(at: t0 + .seconds(61 * 60))
        #expect(both == SessionReminder(kind: .both, elapsed: .seconds(61 * 60)))
        #expect(tracker.nextDeadline == nil)

        // Turning off mic narrows `.both` down to `.computerAudio`.
        let narrowed = tracker.update(micLive: false, computerAudioOn: true, at: t0 + .seconds(62 * 60))
        #expect(narrowed?.kind == .computerAudio)
    }
}

@MainActor
@Suite struct HUDUsageNoticesAndRemindersTests {
    @Test func codexRateLimitNoticeShowsInHUDExpandsOrbAndCanBeDismissedOrAutoHidden() async {
        let session = HUDTestSession()
        let settings = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.rl.\(UUID().uuidString)")!)
        let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
        let hud = HUDModel(session: session, settings: settings, dateNow: { fixedDate })
        hud.autoHides = false

        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        hud.minimize()
        #expect(hud.showsOrb)

        let warningStatus = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 88, windowMinutes: 300, resetsAt: 1_800_003_600),
            secondary: RateLimitWindow(usedPercent: 30, windowMinutes: 10_080)
        )
        hud.apply(.rateLimit(warningStatus))
        #expect(hud.rateLimitNotice == RateLimitNotice(
            status: warningStatus,
            message: "Codex usage: 88% (5h) · 30% (7d) · resets in 1h",
            isWarning: true
        ))
        #expect(hud.hasBanner)
        #expect(!hud.showsOrb, "rate-limit notice expands the orb so the user sees it")
        #expect(hud.width == HUDMetrics.taskWidth)
        #expect(!hud.isRounded)

        hud.dismissRateLimitNotice()
        #expect(hud.rateLimitNotice == nil)
        #expect(hud.showsOrb, "returns to orb once dismissed")

        // Auto-hide works when enabled.
        hud.autoHides = true
        hud.rateLimitNoticeDuration = .milliseconds(40)
        hud.apply(.rateLimit(RateLimitStatus(harness: .codex, primary: RateLimitWindow(usedPercent: 25, windowMinutes: 300))))
        #expect(hud.rateLimitNotice?.isWarning == false)
        #expect(await waitUntil { hud.rateLimitNotice == nil })
    }

    @Test func sessionReminderWithInjectableClockWakesHiddenHUDAndStopsSensors() {
        let clock = Mutex(ContinuousClock.now)
        let session = HUDTestSession()
        let settings = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.rem.\(UUID().uuidString)")!)
        settings.app.listenToComputerAudio = true
        session.computerAudioOn = true

        let hud = HUDModel(session: session, settings: settings, reminderThreshold: .seconds(30 * 60),
                           now: { clock.withLock { $0 } })
        #expect(hud.phase == .hidden)
        #expect(hud.sessionReminder == nil)

        clock.withLock { $0 += .seconds(30 * 60) }
        hud.checkSessionReminder()

        #expect(hud.sessionReminder == SessionReminder(kind: .computerAudio, elapsed: .seconds(30 * 60)))
        #expect(hud.phase == .idle, "a hidden HUD opens so the reminder is visible")
        #expect(hud.hasBanner)
        #expect(hud.width == HUDMetrics.taskWidth)

        // Starting a new task keeps the long-session reminder visible.
        hud.apply(.state(.routing))
        hud.apply(.state(.acting))
        #expect(hud.sessionReminder?.kind == .computerAudio)

        // "Turn off" flips the computer-audio setting off and clears the reminder.
        hud.stopRemindedSensors()
        #expect(!settings.app.listenToComputerAudio)
        #expect(hud.sessionReminder == nil)
    }

    @Test func sessionReminderWithLoweredThresholdFiresAutomaticallyForMicAndMuteStopsIt() async {
        let session = HUDTestSession()
        let settings = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.rem2.\(UUID().uuidString)")!)
        session.micLive = true
        let hud = HUDModel(session: session, settings: settings, reminderThreshold: .milliseconds(50))
        hud.minimize()

        #expect(await waitUntil { hud.sessionReminder?.kind == .microphone })
        #expect(!hud.showsOrb, "reminder expands minimized orb")

        hud.stopRemindedSensors()
        #expect(session.calls.contains("mute"))
        #expect(!session.micLive)
        #expect(hud.sessionReminder == nil)
    }
}

// MARK: - Redaction in FeedbackReport, EventTrace, and CLI EventText

@Suite struct UsageRedactionTests {
    @Test func feedbackLogEventTraceAndCLIRedactUsageAndRateLimitEvents() {
        let brainUsage = BrainUsage(inputTokens: 12_400, outputTokens: 320, cachedInputTokens: 8_000)
        let rateLimit = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 85, windowMinutes: 300, resetsAt: 1_800_005_400),
            secondary: RateLimitWindow(usedPercent: 20, windowMinutes: 10_080, resetsAt: 1_800_500_000),
            limitReached: true
        )

        #expect(FeedbackLog.line(.brainUsage(brainUsage)) == "brain usage 12400 in / 320 out (8000 cached)")
        #expect(FeedbackLog.line(.rateLimit(rateLimit)) == "rate limit codex primary 85% secondary 20% reached")
        // FeedbackLog never leaks reset timestamps or non-numeric metadata.
        #expect(!FeedbackLog.line(.rateLimit(rateLimit)).contains("1800005400"))

        var typed = TypedTexts()
        #expect(EventTrace.line(.brainUsage(brainUsage), typed: &typed) == "brain usage 12400 in / 320 out (8000 cached)")
        #expect(EventTrace.line(.rateLimit(rateLimit), typed: &typed)
                == "rate limit codex primary 85% (300m) secondary 20% (10080m) reached")

        var cliTyped = TypedTexts()
        #expect(EventText.line(.brainUsage(brainUsage), typed: &cliTyped)
                == "brain usage: 12400 in / 320 out tokens (8000 cached)")
        #expect(EventText.line(.rateLimit(rateLimit), typed: &cliTyped)
                == "rate limit (Codex): 85% (300m) · 20% (10080m) · limit reached")
    }

    @MainActor
    @Test func eventTraceSensorsReportsRedactedScribeReminderAndRateLimitOnlyWhenActive() async {
        let clock = Mutex(ContinuousClock.now)
        let session = HUDTestSession()
        let settings = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.tr.\(UUID().uuidString)")!)
        let hud = HUDModel(session: session, settings: settings, reminderThreshold: .seconds(30 * 60),
                           now: { clock.withLock { $0 } })
        hud.autoHides = false

        let baseline = EventTrace.sensors(hud: hud, session: session)
        #expect(!baseline.contains("scribe"))
        #expect(!baseline.contains("reminder"))
        #expect(!baseline.contains("rate limit"))

        session.scribeSeconds = 4.5
        session.computerAudioOn = true
        await Task.yield()
        hud.apply(.rateLimit(RateLimitStatus(harness: .codex, primary: RateLimitWindow(usedPercent: 42, windowMinutes: 300))))
        clock.withLock { $0 += .seconds(30 * 60) }
        hud.checkSessionReminder()

        let active = EventTrace.sensors(hud: hud, session: session)
        #expect(active.contains("| scribe 4.5s"))
        #expect(active.contains("| reminder computerAudio"))
        #expect(active.contains("| rate limit codex 42%"))
    }
}
