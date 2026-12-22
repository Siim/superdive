import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// The real adapters, wired once and shared by the app and the CLI.
public final class Services: Sendable {
    /// Process-wide MLX model manager shared across `AppModel`, `LiveSessionController`, and `Services` so loaded GPU
    /// weights stay warm across tasks and Settings/onboarding share live download state.
    public static let sharedMLXManager = MLXModelManager()

    public let eyes: ScreenCaptureEyes
    public let accessibility: AXAccessibility
    public let hands: CGEventHands
    /// Stops the action in flight when the user takes over (`CGEventHands`). Engage it from the takeover tap; release
    /// it on Resume and before each task.
    public let brake: ActionBrake
    public let apps: InstalledApps
    public let jev: JevClient
    public let jevReflexes: JevReflexes
    public let ocr: AppleVisionOCR
    public let mlxManager: MLXModelManager
    public let mlxVisionEngine: MLXVisionEngine
    public let ollamaVisionEngine: OllamaVisionEngine
    public let groqVisionEngine: GroqVisionEngine
    public let reflexes: any Reflexes
    public let service: ServiceSettings
    private let hasJevKeyValue: Bool
    private let hasGroqKeyValue: Bool
    /// Session-scoped self-test cache for opt-in BG6 simulated native background clicks (runs lazily on first attempt).
    private let backgroundClickSelfTest: SimulatedBackgroundClickSelfTest

    private struct AppClassKey: Hashable {
        var pid: Int32
        var bundleID: String?
        var sensitiveApps: [String]
    }

    private static let appClassCache = Mutex<[AppClassKey: AppClass]>([:])

    public init(service: ServiceSettings = ServiceSettings(), jevKey: String?, groqKey: String? = nil,
                actionSpeed: ActionSpeed = .balanced,
                jevTransport: any HTTPTransport = URLSessionTransport.shared,
                groqTransport: any HTTPTransport = GroqURLSessionTransport.shared,
                mlxManager: MLXModelManager = Services.sharedMLXManager,
                onSyntheticPointer: (@Sendable (CGPoint) -> Void)? = nil) {
        self.service = service
        self.mlxManager = mlxManager
        let trimmedJevKey = jevKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasKey = trimmedJevKey?.isEmpty == false
        self.hasJevKeyValue = hasKey
        let trimmedGroqKey = groqKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasGroqKey = trimmedGroqKey?.isEmpty == false
        self.hasGroqKeyValue = hasGroqKey
        eyes = ScreenCaptureEyes(settings: service)
        accessibility = .shared
        apps = .shared
        let brake = ActionBrake()
        self.brake = brake
        hands = CGEventHands(accessibility: .shared, apps: InstalledApps.shared, actionSpeed: actionSpeed, brake: brake,
                             onSyntheticPointer: onSyntheticPointer)
        jev = JevClient(apiKey: jevKey, model: service.jevModel, transport: jevTransport)
        let jevRef = JevReflexes(client: jev, listener: JevClient(apiKey: jevKey, model: service.jevVoiceModel, transport: jevTransport))
        self.jevReflexes = jevRef
        ocr = AppleVisionOCR()
        let localVision = service.localVision
        let mlxEngine = MLXVisionEngine(manager: mlxManager)
        let ollamaEngine = OllamaVisionEngine(
            baseURLProvider: { localVision.normalizedOllamaURL ?? OllamaVisionEngine.defaultBaseURL },
            transport: OllamaURLSessionTransport.shared
        )
        let groqEngine = GroqVisionEngine(apiKey: trimmedGroqKey, transport: groqTransport)
        self.mlxVisionEngine = mlxEngine
        self.ollamaVisionEngine = ollamaEngine
        self.groqVisionEngine = groqEngine
        let mlxReflexes = LocalVisionReflexes(engine: mlxEngine, settings: localVision)
        let ollamaReflexes = LocalVisionReflexes(engine: ollamaEngine, settings: localVision)
        let groqReflexes = LocalVisionReflexes(engine: groqEngine, settings: localVision)
        self.reflexes = ResilientReflexes(
            settingsProvider: { localVision },
            localMLX: mlxReflexes,
            localMLXReady: { [mlxManager] in
                let required = localVision.requiredMLXModelIDs
                return !required.isEmpty && required.allSatisfy { mlxManager.isModelDownloaded($0) }
            },
            ollama: ollamaReflexes,
            groq: groqReflexes,
            hasGroqKey: { hasGroqKey },
            jev: jevRef,
            hasJevKey: { hasKey }
        )
        backgroundClickSelfTest = SimulatedBackgroundClickSelfTest(poster: LivePrivateClickPoster(),
                                                                   runner: FixtureSelfTestRunner())
    }

