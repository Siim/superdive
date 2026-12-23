import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

// G31: Brain usage & duration parsing (Claude, Codex app-server, Codex exec, Antigravity), Codex rate-limit parsing
// and broadcast sanitization, Scribe audioSeconds math, and Pilot telemetry forwarding.

@Suite(.timeLimit(.minutes(1))) struct UsageVisibilityCoreTests {
    static let claude = URL(fileURLWithPath: "/opt/fake/bin/claude")
    static let codex = URL(fileURLWithPath: "/opt/fake/bin/codex")

    // MARK: Claude usage & telemetry

    @Test func claudeParsesUsageAndDurationFromCapturedResult() async throws {
        let runner = FakeRunner(makeProcess: { _ in FakeProcess(reply: brainFixtureLines(BrainFixtures.claudeStream)) })
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: Self.claude,
                                    timeout: Starved.never, keepsWarmSpare: false)
        let (plan, usage) = try await brain.planDetailed(BrainRequest(task: "open Calculator and compute 12 times 7",
                                                                      observation: Observation(frame: brainTestFrame())))
        #expect(plan.steps.count == 3)
        // input_tokens (2) + cache_creation_input_tokens (3199) + cache_read_input_tokens (0) = 3201.
        #expect(usage == BrainUsage(inputTokens: 3201, outputTokens: 281, cachedInputTokens: 0, cacheWriteInputTokens: 3199))
    }

    @Test func claudeUsageHelperHandlesCacheReadsAndRejectsInvalidValues() {
        let object: [String: Any] = [
            "duration_ms": 1850,
            "usage": [
                "input_tokens": 120,
                "cache_creation_input_tokens": 300,
                "cache_read_input_tokens": 4500,
                "output_tokens": 95,
            ],
        ]
        #expect(ClaudeCodeBrain.usage(in: object) == BrainUsage(inputTokens: 4920, outputTokens: 95, cachedInputTokens: 4500, cacheWriteInputTokens: 300))
        #expect(ClaudeCodeBrain.duration(in: object) == .milliseconds(1850))
        #expect(ClaudeCodeBrain.usage(in: ["usage": ["input_tokens": true]]) == nil)
        #expect(ClaudeCodeBrain.usage(in: [:]) == nil)
        #expect(ClaudeCodeBrain.duration(in: ["duration_ms": -1]) == nil)
    }

    @Test func claudeSessionStreamsTelemetryAndDrainsTrailingResult() async throws {
        let resultWithUsage = #"{"type":"result","subtype":"success","is_error":false,"duration_ms":1420,"usage":{"input_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":500,"output_tokens":45},"result":""}"#
        let process = SessionProcess()
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner, executable: Self.claude,
                                    timeout: Starved.never, keepsWarmSpare: false)
        let session = try await brain.openSession()

        let collected = Task<[BrainTelemetry], Never> {
            var items: [BrainTelemetry] = []
            for await item in session.telemetry { items.append(item) }
            return items
        }

        let turnTask = Task { await brainCollect(session.turn(BrainRequest(task: "x"))) }
        #expect(await brainEventually { process.writes.count == 1 })
        process.emit(ClaudeStream.preamble + [
            ClaudeStream.delta(#"{"kind":"open_app","app":"Notes"}"# + "\n" + #"{"end":true,"reply":null,"more":false}"#),
        ] + ClaudeStream.closing(""))

        let (events, error) = await turnTask.value
        #expect(error == nil)
        #expect(events.count == 2)
        // Result arrives shortly after `.end`: drainTelemetry waits for it instead of losing usage.
        let delayed = Task {
            try? await Task.sleep(for: .milliseconds(30))
            process.emit([resultWithUsage])
        }
        await session.drainTelemetry(within: .seconds(2))
        await delayed.value
        #expect(await session.lastUsage == BrainUsage(inputTokens: 800, outputTokens: 45, cachedInputTokens: 500, cacheWriteInputTokens: 200))
        await session.close()

        let telemetry = await collected.value
        #expect(telemetry == [.usage(BrainUsage(inputTokens: 800, outputTokens: 45, cachedInputTokens: 500, cacheWriteInputTokens: 200),
                                     duration: .milliseconds(1420))])
    }

    @Test func brainUsageRoundTripsAndDecodesLegacyPayloadWithoutCacheWrite() throws {
        let full = BrainUsage(inputTokens: 4920, outputTokens: 95, cachedInputTokens: 4500, cacheWriteInputTokens: 300)
        let encoded = try JSONEncoder().encode(full)
        #expect(try JSONDecoder().decode(BrainUsage.self, from: encoded) == full)

        let legacyJSON = Data(#"{"input":800,"cachedInput":500,"output":45}"#.utf8)
        let legacy = try JSONDecoder().decode(BrainUsage.self, from: legacyJSON)
        #expect(legacy == BrainUsage(inputTokens: 800, outputTokens: 45, cachedInputTokens: 500, cacheWriteInputTokens: 0))
    }

    // MARK: Codex usage & rate-limit telemetry

    @Test func codexProtocolParsesAndSanitizesRateLimits() {
        let full: [String: Any] = [
            "rateLimits": [
                "limitId": "acct-secret-limit-id",
                "limitName": "Internal Enterprise Plan",
                "normalModelSlug": "gpt-6-secret",
                "planType": "enterprise",
                "credits": ["hasCredits": true, "unlimited": false, "balance": "$42.50"],
                "primary": ["usedPercent": 42.6, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
                "secondary": ["usedPercent": 18, "windowDurationMins": 10_080, "resetsAt": 1_800_500_000],
                "spendControlReached": false,
                "rateLimitReachedType": NSNull(),
            ] as [String: Any],
        ]
        let parsed = CodexProtocol.rateLimit(in: full)
        #expect(parsed == RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 43, windowMinutes: 300, resetsAt: 1_800_000_000),
            secondary: RateLimitWindow(usedPercent: 18, windowMinutes: 10_080, resetsAt: 1_800_500_000),
            limitReached: false
        ))

        let reached: [String: Any] = [
            "rateLimits": [
                "primary": ["usedPercent": 120, "windowDurationMins": 0, "resetsAt": -5],
                "spendControlReached": false,
                "rateLimitReachedType": "rate_limit_reached",
            ] as [String: Any],
        ]
        #expect(CodexProtocol.rateLimit(in: reached) == RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 100, windowMinutes: nil, resetsAt: nil),
            secondary: nil,
            limitReached: true
        ))

        let spendReached: [String: Any] = [
            "rate_limits": [
                "spend_control_reached": true,
                "secondary": ["used_percent": -10, "window_duration_mins": 60, "resets_at": 1_800_000_123],
            ] as [String: Any],
        ]
        #expect(CodexProtocol.rateLimit(in: spendReached) == RateLimitStatus(
            harness: .codex,
            primary: nil,
            secondary: RateLimitWindow(usedPercent: 0, windowMinutes: 60, resetsAt: 1_800_000_123),
            limitReached: true
        ))

        // Empty sparse update and boolean percentages are ignored.
        #expect(CodexProtocol.rateLimit(in: ["rateLimits": ["primary": NSNull(), "secondary": NSNull()]]) == nil)
        #expect(CodexProtocol.rateLimit(in: ["rateLimits": ["primary": ["usedPercent": true]]]) == nil)
    }

    @Test func codexSessionStreamsUsageAndRateLimitsAndWarmSpareIgnoresBroadcasts() async throws {
        let rateLimitNotification = CodexWire.notification("account/rateLimits/updated", [
            "rateLimits": [
                "limitId": "secret-id",
                "planType": "pro",
                "primary": ["usedPercent": 65, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
                "secondary": ["usedPercent": 22, "windowDurationMins": 10_080, "resetsAt": 1_800_500_000],
                "spendControlReached": false,
                "rateLimitReachedType": NSNull(),
            ] as [String: Any],
        ])
        let process = CodexServerProcess(turns: [[
            CodexWire.delta(BrainClaudeSessionTests.calculatorLines.joined(separator: "\n")),
            CodexWire.usage(input: 4685, cached: 3200, output: 61),
            rateLimitNotification,
            CodexWire.completed(),
        ]])
        let server = CodexAppServer(executable: Self.codex, runner: CodexServerRunner(process))
        let active = try await CodexSession.open(on: server, model: "gpt-6-sol", effort: "low", timeout: Starved.never,
                                                 maxSteps: PlanSchema.maxSteps)
        let spare = try await CodexSession.open(on: server, model: "gpt-6-sol", effort: "low", timeout: Starved.never,
                                                maxSteps: PlanSchema.maxSteps)

        let activeTelemetry = Task<[BrainTelemetry], Never> {
            var items: [BrainTelemetry] = []
            for await item in active.telemetry { items.append(item) }
            return items
        }
        let spareTelemetry = Task<[BrainTelemetry], Never> {
            var items: [BrainTelemetry] = []
            for await item in spare.telemetry { items.append(item) }
            return items
        }

        let (events, error) = await brainCollect(active.turn(BrainRequest(task: "x")))
        #expect(error == nil)
        #expect(events == BrainClaudeSessionTests.calculatorEvents)
        await active.drainTelemetry(within: .seconds(2))

        let expectedStatus = RateLimitStatus(
            harness: .codex,
            primary: RateLimitWindow(usedPercent: 65, windowMinutes: 300, resetsAt: 1_800_000_000),
            secondary: RateLimitWindow(usedPercent: 22, windowMinutes: 10_080, resetsAt: 1_800_500_000),
            limitReached: false
        )
        #expect(await server.lastRateLimit == expectedStatus)
        #expect(await active.lastRateLimit == expectedStatus)
        #expect(await spare.lastRateLimit == nil, "idle warm spare ignores server-wide rate-limit broadcasts")

        await active.close()
        await spare.close()
        await server.shutdown()

        #expect(await activeTelemetry.value == [
            .usage(BrainUsage(inputTokens: 4685, outputTokens: 61, cachedInputTokens: 3200), duration: nil),
            .rateLimit(expectedStatus),
        ])
        #expect(await spareTelemetry.value.isEmpty)
    }

    @Test func codexExecPlanDetailedExtractsUsageFromTurnCompleted() async throws {
        let runner = FakeRunner(respond: { request in
            try Data(BrainFixtures.codexSuccessLastMessage.utf8).write(
                to: URL(fileURLWithPath: BrainCodexTests.value(after: "--output-last-message", in: request.arguments)!))
            return fakeResult(BrainFixtures.codexSuccessStdout)
        })
        let brain = CodexBrain(model: "gpt-6-sol", effort: "low", runner: runner, executable: Self.codex, transport: .exec)
        let (plan, usage) = try await brain.planDetailed(BrainRequest(task: "open Calculator"))
        #expect(plan == BrainFixtures.calculatorPlan)
        #expect(usage == BrainUsage(inputTokens: 17849, outputTokens: 134, cachedInputTokens: 0))
    }

    @Test func antigravityPlanDetailedExtractsUsageFromTranscript() async throws {
        let home = try BrainAntigravityTests.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(respond: { _ in
            try BrainAntigravityTests.writeTranscript(BrainFixtures.antigravityTranscript, home: home)
            return fakeResult(BrainFixtures.antigravityNewConversation)
        })
        let brain = AntigravityBrain(model: "flash", runner: runner, home: home)
        let (plan, usage) = try await brain.planDetailed(BrainRequest(task: "open Calculator and compute 12 times 7"))
        #expect(plan.steps.count == 3)
        #expect(usage == BrainUsage(inputTokens: 20120, outputTokens: 2080, cachedInputTokens: 16517))
    }

    // MARK: Scribe audio seconds math

    @Test func scribeAudioSecondsFromPCMBytes() {
        #expect(ScribeConfig.bytesPerSecond == 32_000)
        #expect(ScribeConfig.audioSeconds(forBytes: 0) == 0)
        #expect(ScribeConfig.audioSeconds(forBytes: -1280) == 0)
        #expect(abs(ScribeConfig.audioSeconds(forBytes: 1280) - 0.04) < 1e-9)
        #expect(abs(ScribeConfig.audioSeconds(forBytes: 32_000) - 1.0) < 1e-9)
        #expect(abs(ScribeConfig.audioSeconds(forBytes: 80_000) - 2.5) < 1e-9)
    }

    // MARK: Pilot telemetry forwarding

    @Test func pilotEmitsBrainUsageAndRateLimitBeforeOutcomeAcrossTurns() async {
        let usage1 = BrainUsage(inputTokens: 3200, outputTokens: 120, cachedInputTokens: 2000)
        let usage2 = BrainUsage(inputTokens: 3800, outputTokens: 90, cachedInputTokens: 3000)
        let rateLimit = RateLimitStatus(harness: .codex, primary: RateLimitWindow(usedPercent: 72, windowMinutes: 300))

        let session = TelemetryFakeSession(turns: [
            ([.end(reply: nil, more: true)], [.usage(usage1, duration: .milliseconds(900)), .rateLimit(rateLimit)]),
            ([.end(reply: "All set.", more: false)], [.usage(usage2, duration: .milliseconds(600))]),
        ])
        let rig = PilotRig(brain: TelemetryFakeBrain(sessions: [session]))

        let outcome = await rig.run("do something complex")
        #expect(outcome == .done("All set."))
        let events = rig.events.get()

        let brainUsages = events.compactMap { if case .brainUsage(let u) = $0 { return u } else { return nil } }
        let rateLimits = events.compactMap { if case .rateLimit(let s) = $0 { return s } else { return nil } }
        #expect(brainUsages == [usage1, usage2])
        #expect(rateLimits == [rateLimit])

        let lastTelemetryIndex = events.lastIndex {
            switch $0 {
            case .brainUsage, .rateLimit: return true
            default: return false
            }
        }
        let outcomeIndex = events.firstIndex { if case .outcome = $0 { return true } else { return false } }
        #expect(lastTelemetryIndex != nil && outcomeIndex != nil && lastTelemetryIndex! < outcomeIndex!)
    }

    @Test func pilotEmitsOneShotSessionBrainUsage() async {
        let expected = BrainUsage(inputTokens: 5400, outputTokens: 110, cachedInputTokens: 1200)
        let rig = PilotRig(brain: DetailedOneShotBrain(plan: Plan(reply: "Tallinn.", steps: []), usage: expected))
        let outcome = await rig.run("what is the capital of Estonia")
        #expect(outcome == .done("Tallinn."))
        let brainUsages = rig.events.get().compactMap { if case .brainUsage(let u) = $0 { return u } else { return nil } }
        #expect(brainUsages == [expected])
    }

    @Test func pilotForwardsAdoptedSpeculationTelemetryAndDropsDiscardedSpeculationTelemetry() async {
        let adoptedUsage = BrainUsage(inputTokens: 1500, outputTokens: 40, cachedInputTokens: 1000)
        let discardedUsage = BrainUsage(inputTokens: 9999, outputTokens: 99, cachedInputTokens: 0)
        let adoptedSession = TelemetryFakeSession(turns: [
            ([.end(reply: "Done.", more: false)], [.usage(adoptedUsage, duration: .milliseconds(400))]),
        ])
        let discardedSession = TelemetryFakeSession(turns: [
            ([.end(reply: "Never used.", more: false)], [.usage(discardedUsage, duration: .milliseconds(400))]),
        ])
        let rig = PilotRig(brain: TelemetryFakeBrain(sessions: [discardedSession, adoptedSession]))
        rig.ax.front.set(AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 42))
        rig.ax.windowTitle.set("Grocery List")

        // First speculation is discarded when a different partial arrives; its telemetry must never emit.
        await rig.pilot.prepare("draft an email to Anna")
        await rig.pilot.prepare("summarize this note please")

        let outcome = await rig.run("summarize this note please")
        #expect(outcome == .done("Done."))
        let brainUsages = rig.events.get().compactMap { if case .brainUsage(let u) = $0 { return u } else { return nil } }
        #expect(brainUsages == [adoptedUsage])
    }
}

