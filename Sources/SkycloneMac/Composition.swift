import Foundation
import SkycloneCore

/// The real adapters, wired once and shared by the app and the CLI.
public final class Services: Sendable {
    public let eyes: ScreenCaptureEyes
    public let accessibility: AXAccessibility
    public let hands: CGEventHands
    public let apps: InstalledApps
    public let jev: JevClient
    public let reflexes: JevReflexes
    public let service: ServiceSettings

    public init(service: ServiceSettings = ServiceSettings(), jevKey: String?, cursor: CursorSpeed = .instant) {
        self.service = service
        eyes = ScreenCaptureEyes(settings: service)
        accessibility = .shared
        apps = .shared
        hands = CGEventHands(accessibility: .shared, apps: InstalledApps.shared, speed: cursor)
        jev = JevClient(apiKey: jevKey, model: service.jevModel, transport: URLSessionTransport())
        reflexes = JevReflexes(client: jev)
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

    /// A Pilot over these adapters with the given Brain and review gate.
    public func pilot(brain: any Brain, guardian: any ActionGuard, settings: PilotSettings = PilotSettings(),
                      overhearing: (any Overhearing)? = nil) -> Pilot {
        Pilot(ports: PilotPorts(eyes: eyes, accessibility: accessibility, reflexes: reflexes, brain: brain, hands: hands,
                                guardian: guardian, apps: apps, overhearing: overhearing), settings: settings)
    }
}

/// Stands in when no Brain is configured: simple commands still run through the Grammar and Router.
public struct NoBrain: Brain {
    public let reason: String
    public init(reason: String = "No Brain is configured. Pick Claude Code, Codex or Antigravity in Settings.") {
        self.reason = reason
    }
    public func plan(_ request: BrainRequest) async throws -> Plan { throw SkycloneError.brain(reason) }
}
