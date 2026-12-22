import CoreGraphics
import Foundation
import Testing
import struct SuperdiveCore.AppInfo
import enum SuperdiveCore.ApprovalMode
import struct SuperdiveCore.Frame
import struct SuperdiveCore.OverlayDrawing
import enum SuperdiveCore.Outcome
import class SuperdiveCore.Pilot
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.Plan
import struct SuperdiveCore.ServiceSettings
import struct SuperdiveCore.Step
import struct SuperdiveCore.TargetWindow
import struct SuperdiveCore.Timing
import struct SuperdiveCore.TypedTexts
import struct SuperdiveCore.Usage

// G22: Send Feedback… opens a prefilled GitHub issue with the versions, the settings with nothing personal in them and a
// redacted log. FeedbackReport and FeedbackLog come from AppUISharedFeedbackReport.swift.

@Suite struct AppFeedbackTests {
    /// Words that stand for what the user said, typed, has on screen or wrote in Settings. None may reach the report.
    static let personal = ["Anna", "hunter2", "secret", "Apple Mail", "dinner", "42"]

    static let typing = Step(kind: .type, target: "the message field in Anna's chat", text: "my secret is hunter2")
    static let sending = Step(kind: .click, target: "the Send button to Anna", risky: true)

    static let events: [PilotEvent] = [
        .state(.routing),
        .state(.planning),
        .plan(Plan(reply: "Telling Anna about dinner", steps: [typing, sending])),
        .step(index: 0, typing),
        .target(CGRect(x: 10, y: 20, width: 30, height: 40), label: "Anna's chat"),
        .timing(Timing(.type, observe: .milliseconds(41), reflex: .milliseconds(300), ground: .zero, act: .milliseconds(18))),
        .stepFinished(index: 0),
        .note("Found Anna by its label"),
        .confirm(sending),
        .annotation(.zero, label: "Anna"),
        .reply("Anna's dinner is at 42 Main St"),
        .usage(Usage(input: 1204, output: 36)),
        .outcome(.failed("Couldn't find the Send button to Anna")),
        .state(.failed),
    ]

    static func log() -> FeedbackLog {
        var log = FeedbackLog()
        let start = ContinuousClock.now
        for (index, event) in events.enumerated() { log.record(event, at: start + .milliseconds(100 * index)) }
        return log
    }

    @Test func theLogKeepsWhatHappenedButNothingTheUserSaidTypedOrSaw() {
        let lines = Self.log().lines
        #expect(lines.count == Self.events.count)
        let text = lines.joined(separator: "\n")
        for word in Self.personal { #expect(!text.contains(word), "\(word)") }
        #expect(lines[0].hasSuffix("state routing"))
        #expect(lines[0].hasPrefix("    0.0 s"))
        #expect(lines[2].hasSuffix("plan 2 steps: type, click!"))
        #expect(lines[3].hasSuffix("step 1 type"))
        #expect(lines[5].hasSuffix("timing type observe 41, decide 300, ground 0, act 18 ms"))
        #expect(lines[8].hasSuffix("review click"))
        #expect(lines[12].hasSuffix("outcome failed"))
        #expect(lines[13].hasPrefix("    1.3 s"))
    }

    @Test func backgroundModeEventsLeaveOutTheAppWindowPointAndCrop() {
        let target = TargetWindow(app: AppInfo(name: "Anna's secret notes", bundleID: "com.example.secret"), windowID: 42)
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data("secret".utf8), format: .jpeg,
                          pixelSize: CGSize(width: 42, height: 42), displayFrame: CGRect(x: 42, y: 42, width: 42, height: 42))
        let lines = [PilotEvent.venue(.foreground), .venue(.background(target)), .agentCursor(CGPoint(x: 42, y: 42), .press),
                     .preview(frame)].map(FeedbackLog.line)
        #expect(lines == ["venue front", "venue background", "agent cursor press", "preview"])
    }

    @Test func reminderEventLogsWithoutText() {
        #expect(FeedbackLog.line(.reminder("Still working (5 min) — Stop anytime")) == "reminder")
    }