    public convenience init(service: ServiceSettings = ServiceSettings(), jevKey: String?, groqKey: String? = nil,
                            cursor: CursorSpeed,
                            jevTransport: any HTTPTransport = URLSessionTransport.shared,
                            groqTransport: any HTTPTransport = GroqURLSessionTransport.shared,
                            mlxManager: MLXModelManager = Services.sharedMLXManager,
                            onSyntheticPointer: (@Sendable (CGPoint) -> Void)? = nil) {
        self.init(service: service, jevKey: jevKey, groqKey: groqKey, actionSpeed: ActionSpeed(cursorSpeed: cursor),
                  jevTransport: jevTransport, groqTransport: groqTransport, mlxManager: mlxManager,
                  onSyntheticPointer: onSyntheticPointer)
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

    private func prewarmJevIfConfigured() async -> Bool {
        guard hasJevKeyValue else { return false }
        return await jev.prewarm()
    }

    /// Pays the first-call costs up front, in parallel: warming the active vision backend (GPU weights if already
    /// downloaded for MLX, Ollama model keep-alive, Groq TLS, or Jev TLS), ALWAYS prewarming Jev TLS when a Jev key
    /// is configured (open-mic `addressed` uses Jev regardless of vision backend), Apple Vision OCR's Neural Engine
    /// pipeline when OCR is enabled, and the first walk of the apps that own menu-bar status items (70–190 ms cold).
    /// Never downloads models automatically.
    @discardableResult
    public func warmUp() async -> Bool {
        async let extras: Void = accessibility.prepareMenuBarExtras()
        async let jevWarmed = prewarmJevIfConfigured()
        let ocrToWarm: AppleVisionOCR? = service.localVision.visionOCREnabled ? ocr : nil
        async let ocrWarmed: Void = {
            if let ocrToWarm { await ocrToWarm.warmUp() }
        }()
        let visionReady: Bool
        switch service.localVision.backend {
        case .localMLX:
            let required = service.localVision.requiredMLXModelIDs
            let downloaded = required.filter { mlxManager.isModelDownloaded($0) }
            if !downloaded.isEmpty {
                var allWarmed = true
                for modelID in downloaded {
                    do {
                        try await mlxManager.warmUp(modelID: modelID)
                    } catch {
                        allWarmed = false
                    }
                }
                visionReady = allWarmed
            } else if hasJevKeyValue {
                visionReady = await jevWarmed
            } else {
                visionReady = false
            }
        case .ollama:
            visionReady = await ollamaVisionEngine.prewarm(modelID: service.localVision.ollamaModel)
        case .groq:
            if hasGroqKeyValue {
                visionReady = await groqVisionEngine.prewarm()
            } else if hasJevKeyValue {
                visionReady = await jevWarmed
            } else {
                visionReady = false
            }
        case .jev:
            visionReady = await jevWarmed
        }
        _ = await (extras, jevWarmed, ocrWarmed)
        return visionReady
    }

    /// Wraps `brain` in Tier 1.5 `HybridLocalFastBrain` when local fast planning is enabled and a local vision backend
    /// is selected (leaving `NoBrain` untouched). High effort chosen in Settings keeps every task with the Brain: a
    /// request carries only an effort of its own ("think hard"), so the chosen one has to be read here.
    public func wrapFastPlanner(
        around brain: any Brain,
        sensitiveApps: @escaping @Sendable () -> [String] = { PilotSettings.builtInSensitiveApps }
    ) -> any Brain {
        let localVision = service.localVision
        guard localVision.fastPlannerEnabled, !(brain is NoBrain),
              !LocalFastPlannerPolicy.isHighEffort(service.effectiveBrainEffort) else { return brain }
        switch localVision.backend {
        case .localMLX:
            return HybridLocalFastBrain(
                fallback: brain,
                engine: mlxVisionEngine,
                settingsProvider: { localVision },
                sensitiveAppsProvider: sensitiveApps
            )
        case .ollama:
            return HybridLocalFastBrain(
                fallback: brain,
                engine: ollamaVisionEngine,
                settingsProvider: { localVision },
                sensitiveAppsProvider: sensitiveApps
            )
        case .groq:
            guard hasGroqKeyValue else { return brain }
            return HybridLocalFastBrain(
                fallback: brain,
                engine: groqVisionEngine,
                settingsProvider: { localVision },
                sensitiveAppsProvider: sensitiveApps
            )
        case .jev:
            return brain
        }
    }

    /// Unwraps the underlying `HarnessBrain` from a `HybridLocalFastBrain` wrapper (for prewarm/shutdown lifecycle).
    public static func underlyingHarnessBrain(of brain: any Brain) -> (any HarnessBrain)? {
        if let hybrid = brain as? HybridLocalFastBrain {
            return hybrid.fallback as? any HarnessBrain
        }
        return brain as? any HarnessBrain
    }

    /// A Pilot over these adapters with the given Brain and review gate. `eyes` replaces `self.eyes`, e.g. with
    /// `TaskEyes` over it so capture can pause with the task; `hands` replaces `self.hands`, e.g. with `TaskHands`;
    /// `stage` enables background venue selection when `settings.backgroundMode` is on.
    public func pilot(brain: any Brain, guardian: any ActionGuard, settings: PilotSettings = PilotSettings(),
                      overhearing: (any Overhearing)? = nil, memory: (any MemoryStoring)? = nil,
                      eyes: (any Eyes)? = nil, accessibility: (any Accessibility)? = nil, hands: (any Hands)? = nil,
                      diagnostics: (any DiagnosticSink)? = nil, stage: (any Stage)? = nil,
                      recipes: (any RecipeStoring)? = nil, mac: (any MacControl)? = MacController(),
                      hiddenApps: HiddenApps = .shared,
                      canMovePointerSpeculatively: (@Sendable () -> Bool)? = nil) -> Pilot {
        // From the start: music the user paused by hand a moment ago looks as if it still played, and the first "pause the
        // music" would start it.
        if mac != nil { PlayMemory.shared.listen(.live) }
        return Pilot(ports: PilotPorts(eyes: eyes ?? self.eyes, accessibility: accessibility ?? self.accessibility, reflexes: reflexes, brain: brain,
                                hands: hands ?? self.hands, guardian: guardian, apps: apps, overhearing: overhearing,
                                memory: memory, diagnostics: diagnostics, classifyApp: Self.classifyApp, stage: stage,
                                ocr: service.localVision.visionOCREnabled ? ocr : nil, recipes: recipes, mac: mac,
                                sessionDialog: MacSessionDialog(), hiddenApps: hiddenApps,
                                canMovePointerSpeculatively: canMovePointerSpeculatively),
              settings: service.effectivePilotSettings(from: settings))
    }

    /// A macOS `Stage` over these foreground adapters for background mode (BG5 `BackgroundHands` + opt-in BG6
    /// `SimulatedBackgroundClick` + BG7 `MacStage`). Background mode stays off unless `PilotSettings.backgroundModeEnabled`
    /// is turned on, and private background clicks stay off unless `PilotSettings.allowPrivateBackgroundClicks` is on.
    /// `onFocusStolen` hears of a background app that took the keyboard.
    public func stage(settings: @escaping @Sendable () -> PilotSettings = { PilotSettings() },
                      sensitiveApps: [String]? = nil,
                      eyes: (any Eyes)? = nil, hands: (any Hands)? = nil,
                      onFocusStolen: (@Sendable (FocusTheft) -> Void)? = nil,
                      backgroundHands: MacStage.BackgroundHandsFactory? = nil) -> MacStage {
        // The saved list may be from before an app was built in.
        let initialSensitive = (sensitiveApps ?? settings().sensitiveApps) + PilotSettings.builtInSensitiveApps
        let targetFinder = TargetFinder()
        let brake = self.brake
        let selfTest = self.backgroundClickSelfTest
        let factory: MacStage.BackgroundHandsFactory = backgroundHands ?? { target, scoped, windowEyes in
            let liveSensitive = (sensitiveApps ?? settings().sensitiveApps) + PilotSettings.builtInSensitiveApps
            let appClass = AppClassifier.appClass(of: target.app, sensitiveApps: liveSensitive)
            let userPIDs: @Sendable () async -> Set<Int32> = { await targetFinder.userPIDs() }
            let simulatedClick = SimulatedBackgroundClick(
                eyes: windowEyes,
                accessibility: scoped,
                settings: settings,
                selfTest: selfTest,
                userPIDs: userPIDs
            )
            return BackgroundHands(
                target: target,
                accessibility: scoped,
                appClass: appClass,
                eyes: windowEyes,
                brake: brake,
                config: BackgroundHands.Config(sensitiveApps: liveSensitive),
                simulatedClick: simulatedClick,
                userPIDs: userPIDs,
                onFocusStolen: onFocusStolen
            )
        }
        return MacStage(foregroundEyes: eyes ?? self.eyes, foregroundAccessibility: accessibility,
                        foregroundHands: hands ?? self.hands, service: service, sensitiveApps: initialSensitive,
                        targetFinder: targetFinder, backgroundHands: factory)
    }
}

/// Picks the Brain from the service settings. Nil (`--brain none`) keeps only the Grammar and Router fast paths.
public enum BrainChoice {
    public static func make(_ service: ServiceSettings?) -> any Brain {
        guard let service else { return NoBrain(reason: "Started with --brain none.") }
        return BrainFactory.make(settings: service, runner: FoundationProcessRunner.shared)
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
