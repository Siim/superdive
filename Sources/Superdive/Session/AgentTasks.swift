import Foundation
import SuperdiveMac
import enum SuperdiveCore.AgentCheck
import enum SuperdiveCore.AgentEnd
import protocol SuperdiveCore.AgentHost
import enum SuperdiveCore.AgentNeed
import struct SuperdiveCore.AgentProblem
import struct SuperdiveCore.AgentTask
import struct SuperdiveCore.AgentView
import struct SuperdiveCore.AppInfo
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.RunningApp
import struct SuperdiveCore.ServiceSettings

/// What the app does for coding agents: their tasks run in the user's own session, on the HUD, with the same review
/// cards and the same Stop; their looks at a window go through the vision engine the user chose.
@MainActor
final class AgentTasks: AgentHost {
    private let session: LiveSessionController
    private let settings: SettingsStore
    private let keys: KeyStore
    private let isComposing: @MainActor () -> Bool
    private let isGranted: @MainActor (Permission) -> Bool
    /// The vision engine for checks, kept while the settings and keys it was made from hold.
    private var vision: (config: VisionConfig, services: Services)?

    private struct VisionConfig: Equatable {
        var service: ServiceSettings
        var jevKey: String?
        var groqKey: String?
    }

    init(session: LiveSessionController, settings: SettingsStore, keys: KeyStore = KeyStore(),
         isGranted: @escaping @MainActor (Permission) -> Bool = { Permissions.status($0) == .granted },
         isComposing: @escaping @MainActor () -> Bool) {
        self.session = session
        self.settings = settings
        self.keys = keys
        self.isGranted = isGranted
        self.isComposing = isComposing
    }

    func userActivity() -> String? {
        if session.hasTask, !session.agentTaskRunning { return "The user's own task is running." }
        if isComposing() { return "The user is typing to Superdive." }
        // An open mic that only listens doesn't count: it is on for hours, and what the user says to it goes first anyway.
        if session.isDictating || session.isFinishingDictation || session.checkingSentences
            || (session.micLive && !session.micStaysOpen) {
            return "The user is talking to Superdive."
        }
        return nil
    }

    func problem(for need: AgentNeed) -> String? {
        if ScreenLock.isLocked() { return "The Mac is locked. Nothing can be seen or done until the user unlocks it." }
        let needed: [Permission] = need == .act ? Permission.setupRows.filter(\.isRequired) : [.screenRecording, .accessibility]
        if let missing = needed.first(where: { !isGranted($0) }) {
            return "Superdive needs \(missing.title) first. Ask the user to allow it: Superdive in the menu bar, then Setup."
        }
        guard need != .look, let missing = session.visionProblem else { return nil }
        return "Superdive has no vision engine to judge the screen with yet. Tell the user: \(missing)"
    }

    func runningApps() -> [RunningApp] { AgentSight.runningApps() }

    func sensitiveApps() -> [String] { settings.pilot.sensitiveApps }

    func run(_ task: AgentTask, in app: AppInfo?, from client: String,
             onEvent: @escaping @Sendable (PilotEvent) -> Void) async -> AgentEnd {
        guard userActivity() == nil else { return .busy }
        return await session.runAgentTask(task, in: app, from: client, onEvent: onEvent)
    }

    func see(_ app: AppInfo, window: String?) async throws -> AgentView {
        try await AgentSight(service: settings.service).see(app, window: window)
    }

    func check(_ statements: [String], in app: AppInfo, window: String?,
               within: Duration) async throws -> (results: [AgentCheck.Result], title: String?) {
        let config = VisionConfig(service: settings.service, jevKey: keys.key(.jev), groqKey: keys.key(.groq))
        let services: Services
        if let vision, vision.config == config {
            services = vision.services
        } else {
            services = Services(service: config.service, jevKey: config.jevKey, groqKey: config.groqKey)
            vision = (config, services)
        }
        return try await AgentSight(service: config.service)
            .check(statements, in: app, window: window, within: within, by: services.reflexes)
    }
}
