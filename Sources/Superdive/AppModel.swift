import AppKit
import Observation
import SuperdiveMac
import SwiftUI
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import enum SuperdiveCore.ConfirmMode
import class SuperdiveCore.HiddenApps
import enum SuperdiveCore.LocalMLXProfile
import enum SuperdiveCore.LocalVisionDownloadPhase
import struct SuperdiveCore.LocalVisionModelPreset
import struct SuperdiveCore.LocalVisionModelProgress
import struct SuperdiveCore.LocalVisionSettings
import struct SuperdiveCore.OllamaVisionEngine
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotState
import enum SuperdiveCore.ReflexBackend
import struct SuperdiveCore.RemoteCommandRequest
import struct SuperdiveCore.RemoteCommandResponse
import struct SuperdiveCore.RemoteControlRequest
import struct SuperdiveCore.RemoteMacStatus
import struct SuperdiveCore.RemoteRelaySettings
import enum SuperdiveCore.RequestOrigin
import enum SuperdiveCore.StartupVisionPromptPolicy
import struct SuperdiveCore.TypedTexts
import class SuperdiveCore.AgentDesk

extension LaunchOptions {
    init() { self.init(arguments: CommandLine.arguments) }

    /// The `--demo-scene` to hold, when it names one.
    var scene: DemoSessionController.Scene? { demoScene.flatMap(DemoSessionController.Scene.init(rawValue:)) }
}

/// A menu item that runs a closure (the Dock menu's items).
final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func fire() {
        // Menus run their actions on the main thread.
        let handler = self.handler
        MainActor.assumeIsolated { handler() }
    }
}

/// Live observable state for the opt-in Mac Remote Relay (`RemoteRelayServer`), consumed by Settings.
@MainActor
@Observable
final class RemoteRelayViewState {
    var isRunning = false
    var listeningPort: UInt16?
    var pairingToken: String?
    var pairedCount = 0
    var serverError: String?
}

