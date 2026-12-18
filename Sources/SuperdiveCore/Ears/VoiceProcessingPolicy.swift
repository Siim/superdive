import Foundation

/// Where the Mac's sound goes, as far as echo is concerned.
public enum OutputRoute: String, Sendable, Equatable {
    /// The MacBook's own speakers: the built-in mic hears them.
    case builtInSpeakers
    /// Speakers out in the room: a display's (HDMI, DisplayPort) or AirPlay's. The mic hears them too.
    case externalSpeakers
    /// Wired headphones on the built-in jack.
    case headphones
    case bluetooth
    /// USB, Thunderbolt, virtual and other outputs, taken as a headset (open-mic-neon.md, Table 4A).
    case external
    case unknown

    /// The mic can hear what plays here.
    public var isOpenAir: Bool { self == .builtInSpeakers || self == .externalSpeakers }
}

/// When the open mic turns on Apple's voice processing (echo cancellation): only while the built-in speakers play sound
/// from another app (G7), and for `offDelay` after, so a pause between tracks doesn't rebuild the engine twice. It costs
/// about 12% of a performance core and 400 mW, against under 1 mW for the plain engine, so never on a headset or while
/// nothing plays (open-mic-neon.md, Tables 2A and 4A). Not on a display's or AirPlay output either: the Mac can't tell a
/// display's speakers from headphones in its jack, and AirPlay's two seconds of latency are beyond the echo canceller;
/// while those play, the open mic takes nothing on its own (`MicrophoneSource.speakersUnprotected`), and the echo filter
/// on the computer-audio transcript, when that is on, drops what they say. Where voice processing failed to
/// start, it isn't tried again until the route changes or `retryAfterFailure` has passed, so the engine isn't torn down
/// and rebuilt every second.
public struct VoiceProcessingPolicy: Sendable, Equatable {
    public var offDelay: Duration = .seconds(10)
    public var retryAfterFailure: Duration = .seconds(60)
    private var lastPlaying: ContinuousClock.Instant?
    /// The route voice processing last failed to start on, and when.
    private var failure: (route: OutputRoute, at: ContinuousClock.Instant)?

    public init() {}

    public mutating func wants(route: OutputRoute, otherAudioPlaying: Bool, at now: ContinuousClock.Instant) -> Bool {
        if let failure, failure.route != route || now - failure.at >= retryAfterFailure { self.failure = nil }
        guard route == .builtInSpeakers, failure == nil else {
            lastPlaying = nil
            return false
        }
        if otherAudioPlaying {
            lastPlaying = now
            return true
        }
        guard let lastPlaying else { return false }
        return now - lastPlaying < offDelay
    }

    /// Whether what the open mic hears now may be the speakers, with nothing cancelling them: another app's sound (whose
    /// words Superdive can't know) on an open-air route without voice processing. Superdive's own spoken reply never
    /// counts: its words are known, and the self-echo check (`VoiceBargeInPolicy.isSelfEcho`) drops a sentence that
    /// repeats them. Counting it blocked the open mic for `EchoFilter.window` after every reply began, so the user's
    /// next command, said right after a reply, was dropped as "the speakers" (live, 2026-12-18).
    public static func speakersUnprotected(route: OutputRoute, otherAppPlaying: Bool, voiceProcessing: Bool) -> Bool {
        route.isOpenAir && otherAppPlaying && !voiceProcessing
    }

    /// Voice processing couldn't start on `route` (the plain engine runs instead).
    public mutating func failed(on route: OutputRoute, at now: ContinuousClock.Instant) {
        failure = (route, now)
        lastPlaying = nil
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.offDelay == b.offDelay && a.retryAfterFailure == b.retryAfterFailure && a.lastPlaying == b.lastPlaying
            && a.failure?.route == b.failure?.route && a.failure?.at == b.failure?.at
    }
}