    @Test func drawingEventsRedactLabelsAndCoordinatesInFeedbackLog() {
        let circle = OverlayDrawing(shape: .circle, geometry: .rect(CGRect(x: 42, y: 42, width: 42, height: 42)),
                                    label: "Anna's secret hunter2", stepNumber: 2)
        let arrow = OverlayDrawing(shape: .arrow,
                                   geometry: .arrow(from: CGRect(x: 10, y: 10, width: 20, height: 20),
                                                    to: CGRect(x: 80, y: 90, width: 30, height: 30)),
                                   label: "Start here Anna")
        let lines = [PilotEvent.drawing(circle), .drawing(arrow), .clearDrawings].map(FeedbackLog.line)
        #expect(lines == ["drawing circle #2", "drawing arrow", "clear drawings"])
        let joined = lines.joined(separator: "\n")
        for word in Self.personal { #expect(!joined.contains(word), "\(word)") }
    }

    @Test func timingsKeepTheirNumbers() {
        let line = FeedbackLog.line(.timing(Timing(.click, observe: .milliseconds(41), reflex: .milliseconds(286),
                                                   ground: .milliseconds(3), act: .milliseconds(18))))
        #expect(line == "timing click observe 41, decide 286, ground 3, act 18 ms")
        let warm = FeedbackLog.line(.timing(Timing(.brain, firstStep: .milliseconds(380), turn: .milliseconds(820),
                                                   carriedSession: true)))
        #expect(warm == "timing brain (warm) first step 380 ms, end 820 ms")
        let cold = FeedbackLog.line(.timing(Timing(.brain, firstStep: .milliseconds(2_100), turn: .milliseconds(2_900),
                                                   carriedSession: false)))
        #expect(cold == "timing brain (cold) first step 2100 ms, end 2900 ms")
    }

    @Test func theLogKeepsOnlyTheLast80Events() {
        var log = FeedbackLog()
        for index in 0..<100 { log.record(.stepFinished(index: index)) }
        #expect(log.lines.count == FeedbackLog.capacity)
        #expect(log.lines.first?.hasSuffix("step 21 finished") == true)
        #expect(log.lines.last?.hasSuffix("step 100 finished") == true)
    }

    @Test func settingsShowNoInstructionsShortcutsOnlyAndChangedThresholds() {
        var app = AppPreferences()
        app.customInstructions = "Use Apple Mail for email. My password is hunter2."
        app.showInDock = true
        app.panelAnchor = .topRight
        var pilot = PilotSettings()
        pilot.approval = .countdown(seconds: 8)
        pilot.riskThreshold = 0.5
        pilot.sensitiveApps.append("com.example.secret")
        let lines = FeedbackReport.settingsLines(pilot: pilot, service: ServiceSettings(), app: app)
        let text = lines.joined(separator: "\n")
        for word in Self.personal { #expect(!text.contains(word), "\(word)") }
        #expect(lines.contains("custom instructions: set (49 characters)"))
        #expect(lines.contains("show in Dock: on"))
        #expect(lines.contains("panel: topRight"))
        #expect(lines.contains("approval: countdown 8 s"))
        #expect(lines.contains("keep focus: automatic"))
        #expect(lines.contains("sensitive apps: \(PilotSettings.builtInSensitiveApps.count + 1)"))
        #expect(lines.contains("thresholds: risk 0.50"))
        #expect(lines.contains("shortcuts: talk ⌥Space, type ⌥⇧Space"))
        let plain = FeedbackReport.settingsLines(pilot: PilotSettings(), service: ServiceSettings(), app: AppPreferences())
        #expect(plain.contains("custom instructions: none"))
        #expect(plain.contains("keep focus: automatic"))
        #expect(plain.contains("thresholds: defaults"))
        #expect(plain.contains("sensitive apps: \(PilotSettings.builtInSensitiveApps.count) (default)"))
        var older = PilotSettings()
        older.sensitiveApps = ["com.apple.Terminal"] // saved before the others were built in
        #expect(FeedbackReport.settingsLines(pilot: older, service: ServiceSettings(), app: AppPreferences())
            .contains("sensitive apps: \(PilotSettings.builtInSensitiveApps.count) (default)"))
        var offPilot = PilotSettings()
        offPilot.keepFocus = .off
        let offLines = FeedbackReport.settingsLines(pilot: offPilot, service: ServiceSettings(), app: AppPreferences())
        #expect(offLines.contains("keep focus: off"))
    }

    @Test func liveSteeringNotesNeverLeakCorrectionWordsIntoTraceOrFeedbackLog() {
        let secretCorrection = "send my password hunter2 to Anna"
        let correctionNote = PilotEvent.note(TypedTexts.correctionNote(secretCorrection))
        let steeredNote = PilotEvent.note("Re-planning: \(Pilot.steeredReason)")
        var typed = TypedTexts()
        let traceLines = [correctionNote, steeredNote].map { EventTrace.line($0, typed: &typed) }
        let feedbackLines = [correctionNote, steeredNote].map(FeedbackLog.line)
        for line in traceLines + feedbackLines {
            for word in Self.personal { #expect(!line.contains(word), "\(word) leaked in \(line)") }
            #expect(!line.contains(secretCorrection))
        }
        #expect(traceLines[0] == "note: Correction: <\(secretCorrection.count) characters>")
        #expect(feedbackLines == ["note", "note"])
    }

    @Test func typedModelsAndEffortShowAsCustom() {
        var service = ServiceSettings()
        service.speedPreset = .custom
        service.brainModel = "sk-SECRET-1"
        service.brainEffort = "SECRET-2"
        service.jevModel = "SECRET-3"
        service.jevVoiceModel = "SECRET-4"
        let text = FeedbackReport.settingsLines(pilot: PilotSettings(), service: service, app: AppPreferences())
            .joined(separator: "\n")
        #expect(!text.contains("SECRET"))
        #expect(text.contains("brain: claude-code, model custom, effort custom\njev: custom, open mic custom, 60 fps"))
        #expect(text.contains("speed preset: custom"))
        #expect(text.contains("action speed: balanced"))

        // Secrets left in custom model/effort fields never leak when another preset is active either.
        service.speedPreset = .fastest
        let fastestText = FeedbackReport.settingsLines(pilot: PilotSettings(), service: service, app: AppPreferences())
            .joined(separator: "\n")
        #expect(!fastestText.contains("SECRET"))
        #expect(fastestText.contains("brain: claude-code, model claude-haiku-5-5, effort low"))
        #expect(fastestText.contains("speed preset: fastest"))

        let suggested = FeedbackReport.settingsLines(pilot: PilotSettings(), service: ServiceSettings(), app: AppPreferences())
        #expect(suggested.contains("brain: claude-code, model claude-sonnet-5-5, effort low"))
        #expect(suggested.contains("jev: jev-1.14.0, open mic jev-1.16.0, 60 fps"))
        #expect(suggested.contains("speed preset: default"))
        #expect(suggested.contains("action speed: balanced"))
    }

    @Test func itOpensAPrefilledGitHubIssue() throws {
        let report = FeedbackReport(version: "0.1.0 (1)", system: "macOS 26.1.0", settings: ["brain: codex"],
                                    log: Self.log().lines)
        let components = try #require(URLComponents(url: report.url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "github.com")
        #expect(components.path == "/Siim/superdive/issues/new")
        let items = components.queryItems ?? []
        #expect(items.first { $0.name == "title" }?.value == "Feedback: Superdive 0.1.0 (1)")
        let body = try #require(items.first { $0.name == "body" }?.value)
        #expect(body == report.body)
        #expect(body.contains("Superdive 0.1.0 (1) · macOS 26.1.0"))
        #expect(body.contains("```\nbrain: codex\n```"))
        #expect(body.contains("Redacted log, last 14 events: kinds of events plus timings and counts, never words"))
        #expect(body.contains("plan 2 steps: type, click!"))
    }

    @Test func aPlusSignSurvivesTheLink() throws {
        let url = FeedbackReport.issueURL(title: "a+b", body: "⌘+Space")
        #expect(url.absoluteString.contains("a%2Bb"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "body" }?.value == "⌘+Space")
    }

    @Test func aLongLogDropsItsOldestLinesToFitTheLink() {
        let lines = (1...80).map { "line \($0) " + String(repeating: "x", count: 150) }
        let report = FeedbackReport(version: "1", system: "macOS", settings: [], log: lines)
        let url = report.url.absoluteString
        #expect(url.count <= FeedbackReport.maxURLLength)
        #expect(url.contains("line%2080%20"), "the newest line stays")
        #expect(!url.contains("line%201%20"), "the oldest go")
    }

    @Test func versionComesFromTheInfoPlist() {
        #expect(FeedbackReport.version(info: ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "7"]) == "0.1.0 (7)")
        #expect(FeedbackReport.version(info: ["CFBundleShortVersionString": "0.1.0"]) == "0.1.0")
        #expect(FeedbackReport.version(info: nil) == "?")
    }

    @Test func theDockMenuHasTalkTypeFeedbackAndSettings() {
        #expect(AppMenuItem.dock.map(\.title) == ["Talk", "Type", "Send Feedback…", "Settings…"])
        // Quit is macOS's own on every Dock menu; the menu-bar menu has its own.
        #expect(!AppMenuItem.dock.contains(.quit))
        #expect(AppMenuItem.quit.title == "Quit Superdive")
    }
}
