import CoreGraphics
import Darwin
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

@Suite struct DiagnosticLogTests {
    // MARK: - Helpers

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-diag-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileMode(_ url: URL) throws -> mode_t {
        var st = stat()
        #expect(Darwin.lstat(url.path, &st) == 0, "lstat failed for \(url.path)")
        return st.st_mode & 0o777
    }

    private func readLines(_ url: URL) throws -> [String] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func decodeRecords(_ url: URL) throws -> [DiagnosticRecord] {
        let decoder = JSONDecoder()
        return try readLines(url).map { line in
            try decoder.decode(DiagnosticRecord.self, from: Data(line.utf8))
        }
    }

    /// Recursively asserts that every JSON value in every line of `url` is strictly a number, boolean, nested object,
    /// or a closed enum raw value in `DiagnosticRecord.allowedEnumValues`.
    private func assertOnlyNumbersBoolsAndClosedEnums(_ url: URL) throws {
        let allowed = DiagnosticRecord.allowedEnumValues
        func check(_ value: Any, path: String) {
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    check(child, path: "\(path).\(key)")
                }
            } else if let array = value as? [Any] {
                for (index, child) in array.enumerated() {
                    check(child, path: "\(path)[\(index)]")
                }
            } else if let text = value as? String {
                #expect(allowed.contains(text), "non-enum string \(text) at \(path)")
            } else if value is NSNumber {
                // Covers JSON numbers and booleans.
            } else {
                Issue.record("unexpected JSON value type at \(path): \(type(of: value))")
            }
        }
        for (index, line) in try readLines(url).enumerated() {
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                "line \(index) is not a JSON object"
            )
            check(object, path: "line[\(index)]")
        }
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        await Starved.eventually(condition)
    }

    // MARK: - Type-safety and defaults

    @Test func defaultsMatchSpec() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        #expect(DiagnosticLog.defaultURL(home: home).path == "/Users/tester/Library/Logs/Superdive/superdive.log")
        #expect(DiagnosticLog.filePermissions == 0o600)
        #expect(DiagnosticLog.defaultMaxFileBytes == 1 << 20)
        #expect(DiagnosticLog.defaultMaxFiles == 5)
        #expect(DiagnosticLog.defaultFlushInterval <= .seconds(1))
    }

    @Test func recordTypesContainNoStringPropertiesByConstruction() {
        let record = DiagnosticRecord(tsMs: 1_700_000_000_000, runID: 1, elapsedMs: 0, kind: .runStart)
        for child in Mirror(reflecting: record).children {
            let typeName = String(describing: type(of: child.value))
            #expect(typeName != "String" && typeName != "Optional<String>",
                    "DiagnosticRecord.\(child.label ?? "?") must not be a String")
        }
        let durations = DiagnosticStateDurations()
        for child in Mirror(reflecting: durations).children {
            let typeName = String(describing: type(of: child.value))
            #expect(typeName == "Int", "DiagnosticStateDurations.\(child.label ?? "?") must be Int")
        }
    }

    @Test func voiceGateRecordsRoundTripWithOnlyAllowedEnumValues() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .seconds(60))

        var rec = DiagnosticRecord(tsMs: 1_700_000_001_000, runID: 0, elapsedMs: 0, kind: .voiceGate)
        rec.voiceGateResult = .droppedSideTalk
        rec.addressProbabilityPermille = 520
        rec.addressThresholdPermille = 650
        rec.inCall = false
        rec.wordCount = 5
        rec.appClass = .electron
        log.record(rec)
        log.flushSync()

        let decoded = try decodeRecords(logURL)
        #expect(decoded.count == 1)
        #expect(decoded[0].kind == .voiceGate)
        #expect(decoded[0].voiceGateResult == .droppedSideTalk)
        #expect(decoded[0].addressProbabilityPermille == 520)
        #expect(decoded[0].addressThresholdPermille == 650)
        #expect(decoded[0].inCall == false)
        #expect(decoded[0].wordCount == 5)
        #expect(decoded[0].appClass == .electron)

        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
    }

    @Test func holdRecordsRoundTripWithOnlyAllowedEnumValues() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .seconds(60))

        var run = DiagnosticRun(sink: log, sessionKind: .appVoice, brainKind: .codex)
        run.recordHold(.tier0Lookup, duration: .milliseconds(20))
        run.recordHold(.tier0Lookup, duration: .milliseconds(1500), timedOut: true, stepIndex: 0)
        run.recordHold(.speculationCancel, duration: .seconds(37))
        log.flushSync()

        let holds = try decodeRecords(logURL).filter { $0.kind == .hold }
        #expect(holds.count == 2, "a quick hold isn't worth a line")
        #expect(holds[0].holdKind == .tier0Lookup)
        #expect(holds[0].timedOut == true)
        #expect(holds[0].durationMs == 1500)
        #expect(holds[0].stepIndex == 0)
        #expect(holds[1].holdKind == .speculationCancel)
        #expect(holds[1].durationMs == 37_000)
        #expect(holds[1].timedOut == false)
        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
    }

    @Test func t3CommandRecordsRoundTripWithOnlyAllowedEnumValues() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .seconds(60))

        #expect(DiagnosticT3Command(.sendToThread(target: "secret thread", message: "secret words")) == .send)
        #expect(DiagnosticT3Command(.threadStatus(target: nil)) == .status)
        for (command, result) in zip(DiagnosticT3Command.allCases, DiagnosticT3Result.allCases) {
            var rec = DiagnosticRecord(tsMs: 1_700_000_002_000, runID: 0, elapsedMs: 0, kind: .t3Command)
            rec.t3Command = command
            rec.t3Result = result
            rec.durationMs = 412
            rec.t3ListMs = 190
            rec.t3CallMs = 210
            rec.alongside = true
            rec.sessionKind = .appVoice
            log.record(rec)
        }
        log.flushSync()

        let decoded = try decodeRecords(logURL)
        #expect(decoded.map(\.t3Command) == DiagnosticT3Command.allCases)
        #expect(decoded.map(\.t3Result) == DiagnosticT3Result.allCases)
        #expect(decoded.allSatisfy { $0.kind == .t3Command && $0.durationMs == 412 && $0.t3ListMs == 190 && $0.t3CallMs == 210 })
        #expect(decoded.allSatisfy { $0.alongside == true })
        let raw = try String(contentsOf: logURL, encoding: .utf8)
        #expect(raw.contains(#""kind":"t3_command""#) && raw.contains(#""t3_list_ms":190"#) && raw.contains(#""t3_call_ms":210"#))
        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
    }

    @Test func aPauseSaysItsCauseAsAnEnum() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .seconds(60))
        var run = DiagnosticRun(sink: log, sessionKind: .appVoice, brainKind: .codex)
        for cause in DiagnosticPauseCause.allCases { run.recordPause(cause, stepIndex: 2) }
        // A nudge ridden out counts however short it was: it is what the pauses are compared with.
        run.recordHold(.handMoving, duration: .milliseconds(160), stepIndex: 1)
        log.flushSync()
        let records = try decodeRecords(logURL)
        #expect(records.filter { $0.kind == .pause }.map(\.pauseCause) == DiagnosticPauseCause.allCases)
        #expect(records.filter { $0.kind == .pause }.allSatisfy { $0.stepIndex == 2 })
        #expect(records.filter { $0.kind == .hold }.map(\.holdKind) == [.handMoving])
        #expect(try String(contentsOf: logURL, encoding: .utf8).contains(#""pause_cause":"clicked""#))
        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
    }

    /// Runs `request` over fakes with a log; `during` runs as the first action goes out.
    private func loggedRun(_ request: String = "press cmd+n", holds: Int = 0, cut: ActionInterrupted? = nil,
                           during: @escaping @Sendable (Pilot) async -> Void) async throws -> [DiagnosticRecord] {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .seconds(60))
        let hands = RecordingHands()
        hands.holds.set(holds)
        hands.holdsForHand.set(true)
        if let cut { hands.cuts.set([cut]) }
        let pilot = Pilot(ports: PilotPorts(eyes: FakeEyes(), accessibility: FakeAccessibility(), reflexes: readyReflexes(),
                                            brain: ScriptedBrain([]), hands: hands, guardian: FakeGuard(),
                                            apps: FakeApps(), diagnostics: log))
        let first = Locked(true)
        let acted = Locked<Task<Void, Never>?>(nil)
        hands.onPerform.set { _ in
            guard first.mutate({ was in defer { was = false }; return was }) else { return }
            acted.set(Task { await during(pilot) })
        }
        _ = await pilot.run(request, sessionKind: .appVoice)
        await acted.get()?.value
        log.flushSync()
        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
        return try decodeRecords(logURL)
    }

    @Test func eachPauseIsLoggedOnceWithTheFirstCauseGiven() async throws {
        // The takeover cuts the action off, and the tap's own pause, with its cause, comes a moment later. What the user
        // does while it is paused is no cause of it.
        let records = try await loggedRun(cut: ActionInterrupted(partial: false)) { pilot in
            _ = await Starved.eventually { await pilot.isPaused }
            await pilot.pause(cause: .clicked)
            await pilot.pause(cause: .key)
            await pilot.pause(cause: nil)
            await pilot.resume()
        }
        #expect(records.compactMap(\.pauseCause) == [.clicked])
    }

    @Test func aDragLetGoOfForANudgeSaysTheMouseMoved() async throws {
        let records = try await loggedRun(cut: ActionInterrupted(partial: false, handMoved: true)) { pilot in
            _ = await Starved.eventually { await pilot.isPaused }
            await pilot.resume()
        }
        #expect(records.compactMap(\.pauseCause) == [.moved])
    }

    @Test func aPauseNobodyExplainedIsOther() async throws {
        let records = try await loggedRun(cut: ActionInterrupted(partial: false)) { pilot in
            _ = await Starved.eventually { await pilot.isPaused }
            await pilot.resume()
        }
        #expect(records.compactMap(\.pauseCause) == [.other])
    }

    @Test func aNudgeIsLoggedAsAHoldAndNoPause() async throws {
        let records = try await loggedRun(holds: 2) { _ in }
        #expect(records.filter { $0.holdKind == .handMoving }.count == 2)
        #expect(records.allSatisfy { $0.pauseCause == nil })
        #expect(records.contains { $0.kind == .runEnd && $0.outcome == .done })
    }

    // MARK: - Permissions and safety

    @Test func createsPrivateDirectoryAnd0600LogAndTightensLoosePermissions() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let nestedDir = root.appendingPathComponent("Logs/Superdive", isDirectory: true)
        let logURL = nestedDir.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .seconds(60))

        log.record(DiagnosticRecord(tsMs: 1000, runID: 7, elapsedMs: 0, kind: .runStart))
        log.flushSync()

        #expect(try fileMode(nestedDir) == 0o700)
        #expect(try fileMode(logURL) == 0o600)

        // Loosen permissions externally; the next flush must tighten back to 0600.
        #expect(Darwin.chmod(logURL.path, 0o644) == 0)
        #expect(try fileMode(logURL) == 0o644)
        log.record(DiagnosticRecord(tsMs: 1010, runID: 7, elapsedMs: 10, kind: .runEnd))
        log.flushSync()
        #expect(try fileMode(logURL) == 0o600)
        #expect(try decodeRecords(logURL).count == 2)
    }

    @Test func refusesToFollowSymlinkAtLogPath() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let decoy = root.appendingPathComponent("decoy.txt")
        try Data("untouched".utf8).write(to: decoy)
        let link = root.appendingPathComponent("superdive.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: decoy)

        let log = DiagnosticLog(url: link, flushInterval: .seconds(60))
        log.record(DiagnosticRecord(tsMs: 1000, runID: 1, elapsedMs: 0, kind: .runStart))
        log.flushSync()

        #expect(try String(contentsOf: decoy, encoding: .utf8) == "untouched")
    }

    // MARK: - Rotation

    @Test func rotatesAtMaxFileBytesKeepingFiveFilesWith0600AndWholeLines() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let logURL = root.appendingPathComponent("superdive.log")
        let maxBytes = 420
        let maxFiles = 5
        let log = DiagnosticLog(url: logURL, maxFileBytes: maxBytes, maxFiles: maxFiles, flushInterval: .seconds(60))

        // Write 60 records (~95 bytes each -> ~5.7 KB total, triggering >10 rotations).
        for index in 0..<60 {
            var record = DiagnosticRecord(tsMs: Int64(10_000 + index), runID: 1, elapsedMs: index, kind: .settle)
            record.settleReason = .afterAction
            record.durationMs = index
            record.timeoutMs = 600
            log.record(record)
        }
        log.flushSync()

        let fm = FileManager.default
        let files = [logURL] + (1..<maxFiles).map { log.rotatedURL($0) }
        for file in files {
            #expect(fm.fileExists(atPath: file.path), "expected \(file.lastPathComponent)")
            #expect(try fileMode(file) == 0o600, "mode of \(file.lastPathComponent) must be 0600")
            let attrs = try fm.attributesOfItem(atPath: file.path)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            #expect(size > 0 && size <= maxBytes, "\(file.lastPathComponent) size \(size) exceeded \(maxBytes)")
            try assertOnlyNumbersBoolsAndClosedEnums(file)
        }
        // Only 5 files are kept: .5 must not exist.
        #expect(!fm.fileExists(atPath: log.rotatedURL(maxFiles).path))

        // Oldest (.4) through newest (active) must be strictly increasing with no dropped/split lines in kept window.
        let ordered = try files.reversed().flatMap { try decodeRecords($0) }
        let elapsed = ordered.map(\.elapsedMs)
        #expect(elapsed == Array(elapsed.first!...elapsed.last!))
        #expect(elapsed.last == 59)
        #expect(elapsed.first! > 0, "oldest records rotated out after exceeding 5 files")
    }

    // MARK: - Auto-flush within <= 1 s

    @Test func flushesAutomaticallyWithinFlushIntervalAndOnDeinit() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .milliseconds(60))
        log.record(DiagnosticRecord(tsMs: 1_000, runID: 9, elapsedMs: 0, kind: .runStart))

        let appeared = await eventually {
            (try? Data(contentsOf: logURL)).map { !$0.isEmpty } ?? false
        }
        #expect(appeared, "record must auto-flush without explicit flush()")
        #expect(try decodeRecords(logURL).map(\.runID) == [9])

        // Verify deinit flushes buffered records even with a long timer.
        let deinitURL = root.appendingPathComponent("deinit.log")
        do {
            let scoped = DiagnosticLog(url: deinitURL, flushInterval: .seconds(60))
            scoped.record(DiagnosticRecord(tsMs: 2_000, runID: 11, elapsedMs: 0, kind: .runEnd))
        }
        #expect(try decodeRecords(deinitURL).map(\.runID) == [11])
    }

    // MARK: - Brain token extraction across harnesses

    @Test func claudeSessionExtractsTokensFromStreamAndResultEvenAfterEnd() async throws {
        let startEvent = ClaudeStream.event([
            "type": "message_start",
            "message": [
                "id": "msg_1", "role": "assistant",
                "usage": ["input_tokens": 2, "cache_creation_input_tokens": 3100, "cache_read_input_tokens": 100, "output_tokens": 1],
            ],
        ])
        let endLine = #"{"end":true,"reply":"Done","more":false}"#
        let deltaUsage = ClaudeStream.event([
            "type": "message_delta",
            "delta": ["stop_reason": "end_turn"],
            "usage": ["output_tokens": 42],
        ])
        let resultLine = #"""
        {"type":"result","subtype":"success","is_error":false,"duration_ms":900,"num_turns":1,"stop_reason":"end_turn","result":"","usage":{"input_tokens":2,"cache_creation_input_tokens":3100,"cache_read_input_tokens":100,"output_tokens":77},"session_id":"00000000-0000-0000-0000-000000000000"}
        """#
        let process = SessionProcess(turns: [[
            startEvent,
            ClaudeStream.delta(endLine + "\n"),
            ClaudeStream.event(["type": "content_block_stop", "index": 1]),
            deltaUsage,
            ClaudeStream.event(["type": "message_stop"]),
            resultLine,
        ]])
        let runner = SessionRunner(runner: FakeRunner(), process: process)
        let brain = ClaudeCodeBrain(model: "claude-sonnet-5-5", effort: "low", runner: runner,
                                    executable: URL(fileURLWithPath: "/opt/fake/bin/claude"),
                                    timeout: Starved.never, keepsWarmSpare: false)
        let session = try await brain.openSession()
        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(error == nil)
        #expect(events == [.end(reply: "Done", more: false)])

        let gotFinal = await eventually { await session.turnUsages[1]?.output == 77 }
        #expect(gotFinal)
        let usage = try #require(await session.turnUsages[1])
        #expect(usage == BrainUsage(input: 3202, cachedInput: 100, cacheWriteInput: 3100, output: 77))
        #expect(session.diagnosticSessionKind == .claudeStream)
        #expect(await session.diagnosticWarmSpare == false)
        await session.close()
    }

    @Test func codexExecAndAntigravityExtractBrainTokens() async throws {
        let codexUsage = try #require(CodexBrain.parseUsage(fakeResult(BrainFixtures.codexSuccessStdout)))
        #expect(codexUsage == BrainUsage(input: 17_849, cachedInput: 0, cacheWriteInput: 0, output: 134))

        let agUsage = try #require(AntigravityBrain.usage(ofTranscript: BrainFixtures.antigravityTranscript))
        #expect(agUsage == BrainUsage(input: 3_603 + 16_517, cachedInput: 16_517, cacheWriteInput: 0, output: 2_080))
    }

    @Test func codexAppServerSessionRecordsTurnUsageAndWarmSpare() async throws {
        let turnLines = [
            CodexWire.delta(#"{"end":true,"reply":"ok","more":false}"# + "\n"),
            CodexWire.usage(input: 4500, cached: 3000, output: 95),
            CodexWire.completed(),
        ]
        let process = CodexServerProcess(turns: [turnLines])
        let runner = CodexServerRunner(process)
        let brain = CodexBrain(model: "gpt-6-sol", effort: "low", runner: runner,
                               executable: URL(fileURLWithPath: "/opt/fake/bin/codex"),
                               timeout: Starved.never, maxSteps: PlanSchema.maxSteps,
                               home: FileManager.default.homeDirectoryForCurrentUser,
                               transport: .appServer, server: nil, keepsWarmSpare: true,
                               refillDelay: .seconds(60))
        await brain.prewarm()
        let session = try await brain.openSession()
        #expect(await session.diagnosticWarmSpare == true)
        #expect(session.diagnosticSessionKind == .codexAppServer)

        let (events, error) = await brainCollect(session.turn(BrainRequest(task: "x")))
        #expect(error == nil)
        #expect(events == [.end(reply: "ok", more: false)])

        let recorded = await eventually { await session.turnUsages[1] != nil }
        #expect(recorded)
        #expect(await session.turnUsages[1] == BrainUsage(input: 4500, cachedInput: 3000, cacheWriteInput: 0, output: 95))
        await session.close()
        await brain.shutdown()
    }

    // MARK: - End-to-end Pilot run (draft email with zero email words in log)

    /// Scripted streaming Brain that also reports per-turn BrainUsage and warm-spare metadata.
    private final class UsageStreamingBrain: Brain, @unchecked Sendable {
        private let plan: Plan
        private let usage: BrainUsage
        private let delay: Duration

        init(plan: Plan, usage: BrainUsage, delay: Duration = .milliseconds(15)) {
            self.plan = plan
            self.usage = usage
            self.delay = delay
        }

        var diagnosticBrainKind: DiagnosticBrainKind { .claudeCode }

        func plan(_ request: BrainRequest) async throws -> Plan { plan }

        func open() async -> any BrainSession {
            UsageSession(plan: plan, usage: usage, delay: delay)
        }
    }

    private final class UsageSession: BrainSession, @unchecked Sendable {
        private let plan: Plan
        private let usage: BrainUsage
        private let delay: Duration
        private let usages = Mutex<[Int: BrainUsage]>([:])
        private let turnCount = Mutex(0)

        init(plan: Plan, usage: BrainUsage, delay: Duration) {
            self.plan = plan
            self.usage = usage
            self.delay = delay
        }

        var diagnosticSessionKind: DiagnosticBrainSessionKind { .claudeStream }
        var diagnosticWarmSpare: Bool? { get async { true } }
        var turnUsages: [Int: BrainUsage] { get async { usages.withLock { $0 } } }

        func turn(_ request: BrainRequest) -> AsyncThrowingStream<PlanEvent, any Error> {
            let number = turnCount.withLock { count -> Int in
                count += 1
                return count
            }
            return AsyncThrowingStream { continuation in
                Task { [self] in
                    try? await Task.sleep(for: self.delay)
                    for step in self.plan.steps {
                        continuation.yield(.step(step))
                    }
                    self.usages.withLock { $0[number] = self.usage }
                    continuation.yield(.end(reply: self.plan.reply, more: self.plan.more))
                    continuation.finish()
                }
            }
        }

        func close() async {}
    }

    /// Guard fake that waits before approving so review_wait_ms is deterministically measurable.
    private final class DelayedGuard: ActionGuard, @unchecked Sendable {
        private let wait: Duration
        private let allow: Bool

        init(wait: Duration, allow: Bool = true) {
            self.wait = wait
            self.allow = allow
        }

        func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
            try? await Task.sleep(for: wait)
            return allow
        }
    }

    @Test func draftEmailRunLogsPerPhaseMetricsWithZeroEmailWords() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .milliseconds(250))

        let mailApp = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 42)
        let eyes = FakeEyes()
        eyes.app.set(mailApp)
        eyes.onSettle.set { try? await Task.sleep(for: .milliseconds(15)) }

        let ax = FakeAccessibility()
        ax.front.set(mailApp)
        ax.windowTitle.set("New Message — Anna Kask")
        ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Message Body",
                                 frame: CGRect(x: 100, y: 200, width: 500, height: 300),
                                 ownerBundleID: "com.apple.mail"))
        ax.elements.set([UIElement(id: 2, role: "AXButton", label: "Compose",
                                   frame: CGRect(x: 400, y: 80, width: 40, height: 30),
                                   ownerBundleID: "com.apple.mail")])

        // Compose click verify poll: first poll not done (0.2), second poll done (0.95).
        let verifyPoll = Mutex(0)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                var v = Verdict.found(obs, x: 0.42, y: 0.095, done: 0.1)
                v.usage = Usage(input: 600, output: 12)
                return v
            }
            if ask.doneWhen != nil {
                let n = verifyPoll.withLock { c -> Int in c += 1; return c }
                var v = Verdict.done(obs, n >= 2 ? 0.95 : 0.2)
                v.usage = Usage(input: 450, output: 4)
                return v
            }
            var v = Verdict.done(obs)
            v.usage = Usage(input: 300, output: 3)
            return v
        }

        let plan = Plan(
            reply: "Drafted the email to Anna Kask about Project Falcon.",
            steps: [
                Step(kind: .click, target: "the Compose button", doneWhen: "a New Message window is open"),
                Step(kind: .type, text: "Hi Anna,\nSecret Project Falcon launches Friday at 14:00.", risky: true),
            ]
        )
        let brain = UsageStreamingBrain(
            plan: plan,
            usage: BrainUsage(input: 3201, cachedInput: 1000, cacheWriteInput: 200, output: 185),
            delay: .milliseconds(20)
        )
        let hands = RecordingHands()
        let guardian = DelayedGuard(wait: .milliseconds(30), allow: true)

        var settings = PilotSettings()
        settings.verifyTimeout = .seconds(2)

        let pilot = Pilot(
            ports: PilotPorts(
                eyes: eyes, accessibility: ax, reflexes: reflexes, brain: brain,
                hands: hands, guardian: guardian, apps: FakeApps(names: ["Mail", "Notes"]),
                diagnostics: log
            ),
            settings: settings
        )

        let outcome = await pilot.run(
            "write Anna Kask an email about Secret Project Falcon at anna@example.com",
            sessionKind: .appTyped
        )
        // Step 2 (type) has no doneWhen, so Pilot withholds the unverified Brain reply.
        #expect(outcome == .done(nil))

        // File must exist, be 0600, contain only numbers/bools/closed enums, and ZERO email words.
        #expect(try fileMode(logURL) == 0o600)
        try assertOnlyNumbersBoolsAndClosedEnums(logURL)

        let raw = try String(contentsOf: logURL, encoding: .utf8)
        let forbidden = [
            "Anna", "Kask", "Falcon", "Secret", "Friday", "14:00", "anna@example.com",
            "Compose", "New Message", "Message Body", "Mail", "com.apple.mail", "Drafted",
        ]
        for word in forbidden {
            #expect(!raw.localizedCaseInsensitiveContains(word), "forbidden word '\(word)' leaked into diagnostic log")
        }

        let records = try decodeRecords(logURL)
        let start = try #require(records.first { $0.kind == .runStart })
        #expect(start.sessionKind == .appTyped)
        #expect(start.brain == .claudeCode)
        #expect(start.appClass == .appKit)

        let states = records.filter { $0.kind == .state }
        #expect(states.map(\.state) == [.routing, .planning, .acting, .confirming, .acting, .done])
        let confirmingExit = try #require(states.first { $0.prevState == .confirming })
        #expect((confirmingExit.prevStateMs ?? 0) >= 20)

        let brainTurn = try #require(records.first { $0.kind == .brainTurn })
        #expect(brainTurn.turn == 1)
        #expect(brainTurn.turnReason == .initial)
        #expect(brainTurn.brainSession == .claudeStream)
        #expect(brainTurn.warmSpare == true)
        #expect((brainTurn.firstStepMs ?? 0) >= 15)
        #expect((brainTurn.turnMs ?? 0) >= 15)
        #expect(brainTurn.steps == 2)
        #expect(brainTurn.inputTokens == 3201)
        #expect(brainTurn.cachedInputTokens == 1000)
        #expect(brainTurn.cacheWriteInputTokens == 200)
        #expect(brainTurn.outputTokens == 185)

        let verifyRecords = records.filter { $0.kind == .jevCall && $0.callKind == .verify }
        #expect(verifyRecords.count == 2)
        #expect(verifyRecords.map(\.poll) == [1, 2])
        #expect(verifyRecords.map(\.passed) == [false, true])
        #expect(verifyRecords.allSatisfy { $0.inputTokens == 450 && $0.outputTokens == 4 })

        let settleRecords = records.filter { $0.kind == .settle }
        #expect(settleRecords.count >= 3)
        #expect(settleRecords.contains { $0.settleReason == .afterAction })
        #expect(settleRecords.contains { $0.settleReason == .verify })

        let review = try #require(records.first { $0.kind == .review })
        #expect(review.stepKind == .type)
        // Typing a risky newline in Mail on a "write" request triggers off-scope / recipient explicit review.
        #expect(review.confirmMode == .explicit)
        #expect(review.reviewResult == .approved)
        #expect((review.waitMs ?? 0) >= 20)
        #expect(review.appClass == .appKit)

        let summary = try #require(records.last { $0.kind == .runEnd })
        #expect(summary.outcome == .done)
        #expect(summary.sessionKind == .appTyped)
        #expect(summary.appClass == .appKit)
        #expect(summary.fastPath == .brain)
        #expect(summary.brainTurns == 1)
        #expect(summary.brainInputTokens == 3201)
        #expect(summary.brainCachedInputTokens == 1000)
        #expect(summary.brainCacheWriteInputTokens == 200)
        #expect(summary.brainOutputTokens == 185)
        #expect(summary.verifyPolls == 2)
        #expect((summary.settleCount ?? 0) >= 3)
        #expect((summary.settleMs ?? 0) >= 30)
        #expect(summary.reviewCount == 1)
        #expect((summary.reviewWaitMs ?? 0) >= 20)
        #expect(summary.jevCalls == 3) // 1 locate + 2 verify polls
        #expect(summary.jevInputTokens == 600 + 450 + 450)
        #expect(summary.jevOutputTokens == 12 + 4 + 4)
        #expect(summary.stepsExecuted == 2)
        #expect((summary.stateMs?.confirming ?? 0) >= 20)
        #expect((summary.totalMs ?? 0) >= (summary.engineMs ?? 0))
    }

    @Test func logsSensitiveAppClassAndFastPathRuns() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .milliseconds(250))

        // 1. Sensitive app (Terminal) with explicit review declined.
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 99)
        let eyes = FakeEyes()
        eyes.app.set(terminal)
        let ax = FakeAccessibility()
        ax.front.set(terminal)
        let guardian = FakeGuard()
        guardian.answer.set(false)
        let pilot = Pilot(ports: PilotPorts(
            eyes: eyes,
            accessibility: ax,
            reflexes: readyReflexes(),
            brain: ScriptedBrain([Plan(steps: [Step(kind: .key, keys: "cmd+k")])]),
            hands: RecordingHands(),
            guardian: guardian,
            apps: FakeApps(names: ["Terminal", "Notes"]),
            diagnostics: log
        ))
        let outcome = await pilot.run("clear the terminal screen", sessionKind: .cliRun)
        if case .stopped = outcome {} else { Issue.record("expected stopped, got \(outcome)") }

        // 2. Grammar fast path (0 Brain turns, 0 Jev calls) in a non-sensitive app.
        let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 100)
        eyes.app.set(notes)
        ax.front.set(notes)
        let fastOutcome = await pilot.run("open Notes", sessionKind: .cliListen)
        #expect(fastOutcome == .done(nil))

        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
        let raw = try String(contentsOf: logURL, encoding: .utf8)
        #expect(!raw.contains("Terminal") && !raw.contains("com.apple.Terminal") && !raw.contains("cmd+k")
                && !raw.contains("Notes"))

        let ends = try decodeRecords(logURL).filter { $0.kind == .runEnd }
        #expect(ends.count == 2)
        #expect(ends[0].sessionKind == .cliRun)
        #expect(ends[0].appClass == .sensitive)
        #expect(ends[0].outcome == .stopped)
        #expect(ends[0].reviewCount == 1)

        #expect(ends[1].sessionKind == .cliListen)
        #expect(ends[1].appClass == .appKit)
        #expect(ends[1].fastPath == .grammar)
        #expect(ends[1].brainTurns == 0)
        #expect(ends[1].jevCalls == 0)
        #expect(ends[1].outcome == .done)
    }

    /// Steps the app hands over ready-made (a T3 Code thread to show) run without the Router or Brain, logged as such.
    @Test func presetStepsRunWithoutTheBrainAndLogTheirPath() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("superdive.log")
        let log = DiagnosticLog(url: logURL, flushInterval: .milliseconds(250))

        let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 100)
        let eyes = FakeEyes()
        eyes.app.set(notes)
        let ax = FakeAccessibility()
        ax.front.set(notes)
        let brain = ScriptedBrain([])
        let hands = RecordingHands()
        let pilot = Pilot(ports: PilotPorts(
            eyes: eyes,
            accessibility: ax,
            reflexes: readyReflexes(),
            brain: brain,
            hands: hands,
            guardian: FakeGuard(),
            apps: FakeApps(names: ["Notes", "T3 Code (Nightly)"]),
            diagnostics: log
        ))
        // Words the Grammar can't read and that would otherwise go to the Brain.
        let outcome = await pilot.run("Open the T3 Code thread \"Build fixes\" and look around", sessionKind: .appVoice,
                                      preset: Plan(steps: [Step(kind: .openApp, app: "Notes")]))
        #expect(outcome == .done(nil))
        #expect(brain.requests.get().isEmpty)
        #expect(hands.actions.get() == [.openApp("Notes")])

        try assertOnlyNumbersBoolsAndClosedEnums(logURL)
        let ends = try decodeRecords(logURL).filter { $0.kind == .runEnd }
        #expect(ends.count == 1)
        #expect(ends.first?.fastPath == .preset)
        #expect(ends.first?.brainTurns == 0)
    }
}
