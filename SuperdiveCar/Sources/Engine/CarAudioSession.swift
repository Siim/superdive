@preconcurrency import AVFoundation
import Foundation

/// Manages `AVAudioSession` routing and interruption handling for iOS and Apple CarPlay.
///
/// Switches cleanly between hands-free Bluetooth HFP / CarPlay voice capture (`.playAndRecord`
/// + `.voiceChat`) and spoken-audio playback (`.playback` + `.spokenAudio` + `.duckOthers`)
/// so car music and podcasts duck smoothly while Superdive speaks and resume right after.
@MainActor
public final class CarAudioSession {
    public enum Mode: Sendable, Equatable {
        case inactive
        case listening
        case playback
    }

    /// Current active audio session mode.
    public private(set) var mode: Mode = .inactive

    /// True whenever the audio session is active for listening or playback.
    public var isActive: Bool { mode != .inactive }

    /// Invoked on the main actor when an audio interruption begins (phone call, Siri, navigation alert, etc.).
    public var onInterruption: (() -> Void)?

    /// Optional callback invoked on the main actor when an audio interruption ends.
    public var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?

    private var interruptionToken: NotificationToken?

    /// Category options enabling CarPlay / Bluetooth HFP microphone routing plus A2DP and speaker output.
    private static var listeningOptions: AVAudioSession.CategoryOptions {
        #if compiler(>=6.2)
        return [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
        #else
        return [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        #endif
    }

    /// Category options allowing spoken replies to duck car music and briefly pause podcasts.
    private static let playbackOptions: AVAudioSession.CategoryOptions = [
        .duckOthers,
        .interruptSpokenAudioAndMixWithOthers,
    ]

    public init(notificationCenter: NotificationCenter = .default) {
        let token = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(rawType: rawType, rawOptions: rawOptions)
            }
        }
        self.interruptionToken = NotificationToken(center: notificationCenter, token: token)
    }

    /// Activates the audio session for live CarPlay / Bluetooth HFP hands-free listening.
    public func activateForListening() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: Self.listeningOptions)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        mode = .listening
    }

    /// Activates the audio session for spoken TTS playback, ducking car music and pausing podcasts cleanly.
    public func activateForPlayback() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: Self.playbackOptions)
        try session.setActive(true)
        mode = .playback
    }

    /// Deactivates the audio session and notifies other apps (Music, Spotify, Podcasts) to resume cleanly.
    public func deactivate() {
        mode = .inactive
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Private interruption handling

    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            mode = .inactive
            onInterruption?()
            return
        }
        switch type {
        case .began:
            mode = .inactive
            onInterruption?()
        case .ended:
            let options = rawOptions.map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            onInterruptionEnded?(options.contains(.shouldResume))
        @unknown default:
            mode = .inactive
            onInterruption?()
        }
    }

    /// RAII observer token so `CarAudioSession` needs no `nonisolated deinit` under Swift 6 strict concurrency.
    private final class NotificationToken: @unchecked Sendable {
        private let center: NotificationCenter
        private let token: any NSObjectProtocol

        init(center: NotificationCenter, token: any NSObjectProtocol) {
            self.center = center
            self.token = token
        }

        deinit {
            center.removeObserver(token)
        }
    }
}
