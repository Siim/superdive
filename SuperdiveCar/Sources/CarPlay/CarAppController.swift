import Foundation
import Observation
// Selective imports: SuperdiveCore's `Observation` struct shadows the `Observation` module
// that `@Observable` expands into.
import enum SuperdiveCore.Command
import enum SuperdiveCore.Grammar
import struct SuperdiveCore.OnScreenTextStyle
import struct SuperdiveCore.RemoteCommandRequest
import struct SuperdiveCore.RemoteCommandResponse
import enum SuperdiveCore.RemoteCommandTarget
import enum SuperdiveCore.RemoteControlAction
import struct SuperdiveCore.RemoteMacStatus
import struct SuperdiveCore.RemotePairingLink
import struct SuperdiveCore.RemotePendingReview
import class SuperdiveCore.RemoteRelayClient
import struct SuperdiveCore.RemoteRelaySettings
import struct SuperdiveCore.ScribeConfig
import enum SuperdiveCore.SpokenControl
import enum SuperdiveCore.SuperdiveError
import class SuperdiveCore.T3CodeClient
import struct SuperdiveCore.T3CodePairingLink
import struct SuperdiveCore.T3CodeProject
import enum SuperdiveCore.T3CodeReplyText
import struct SuperdiveCore.T3CodeSettings
import struct SuperdiveCore.T3CodeSnapshot
import struct SuperdiveCore.T3CodeThread
import enum SuperdiveCore.T3CodeVoiceCommand
import struct SuperdiveCore.TextStyleChange
import enum SuperdiveCore.TextStyleError
import enum SuperdiveCore.VoiceReplyCodec
import enum SuperdiveCore.VoiceReplyCommand
import struct SuperdiveCore.VoiceReplySettings

/// Semantic category for the live subtitle banner shared by the iOS Drive UI and CarPlay.
public enum CarSubtitleKind: String, Sendable, Equatable {
    case listening
    case reply
    case status
}

/// One voice or typed command exchange recorded in recent activity (newest first).
public struct CarActivityItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let source: String
    public let prompt: String
    public let reply: String
    public let targetLabel: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        source: String,
        prompt: String,
        reply: String,
        targetLabel: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.prompt = prompt
        self.reply = reply
        self.targetLabel = targetLabel
    }
}

/// Shared coordinator driving both the iPhone companion UI and the CarPlay template hierarchy.
///
/// Owns live voice capture (`CarScribeClient`), spoken replies (`CarSpeechPlayer`), audio session
/// switching (`CarAudioSession`), deterministic local commands (voice reply toggle, subtitle restyle,
/// review approval, spoken stop/pause/resume), direct T3 Code orchestration, and Mac Superdive
/// Remote Relay requests.
@MainActor
@Observable
public final class CarAppController {
    public static let shared = CarAppController()

    private static let maxHistoryItems = 50

    public let settings: CarSettingsStore
    public let keychain: CarKeychainStore

    public private(set) var isListening = false
    public private(set) var isBusy = false
    public private(set) var isSpeaking = false
    public private(set) var micLevel: Float = 0
    public private(set) var subtitleText = ""
    public private(set) var subtitleKind: CarSubtitleKind = .status

    public private(set) var t3Snapshot = T3CodeSnapshot(projects: [], threads: [])
    public private(set) var t3Connected = false
    public private(set) var t3Error: String?

    public private(set) var macStatus: RemoteMacStatus?
    public private(set) var macConnected = false
    public private(set) var macError: String?

    public private(set) var history: [CarActivityItem] = []
    public private(set) var pendingTargetThreadID: String?

    /// Notifies `CarPlaySceneDelegate` to refresh CarPlay templates whenever controller state changes.
    @ObservationIgnored public var onStateChanged: (() -> Void)?

    @ObservationIgnored private let t3Client: T3CodeClient
    @ObservationIgnored private let remoteClient: RemoteRelayClient
    @ObservationIgnored private let audioSession: CarAudioSession
    @ObservationIgnored private let scribeClient: CarScribeClient
    @ObservationIgnored private let speechPlayer: CarSpeechPlayer

    @ObservationIgnored private var listenGeneration: UInt64 = 0
    @ObservationIgnored private var speechGeneration: UInt64 = 0
    @ObservationIgnored private var listeningTask: Task<Void, Never>?
    @ObservationIgnored private var speechTask: Task<Void, Never>?
    @ObservationIgnored private var speechObserverWired = false
    @ObservationIgnored private var pendingForceTarget: CarRoutingMode?
    @ObservationIgnored private var pendingCreateNewThread = false
    @ObservationIgnored private var activeListeningSource = "ios"

