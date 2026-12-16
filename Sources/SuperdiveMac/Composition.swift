import Foundation
import SuperdiveCore
import Synchronization

/// The real adapters, wired once and shared by the app and the CLI.
public final class Services: Sendable {
    public let eyes: ScreenCaptureEyes
    public let accessibility: AXAccessibility
    public let hands: CGEventHands
    /// Stops the action in flight when the user takes over (`CGEventHands`). Engage it from the takeover tap; release
    /// it on Resume and before each task.
    public let brake: ActionBrake
    public let apps: InstalledApps
    public let jev: JevClient
    public let reflexes: JevReflexes
    public let service: ServiceSettings

    private struct AppClassKey: Hashable {
        var pid: Int32
        var bundleID: String?
        var sensitiveApps: [String]
    }

    private static let appClassCache = Mutex<[AppClassKey: AppClass]>([:])

    public init(service: ServiceSettings = ServiceSettings(), jevKey: String?, actionSpeed: ActionSpeed = .balanced,
                jevTransport: any HTTPTransport = URLSessionTransport()) {
        self.service = service
        eyes = ScreenCaptureEyes(settings: service)
        accessibility = .shared
        apps = .shared
        let brake = ActionBrake()
        self.brake = brake
        hands = CGEventHands(accessibility: .shared, apps: InstalledApps.shared, actionSpeed: actionSpeed, brake: brake)
        jev = JevClient(apiKey: jevKey, model: service.jevModel, transport: jevTransport)
        reflexes = JevReflexes(client: jev)
    }

    public convenience init(service: ServiceSettings = ServiceSettings(), jevKey: String?, cursor: CursorSpeed,
                            jevTransport: any HTTPTransport = URLSessionTransport()) {
        self.init(service: service, jevKey: jevKey, actionSpeed: ActionSpeed(cursorSpeed: cursor),
                  jevTransport: jevTransport)
    }

    /// Cached `AppClassifier.appClass` lookup so diagnostic logging doesn't re-read app Info.plists on every event.
    public static func classifyApp(_ app: AppInfo, sensitiveApps: [String]) -> AppClass {
        let key = AppClassKey(pid: app.pid, bundleID: app.bundleID, sensitiveApps: sensitiveApps)
        if let cached = appClassCache.withLock({ $0[key] }) { return cached }
        let classified = AppClassifier.appClass(of: app, sensitiveApps: sensitiveApps)
        appClassCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
            cache[key] = classified
        }
        return classified
    }

    /// Pays the first-call costs up front, in parallel: the Jev connection and the first walk of the apps
    /// that own menu-bar status items (70–190 ms cold). Returns whether Jev answered.
    @discardableResult
    public func warmUp() async -> Bool {
        async let extras: Void = accessibility.prepareMenuBarExtras()
        let jevReady = await jev.prewarm()
        await extras
        return jevReady
    }

    /// A Pilot over these adapters with the given Brain and review gate. `eyes` replaces `self.eyes`, e.g. with
    /// `TaskEyes` over it so capture can pause with the task; `hands` replaces `self.hands`, e.g. with `TaskHands`;
    /// `stage` enables background venue selection when `settings.backgroundMode` is on.
    public func pilot(brain: any Brain, guardian: any ActionGuard, settings: PilotSettings = PilotSettings(),
                      overhearing: (any Overhearing)? = nil, memory: (any MemoryStoring)? = nil,
                      eyes: (any Eyes)? = nil, hands: (any Hands)? = nil,
                      diagnostics: (any DiagnosticSink)? = nil, stage: (any Stage)? = nil) -> Pilot {
        Pilot(ports: PilotPorts(eyes: eyes ?? self.eyes, accessibility: accessibility, reflexes: reflexes, brain: brain,
                                hands: hands ?? self.hands, guardian: guardian, apps: apps, overhearing: overhearing,
                                memory: memory, diagnostics: diagnostics, classifyApp: Self.classifyApp, stage: stage),
              settings: service.effectivePilotSettings(from: settings))
    }

    /// A macOS `Stage` over these foreground adapters for background mode (`superdive run --background`).
    public func stage(sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                      eyes: (any Eyes)? = nil, hands: (any Hands)? = nil,
                      backgroundHands: @escaping MacStage.BackgroundHandsFactory = { _, _, _ in
                          MacStage.defaultUnavailableHands
                      }) -> MacStage {
        MacStage(foregroundEyes: eyes ?? self.eyes, foregroundAccessibility: accessibility,
                 foregroundHands: hands ?? self.hands, service: service, sensitiveApps: sensitiveApps,
                 backgroundHands: backgroundHands)
    }
}

/// Picks the Brain from the service settings. Nil (`--brain none`) keeps only the Grammar and Router fast paths.
public enum BrainChoice {
    public static func make(_ service: ServiceSettings?) -> any Brain {
        guard let service else { return NoBrain(reason: "Started with --brain none.") }
        return BrainFactory.make(settings: service, runner: FoundationProcessRunner())
    }
}

/// Stands in when no Brain is configured: simple commands still run through the Grammar and Router.
public struct NoBrain: Brain {
    public let reason: String
    public var diagnosticBrainKind: DiagnosticBrainKind { .none }
    public init(reason: String = "No Brain is configured. Pick Claude Code, Codex or Antigravity in Settings.") {
        self.reason = reason
    }
    public func plan(_ request: BrainRequest) async throws -> Plan { throw SuperdiveError.brain(reason) }
}
