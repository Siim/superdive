import AppIntents
import Foundation
import SuperdiveCore

// MARK: - Ask Superdive

/// Sends a natural-language voice or typed command through Superdive's smart router (T3 Code or Mac).
struct AskSuperdiveIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Superdive"
    static let description = IntentDescription(
        "Send a voice command to your paired Mac or T3 Code server through Superdive."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(
        title: "Command",
        description: "The command or question to send to Superdive.",
        requestValueDialog: IntentDialog("What should Superdive do?")
    )
    var command: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "I didn't hear a command for Superdive.")
        }

        let controller = CarAppController.shared
        let reply = await controller.submitCommand(
            trimmed,
            targetThreadID: nil,
            forceTarget: nil,
            source: "siri"
        )
        let spoken = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        return .result(dialog: "\(spoken.isEmpty ? "Done." : spoken)")
    }
}

// MARK: - Tell T3 Code

/// Routes a prompt directly to the active or default T3 Code thread.
struct TellT3CodeIntent: AppIntent {
    static let title: LocalizedStringResource = "Tell T3 Code"
    static let description = IntentDescription(
        "Send a prompt or instruction straight to your paired T3 Code thread."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(
        title: "Message",
        description: "The prompt to send to T3 Code.",
        requestValueDialog: IntentDialog("What should I tell T3 Code?")
    )
    var message: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "I didn't hear a message for T3 Code.")
        }

        let controller = CarAppController.shared
        guard controller.isT3Paired else {
            return .result(dialog: "T3 Code isn't paired yet. Open Superdive Car Settings to scan your T3 Code QR code.")
        }

        let reply = await controller.submitCommand(
            trimmed,
            targetThreadID: controller.activeTargetThread?.id,
            forceTarget: .t3Code,
            source: "siri"
        )
        let spoken = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        return .result(dialog: "\(spoken.isEmpty ? "Sent to T3 Code." : spoken)")
    }
}

// MARK: - Check T3 Threads

/// Refreshes and reads out a concise spoken summary of active T3 Code threads.
struct CheckT3ThreadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Check T3 Threads"
    static let description = IntentDescription(
        "Read the status of your active T3 Code threads hands-free."
    )
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let controller = CarAppController.shared
        guard controller.isT3Paired else {
            return .result(dialog: "T3 Code isn't paired yet. Open Superdive Car Settings to pair it.")
        }

        await controller.refreshT3Code()

        if let error = controller.t3Error, !error.isEmpty, controller.t3Snapshot.threads.isEmpty {
            return .result(dialog: "Couldn't reach T3 Code: \(error)")
        }

        let threads = controller.t3Snapshot.threads
        guard !threads.isEmpty else {
            return .result(dialog: "You don't have any active T3 Code threads right now.")
        }

        let activeStatuses: Set<String> = ["running", "working", "active", "streaming", "in_progress", "executing"]
        let running = threads.filter { activeStatuses.contains($0.status.lowercased()) }
        let topNames = threads.prefix(4).map { thread in
            let status = thread.status.trimmingCharacters(in: .whitespacesAndNewlines)
            if status.isEmpty || status.lowercased() == "idle" {
                return thread.title
            }
            return "\(thread.title) (\(status))"
        }

        let summary: String
        if running.isEmpty {
            summary = "You have \(threads.count) T3 Code \(threads.count == 1 ? "thread" : "threads"): \(topNames.joined(separator: ", "))."
        } else {
            summary = "\(running.count) of \(threads.count) T3 Code threads are running: \(topNames.joined(separator: ", "))."
        }
        return .result(dialog: "\(summary)")
    }
}

// MARK: - Stop Superdive

/// Stops active speech, listening, Mac Superdive runs, and the active T3 Code thread.
struct StopSuperdiveIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Superdive"
    static let description = IntentDescription(
        "Stop current Mac automation, interrupt the active T3 Code thread, and silence speech."
    )
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let controller = CarAppController.shared
        controller.stopSpeaking()
        if controller.isListening {
            controller.stopListening(commit: false)
        }

        var stoppedTargets: [String] = []

        if controller.isMacPaired {
            await controller.sendMacControl(.stop)
            stoppedTargets.append("Mac")
        }

        if controller.isT3Paired, let thread = controller.activeTargetThread {
            await controller.interruptT3Thread(thread.id)
            stoppedTargets.append("T3 Code thread \(thread.title)")
        }

        if stoppedTargets.isEmpty {
            return .result(dialog: "Stopped Superdive.")
        }
        return .result(dialog: "Stopped \(stoppedTargets.joined(separator: " and ")).")
    }
}

// MARK: - Siri App Shortcuts Provider

struct SuperdiveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskSuperdiveIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Tell \(.applicationName)",
                "Command \(.applicationName)",
            ],
            shortTitle: "Ask Superdive",
            systemImageName: "mic.fill"
        )

        AppShortcut(
            intent: TellT3CodeIntent(),
            phrases: [
                "Tell T3 Code in \(.applicationName)",
                "Message T3 Code with \(.applicationName)",
            ],
            shortTitle: "Tell T3 Code",
            systemImageName: "terminal.fill"
        )

        AppShortcut(
            intent: CheckT3ThreadsIntent(),
            phrases: [
                "Check threads in \(.applicationName)",
                "Check T3 threads in \(.applicationName)",
                "List threads in \(.applicationName)",
            ],
            shortTitle: "Check T3 Threads",
            systemImageName: "list.bullet.rectangle.portrait"
        )

        AppShortcut(
            intent: StopSuperdiveIntent(),
            phrases: [
                "Stop \(.applicationName)",
                "Cancel \(.applicationName)",
            ],
            shortTitle: "Stop Superdive",
            systemImageName: "stop.circle.fill"
        )
    }
}