    public init(
        settings: CarSettingsStore = CarSettingsStore(),
        keychain: CarKeychainStore = CarKeychainStore(),
        t3Client: T3CodeClient = T3CodeClient(),
        remoteClient: RemoteRelayClient = RemoteRelayClient()
    ) {
        self.settings = settings
        self.keychain = keychain
        self.t3Client = t3Client
        self.remoteClient = remoteClient
        self.audioSession = CarAudioSession()
        self.scribeClient = CarScribeClient()
        self.speechPlayer = CarSpeechPlayer()

        audioSession.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleAudioInterruption()
            }
        }

        Task { @MainActor [weak self] in
            await self?.ensureSpeechObserverWired()
        }
    }

    // MARK: - Computed Helpers

    /// Preferred T3 Code thread: explicit pending CarPlay target, then Settings default thread,
    /// then first actively running thread, then most recent thread (preferring default project).
    public var activeTargetThread: T3CodeThread? {
        if let pendingID = pendingTargetThreadID,
           let match = t3Snapshot.threads.first(where: { $0.id == pendingID }) {
            return match
        }
        if let defaultID = settings.t3Code.defaultThreadID,
           let match = t3Snapshot.threads.first(where: { $0.id == defaultID }) {
            return match
        }
        let ordered = Self.sortedT3Threads(t3Snapshot.threads)
        if let running = ordered.first(where: { Self.isActiveT3ThreadStatus($0.status) }) {
            return running
        }
        if let defaultProjectID = settings.t3Code.defaultProjectID,
           let inProject = ordered.first(where: { $0.projectId == defaultProjectID }) {
            return inProject
        }
        return ordered.first
    }

    public var hasElevenLabsKey: Bool {
        keychain.hasKey(.elevenLabs)
    }

    public var isT3Paired: Bool {
        keychain.hasKey(.t3Code)
            && !settings.t3Code.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isMacPaired: Bool {
        keychain.hasKey(.macRemote)
            && !settings.macRemote.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Threads sorted by most recent activity first for consistent display across iOS and CarPlay.
    public var orderedT3Threads: [T3CodeThread] {
        Self.sortedT3Threads(t3Snapshot.threads)
    }

    /// Resolves the workspace project display name for a T3 Code thread, if known.
    public func projectName(for thread: T3CodeThread) -> String? {
        guard let projectID = thread.projectId else { return nil }
        return t3Snapshot.projects.first(where: { $0.id == projectID })?.name
    }

    // MARK: - Voice Listening

    public func toggleListening() {
        if isListening {
            stopListening(commit: true)
        } else {
            startListening()
        }
    }

    public func startListening(targetThreadID: String? = nil) {
        startVoiceSession(
            targetThreadID: targetThreadID,
            forceTarget: nil,
            createNewThread: false,
            source: "ios"
        )
    }

    /// Starts a live voice capture session with optional thread targeting, routing override,
    /// new-thread creation mode, and source provenance (e.g. `"ios"` or `"carplay"`).
    public func startVoiceSession(
        targetThreadID: String? = nil,
        forceTarget: CarRoutingMode? = nil,
        createNewThread: Bool = false,
        source: String = "ios"
    ) {
        // Immediate TTS barge-in whenever the user initiates voice input.
        stopSpeaking()
        listeningTask?.cancel()
        listeningTask = nil

        guard let apiKey = keychain.load(.elevenLabs) else {
            isListening = false
            micLevel = 0
            pendingTargetThreadID = nil
            pendingForceTarget = nil
            pendingCreateNewThread = false
            subtitleKind = .status
            subtitleText = "Add your ElevenLabs API key in Settings to use voice."
            notifyStateChanged()
            return
        }

        listenGeneration &+= 1
        let gen = listenGeneration

        pendingTargetThreadID = targetThreadID
        pendingForceTarget = forceTarget
        pendingCreateNewThread = createNewThread
        activeListeningSource = source

        isListening = true
        micLevel = 0
        subtitleKind = .listening
        subtitleText = listeningPromptBanner(
            targetThreadID: targetThreadID,
            forceTarget: forceTarget,
            createNewThread: createNewThread
        )
        notifyStateChanged()

        let config = settings.openMicScribeConfig(keyterms: voiceKeyterms())

        listeningTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.speechPlayer.stop()
            guard self.listenGeneration == gen, !Task.isCancelled else { return }

            do {
                try self.audioSession.activateForListening()
                try await self.scribeClient.startListening(
                    config: config,
                    apiKey: apiKey,
                    onLevel: { [weak self] level in
                        Task { @MainActor [weak self] in
                            guard let self, self.listenGeneration == gen, self.isListening else { return }
                            self.micLevel = level
                        }
                    },
                    onPartial: { [weak self] partial in
                        Task { @MainActor [weak self] in
                            guard let self, self.listenGeneration == gen, self.isListening else { return }
                            let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            self.subtitleKind = .listening
                            self.subtitleText = trimmed
                            self.notifyStateChanged()
                        }
                    },
                    onCommitted: { [weak self] committed in
                        Task { @MainActor [weak self] in
                            await self?.handleCommittedUtterance(committed, generation: gen)
                        }
                    },
                    onError: { [weak self] message in
                        Task { @MainActor [weak self] in
                            self?.handleListeningError(message, generation: gen)
                        }
                    }
                )
            } catch is CancellationError {
                guard self.listenGeneration == gen else { return }
                self.resetListeningState(clearSubtitle: false)
            } catch {
                self.handleListeningError(Self.userMessage(for: error), generation: gen)
            }
        }
    }

    public func stopListening(commit: Bool = true) {
        let currentGen = listenGeneration
        isListening = false
        micLevel = 0

        if !commit {
            listenGeneration &+= 1
            listeningTask?.cancel()
            listeningTask = nil
            pendingTargetThreadID = nil
            pendingForceTarget = nil
            pendingCreateNewThread = false
            if subtitleKind == .listening {
                subtitleKind = .status
                subtitleText = ""
            }
        }
        notifyStateChanged()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scribeClient.stopListening(commit: commit)
            // If `commit == true` finished without any committed transcript arriving, clean up state.
            if commit, self.listenGeneration == currentGen {
                self.pendingTargetThreadID = nil
                self.pendingForceTarget = nil
                self.pendingCreateNewThread = false
                if self.subtitleKind == .listening {
                    self.subtitleKind = .status
                    self.subtitleText = ""
                }
                self.notifyStateChanged()
            }
            if !self.isListening && !self.isSpeaking {
                self.audioSession.deactivate()
            }
        }
    }

    // MARK: - Speech Output

    public func stopSpeaking() {
        speechGeneration &+= 1
        speechTask?.cancel()
        speechTask = nil
        if isSpeaking {
            isSpeaking = false
        }
        notifyStateChanged()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.speechPlayer.stop()
            if !self.isListening && !self.isSpeaking {
                self.audioSession.deactivate()
            }
        }
    }

    public func toggleVoiceReplies() {
        settings.voiceReply.enabled.toggle()
        if !settings.voiceReply.enabled {
            stopSpeaking()
        } else {
            notifyStateChanged()
        }
    }

    public func speak(_ text: String) {
        guard settings.voiceReply.enabled else { return }
        startSpeaking(text, languageCode: settings.effectiveLanguageCode, ignoreEnabledFlag: false)
    }

    /// Speaks a short sample aloud regardless of the `voiceReply.enabled` toggle so users can test
    /// their ElevenLabs voice, model, and language configuration directly from Settings.
    public func testVoice() async {
        guard let apiKey = keychain.load(.elevenLabs) else {
            subtitleKind = .status
            subtitleText = "Add your ElevenLabs API key in Settings to test voice replies."
            notifyStateChanged()
            return
        }

        let language = settings.effectiveLanguageCode
        let sample = language == "et"
            ? "Superdive häälvastused on sõiduks valmis."
            : "Superdive voice replies are ready for the road."

        subtitleKind = .reply
        subtitleText = sample
        notifyStateChanged()

        speechGeneration &+= 1
        let gen = speechGeneration
        speechTask?.cancel()
        speechTask = nil

        await performSpeech(
            sample,
            languageCode: language,
            apiKey: apiKey,
            generation: gen
        )
    }

    /// Speaks `text` even if the `voiceReply.enabled` toggle is currently off (used for explicit
    /// CarPlay actions like "Read last reply aloud" and "Read Status").
    public func readAloud(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        subtitleKind = .reply
        subtitleText = trimmed
        notifyStateChanged()
        startSpeaking(trimmed, languageCode: settings.effectiveLanguageCode, ignoreEnabledFlag: true)
    }

    // MARK: - Command Routing

    @discardableResult
    public func submitCommand(
        _ text: String,
        targetThreadID: String? = nil,
        forceTarget: CarRoutingMode? = nil,
        source: String = "ios"
    ) async -> String {
        await routeCommand(
            text,
            targetThreadID: targetThreadID,
            forceTarget: forceTarget,
            createNewThread: false,
            source: source
        )
    }

    private func routeCommand(
        _ rawText: String,
        targetThreadID: String?,
        forceTarget: CarRoutingMode?,
        createNewThread: Bool,
        source: String
    ) async -> String {
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }

        // 0. Words for a T3 Code thread are that thread's, whatever else they could mean: "yes" answers its question and not
        //    the Mac's review card, "pause" doesn't pause the Mac, and "make the text bigger" is about its code.
        let effectiveTargetThreadID = targetThreadID ?? pendingTargetThreadID
        if effectiveTargetThreadID != nil || forceTarget == .t3Code || createNewThread {
            return await sendToT3Code(cleaned, threadID: effectiveTargetThreadID, inNewThread: createNewThread, source: source)
        }

        // 1. Voice reply toggle / mute commands (English + Estonian).
        if let voiceCommand = VoiceReplyCommand.parse(cleaned) {
            return handleVoiceReplyCommand(voiceCommand, utterance: cleaned, source: source)
        }

        // 2. Subtitle / on-screen text restyle commands (WCAG AA contrast enforced).
        if let styleChange = Self.parseStyleChange(cleaned) {
            return handleStyleChange(styleChange, prompt: cleaned, source: source)
        }

        // 3. Pending Mac safety review verbal approval / decline. With T3 Code as the default target, only words that can't
        //    be an answer to the thread.
        let goesToT3Code = forceTarget == nil && settings.routingMode == .t3Code
        if let review = macStatus?.pendingReview, let answer = SpokenReviewAnswer.parse(cleaned),
           !goesToT3Code || answer.namesTheCard {
            switch answer {
            case .approve:
                return await handleVerbalReviewDecision(.approve, review: review, prompt: cleaned, source: source)
            case .decline, .no:
                return await handleVerbalReviewDecision(.decline, review: review, prompt: cleaned, source: source)
            case .nearly:
                return sayHowToApprove(prompt: cleaned, source: source)
            }
        }

        // 4. Deterministic stop / pause / resume control commands.
        if let control = SpokenControl.parse(cleaned) {
            return await handleSpokenControl(control, prompt: cleaned, source: source)
        }

        // 5. Direct T3 Code voice commands (list / send / create / interrupt / open).
        if let t3Command = T3CodeVoiceCommand.parse(cleaned) {
            return await handleT3VoiceCommand(t3Command, prompt: cleaned, source: source)
        }

        // 6. T3 Code default routing mode.
        if goesToT3Code {
            return await sendPromptToT3Code(cleaned, explicitThreadID: nil, source: source)
        }

        // 7. Forced Mac Desktop target or Mac Desktop default routing mode.
        let explicitMacRoute = forceTarget == .macDesktop
            || (forceTarget == nil && settings.routingMode == .macDesktop)
        if explicitMacRoute {
            return await sendPromptToMac(cleaned, target: .mac, source: source)
        }

        // 8. Auto routing: prefer Mac Superdive Remote when paired (it orchestrates both Mac apps
        //    and T3 Code), otherwise fall back to direct T3 Code, otherwise guide user to pair.
        if isMacPaired {
            return await sendPromptToMac(cleaned, target: .auto, source: source)
        }
        if isT3Paired {
            return await sendPromptToT3Code(cleaned, explicitThreadID: nil, source: source)
        }

        return finalizeExchange(
            prompt: cleaned,
            reply: "Not paired yet. Pair Mac Superdive or T3 Code in Settings.",
            source: source,
            targetLabel: "Setup",
            subtitleKind: .status,
            speakReply: true
        )
    }

    /// Words the user sent to T3 Code themselves: to `threadID`, a new thread, or the active one. "Stop" stops the thread
    /// when it is working, and is a message to it when it isn't.
    private func sendToT3Code(_ text: String, threadID: String?, inNewThread: Bool, source: String) async -> String {
        if SpokenControl.parse(text) == .stop, !inNewThread {
            let thread = threadID.flatMap { id in t3Snapshot.threads.first { $0.id == id } }
                ?? (threadID == nil ? activeTargetThread : nil)
            if let thread, Self.isActiveT3ThreadStatus(thread.status) {
                return await interruptT3ThreadForCommand(thread, prompt: text, source: source)
            }
        }
        if let command = T3CodeVoiceCommand.parse(text) {
            // "Tell T3 Code to run the tests" names no thread: it is for the new one here, or for `threadID`.
            if inNewThread, case .sendToThread(nil, let message) = command {
                return await createT3ThreadInternal(prompt: message, projectID: nil, source: source)
            }
            return await handleT3VoiceCommand(command, prompt: text, threadID: threadID, source: source)
        }
        if inNewThread {
            return await createT3ThreadInternal(prompt: text, projectID: nil, source: source)
        }
        return await sendPromptToT3Code(text, explicitThreadID: threadID, source: source)
    }

    /// "Yes" is said all the time, also to someone else in the car: it approves nothing, and isn't sent on as a request.
    private func sayHowToApprove(prompt: String, source: String) -> String {
        let estonian = Self.isEstonianUtterance(prompt)
        return finalizeExchange(
            prompt: prompt,
            reply: estonian
                ? "Kinnitamiseks ütle „kinnita“, keeldumiseks „ei“."
                : "Say \u{201C}approve\u{201D} to approve it, or \u{201C}no\u{201D} to decline.",
            source: source,
            targetLabel: "Mac Review",
            subtitleKind: .status,
            speakReply: true,
            languageOverride: estonian ? "et" : nil
        )
    }

    // MARK: - Mac & T3 Direct Actions

    /// `review`: the card that was on this screen when the user answered. The Mac does nothing for any other card.
    public func sendMacControl(_ action: RemoteControlAction, review: RemotePendingReview? = nil) async {
        guard let credentials = resolveMacCredentials() else {
            let message = "Mac Superdive isn't paired yet. Pair your Mac in Settings."
            macConnected = false
            macError = message
            subtitleKind = .status
            subtitleText = message
            notifyStateChanged()
            return
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            let status = try await remoteClient.sendControl(
                action,
                review: review?.id,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            macStatus = status
            macConnected = true
            macError = nil
            let reply = Self.macControlConfirmation(for: action)
            _ = finalizeExchange(
                prompt: Self.macControlPromptLabel(for: action),
                reply: reply,
                source: "control",
                targetLabel: "Mac",
                subtitleKind: .reply,
                speakReply: action != .muteVoice
            )
        } catch {
            let message = await macControlFailed(error)
            subtitleKind = .status
            subtitleText = message
            notifyStateChanged()
        }
    }

    /// What to tell the user when the Mac didn't do it. A Mac that says no is still there ("another card is waiting
    /// now"), so this looks again: what waits now shows at once, and the connection is what that look finds.
    private func macControlFailed(_ error: any Error) async -> String {
        let message = Self.userMessage(for: error)
        await refreshMacStatus()
        if !macConnected { macError = message }
        return message
    }

    public func interruptT3Thread(_ threadID: String) async {
        guard let credentials = resolveT3Credentials() else {
            let message = "T3 Code isn't paired yet. Pair it in Settings."
            t3Connected = false
            t3Error = message
            subtitleKind = .status
            subtitleText = message
            notifyStateChanged()
            return
        }

        let threadTitle = t3Snapshot.threads.first(where: { $0.id == threadID })?.title ?? "thread"

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            try await t3Client.interruptThread(
                threadID: threadID,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            t3Connected = true
            t3Error = nil
            if let refreshed = try? await t3Client.snapshot(
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            ) {
                t3Snapshot = refreshed
            }
            _ = finalizeExchange(
                prompt: "Stop \(threadTitle)",
                reply: "Stopped \(threadTitle).",
                source: "control",
                targetLabel: "T3 Code",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = Self.userMessage(for: error)
            t3Connected = false
            t3Error = message
            subtitleKind = .status
            subtitleText = message
            notifyStateChanged()
        }
    }

    @discardableResult
    public func createT3Thread(prompt: String, projectID: String? = nil) async -> String {
        await createT3ThreadInternal(prompt: prompt, projectID: projectID, source: "ios")
    }

    // MARK: - Refresh

    public func refreshAll() async {
        async let t3Refresh: Void = refreshT3Code()
        async let macRefresh: Void = refreshMacStatus()
        _ = await (t3Refresh, macRefresh)
    }

    public func refreshT3Code() async {
        guard let credentials = resolveT3Credentials() else {
            t3Connected = false
            notifyStateChanged()
            return
        }

        do {
            let snapshot = try await t3Client.snapshot(
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            t3Snapshot = snapshot
            t3Connected = true
            t3Error = nil
        } catch {
            t3Connected = false
            t3Error = Self.userMessage(for: error)
        }
        notifyStateChanged()
    }

    public func refreshMacStatus() async {
        guard let credentials = resolveMacCredentials() else {
            macConnected = false
            notifyStateChanged()
            return
        }

        do {
            let status = try await remoteClient.status(
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            macStatus = status
            macConnected = true
            macError = nil
            if !status.machineName.isEmpty,
               settings.macRemote.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                settings.macRemote.label = status.machineName
            }
        } catch {
            macConnected = false
            macError = Self.userMessage(for: error)
        }
        notifyStateChanged()
    }

    // MARK: - Pairing & Deep Links

    @discardableResult
    public func pairT3Code(raw: String) async -> Result<T3CodeSnapshot, Error> {
        let existingURL = settings.t3Code.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = existingURL.isEmpty ? T3CodeSettings.defaultServerURLString : existingURL
        guard let link = T3CodePairingLink.parse(raw, fallbackServerURL: fallback) else {
            let error = SuperdiveError.refused("Paste a valid T3 Code pairing link or authorization code.")
            t3Error = error.description
            notifyStateChanged()
            return .failure(error)
        }

        do {
            let (serverURL, bearerToken) = try await t3Client.pair(with: link)
            try keychain.save(bearerToken, for: .t3Code)

            settings.t3Code.serverURL = serverURL.absoluteString
            settings.t3Code.enabled = true
            if let label = link.label, !label.isEmpty {
                settings.t3Code.label = label
            }

            let snapshot = try await t3Client.snapshot(serverURL: serverURL, bearerToken: bearerToken)
            t3Snapshot = snapshot
            t3Connected = true
            t3Error = nil
            subtitleKind = .status
            subtitleText = "Paired with T3 Code (\(snapshot.threads.count) threads)."
            notifyStateChanged()
            return .success(snapshot)
        } catch {
            t3Connected = false
            t3Error = Self.userMessage(for: error)
            notifyStateChanged()
            return .failure(error)
        }
    }

    public func disconnectT3Code() {
        keychain.delete(.t3Code)
        settings.t3Code.enabled = false
        settings.t3Code.serverURL = ""
        settings.t3Code.label = ""
        settings.t3Code.defaultProjectID = nil
        settings.t3Code.defaultThreadID = nil
        pendingTargetThreadID = nil
        t3Snapshot = T3CodeSnapshot(projects: [], threads: [])
        t3Connected = false
        t3Error = nil
        notifyStateChanged()
    }

    @discardableResult
    public func pairMacRemote(raw: String) async -> Result<RemoteMacStatus, Error> {
        let existingURL = settings.macRemote.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = existingURL.isEmpty ? RemoteRelaySettings.defaultServerURLString : existingURL
        guard let link = RemotePairingLink.parse(raw, fallbackServerURL: fallback) else {
            let error = SuperdiveError.refused("Scan or paste a valid Mac Superdive pairing link or code.")
            macError = error.description
            notifyStateChanged()
            return .failure(error)
        }

        do {
            let (serverURL, bearerToken, machineName) = try await remoteClient.pair(with: link)
            try keychain.save(bearerToken, for: .macRemote)

            settings.macRemote.serverURL = serverURL.absoluteString
            settings.macRemote.enabled = true
            if !machineName.isEmpty {
                settings.macRemote.label = machineName
            } else if let label = link.label, !label.isEmpty {
                settings.macRemote.label = label
            }

            let status = try await remoteClient.status(serverURL: serverURL, bearerToken: bearerToken)
            macStatus = status
            macConnected = true
            macError = nil
            let displayName = status.machineName.isEmpty
                ? (settings.macRemote.label.isEmpty ? "Mac Superdive" : settings.macRemote.label)
                : status.machineName
            subtitleKind = .status
            subtitleText = "Paired with \(displayName)."
            notifyStateChanged()
            return .success(status)
        } catch {
            macConnected = false
            macError = Self.userMessage(for: error)
            notifyStateChanged()
            return .failure(error)
        }
    }

    public func disconnectMacRemote() {
        keychain.delete(.macRemote)
        settings.macRemote.enabled = false
        settings.macRemote.serverURL = ""
        settings.macRemote.label = ""
        macStatus = nil
        macConnected = false
        macError = nil
        notifyStateChanged()
    }

    /// Handles incoming `superdive://pair?...` and `t3code://pair?...` pairing URLs.
    @discardableResult
    public func handleDeepLink(_ url: URL) async -> String? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "superdive":
            let result = await pairMacRemote(raw: url.absoluteString)
            switch result {
            case .success(let status):
                let name = status.machineName.isEmpty ? "Mac Superdive" : status.machineName
                return "Paired with \(name)."
            case .failure(let error):
                return Self.userMessage(for: error)
            }
        case "t3code":
            let result = await pairT3Code(raw: url.absoluteString)
            switch result {
            case .success(let snapshot):
                let word = snapshot.threads.count == 1 ? "thread" : "threads"
                return "Paired with T3 Code (\(snapshot.threads.count) \(word))."
            case .failure(let error):
                return Self.userMessage(for: error)
            }
        default:
            return nil
        }
    }

    // MARK: - Private Voice & Audio Lifecycle

    private func ensureSpeechObserverWired() async {
        guard !speechObserverWired else { return }
        speechObserverWired = true
        await speechPlayer.setOnSpeakingChanged { [weak self] speaking in
            Task { @MainActor [weak self] in
                self?.handleSpeakingChanged(speaking)
            }
        }
    }

    private func handleSpeakingChanged(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        if !speaking && !isListening {
            audioSession.deactivate()
        }
        notifyStateChanged()
    }

    private func handleAudioInterruption() {
        if isListening {
            stopListening(commit: false)
        }
        if isSpeaking {
            stopSpeaking()
        }
    }

    private func handleCommittedUtterance(_ text: String, generation gen: UInt64) async {
        guard listenGeneration == gen else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetThreadID = pendingTargetThreadID
        let forceTarget = pendingForceTarget
        let createNewThread = pendingCreateNewThread
        let source = activeListeningSource

        listenGeneration &+= 1
        listeningTask?.cancel()
        listeningTask = nil
        isListening = false
        micLevel = 0
        pendingTargetThreadID = nil
        pendingForceTarget = nil
        pendingCreateNewThread = false
        subtitleKind = .listening
        subtitleText = trimmed
        notifyStateChanged()

        await scribeClient.stopListening(commit: false)

        _ = await routeCommand(
            trimmed,
            targetThreadID: targetThreadID,
            forceTarget: forceTarget,
            createNewThread: createNewThread,
            source: source
        )

        if !isListening && !isSpeaking {
            audioSession.deactivate()
        }
    }

    private func handleListeningError(_ message: String, generation gen: UInt64) {
        guard listenGeneration == gen else { return }
        listenGeneration &+= 1
        listeningTask?.cancel()
        listeningTask = nil
        resetListeningState(clearSubtitle: false)
        subtitleKind = .status
        subtitleText = message
        if !isSpeaking {
            audioSession.deactivate()
        }
        notifyStateChanged()
    }

    private func resetListeningState(clearSubtitle: Bool) {
        isListening = false
        micLevel = 0
        pendingTargetThreadID = nil
        pendingForceTarget = nil
        pendingCreateNewThread = false
        if clearSubtitle, subtitleKind == .listening {
            subtitleKind = .status
            subtitleText = ""
        }
        notifyStateChanged()
    }

    private func startSpeaking(_ text: String, languageCode: String?, ignoreEnabledFlag: Bool) {
        guard ignoreEnabledFlag || settings.voiceReply.enabled else { return }
        guard let apiKey = keychain.load(.elevenLabs) else { return }
        guard VoiceReplyCodec.sanitize(text) != nil else { return }

        speechGeneration &+= 1
        let gen = speechGeneration
        speechTask?.cancel()
        speechTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSpeech(text, languageCode: languageCode, apiKey: apiKey, generation: gen)
        }
    }

    private func performSpeech(
        _ text: String,
        languageCode: String?,
        apiKey: String,
        generation gen: UInt64
    ) async {
        await ensureSpeechObserverWired()
        guard speechGeneration == gen, !Task.isCancelled else { return }
        try? audioSession.activateForPlayback()
        await speechPlayer.speak(
            text,
            settings: settings.voiceReply,
            languageCode: languageCode,
            apiKey: apiKey
        )
        guard speechGeneration == gen else { return }
        isSpeaking = false
        if !isListening {
            audioSession.deactivate()
        }
        notifyStateChanged()
    }

    private func listeningPromptBanner(
        targetThreadID: String?,
        forceTarget: CarRoutingMode?,
        createNewThread: Bool
    ) -> String {
        if createNewThread {
            return "Listening for new T3 Code thread…"
        }
        if let targetThreadID,
           let title = t3Snapshot.threads.first(where: { $0.id == targetThreadID })?.title {
            return "Listening for \(title)…"
        }
        if forceTarget == .macDesktop {
            return "Listening for Mac…"
        }
        return "Listening…"
    }

    private func voiceKeyterms() -> [String] {
        var terms: [String] = ["Superdive", "T3 Code"]
        for project in t3Snapshot.projects.prefix(6) {
            terms.append(project.name)
        }
        for thread in orderedT3Threads.prefix(6) {
            terms.append(thread.title)
        }
        if let app = macStatus?.frontmostApp, !app.isEmpty {
            terms.append(app)
        }
        return terms
    }

    // MARK: - Private Command Handlers

    private func handleVoiceReplyCommand(
        _ command: VoiceReplyCommand,
        utterance: String,
        source: String
    ) -> String {
        let estonian = Self.isEstonianUtterance(utterance)
        switch command {
        case .enable:
            settings.voiceReply.enabled = true
            let reply = estonian ? "Häälvastused sees." : "Voice replies on."
            recordHistory(source: source, prompt: utterance, reply: reply, targetLabel: "Voice")
            subtitleKind = .reply
            subtitleText = reply
            notifyStateChanged()
            startSpeaking(
                reply,
                languageCode: estonian ? "et" : settings.effectiveLanguageCode,
                ignoreEnabledFlag: true
            )
            return reply

        case .disable:
            settings.voiceReply.enabled = false
            stopSpeaking()
            let reply = estonian ? "Häälvastused väljas." : "Voice replies off."
            return finalizeExchange(
                prompt: utterance,
                reply: reply,
                source: source,
                targetLabel: "Voice",
                subtitleKind: .status,
                speakReply: false
            )

        case .muteNow:
            stopSpeaking()
            let reply = estonian ? "Vaigistatud." : "Muted."
            return finalizeExchange(
                prompt: utterance,
                reply: reply,
                source: source,
                targetLabel: "Voice",
                subtitleKind: .status,
                speakReply: false
            )
        }
    }

    private func handleStyleChange(
        _ change: TextStyleChange,
        prompt: String,
        source: String
    ) -> String {
        switch settings.textStyle.applying(change) {
        case .success(let updated):
            settings.textStyle = updated
            let reply = updated.describeApplied(change)
            return finalizeExchange(
                prompt: prompt,
                reply: reply,
                source: source,
                targetLabel: "Display",
                subtitleKind: .reply,
                speakReply: true
            )
        case .failure(let error):
            return finalizeExchange(
                prompt: prompt,
                reply: error.description,
                source: source,
                targetLabel: "Display",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    private func handleVerbalReviewDecision(
        _ action: RemoteControlAction,
        review: RemotePendingReview,
        prompt: String,
        source: String
    ) async -> String {
        guard let credentials = resolveMacCredentials() else {
            return finalizeExchange(
                prompt: prompt,
                reply: "Mac Superdive isn't paired yet. Pair your Mac in Settings.",
                source: source,
                targetLabel: "Mac Review",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            let status = try await remoteClient.sendControl(
                action,
                review: review.id,
                spoken: true,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            macStatus = status
            macConnected = true
            macError = nil

            let estonian = Self.isEstonianUtterance(prompt)
            let reply: String
            if action == .approve {
                reply = estonian ? "Kinnitatud." : "Approved Mac review."
            } else {
                reply = estonian ? "Keeldutud." : "Declined Mac review."
            }
            return finalizeExchange(
                prompt: prompt,
                reply: reply,
                source: source,
                targetLabel: "Mac Review",
                subtitleKind: .reply,
                speakReply: true,
                languageOverride: estonian ? "et" : nil
            )
        } catch {
            let message = await macControlFailed(error)
            return finalizeExchange(
                prompt: prompt,
                reply: message,
                source: source,
                targetLabel: "Mac Review",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    private func handleSpokenControl(
        _ control: SpokenControl,
        prompt: String,
        source: String
    ) async -> String {
        let macActive = Self.isActiveMacStatus(macStatus)
        let runningT3Thread = orderedT3Threads.first(where: { Self.isActiveT3ThreadStatus($0.status) })

        if isMacPaired && macActive {
            return await sendMacControlForCommand(
                Self.remoteAction(for: control),
                prompt: prompt,
                source: source
            )
        }

        if control == .stop, isT3Paired {
            if let runningT3Thread {
                return await interruptT3ThreadForCommand(runningT3Thread, prompt: prompt, source: source)
            }
            if isMacPaired {
                return await sendMacControlForCommand(.stop, prompt: prompt, source: source)
            }
            if let thread = activeTargetThread {
                return await interruptT3ThreadForCommand(thread, prompt: prompt, source: source)
            }
            if let credentials = resolveT3Credentials(),
               let refreshed = try? await t3Client.snapshot(
                   serverURL: credentials.serverURL,
                   bearerToken: credentials.token
               ) {
                t3Snapshot = refreshed
                t3Connected = true
                t3Error = nil
                if let thread = orderedT3Threads.first(where: { Self.isActiveT3ThreadStatus($0.status) }) ?? activeTargetThread {
                    return await interruptT3ThreadForCommand(thread, prompt: prompt, source: source)
                }
            }
            return finalizeExchange(
                prompt: prompt,
                reply: "No active T3 Code thread to stop.",
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }

        if isMacPaired {
            return await sendMacControlForCommand(
                Self.remoteAction(for: control),
                prompt: prompt,
                source: source
            )
        }

        let fallback = switch control {
        case .stop: "Nothing is currently running to stop."
        case .pause: "No active Mac task to pause."
        case .resume: "No paused Mac task to resume."
        }
        return finalizeExchange(
            prompt: prompt,
            reply: fallback,
            source: source,
            targetLabel: "Control",
            subtitleKind: .status,
            speakReply: true
        )
    }

    private func sendMacControlForCommand(
        _ action: RemoteControlAction,
        prompt: String,
        source: String
    ) async -> String {
        guard let credentials = resolveMacCredentials() else {
            return finalizeExchange(
                prompt: prompt,
                reply: "Mac Superdive isn't paired yet. Pair your Mac in Settings.",
                source: source,
                targetLabel: "Mac",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            let status = try await remoteClient.sendControl(
                action,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            macStatus = status
            macConnected = true
            macError = nil
            return finalizeExchange(
                prompt: prompt,
                reply: Self.macControlConfirmation(for: action),
                source: source,
                targetLabel: "Mac",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = await macControlFailed(error)
            return finalizeExchange(
                prompt: prompt,
                reply: message,
                source: source,
                targetLabel: "Mac",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    private func interruptT3ThreadForCommand(
        _ thread: T3CodeThread,
        prompt: String,
        source: String
    ) async -> String {
        guard let credentials = resolveT3Credentials() else {
            return finalizeExchange(
                prompt: prompt,
                reply: "T3 Code isn't paired yet. Pair it in Settings.",
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            try await t3Client.interruptThread(
                threadID: thread.id,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            t3Connected = true
            t3Error = nil
            if let refreshed = try? await t3Client.snapshot(
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            ) {
                t3Snapshot = refreshed
            }
            return finalizeExchange(
                prompt: prompt,
                reply: "Interrupted \(thread.title).",
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = Self.userMessage(for: error)
            t3Connected = false
            t3Error = message
            return finalizeExchange(
                prompt: prompt,
                reply: message,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    /// `threadID`: the thread the user was talking to. A command that names no thread is for that one, not the default.
    private func handleT3VoiceCommand(
        _ command: T3CodeVoiceCommand,
        prompt: String,
        threadID: String? = nil,
        source: String
    ) async -> String {
        guard let credentials = resolveT3Credentials() else {
            return finalizeExchange(
                prompt: prompt,
                reply: "T3 Code isn't paired yet. Pair it in Settings.",
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            let snapshot = try await t3Client.snapshot(
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            t3Snapshot = snapshot
            t3Connected = true
            t3Error = nil

            func thread(_ target: String?, preferActive: Bool) -> T3CodeThread? {
                if target == nil, let threadID, let addressed = snapshot.threads.first(where: { $0.id == threadID }) {
                    return addressed
                }
                return Self.resolveT3Thread(named: target, in: snapshot, settings: settings.t3Code, preferActive: preferActive)
            }

            let reply: String
            switch command {
            case .listThreads:
                reply = Self.formatT3ThreadList(snapshot)

            case .sendToThread(let target, let message):
                guard let thread = thread(target, preferActive: false) else {
                    if let target, !target.isEmpty {
                        reply = "Couldn't find a T3 Code thread matching \"\(target)\"."
                    } else {
                        reply = "No T3 Code threads found. Say \"new T3 thread\" to start one."
                    }
                    break
                }
                try await t3Client.sendMessage(
                    message,
                    threadID: thread.id,
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                reply = "Sent to \(thread.title)."

            case .createThread(let projectName, let threadPrompt):
                guard let project = Self.resolveT3Project(
                    named: projectName,
                    in: snapshot,
                    settings: settings.t3Code
                ) else {
                    if let projectName, !projectName.isEmpty {
                        reply = "Couldn't find a T3 Code project matching \"\(projectName)\"."
                    } else {
                        reply = "No T3 Code projects found. Open a project in T3 Code first."
                    }
                    break
                }
                _ = try await t3Client.createThread(
                    prompt: threadPrompt,
                    projectID: project.id,
                    title: nil,
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                if let refreshed = try? await t3Client.snapshot(
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                ) {
                    t3Snapshot = refreshed
                }
                reply = "Started a new T3 Code thread in \(project.name)."

            case .interruptThread(let target):
                guard let thread = thread(target, preferActive: true) else {
                    if let target, !target.isEmpty {
                        reply = "Couldn't find a T3 Code thread matching \"\(target)\"."
                    } else {
                        reply = "No T3 Code threads found."
                    }
                    break
                }
                try await t3Client.interruptThread(
                    threadID: thread.id,
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                if let refreshed = try? await t3Client.snapshot(
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                ) {
                    t3Snapshot = refreshed
                }
                reply = "Interrupted \(thread.title)."

            case .openThread(let target):
                guard let thread = snapshot.matchThread(named: target) else {
                    reply = "Couldn't find a T3 Code thread matching \"\(target)\"."
                    break
                }
                try await t3Client.visitThread(
                    threadID: thread.id,
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                reply = "Opened T3 Code thread \(thread.title)."

            case .threadStatus(let target):
                guard let thread = thread(target, preferActive: false) else {
                    if let target, !target.isEmpty {
                        reply = "Couldn't find a T3 Code thread matching \"\(target)\"."
                    } else {
                        reply = "No T3 Code threads found."
                    }
                    break
                }
                let latest = try await t3Client.latestReply(
                    threadID: thread.id,
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                reply = T3CodeReplyText.status(of: thread, reply: latest)
            }

            return finalizeExchange(
                prompt: prompt,
                reply: reply,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = Self.userMessage(for: error)
            t3Connected = false
            t3Error = message
            return finalizeExchange(
                prompt: prompt,
                reply: message,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    private func sendPromptToT3Code(
        _ prompt: String,
        explicitThreadID: String?,
        source: String
    ) async -> String {
        guard let credentials = resolveT3Credentials() else {
            return finalizeExchange(
                prompt: prompt,
                reply: "T3 Code isn't paired yet. Pair it in Settings.",
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            pendingTargetThreadID = nil
            notifyStateChanged()
        }

        do {
            var resolvedThreadID = explicitThreadID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if resolvedThreadID?.isEmpty == true { resolvedThreadID = nil }

            if resolvedThreadID == nil, t3Snapshot.threads.isEmpty {
                let snapshot = try await t3Client.snapshot(
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                t3Snapshot = snapshot
                t3Connected = true
                t3Error = nil
            }

            let targetThread: T3CodeThread?
            if let id = resolvedThreadID {
                targetThread = t3Snapshot.threads.first(where: { $0.id == id })
            } else {
                targetThread = activeTargetThread
                resolvedThreadID = targetThread?.id
            }

            guard let finalThreadID = resolvedThreadID else {
                return finalizeExchange(
                    prompt: prompt,
                    reply: "No T3 Code threads found. Say \"new T3 thread\" to start one.",
                    source: source,
                    targetLabel: "T3 Code",
                    subtitleKind: .status,
                    speakReply: true
                )
            }

            try await t3Client.sendMessage(
                prompt,
                threadID: finalThreadID,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            t3Connected = true
            t3Error = nil

            let title = targetThread?.title ?? "T3 Code thread"
            return finalizeExchange(
                prompt: prompt,
                reply: "Sent to \(title).",
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = Self.userMessage(for: error)
            t3Connected = false
            t3Error = message
            return finalizeExchange(
                prompt: prompt,
                reply: message,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    private func createT3ThreadInternal(
        prompt: String,
        projectID: String?,
        source: String
    ) async -> String {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return "Provide a prompt for the new T3 Code thread."
        }
        guard let credentials = resolveT3Credentials() else {
            let message = "T3 Code isn't paired yet. Pair it in Settings."
            t3Connected = false
            t3Error = message
            return finalizeExchange(
                prompt: cleaned,
                reply: message,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            if t3Snapshot.projects.isEmpty {
                let snapshot = try await t3Client.snapshot(
                    serverURL: credentials.serverURL,
                    bearerToken: credentials.token
                )
                t3Snapshot = snapshot
                t3Connected = true
                t3Error = nil
            }

            let trimmedExplicitProject = projectID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedProjectID = (trimmedExplicitProject?.isEmpty == false ? trimmedExplicitProject : nil)
                ?? settings.t3Code.defaultProjectID
                ?? t3Snapshot.projects.first?.id

            guard let finalProjectID = resolvedProjectID else {
                return finalizeExchange(
                    prompt: cleaned,
                    reply: "No T3 Code projects found. Open a project in T3 Code first.",
                    source: source,
                    targetLabel: "T3 Code",
                    subtitleKind: .status,
                    speakReply: true
                )
            }

            _ = try await t3Client.createThread(
                prompt: cleaned,
                projectID: finalProjectID,
                title: nil,
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            t3Connected = true
            t3Error = nil

            let projectName = t3Snapshot.projects.first(where: { $0.id == finalProjectID })?.name
            if let refreshed = try? await t3Client.snapshot(
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            ) {
                t3Snapshot = refreshed
            }

            let reply = projectName.map { "Started a new T3 Code thread in \($0)." }
                ?? "Started a new T3 Code thread."
            return finalizeExchange(
                prompt: cleaned,
                reply: reply,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = Self.userMessage(for: error)
            t3Connected = false
            t3Error = message
            return finalizeExchange(
                prompt: cleaned,
                reply: message,
                source: source,
                targetLabel: "T3 Code",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    private func sendPromptToMac(
        _ prompt: String,
        target: RemoteCommandTarget,
        source: String
    ) async -> String {
        guard let credentials = resolveMacCredentials() else {
            return finalizeExchange(
                prompt: prompt,
                reply: "Mac Superdive isn't paired yet. Pair your Mac in Settings.",
                source: source,
                targetLabel: "Mac",
                subtitleKind: .status,
                speakReply: true
            )
        }

        isBusy = true
        notifyStateChanged()
        defer {
            isBusy = false
            notifyStateChanged()
        }

        do {
            let response = try await remoteClient.sendCommand(
                RemoteCommandRequest(text: prompt, target: target, source: source),
                serverURL: credentials.serverURL,
                bearerToken: credentials.token
            )
            macStatus = response.status
            macConnected = true
            macError = nil

            let replyText = response.reply?.trimmingCharacters(in: .whitespacesAndNewlines)
            let statusReply = response.status.lastReply?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reply: String
            if let replyText, !replyText.isEmpty {
                reply = replyText
            } else if let statusReply, !statusReply.isEmpty {
                reply = statusReply
            } else if response.accepted {
                reply = "Sent to Mac."
            } else {
                reply = "Mac could not run that command."
            }

            return finalizeExchange(
                prompt: prompt,
                reply: reply,
                source: source,
                targetLabel: "Mac",
                subtitleKind: .reply,
                speakReply: true
            )
        } catch {
            let message = Self.userMessage(for: error)
            macConnected = false
            macError = message
            return finalizeExchange(
                prompt: prompt,
                reply: message,
                source: source,
                targetLabel: "Mac",
                subtitleKind: .status,
                speakReply: true
            )
        }
    }

    // MARK: - Recording & Notification Helpers

    private func finalizeExchange(
        prompt: String,
        reply: String,
        source: String,
        targetLabel: String,
        subtitleKind: CarSubtitleKind,
        speakReply: Bool,
        languageOverride: String? = nil
    ) -> String {
        recordHistory(source: source, prompt: prompt, reply: reply, targetLabel: targetLabel)
        self.subtitleKind = subtitleKind
        self.subtitleText = reply
        notifyStateChanged()
        if speakReply, settings.voiceReply.enabled {
            startSpeaking(
                reply,
                languageCode: languageOverride ?? settings.effectiveLanguageCode,
                ignoreEnabledFlag: false
            )
        }
        return reply
    }

    private func recordHistory(
        source: String,
        prompt: String,
        reply: String,
        targetLabel: String
    ) {
        let item = CarActivityItem(
            id: UUID(),
            timestamp: Date(),
            source: source,
            prompt: prompt,
            reply: reply,
            targetLabel: targetLabel
        )
        history.insert(item, at: 0)
        if history.count > Self.maxHistoryItems {
            history.removeLast(history.count - Self.maxHistoryItems)
        }
    }

    private func notifyStateChanged() {
        onStateChanged?()
    }

    // MARK: - Credential Resolution

    private func resolveT3Credentials() -> (serverURL: URL, token: String)? {
        guard let token = keychain.load(.t3Code),
              let url = settings.t3Code.normalizedServerURL else {
            return nil
        }
        return (url, token)
    }

    private func resolveMacCredentials() -> (serverURL: URL, token: String)? {
        guard let token = keychain.load(.macRemote),
              let url = settings.macRemote.normalizedServerURL else {
            return nil
        }
        return (url, token)
    }

    // MARK: - Pure Parsing & Formatting Helpers

    private static func parseStyleChange(_ text: String) -> TextStyleChange? {
        if case .restyle(let change) = Grammar.parse(text, apps: []) {
            return change
        }
        return TextStyleChange.parse(text)
    }

    private static func isEstonianUtterance(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains(where: { "äöüõžš".contains($0) }) { return true }
        let tokens = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let estonianCues: Set<String> = [
            "haal", "haalvastused", "haalevastused", "lulita", "sisse", "valja",
            "raagi", "loe", "pane", "vaiki", "vaikne", "vait", "tasa",
            "palun", "aitah", "okei", "kuule", "kas", "minuga", "vastused", "ette",
            "kinnita", "keeldu", "jah", "luba", "sobib", "tuhista",
        ]
        return !tokens.isDisjoint(with: estonianCues)
    }

    private static func remoteAction(for control: SpokenControl) -> RemoteControlAction {
        switch control {
        case .stop: .stop
        case .pause: .pause
        case .resume: .resume
        }
    }

    private static func macControlConfirmation(for action: RemoteControlAction) -> String {
        switch action {
        case .stop: "Stopped Mac task."
        case .pause: "Paused Mac task."
        case .resume: "Resumed Mac task."
        case .approve: "Approved Mac review."
        case .decline: "Declined Mac review."
        case .muteVoice: "Muted Mac voice."
        }
    }

    private static func macControlPromptLabel(for action: RemoteControlAction) -> String {
        switch action {
        case .stop: "Stop Mac"
        case .pause: "Pause Mac"
        case .resume: "Resume Mac"
        case .approve: "Approve Review"
        case .decline: "Decline Review"
        case .muteVoice: "Mute Mac Voice"
        }
    }

    private static func isActiveMacStatus(_ status: RemoteMacStatus?) -> Bool {
        guard let status else { return false }
        if status.pendingReview != nil { return true }
        if let active = status.activeRequest?.trimmingCharacters(in: .whitespacesAndNewlines),
           !active.isEmpty {
            return true
        }
        let state = status.state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !state.isEmpty else { return false }
        return !["idle", "done", "stopped", "failed", "hidden", "ready", "offline"].contains(state)
    }

    static func isActiveT3ThreadStatus(_ status: String) -> Bool {
        let lower = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return !["idle", "done", "completed", "stopped", "error", "failed", "cancelled", "canceled"].contains(lower)
    }

    private static func sortedT3Threads(_ threads: [T3CodeThread]) -> [T3CodeThread] {
        threads.enumerated().sorted { lhs, rhs in
            let lUpdated = lhs.element.updatedAt ?? ""
            let rUpdated = rhs.element.updatedAt ?? ""
            if lUpdated != rUpdated { return lUpdated > rUpdated }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func resolveT3Thread(
        named target: String?,
        in snapshot: T3CodeSnapshot,
        settings: T3CodeSettings,
        preferActive: Bool
    ) -> T3CodeThread? {
        if let target = target?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            return snapshot.matchThread(named: target)
        }
        let ordered = sortedT3Threads(snapshot.threads)
        if preferActive {
            if let defaultID = settings.defaultThreadID,
               let match = ordered.first(where: { $0.id == defaultID && isActiveT3ThreadStatus($0.status) }) {
                return match
            }
            if let active = ordered.first(where: { isActiveT3ThreadStatus($0.status) }) {
                return active
            }
        }
        if let defaultID = settings.defaultThreadID,
           let match = ordered.first(where: { $0.id == defaultID }) {
            return match
        }
        if let defaultProjectID = settings.defaultProjectID,
           let inProject = ordered.first(where: { $0.projectId == defaultProjectID }) {
            return inProject
        }
        return ordered.first
    }

    private static func resolveT3Project(
        named query: String?,
        in snapshot: T3CodeSnapshot,
        settings: T3CodeSettings
    ) -> T3CodeProject? {
        if let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            return snapshot.matchProject(named: query)
        }
        if let defaultID = settings.defaultProjectID,
           let match = snapshot.projects.first(where: { $0.id == defaultID }) {
            return match
        }
        return snapshot.projects.first
    }

    private static func formatT3ThreadList(_ snapshot: T3CodeSnapshot) -> String {
        let ordered = sortedT3Threads(snapshot.threads)
        guard !ordered.isEmpty else { return "No active T3 Code threads." }
        let limit = 5
        let shown = ordered.prefix(limit).map { thread -> String in
            let status = thread.status.trimmingCharacters(in: .whitespacesAndNewlines)
            if !status.isEmpty, status.lowercased() != "idle" {
                return "\(thread.title) (\(status))"
            }
            return thread.title
        }
        let header = ordered.count == 1 ? "1 T3 Code thread:" : "\(ordered.count) T3 Code threads:"
        if ordered.count > limit {
            return "\(header) \(shown.joined(separator: ", ")), and \(ordered.count - limit) more."
        }
        return "\(header) \(shown.joined(separator: ", "))."
    }

    private static func userMessage(for error: any Error) -> String {
        if let superdive = error as? SuperdiveError {
            return superdive.description
        }
        if let keychainError = error as? CarKeychainError {
            return keychainError.description
        }
        return error.localizedDescription
    }
}