/// Wires the session, HUD, overlay, shortcuts and windows together.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let options = LaunchOptions()
    let settings = SettingsStore()
    let permissions = PermissionCenter()
    let keys = KeyCenter()
    let session: any SessionController
    let hud: HUDModel
    let overlay = OverlayModel()
    let remoteRelayState = RemoteRelayViewState()
    let localVisionState = LocalVisionUIState()
    @ObservationIgnored let localSpeechState = LocalSpeechUIState()
    let codingAgentsState = CodingAgentsState()

    /// Automatic updates. Nil in the demo and outside an app bundle.
    private(set) var updater: Updater?
    /// Schedules and watches (`AppModel+Later`). Nil in the demo.
    private(set) var later: LaterCenter?
    /// Held by the one copy of Superdive that runs schedules and has the shortcuts.
    @ObservationIgnored private let place = SoleCopy()
    @ObservationIgnored private var hasPlace = false

    @ObservationIgnored let mlxManager = Services.sharedMLXManager
    @ObservationIgnored private(set) var hudController: HUDController?
    @ObservationIgnored private var overlayController: OverlayController?
    @ObservationIgnored private var agentPointer: AgentPointerController?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var setupWindow: NSWindow?
    @ObservationIgnored private var settingsWindow: NSWindow?
    @ObservationIgnored private var visionPromptWindow: NSWindow?
    /// Typed in Setup and in Settings, and not saved yet: an update waits for it.
    @ObservationIgnored private let setupDrafts = UnsavedText()
    @ObservationIgnored private let settingsDrafts = UnsavedText()
    @ObservationIgnored private var visionDownloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var visionBatchTask: Task<Void, Never>?
    @ObservationIgnored private var visionWarmTask: Task<Void, Never>?
    @ObservationIgnored private var ollamaDetectTask: Task<Void, Never>?
    /// The last events, redacted, for Send Feedback. In memory only.
    @ObservationIgnored private var feedbackLog = FeedbackLog()
    /// Whether the Dock icon was last shown (nil before launch set it).
    @ObservationIgnored private var dockShown: Bool?
    /// Dedicated ElevenLabs TTS speaker used by Settings' "Test voice" button.
    @ObservationIgnored private let previewSpeaker = ElevenLabsSpeaker()
    @ObservationIgnored private var voiceTestTask: Task<Void, Never>?
    /// Opt-in HTTP server for CarPlay / iPhone remote control. Strictly off until enabled in Settings.
    @ObservationIgnored private let remoteRelayServer = RemoteRelayServer()
    @ObservationIgnored private var remoteRelaySyncTask: Task<Void, Never>?
    /// Listens for coding agents (`superdive mcp`). Nil until Settings > Coding agents is turned on.
    @ObservationIgnored private var agentServer: AgentServer?

    private init() {
        let settings = self.settings
        permissions.asksSystem = !options.demo
        if options.demo {
            session = DemoSessionController(hold: options.scene,
                                            approvalMode: { settings.pilot.approval },
                                            listensToComputer: { settings.app.listenToComputerAudio })
        } else {
            session = LiveSessionController(settings: settings, brain: options.brain, audioFile: options.audioFile)
        }
        hud = HUDModel(session: session, settings: settings,
                       reminderThreshold: options.reminderThreshold ?? SessionReminderTracker.defaultThreshold)
        hud.expandsPlanByDefault = options.expandPlan
        hud.autoHides = options.scene == nil
    }

    func start() {
        let hudController = HUDController(model: hud, capturable: options.capturable)
        self.hudController = hudController
        let overlayController = OverlayController(model: overlay, capturable: options.capturable)
        self.overlayController = overlayController
        let agentPointer = AgentPointerController(feed: (session as? LiveSessionController)?.agentPointer ?? AgentPointerFeed())
        self.agentPointer = agentPointer
        hud.onReset = { [weak self] in self?.overlay.clear() }
        hud.onSessionEnd = { [weak self] in
            self?.overlay.clearAll()
            self?.agentPointer?.release()
        }
        hud.onOpenSettings = { [weak self] in self?.showSettings() }
        overlay.onTarget = { [weak hudController] rect in hudController?.avoid(target: rect) }
        if let live = session as? LiveSessionController {
            live.overlay = overlay
            live.hud = hud
            live.onNeedsSetup = { [weak self] in self?.showSetup() }
            live.onNeedsVisionDownload = { [weak self] in self?.showVisionModelPrompt() }
            // The Pilot's clicks never land on the HUD: it moves off the point first.
            live.moveHUDAside = { [weak hudController] point in hudController?.moveAside(from: point) }
            // Keep key focus in the non-activating HUD panel after non-keyboard steps during live steering.
            live.keepHUDKey = { [weak hudController] in hudController?.keepHUDKey() }
            // The Takeover tap reads the HUD's and dismiss X's frames on its own thread, so clicks there never pause.
            live.start(hudFrame: hudController.frameBox, overlayDismissFrame: overlayController.dismissFrameBox)
        }
        keys.onKeyChanged = { [weak self] _ in self?.session.keysChanged() }
        later = makeLater()
        // The demo runs no schedules, and shows its shortcuts whatever else is open.
        hasPlace = options.demo || place.take()
        if hasPlace { later?.start() } else { waitForPlace() }

        let events = session.events
        let trace = options.trace
        if trace { startTrace() }
        eventsTask = Task { [weak self] in
            var typed = TypedTexts()
            for await event in events {
                guard let self else { return }
                if trace {
                    EventTrace.write(EventTrace.line(event, typed: &typed,
                                                     memories: self.settings.memoryStore.currentFacts))
                }
                if case .textStyle(let style) = event, self.settings.app.textStyle != style {
                    self.settings.app.textStyle = style
                }
                self.feedbackLog.record(event)
                self.later?.apply(event)
                self.hud.apply(event)
                self.overlay.apply(event)
                self.agentPointer?.apply(event)
            }
        }
        registerShortcuts()
        var registered = [settings.app.talkShortcut, settings.app.typeShortcut, settings.app.dictateShortcut]
        observeChanges { [weak self] in
            guard let self else { return }
            // Any preference change lands here (every keystroke in Custom instructions): re-register only on a new one.
            let shortcuts = [self.settings.app.talkShortcut, self.settings.app.typeShortcut, self.settings.app.dictateShortcut]
            guard shortcuts != registered else { return }
            registered = shortcuts
            self.registerShortcuts()
        }
        observeChanges { [weak self] in
            guard let self else { return }
            self.registerSwitchShortcut(VoiceKeys.wantsGlobalSwitch(micLive: self.session.micLive,
                                                                    taskRunning: self.session.hasTask || self.hud.isTaskActive))
        }
        // Applied now, and again whenever Settings › Show in Dock changes.
        observeChanges { [weak self] in
            guard let self else { return }
            _ = self.settings.app.showInDock
            self.applyDockPresence()
        }
        // Keep overlay callout labels in sync with on-screen text style changes (from Settings or voice/type).
        observeChanges { [weak self] in
            guard let self else { return }
            let style = self.settings.app.textStyle
            if self.overlay.textStyle != style { self.overlay.textStyle = style }
        }
        // Superdive's pointer follows Settings › Speed › Pointer (the Mac pointer style lets go at once).
        observeChanges { [weak self] in
            guard let self else { return }
            let style = self.settings.app.agentPointer
            if self.agentPointer?.style != style { self.agentPointer?.style = style }
        }
        // Keep floating subtitles enabled state in sync with Settings and menu bar toggles.
        observeChanges { [weak self] in
            guard let self else { return }
            let enabled = self.settings.app.subtitlesEnabled
            if self.overlay.subtitlesEnabled != enabled { self.overlay.subtitlesEnabled = enabled }
        }
        // Opt-in Mac Remote Relay for CarPlay / iPhone: stays strictly off (zero listening ports) unless enabled.
        remoteRelayState.pairedCount = remoteRelayServer.tokenStore.deviceCount
        var lastRelayEnabled = false
        var lastRelayPort: UInt16 = 0
        observeChanges { [weak self] in
            guard let self else { return }
            let relay = self.settings.app.remoteRelay
            guard relay.enabled != lastRelayEnabled || (relay.enabled && relay.port != lastRelayPort) else { return }
            lastRelayEnabled = relay.enabled
            lastRelayPort = relay.port
            self.syncRemoteRelayServer()
        }
        observeChanges { [weak self] in
            guard let self else { return }
            self.syncCodingAgents(enabled: self.settings.app.codingAgents.enabled)
        }
        refreshLocalVisionState()
        setStatusItemTooltip()
        if let panel = options.panel { hud.openSession(minimized: panel == .orb) }

        switch options.show {
        case "setup": showSetup()
        case "settings": showSettings()
        default: break
        }
        // Just updated, by itself: the user may be in another app, so no window opens over it.
        let update = options.demo ? nil : UpdateHandoff.take(from: .standard, version: Updater.version, now: .now)
        if let demo = session as? DemoSessionController {
            demo.start()
        } else if options.show == nil, options.run == nil, update == nil, !options.background {
            let visionReady = StartupVisionPromptPolicy.isVisionReady(
                settings: settings.service.localVision,
                installedModelIDs: localVisionState.installedModelIDs,
                hasJevKey: keys.hasRequiredKeys,
                hasGroqKey: keys.entry(.groq).masked != nil
            )
            if !permissions.requiredGranted {
                showSetup()
            } else if StartupVisionPromptPolicy.shouldShowPrompt(
                settings: settings.service.localVision,
                installedModelIDs: localVisionState.installedModelIDs,
                isDemo: options.demo,
                hasCLIRun: options.run != nil,
                explicitWindow: options.show
            ) {
                showVisionModelPrompt()
            } else if !visionReady {
                showSetup()
            }
        }
        if let request = options.run { session.submit(request, origin: .cli) }
        startUpdates(after: update)
    }

    // MARK: Another copy of Superdive

    /// Another copy is open (a new download, say): it keeps schedules, watches and shortcuts, and this one says so and has
    /// them once that one quits. Its sockets (coding agents, the phone) are taken too, which Settings says at each.
    private func waitForPlace() {
        later?.standBy()
        place.whenFree { Task { @MainActor [weak self] in self?.gotPlace() } }
        Task { [weak self] in
            // One that is just quitting (an update, Quit & Reopen) is no second copy.
            try? await Task.sleep(for: .seconds(2))
            guard let self, !self.hasPlace else { return }
            (self.session as? LiveSessionController)?.tell(HUDCopy.otherCopy)
        }
    }

    private func gotPlace() {
        hasPlace = true
        later?.start()
        registerShortcuts()
        if settings.app.codingAgents.enabled { syncCodingAgents(enabled: true) }
        if settings.app.remoteRelay.enabled, !remoteRelayState.isRunning { syncRemoteRelayServer() }
    }

    // MARK: Updates

    private func startUpdates(after note: UpdateHandoff?) {
        guard !options.demo else { return }
        if let note {
            if note.sessionOpen { hud.openSession(minimized: note.minimized) }
            if note.micOpen, hud.openMic, !session.micLive { hud.toggleListening() }
            (session as? LiveSessionController)?.tell(UpdateCopy.updated(to: note.version))
        }
        updater = Updater(quiet: options.updateQuiet ?? UpdateClock.defaultQuiet) { [weak self] in
            self?.updateMoment ?? UpdateMoment()
        } willRelaunch: { [weak self] version in
            guard let self else { return }
            for window in [self.settingsWindow, self.setupWindow] { window?.close() }
            UpdateHandoff(version: version, sessionOpen: self.hud.sessionOpen, minimized: self.hud.minimized,
                          micOpen: self.session.micStaysOpen && self.session.micLive, savedAt: .now).save(to: .standard)
        }
    }

    /// The menu's update item. It has no place of its own to say why the update waits.
    func checkForUpdates() {
        guard let updater else { return }
        updater.checkOrInstall()
        if let hold = updater.waiting { (session as? LiveSessionController)?.tell(UpdateCopy.waiting(hold)) }
    }

    private static func isOpen(_ window: NSWindow?) -> Bool { window?.isVisible == true || window?.isMiniaturized == true }

    private var updateMoment: UpdateMoment {
        UpdateMoment(
            hasTask: session.hasTask || hud.isTaskActive || later?.isBusy == true,
            hearing: session.isDictating || session.isFinishingDictation || session.micStreaming || session.checkingSentences
                || !session.partialTranscript.isEmpty || (session.micLive && !session.micStaysOpen),
            composing: hud.isComposing,
            speaking: session.isSpeakingReply,
            downloading: visionBatchTask != nil || !localVisionState.activeDownloadOrder.isEmpty || localSpeechState.isDownloadingAny,
            windowOpen: Self.isOpen(settingsWindow) || Self.isOpen(setupWindow),
            unsavedText: (Self.isOpen(settingsWindow) && settingsDrafts.exists) || (Self.isOpen(setupWindow) && setupDrafts.exists),
            tasksStarted: session.tasksStarted,
            idleSeconds: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
        )
    }

    /// Shuts down any live engine and warm Brain subprocesses as the app quits.
    func shutdown() {
        updater?.stop()
        later?.shutdown()
        voiceTestTask?.cancel()
        voiceTestTask = nil
        visionBatchTask?.cancel()
        visionBatchTask = nil
        for task in visionDownloadTasks.values { task.cancel() }
        visionDownloadTasks.removeAll()
        visionWarmTask?.cancel()
        visionWarmTask = nil
        ollamaDetectTask?.cancel()
        ollamaDetectTask = nil
        remoteRelaySyncTask?.cancel()
        remoteRelaySyncTask = nil
        // The WindowServer shows the pointer again when Superdive's connection closes anyway; this is just tidy.
        agentPointer?.release()
        let relay = remoteRelayServer
        Task { await relay.stop() }
        agentServer?.stop()
        (session as? LiveSessionController)?.shutdown()
    }

    // MARK: Coding agents

    /// Opens or closes the door for `superdive mcp`. Closed, there is no socket, and whatever an agent had running stops.
    private func syncCodingAgents(enabled: Bool) {
        guard enabled, let live = session as? LiveSessionController else {
            agentServer?.stop()
            agentServer = nil
            codingAgentsState.problem = nil
            return
        }
        guard agentServer == nil else { return }
        let host = AgentTasks(session: live, settings: settings) { [weak hud] in hud?.isComposing ?? false }
        let state = codingAgentsState
        let server = AgentServer(desk: AgentDesk(host: host)) { names in
            Task { @MainActor in state.clients = names }
        }
        do {
            try server.start()
            agentServer = server
            state.problem = nil
        } catch {
            state.problem = String(describing: error)
        }
    }

    // MARK: Local Vision & Reflexes (MLX / Ollama)

    private var trackedVisionModelIDs: [String] {
        var ids = LocalVisionModelPreset.all.map(\.id)
        let local = settings.service.localVision
        for candidate in [local.unifiedModelID, local.turboReflexModelID, local.turboGroundingModelID] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !ids.contains(trimmed) {
                ids.append(trimmed)
            }
        }
        return ids
    }

    func refreshLocalVisionState() {
        let candidates = trackedVisionModelIDs
        let downloaded = mlxManager.downloadedModelIDs(checking: candidates)
        localVisionState.installedModelIDs = downloaded
        var usage: [String: Int64] = [:]
        for id in downloaded {
            usage[id] = mlxManager.diskUsageBytes(for: id)
        }
        localVisionState.diskUsageBytes = usage
        let manager = mlxManager
        Task { [weak self] in
            let loaded = await manager.loadedModelIDs
            await MainActor.run {
                self?.localVisionState.warmedModelIDs = loaded
            }
        }
    }

    func downloadLocalVisionModel(_ modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        localVisionState.lastError = nil
        if !localVisionState.activeDownloadOrder.contains(trimmed) {
            localVisionState.activeDownloadOrder.append(trimmed)
        }
        let estimated = LocalVisionModelPreset.find(id: trimmed)?.approximateBytes
            ?? LocalVisionSettings.defaultUnknownModelBytes
        localVisionState.activeDownloads[trimmed] = LocalVisionModelProgress(
            modelID: trimmed,
            phase: .downloading,
            fractionCompleted: 0,
            completedBytes: 0,
            totalBytes: estimated,
            statusText: "Preparing download…"
        )
        visionDownloadTasks[trimmed]?.cancel()
        let manager = mlxManager
        visionDownloadTasks[trimmed] = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await manager.download(modelID: trimmed) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.localVisionState.activeDownloads[trimmed] = progress
                    }
                }
                guard !Task.isCancelled else { return }
                self.refreshLocalVisionState()
                try await manager.warmUp(modelID: trimmed) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.localVisionState.activeDownloads[trimmed] = progress
                    }
                }
                guard !Task.isCancelled else { return }
                self.localVisionState.activeDownloads[trimmed] = LocalVisionModelProgress(
                    modelID: trimmed,
                    phase: .ready,
                    fractionCompleted: 1,
                    completedBytes: manager.diskUsageBytes(for: trimmed),
                    totalBytes: manager.diskUsageBytes(for: trimmed),
                    statusText: "Ready on Apple Silicon GPU"
                )
                self.refreshLocalVisionState()
            } catch is CancellationError {
                self.localVisionState.activeDownloads.removeValue(forKey: trimmed)
                self.localVisionState.activeDownloadOrder.removeAll { $0 == trimmed }
                self.refreshLocalVisionState()
            } catch {
                self.localVisionState.lastError = error.localizedDescription
                self.localVisionState.activeDownloads[trimmed] = LocalVisionModelProgress(
                    modelID: trimmed,
                    phase: .failed,
                    fractionCompleted: 0,
                    statusText: "Download failed",
                    errorMessage: error.localizedDescription
                )
                self.refreshLocalVisionState()
            }
            self.visionDownloadTasks.removeValue(forKey: trimmed)
        }
    }

    func downloadActiveLocalVisionProfile() {
        downloadLocalVisionModels(for: settings.service.localVision.mlxProfile)
    }

    func downloadLocalVisionModels(for profile: LocalMLXProfile) {
        settings.service.localVision.backend = .localMLX
        settings.service.localVision.mlxProfile = profile
        settings.service.localVision.dismissedStartupDownloadPrompt = false
        let required = settings.service.localVision.requiredMLXModelIDs
        guard !required.isEmpty else { return }

        visionBatchTask?.cancel()
        localVisionState.lastError = nil
        localVisionState.activeDownloadOrder = required
        let manager = mlxManager
        visionBatchTask = Task { [weak self] in
            guard let self else { return }
            for modelID in required {
                guard !Task.isCancelled else { return }
                if !manager.isModelDownloaded(modelID) {
                    let estimated = LocalVisionModelPreset.find(id: modelID)?.approximateBytes
                        ?? LocalVisionSettings.defaultUnknownModelBytes
                    self.localVisionState.activeDownloads[modelID] = LocalVisionModelProgress(
                        modelID: modelID,
                        phase: .downloading,
                        fractionCompleted: 0,
                        completedBytes: 0,
                        totalBytes: estimated,
                        statusText: "Downloading \(LocalVisionUIState.displayName(for: modelID))…"
                    )
                    do {
                        _ = try await manager.download(modelID: modelID) { [weak self] progress in
                            Task { @MainActor [weak self] in
                                self?.localVisionState.activeDownloads[modelID] = progress
                            }
                        }
                    } catch is CancellationError {
                        self.localVisionState.activeDownloads.removeValue(forKey: modelID)
                        self.refreshLocalVisionState()
                        return
                    } catch {
                        self.localVisionState.lastError = error.localizedDescription
                        self.localVisionState.activeDownloads[modelID] = LocalVisionModelProgress(
                            modelID: modelID,
                            phase: .failed,
                            fractionCompleted: 0,
                            statusText: "Download failed",
                            errorMessage: error.localizedDescription
                        )
                        self.refreshLocalVisionState()
                        return
                    }
                    self.refreshLocalVisionState()
                }
            }

            // Warm up each downloaded model onto the Apple Silicon GPU.
            for modelID in required {
                guard !Task.isCancelled else { return }
                do {
                    try await manager.warmUp(modelID: modelID) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.localVisionState.activeDownloads[modelID] = progress
                        }
                    }
                    let disk = manager.diskUsageBytes(for: modelID)
                    self.localVisionState.activeDownloads[modelID] = LocalVisionModelProgress(
                        modelID: modelID,
                        phase: .ready,
                        fractionCompleted: 1,
                        completedBytes: disk,
                        totalBytes: disk,
                        statusText: "Ready on Apple Silicon GPU"
                    )
                } catch is CancellationError {
                    return
                } catch {
                    // Weights are downloaded; GPU warm-up can retry on first use.
                    self.localVisionState.lastError = error.localizedDescription
                }
            }
            self.refreshLocalVisionState()
        }
    }

    func cancelLocalVisionDownloads() {
        visionBatchTask?.cancel()
        visionBatchTask = nil
        for task in visionDownloadTasks.values { task.cancel() }
        visionDownloadTasks.removeAll()
        localVisionState.activeDownloadOrder.removeAll()
        for (id, progress) in localVisionState.activeDownloads where progress.phase == .downloading || progress.phase == .loadingGPU {
            localVisionState.activeDownloads.removeValue(forKey: id)
        }
        let manager = mlxManager
        Task { [weak self] in
            await manager.cancelAllDownloads()
            await MainActor.run { self?.refreshLocalVisionState() }
        }
    }

    func deleteLocalVisionModel(_ modelID: String) {
        visionDownloadTasks[modelID]?.cancel()
        visionDownloadTasks.removeValue(forKey: modelID)
        localVisionState.activeDownloads.removeValue(forKey: modelID)
        localVisionState.activeDownloadOrder.removeAll { $0 == modelID }
        let manager = mlxManager
        Task { [weak self] in
            do {
                try await manager.deleteModel(modelID)
                await MainActor.run { self?.refreshLocalVisionState() }
            } catch {
                await MainActor.run {
                    self?.localVisionState.lastError = error.localizedDescription
                    self?.refreshLocalVisionState()
                }
            }
        }
    }

    func warmUpLocalVisionModels() {
        let required = settings.service.localVision.requiredMLXModelIDs
        let downloaded = required.filter { mlxManager.isModelDownloaded($0) }
        guard !downloaded.isEmpty else { return }
        visionWarmTask?.cancel()
        localVisionState.lastError = nil
        let manager = mlxManager
        visionWarmTask = Task { [weak self] in
            guard let self else { return }
            for modelID in downloaded {
                guard !Task.isCancelled else { return }
                do {
                    try await manager.warmUp(modelID: modelID) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.localVisionState.activeDownloads[modelID] = progress
                        }
                    }
                    let disk = manager.diskUsageBytes(for: modelID)
                    self.localVisionState.activeDownloads[modelID] = LocalVisionModelProgress(
                        modelID: modelID,
                        phase: .ready,
                        fractionCompleted: 1,
                        completedBytes: disk,
                        totalBytes: disk,
                        statusText: "Warm on GPU"
                    )
                } catch is CancellationError {
                    return
                } catch {
                    self.localVisionState.lastError = error.localizedDescription
                }
            }
            self.refreshLocalVisionState()
        }
    }

    func detectOllamaModels() {
        ollamaDetectTask?.cancel()
        localVisionState.isDetectingOllama = true
        localVisionState.ollamaStatusText = "Checking local server…"
        localVisionState.lastError = nil
        let baseURL = settings.service.localVision.normalizedOllamaURL ?? OllamaVisionEngine.defaultBaseURL
        let engine = OllamaVisionEngine(baseURL: baseURL)
        ollamaDetectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let models = try await engine.listModels()
                guard !Task.isCancelled else { return }
                let names = models.map(\.name)
                self.localVisionState.ollamaModels = names
                self.localVisionState.isDetectingOllama = false
                self.localVisionState.ollamaStatusText = names.isEmpty
                    ? "Connected, but no models found. Run `ollama pull qwen3-vl:4b`."
                    : "Connected · \(names.count) model\(names.count == 1 ? "" : "s") found"
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.localVisionState.isDetectingOllama = false
                self.localVisionState.ollamaStatusText = nil
                self.localVisionState.lastError = error.localizedDescription
            }
        }
    }

    // MARK: Mac Remote Relay (CarPlay & iPhone)

    private func syncRemoteRelayServer() {
        let desired = settings.app.remoteRelay
        remoteRelaySyncTask?.cancel()
        remoteRelaySyncTask = Task { [weak self] in
            guard let self else { return }
            if !desired.enabled {
                await self.remoteRelayServer.stop()
                guard !Task.isCancelled else { return }
                self.remoteRelayState.isRunning = false
                self.remoteRelayState.listeningPort = nil
                self.remoteRelayState.pairingToken = nil
                self.remoteRelayState.serverError = nil
                self.remoteRelayState.pairedCount = self.remoteRelayServer.tokenStore.deviceCount
                return
            }

            let port = desired.port > 0 ? desired.port : RemoteRelaySettings.defaultPort
            let handlers = RemoteRelayHandlers(
                status: { [weak self] in
                    guard let self else { return RemoteMacStatus() }
                    return await MainActor.run { self.buildRemoteMacStatus() }
                },
                command: { [weak self] request in
                    guard let self else {
                        return RemoteCommandResponse(accepted: false, reply: "Superdive is unavailable.", status: RemoteMacStatus())
                    }
                    return await MainActor.run { self.handleRemoteCommand(request) }
                },
                control: { [weak self] request in
                    guard let self else { return RemoteMacStatus() }
                    return try await MainActor.run { try self.handleRemoteControl(request) }
                },
                allowRemoteApproval: { [weak self] in
                    guard let self else { return false }
                    return await MainActor.run { self.settings.app.remoteRelay.allowRemoteApproval }
                }
            )

            self.remoteRelayState.serverError = nil
            do {
                let boundPort = try await self.remoteRelayServer.start(port: port, handlers: handlers)
                let token: String
                if let existing = await self.remoteRelayServer.activePendingPairing {
                    token = existing.token
                } else {
                    token = await self.remoteRelayServer.issuePairingCode()
                }
                guard !Task.isCancelled else { return }
                self.remoteRelayState.isRunning = true
                self.remoteRelayState.listeningPort = boundPort
                self.remoteRelayState.pairingToken = token
                self.remoteRelayState.pairedCount = self.remoteRelayServer.tokenStore.deviceCount
                self.remoteRelayState.serverError = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.remoteRelayState.isRunning = false
                self.remoteRelayState.listeningPort = nil
                self.remoteRelayState.pairingToken = nil
                self.remoteRelayState.serverError = error.localizedDescription
            }
        }
    }

    func regenerateRemoteRelayQR() async {
        guard settings.app.remoteRelay.enabled else { return }
        if !(await remoteRelayServer.isRunning) {
            syncRemoteRelayServer()
            return
        }
        let token = await remoteRelayServer.issuePairingCode()
        remoteRelayState.pairingToken = token
        remoteRelayState.pairedCount = remoteRelayServer.tokenStore.deviceCount
    }

    func revokeAllRemoteRelayDevices() async {
        try? remoteRelayServer.tokenStore.revokeAll()
        remoteRelayState.pairedCount = remoteRelayServer.tokenStore.deviceCount
    }

    func refreshRemoteRelayUIState() {
        remoteRelayState.pairedCount = remoteRelayServer.tokenStore.deviceCount
        Task { [weak self] in
            guard let self else { return }
            let running = await self.remoteRelayServer.isRunning
            let port = await self.remoteRelayServer.listeningPort
            let pending = await self.remoteRelayServer.activePendingPairing?.token
            self.remoteRelayState.isRunning = running
            self.remoteRelayState.listeningPort = port
            self.remoteRelayState.pairingToken = pending
            self.remoteRelayState.pairedCount = self.remoteRelayServer.tokenStore.deviceCount
        }
    }

    private func buildRemoteMacStatus() -> RemoteMacStatus {
        let customLabel = settings.app.remoteRelay.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let machineName = customLabel.isEmpty ? RemoteRelayServer.defaultMachineName() : customLabel

        let stateLabel: String = switch hud.pilotState {
        case .idle: "idle"
        case .routing, .planning: "planning"
        case .acting: "acting"
        case .waiting: "waiting"
        case .confirming: "confirming"
        case .paused: "paused"
        case .done: "done"
        case .failed: "failed"
        case .stopped: "stopped"
        }

        // Not `hud.appName`, the app a step last opened: with a hidden app in front, that is where its name would come from.
        let frontmostApp = session.frontApp
            ?? HiddenApps.shared.outsideTask.shownName(of: NSWorkspace.shared.frontmostApplication)

        let lastError: String? = switch hud.outcome {
        case .failed(let message): message
        default: nil
        }

        return RemoteMacStatus(
            machineName: machineName,
            state: stateLabel,
            frontmostApp: frontmostApp,
            activeRequest: session.hasTask ? session.request : nil,
            lastReply: hud.reply,
            lastError: lastError,
            pendingReview: hud.phoneReview,
            updatedAt: Date(),
            t3CodeConnected: (session as? LiveSessionController)?.t3CodeConnected ?? false
        ).leavingOut(settings.app.hiddenApps, showedHiddenApp: session.showedHiddenApp)
    }

    private func handleRemoteCommand(_ request: RemoteCommandRequest) -> RemoteCommandResponse {
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return RemoteCommandResponse(
                accepted: false,
                reply: "Say or type a command first.",
                status: buildRemoteMacStatus()
            )
        }
        session.submit(trimmed, origin: .cli)
        refreshRemoteRelayUIState()
        return RemoteCommandResponse(
            accepted: true,
            reply: "Sent to \(buildRemoteMacStatus().machineName).",
            status: buildRemoteMacStatus()
        )
    }

    private func handleRemoteControl(_ request: RemoteControlRequest) throws -> RemoteMacStatus {
        try hud.control(fromPhone: request)
        return buildRemoteMacStatus()
    }

    /// `--trace`: the HUD's phase, the request and each sensor, whenever one changes (`EventTrace.sensors`).
    private func startTrace() {
        let session = session, hud = hud
        var last = ""
        observeChanges {
            let line = EventTrace.sensors(hud: hud, session: session)
            guard line != last else { return }
            last = line
            EventTrace.write(line)
        }
    }

    // MARK: Shortcuts and menu actions

    /// Talk from the menu (`HUDModel.talk`): mutes or unmutes the open mic; in push to talk it listens (during a task,
    /// also one still being prepared, for a correction) and, pressed again, sends what was said. It never stops or
    /// discards anything. The shortcut also holds to talk (`HUDModel.talkPressed`).
    func talk() {
        ShortcutRecording.end()
        hud.talk()
    }

    /// Command-D: Voice to Typing while the mic is live. The text field handles it itself while it has focus.
    func switchVoiceAndTyping() {
        session.prewarm()
        hud.toggleVoiceAndTyping()
    }

    /// Type: opens the HUD text field (a correction while a task runs), or closes it. It never stops anything.
    func type() {
        ShortcutRecording.end()
        session.prewarm()
        if hud.isComposing {
            hud.cancelComposing()
        } else {
            if hud.isTaskActive { hud.planExpanded = true }
            hud.beginComposing()
        }
    }

    /// Dictate from the menu: toggles single-utterance dictation directly into the focused text field.
    func dictate() {
        ShortcutRecording.end()
        hud.dictate()
    }

    /// Dictate shortcut pressed: starts or finishes dictation, and arms hold-to-dictate.
    func dictatePressed() {
        ShortcutRecording.end()
        hud.dictatePressed(at: .now)
    }

    /// Dictate shortcut released: finishes dictation after a hold.
    func dictateReleased() {
        ShortcutRecording.end()
        hud.dictateReleased(at: .now)
    }

    private func registerShortcuts() {
        // macOS tells every app that has a shortcut: two copies would both open.
        guard hasPlace else { return }
        let center = HotKeyCenter.shared
        center.register(.talk, shortcut: settings.app.talkShortcut, action: { [weak self] in self?.hud.talkPressed() },
                        onRelease: { [weak self] in self?.hud.talkReleased() })
        center.register(.type, shortcut: settings.app.typeShortcut) { [weak self] in self?.type() }
        center.register(.dictate, shortcut: settings.app.dictateShortcut,
                        action: { [weak self] in self?.dictatePressed() },
                        onRelease: { [weak self] in self?.dictateReleased() })
    }

    /// Why `shortcut` can't be used for `slot`, or nil when it can.
    func shortcutProblem(_ shortcut: Shortcut, for slot: HotKeyCenter.Slot) -> String? {
        let checkSlot: ShortcutCheck.Slot = switch slot {
        case .talk: .talk
        case .type: .type
        case .dictate: .dictate
        case .switchMode: .talk
        }
        return ShortcutCheck.problem(shortcut, slot: checkSlot, in: settings.app) {
            HotKeyCenter.shared.isAvailable(shortcut, ignoring: slot)
        }
    }

    /// Command-D is a global key only while the mic is live and no task runs, so Finder's Duplicate works the rest of the
    /// time, and a Command-D the Pilot presses reaches its app.
    private func registerSwitchShortcut(_ wanted: Bool) {
        let center = HotKeyCenter.shared
        if wanted, hasPlace {
            center.register(.switchMode, shortcut: VoiceKeys.switchShortcut) { [weak self] in self?.switchVoiceAndTyping() }
        } else {
            center.unregister(.switchMode)
        }
    }

    func recordingShortcut(_ recording: Bool) {
        if recording {
            HotKeyCenter.shared.suspend()
        } else {
            HotKeyCenter.shared.resume(with: [
                .talk: settings.app.talkShortcut,
                .type: settings.app.typeShortcut,
                .dictate: settings.app.dictateShortcut,
            ])
            registerSwitchShortcut(VoiceKeys.wantsGlobalSwitch(micLive: session.micLive,
                                                               taskRunning: session.hasTask || hud.isTaskActive))
        }
    }

    /// Setup's Try it: a fresh point-only task, only from idle. During a task it would be a correction of that task.
    /// A shortcut recording in Setup ends first, so Talk works during the task.
    func tryFirstTask() {
        guard FirstTask.blocker(ready: true, taskRunning: session.hasTask) == nil else { return }
        ShortcutRecording.end()
        session.submit(FirstTask.request)
    }

    // MARK: Dock, feedback and the status item

    /// Settings › Show in Dock: a regular app with a Dock icon and menu, or (the default) menu bar only.
    private func applyDockPresence() {
        let show = settings.app.showInDock
        guard show != dockShown else { return }
        let first = dockShown == nil
        dockShown = show
        let window = NSApp.keyWindow
        NSApp.setActivationPolicy(show ? .regular : .accessory)
        // Run outside the bundle (swift run) there's no icon file: the Dock shows the Ink icon drawn in code.
        if show, Bundle.main.bundleURL.pathExtension != "app" { NSApp.applicationIconImage = BrandMark.appIcon(size: 512) }
        // Switching the policy from Settings can send its window behind other apps: keep it in front.
        if !first, let window, window.isVisible {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// The running app was opened again (Show in Dock): a click on the Dock icon starts a session listening, anything
    /// else only brings the panel back (`HUDModel.reopened(by:)`). Returns whether it was handled.
    func reopened() -> Bool {
        // Listening that starts here opens the Jev connection itself (`HUDModel.toggleListening`).
        hud.reopened(by: Self.reopenSender())
    }

    /// The bundle identifier of the app that sent the reopen Apple Event being handled now: the Dock for a click on
    /// its icon; Finder, Spotlight, `open`, a launcher or a script otherwise. Nil when the event doesn't say.
    private static func reopenSender() -> String? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0
        else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    /// The Dock icon's menu: Talk, Type, Send Feedback… and Settings… (macOS adds Quit below them).
    func dockMenu() -> NSMenu? {
        guard settings.app.showInDock else { return nil }
        let menu = NSMenu()
        for item in AppMenuItem.dock {
            menu.addItem(ActionMenuItem(title: item.title) { [weak self] in self?.perform(item) })
        }
        return menu
    }

    func perform(_ item: AppMenuItem) {
        switch item {
        case .talk: talk()
        case .type: type()
        case .forgetRecentTasks: forgetRecentTasks()
        case .sendFeedback: sendFeedback()
        case .settings: showSettings()
        case .quit: NSApplication.shared.terminate(nil)
        }
    }

    /// Clears recent-task memory immediately and shows a brief confirmation.
    func forgetRecentTasks() {
        session.forgetRecentTasks(confirm: true)
    }

    /// Speaks a short ElevenLabs voice preview using the current voice reply settings for `languageCode` (or primary).
    func testVoiceReply(languageCode overrideLanguage: String? = nil) {
        guard let apiKey = KeyStore().key(.elevenLabs) else {
            overlay.showSubtitle("Add your ElevenLabs key in Setup to test voice replies.",
                                 kind: .status, autoHide: .seconds(4))
            return
        }
        let voiceSettings = settings.app.voiceReply
        let language = overrideLanguage ?? VoiceRouting.languageCode(setting: settings.app.voiceLanguage)
        let sample: String = switch language?.lowercased() {
        case "et": "Superdive häälvastused on valmis."
        case "de": "Superdive Sprachantworten sind bereit."
        case "fr": "Les réponses vocales Superdive sont prêtes."
        case "es": "Las respuestas de voz de Superdive están listas."
        case "fi": "Superdive äänivastaukset ovat valmiina."
        default: "Superdive voice replies are ready."
        }
        let speaker = previewSpeaker
        voiceTestTask?.cancel()
        voiceTestTask = Task { [weak self] in
            self?.overlay.showSubtitle(sample, kind: .reply, speaking: true)
            await speaker.speak(sample, settings: voiceSettings, languageCode: language, apiKey: apiKey)
            guard !Task.isCancelled else { return }
            self?.overlay.setSubtitleSpeaking(false)
        }
    }

    /// Send Feedback…: opens a prefilled GitHub issue with the versions, the settings with nothing personal in them and
    /// the redacted log (kinds of events plus timings and counts, never words). Never keys, requests, transcripts or
    /// custom instructions (`FeedbackReport`).
    func sendFeedback() {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let report = FeedbackReport(
            version: FeedbackReport.version(info: Bundle.main.infoDictionary),
            system: "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            settings: FeedbackReport.settingsLines(pilot: settings.pilot, service: settings.service, app: settings.app,
                                                   soundTriggers: settings.soundTriggers,
                                                   memoryCount: settings.memories.count),
            log: feedbackLog.lines)
        NSWorkspace.shared.open(report.url)
    }

    /// The status item's "Open Superdive" tooltip. MenuBarExtra has no API for it, so it goes on the status bar button
    /// once SwiftUI has made it.
    private func setStatusItemTooltip(attempt: Int = 0) {
        let buttons = NSApp.windows
            .filter { String(describing: Swift.type(of: $0)).contains("StatusBar") }
            .compactMap { $0.contentView.flatMap(Self.statusButton(in:)) }
        if buttons.isEmpty {
            guard attempt < 20 else { return }
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.setStatusItemTooltip(attempt: attempt + 1)
            }
            return
        }
        for button in buttons { button.toolTip = HUDCopy.openSession }
    }

    private static func statusButton(in view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton { return button }
        for subview in view.subviews {
            if let button = statusButton(in: subview) { return button }
        }
        return nil
    }

    // MARK: Windows

    func showVisionModelPrompt() {
        if visionPromptWindow == nil {
            let localVisionBinding = Binding(
                get: { [weak self] in self?.settings.service.localVision ?? LocalVisionSettings() },
                set: { [weak self] newValue in self?.settings.service.localVision = newValue }
            )
            let view = VisionModelPromptView(
                localVision: localVisionBinding,
                visionState: localVisionState,
                onStartDownload: { [weak self] profile in
                    self?.downloadLocalVisionModels(for: profile)
                },
                onCancelDownload: { [weak self] in
                    self?.cancelLocalVisionDownloads()
                },
                onChooseOllama: { [weak self] in
                    guard let self else { return }
                    self.settings.service.localVision.backend = .ollama
                    self.settings.service.localVision.dismissedStartupDownloadPrompt = true
                    self.visionPromptWindow?.close()
                    self.showSettings()
                },
                onChooseJev: { [weak self] in
                    guard let self else { return }
                    self.settings.service.localVision.backend = .jev
                    self.settings.service.localVision.dismissedStartupDownloadPrompt = true
                    self.visionPromptWindow?.close()
                    self.showSetup()
                },
                onDismiss: { [weak self] in
                    guard let self else { return }
                    let local = self.settings.service.localVision
                    if !self.localVisionState.areReady(local.requiredMLXModelIDs) {
                        self.settings.service.localVision.dismissedStartupDownloadPrompt = true
                    }
                    self.visionPromptWindow?.close()
                }
            )
            visionPromptWindow = makeWindow(title: "Local Vision Setup", content: view,
                                            size: CGSize(width: 520, height: 640),
                                            autosave: "SuperdiveVisionSetup")
        }
        refreshLocalVisionState()
        present(visionPromptWindow)
    }

    func showSetup() {
        if setupWindow == nil {
            let view = SetupView(permissions: permissions, keys: keys, settings: settings,
                                 visionState: localVisionState,
                                 openVisionSetup: { [weak self] in self?.showVisionModelPrompt() },
                                 speechState: localSpeechState,
                                 shortcutProblem: { [weak self] in self?.shortcutProblem($0, for: $1) },
                                 recordingShortcut: { [weak self] in self?.recordingShortcut($0) },
                                 taskRunning: { [weak self] in self?.session.hasTask ?? false }) { [weak self] in
                self?.tryFirstTask()
            }
            .environment(\.unsavedText, setupDrafts)
            setupWindow = makeWindow(title: "Set up Superdive", content: view, size: CGSize(width: 480, height: 700),
                                     autosave: "SuperdiveSetup")
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: setupWindow,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.permissions.stopPolling() }
                // As in Settings: closing the window ends a shortcut recording, so the global shortcuts come back.
                ShortcutRecording.end()
            }
        }
        refreshLocalVisionState()
        permissions.refresh()
        permissions.startPolling()
        present(setupWindow)
        // macOS's own dialogs put Superdive in each privacy list (never in the demo: `asksSystem`).
        permissions.askMissing()
    }

    func showSettings() {
        if settingsWindow == nil {
            let view = SettingsView(settings: settings,
                                    keys: keys,
                                    shortcutProblem: { [weak self] in self?.shortcutProblem($0, for: $1) },
                                    recordingShortcut: { [weak self] in self?.recordingShortcut($0) },
                                    computerAudioProblem: { [weak self] in
                                        (self?.session as? LiveSessionController)?.computerAudioProblem
                                    },
                                    forgetRecentTasks: { [weak self] in self?.forgetRecentTasks() },
                                    onTestVoice: { [weak self] lang in self?.testVoiceReply(languageCode: lang) },
                                    remoteRelayState: remoteRelayState,
                                    onRegenerateRemoteQR: { [weak self] in await self?.regenerateRemoteRelayQR() },
                                    onRevokeRemoteDevices: { [weak self] in await self?.revokeAllRemoteRelayDevices() },
                                    localVisionState: localVisionState,
                                    onDownloadVisionModel: { [weak self] id in self?.downloadLocalVisionModel(id) },
                                    onDownloadActiveVisionProfile: { [weak self] in self?.downloadActiveLocalVisionProfile() },
                                    onCancelVisionDownloads: { [weak self] in self?.cancelLocalVisionDownloads() },
                                    onDeleteVisionModel: { [weak self] id in self?.deleteLocalVisionModel(id) },
                                    onWarmUpVision: { [weak self] in self?.warmUpLocalVisionModels() },
                                    onDetectOllama: { [weak self] in self?.detectOllamaModels() },
                                    onOpenVisionDownloadAssistant: { [weak self] in self?.showVisionModelPrompt() },
                                    speechState: localSpeechState,
                                    updater: updater,
                                    later: later, codingAgentsState: codingAgentsState)
                .environment(\.unsavedText, settingsDrafts)
            settingsWindow = makeWindow(title: "Superdive Settings", content: view, size: CGSize(width: 520, height: 700),
                                        autosave: "SuperdiveSettings")
            // SwiftUI's onDisappear isn't reliable for a kept-alive window: end any recording on close.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: settingsWindow,
                                                   queue: .main) { _ in
                ShortcutRecording.end()
            }
        }
        refreshLocalVisionState()
        refreshRemoteRelayUIState()
        later?.refreshLogin()
        present(settingsWindow)
    }

    private func makeWindow<Content: View>(title: String, content: Content, size: CGSize, autosave: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.title = title
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        window.backgroundColor = .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: size.width, height: 420)
        window.contentMaxSize = NSSize(width: size.width, height: 2000)
        window.center()
        window.setFrameAutosaveName(autosave)
        return window
    }

    private func present(_ window: NSWindow?) {
        guard let window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
