import AppKit
import Foundation
import SuperdiveMac
// Selective: SuperdiveCore's `Observation` struct would shadow the Observation framework if imported whole.
import enum SuperdiveCore.BrainSpeedTier
import enum SuperdiveCore.HarnessKind

/// Clears recent-task memory whenever the session or trust boundary changes:
/// - screen lock (`com.apple.screenIsLocked`),
/// - system sleep (`NSWorkspace.willSleepNotification`),
/// - microphone mute (`micMuted()`),
/// - Brain harness, Brain model, or API key change (`SettingsStore` / `KeyCenter` / `checkIdentity()`),
/// - or the user choosing "Forget recent tasks" (`forgetByUser()`).
///
/// Kept in `Logic/` with injectable notification centers and key reader so every trigger can be tested deterministically.
@MainActor
final class RecentTasksLifecycle {
    struct Identity: Equatable {
        var brain: HarnessKind
        var brainModel: String
        var brainSpeedTier: BrainSpeedTier
        var effectiveSpeedTier: BrainSpeedTier
        var jevKey: String?
        var elevenLabsKey: String?
    }

    enum Reason: Equatable {
        case screenLock
        case systemSleep
        case micMute
        case brainChanged
        case modelChanged
        case speedTierChanged
        case keyChanged
        case userRequested
    }

    private let settings: SettingsStore
    private let readKey: (KeyKind) -> String?
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let onClear: (Reason) -> Void
    private var identity: Identity
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    private var started = false

    init(settings: SettingsStore,
         readKey: @escaping (KeyKind) -> String?,
         workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
         onClear: @escaping (Reason) -> Void) {
        self.settings = settings
        self.readKey = readKey
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.onClear = onClear
        self.identity = Self.currentIdentity(settings: settings, readKey: readKey)
    }

    /// Starts observing screen lock, system sleep, and Brain harness/model changes. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        let lockToken = distributedCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                                      object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear(.screenLock) }
        }
        let sleepToken = workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification,
                                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear(.systemSleep) }
        }
        observers = [(distributedCenter, lockToken), (workspaceCenter, sleepToken)]

        observeChanges { [weak self] in
            guard let self, self.started else { return }
            _ = self.settings.service.brain
            _ = self.settings.service.brainModel
            _ = self.settings.service.brainSpeedTier
            _ = self.settings.service.speedPreset
            self.checkIdentity()
        }
    }

    /// Detaches notification observers and stops tracking settings changes.
    func stop() {
        started = false
        for (center, token) in observers {
            center.removeObserver(token)
        }
        observers.removeAll()
    }

    /// The microphone was muted.
    func micMuted() {
        clear(.micMute)
    }

    /// An API key was saved or replaced (Setup's `KeyCenter.onKeyChanged`).
    func keysChanged() {
        identity = Self.currentIdentity(settings: settings, readKey: readKey)
        clear(.keyChanged)
    }

    /// Re-checks Brain harness, model and API keys (catches external Keychain/env/dev.env edits between tasks).
    func checkIdentity() {
        let next = Self.currentIdentity(settings: settings, readKey: readKey)
        guard next != identity else { return }
        let old = identity
        identity = next
        if next.brain != old.brain {
            clear(.brainChanged)
        } else if next.brainModel != old.brainModel {
            clear(.modelChanged)
        } else if next.brainSpeedTier != old.brainSpeedTier || next.effectiveSpeedTier != old.effectiveSpeedTier {
            clear(.speedTierChanged)
        } else {
            clear(.keyChanged)
        }
    }

    /// The user chose "Forget recent tasks".
    func forgetByUser() {
        clear(.userRequested)
    }

    private func clear(_ reason: Reason) {
        onClear(reason)
    }

    private static func currentIdentity(settings: SettingsStore, readKey: (KeyKind) -> String?) -> Identity {
        Identity(brain: settings.service.brain, brainModel: settings.service.brainModel,
                 brainSpeedTier: settings.service.brainSpeedTier,
                 effectiveSpeedTier: settings.service.effectiveBrainSpeedTier,
                 jevKey: readKey(.jev), elevenLabsKey: readKey(.elevenLabs))
    }
}
