import CoreGraphics
import Foundation
import Testing
import SuperdiveCore
@testable import superdive_cli

// G30: SettingsStore memory management, FeedbackReport / EventTrace / CLI redaction, and SettingsView / AppModel wiring.

@MainActor
@Suite struct AppMemorySettingsTests {
    @Test func settingsStoreManagesMemoriesAndPreservesMemoryEnabledOnThresholdReset() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("superdive-app-mem-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("memory.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "superdive.tests.memory.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let memoryStore = MemoryStore(fileURL: file)
        let settings = SettingsStore(defaults: defaults, memoryStore: memoryStore)
        #expect(!settings.pilot.memoryEnabled)
        #expect(settings.memories.isEmpty)

        // Opt-in toggle persists in UserDefaults and survives resetThresholds().
        settings.pilot.memoryEnabled = true
        settings.pilot.riskThreshold = 0.8
        settings.resetThresholds()
        #expect(settings.pilot.memoryEnabled)
        #expect(settings.pilot.riskThreshold == PilotSettings().riskThreshold)
        #expect(SettingsStore(defaults: defaults, memoryStore: memoryStore).pilot.memoryEnabled)

        // Adding via MemoryStore reflects after reloadMemory(); deleting and resetting update memories & fire hook.
        let saved = try await memoryStore.remember("my work email is alex@acme.com").entry
        _ = try await memoryStore.remember("my office is in Tallinn")
        await settings.reloadMemory()
        #expect(settings.memories.count == 2)

        await settings.removeMemory(id: saved.id)
        #expect(settings.memories.map(\.fact) == ["my office is in Tallinn"])

        var resetHookFired = false
        settings.onMemoryReset = { resetHookFired = true }
        await settings.resetMemory()
        #expect(settings.memories.isEmpty)
        #expect(resetHookFired)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

@Suite struct AppMemoryRedactionTests {
    static let memoryFacts = [
        "my work email is alex@acme.com",
        "my home address is Kalamaja 12, Tallinn",
    ]
    static let leakedTokens = ["alex@acme.com", "Kalamaja 12", "my work email", "my home address"]

    @Test func feedbackReportNeverLeaksStoredMemoryContent() {
        var pilot = PilotSettings()
        pilot.memoryEnabled = true
        let lines = FeedbackReport.settingsLines(pilot: pilot, service: ServiceSettings(), app: AppPreferences(),
                                                 memoryCount: Self.memoryFacts.count)
        #expect(lines.contains("memory: on (2 facts)"))

        var log = FeedbackLog()
        let start = ContinuousClock.now
        let events: [PilotEvent] = [
            .state(.routing),
            .plan(Plan(reply: "Your work email is alex@acme.com.", steps: [
                Step(kind: .type, target: "the To field", text: "alex@acme.com"),
                Step(kind: .say, text: "Saved: my work email is alex@acme.com"),
            ])),
            .reply("Your work email is alex@acme.com and address is Kalamaja 12, Tallinn."),
            .note("Matched memory: my work email is alex@acme.com"),
            .outcome(.done("Sent to alex@acme.com.")),
        ]
        for (idx, event) in events.enumerated() { log.record(event, at: start + .milliseconds(idx * 50)) }

        let report = FeedbackReport(version: "0.1.0 (1)", system: "macOS 26.0.0", settings: lines, log: log.lines)
        let combined = report.body + "\n" + report.url.absoluteString
        for token in Self.leakedTokens {
            #expect(!combined.localizedCaseInsensitiveContains(token), "FeedbackReport leaked \(token)")
        }

        let offLines = FeedbackReport.settingsLines(pilot: PilotSettings(), service: ServiceSettings(), app: AppPreferences(),
                                                    memoryCount: 0)
        #expect(offLines.contains("memory: off (0 facts)"))
    }

    @Test func eventTraceAndCLITraceRedactStoredMemoryContentEverywhere() {
        let events: [PilotEvent] = [
            .state(.routing),
            .plan(Plan(reply: "Your work email is alex@acme.com.", steps: [
                Step(kind: .click, target: "the row for alex@acme.com"),
                Step(kind: .wait, doneWhen: "the field shows Kalamaja 12, Tallinn"),
                Step(kind: .say, text: "my work email is alex@acme.com"),
            ])),
            .step(index: 0, Step(kind: .click, target: "the row for alex@acme.com")),
            .target(CGRect(x: 0, y: 0, width: 100, height: 20), label: "alex@acme.com"),
            .annotation(CGRect(x: 0, y: 0, width: 100, height: 20), label: "Send to alex@acme.com"),
            .reply("Your work email is alex@acme.com and your address is Kalamaja 12, Tallinn."),
            .note("Using memory: my work email is alex@acme.com"),
            .outcome(.done("Your work email is alex@acme.com.")),
            .outcome(.failed("Couldn't find alex@acme.com in contacts.")),
        ]

        var traceTracker = TypedTexts()
        var cliTracker = TypedTexts()
        let traceLines = events.map { EventTrace.line($0, typed: &traceTracker, memories: Self.memoryFacts) }
        let cliLines = events.compactMap { EventText.line($0, typed: &cliTracker, memories: Self.memoryFacts) }

        for line in traceLines + cliLines {
            for token in Self.leakedTokens {
                #expect(!line.localizedCaseInsensitiveContains(token), "leaked \(token) in \(line)")
            }
        }
        #expect(traceLines.contains { $0.contains("<13 characters>") })
    }

    @MainActor
    @Test func eventTraceSensorsHidesRememberCommandRequest() {
        let session = HUDTestSession()
        session.request = "remember my work email is alex@acme.com"
        let line = EventTrace.sensors(hud: HUDModel(session: session, settings: SettingsStore()), session: session)
        #expect(!line.contains("alex@acme.com"))
        #expect(line.contains("request <39 characters>"))
    }
}

@Suite struct AppMemoryWiringTests {
    @Test func settingsViewHasMemorySectionWithToggleListDeleteAndReset() throws {
        let view = try AppSource("Sources/Superdive/Settings/SettingsView.swift")
        let body = try #require(view.body(of: "var body: some View"))
        #expect(body.contains("memorySection"))
        let section = try #require(view.body(of: "private var memorySection: some View"))
        #expect(section.contains("Toggle(\"Remember facts across sessions\", isOn: $settings.pilot.memoryEnabled)"))
        #expect(section.contains("ForEach(settings.memories)"))
        #expect(section.contains("settings.removeMemory(id: entry.id)"))
        #expect(section.contains("Button(\"Reset memory\", role: .destructive)"))
        #expect(section.contains("settings.resetMemory()"))
    }

    @Test func appModelPassesMemoriesToTraceAndCountOnlyToFeedback() throws {
        let model = try AppSource("Sources/Superdive/AppModel.swift")
        let start = try #require(model.body(of: "func start()"))
        #expect(start.contains("memories: self.settings.memoryStore.currentFacts"))
        let feedback = try #require(model.body(of: "func sendFeedback()"))
        #expect(feedback.contains("memoryCount: settings.memories.count"))
    }
}