private struct DetailedOneShotBrain: Brain {
    let plan: Plan
    let usage: BrainUsage?

    func plan(_ request: BrainRequest) async throws -> Plan { plan }
    func planDetailed(_ request: BrainRequest) async throws -> (plan: Plan, usage: BrainUsage?) { (plan, usage) }
}

private final class TelemetryFakeBrain: Brain, @unchecked Sendable {
    private let sessions: Locked<[TelemetryFakeSession]>

    init(sessions: [TelemetryFakeSession]) {
        self.sessions = Locked(sessions)
    }

    func plan(_ request: BrainRequest) async throws -> Plan {
        Plan(reply: "unused", steps: [])
    }

    func open() async -> any BrainSession {
        sessions.mutate { list in list.removeFirst() }
    }
}

private final class TelemetryFakeSession: BrainSession, @unchecked Sendable {
    let telemetry: AsyncStream<BrainTelemetry>
    private let telemetrySink: AsyncStream<BrainTelemetry>.Continuation
    private let turns: Locked<[([PlanEvent], [BrainTelemetry])]>

    init(turns: [([PlanEvent], [BrainTelemetry])]) {
        self.turns = Locked(turns)
        (telemetry, telemetrySink) = AsyncStream.makeStream(of: BrainTelemetry.self, bufferingPolicy: .unbounded)
    }

    func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
        let next = turns.mutate { list in list.isEmpty ? ([.end(reply: nil, more: false)], []) : list.removeFirst() }
        let telemetrySink = telemetrySink
        return AsyncThrowingStream { continuation in
            let task = Task {
                for event in next.0 { continuation.yield(event) }
                continuation.finish()
                // Deliver telemetry slightly after `.end` to exercise `drainTelemetry` too.
                try? await Task.sleep(for: .milliseconds(10))
                for item in next.1 { telemetrySink.yield(item) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func drainTelemetry(within timeout: Duration) async {
        try? await Task.sleep(for: min(timeout, .milliseconds(30)))
    }

    func close() async {
        telemetrySink.finish()
    }
}
