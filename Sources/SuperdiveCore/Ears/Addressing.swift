import Foundation

/// How the microphone listens. Open mic is the default; the other two are Settings choices for noisy rooms and calls.
public enum VoiceMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// Talk starts a session-long open mic: a local gate sends speech only, each utterance is checked for whether it was
    /// said to Superdive, and Talk mutes or unmutes.
    case openMic = "open-mic"
    /// The open mic, but an utterance counts only when it starts with "Superdive" (the name is stripped).
    case wakePhrase = "wake-phrase"
    /// Talk opens the mic for one request: the first committed sentence runs and closes it.
    case pushToTalk = "push-to-talk"

    public var label: String {
        switch self {
        case .openMic: "Open mic"
        case .wakePhrase: "Wake phrase"
        case .pushToTalk: "Push to talk"
        }
    }

    /// The mic stays open after a sentence.
    public var staysOpen: Bool { self != .pushToTalk }
}

/// A short spoken command that acts at once while a task runs, with no addressee check: stopping or pausing is never
/// the wrong way to be safe.
public enum SpokenControl: Sendable, Equatable {
    case stop
    case pause

    /// The control that `utterance` is (the whole utterance, punctuation and case ignored), or nil. Panic comes out in
    /// many ways ("stop stop stop", "no, stop", "okay stop please", "wait a second"): an utterance counts when every
    /// word is a stop or wait word or a filler around one. A stop word wins over a wait word. Anything else in it ("stop
    /// the music", "wait for the page") makes it a request.
    public static func parse(_ utterance: String) -> SpokenControl? {
        let words = EchoFilter.normalized(utterance)
        let phrase = words.joined(separator: " ")
        if stopPhrases.contains(phrase) { return .stop }
        if pausePhrases.contains(phrase) { return .pause }
        guard !words.isEmpty, words.count <= 6,
              words.allSatisfy({ stopWords.contains($0) || pauseWords.contains($0) || fillers.contains($0) }) else {
            return nil
        }
        if words.contains(where: stopWords.contains) { return .stop }
        if words.contains(where: pauseWords.contains) { return .pause }
        return nil
    }

    static let stopPhrases: Set<String> = ["never mind", "nevermind"]
    static let pausePhrases: Set<String> = ["one second", "one sec", "one moment", "one minute", "just a second",
                                            "just a sec", "just a moment", "just a minute"]
    static let stopWords: Set<String> = ["stop", "cancel", "abort"]
    static let pauseWords: Set<String> = ["wait", "pause", "hold", "hang"]
    /// Words said around a stop or wait that don't make it a request.
    static let fillers: Set<String> = ["no", "please", "okay", "ok", "oh", "hey", "just", "now", "it", "that", "on", "a",
                                       "one", "second", "sec", "minute", "moment", "superdive"]
}

/// The wake phrase: "Superdive, open Notes" or "Hey Superdive open Notes".
public enum WakePhrase {
    public static let names = ["superdive", "super dive", "superdrive", "super drive"]

    /// The request after the wake phrase, or nil when `utterance` doesn't start with it (or has nothing after it).
    public static func request(in utterance: String) -> String? {
        var rest = Substring(utterance.trimmingCharacters(in: .whitespacesAndNewlines))
        for greeting in ["hey ", "ok ", "okay ", "hi "] where rest.lowercased().hasPrefix(greeting) {
            rest = rest.dropFirst(greeting.count)
            break
        }
        let lower = rest.lowercased()
        guard let name = names.first(where: { lower.hasPrefix($0) }) else { return nil }
        let after = rest.dropFirst(name.count)
        // "Superdiver" is not the name.
        if let next = after.first, next.isLetter { return nil }
        let request = after.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return request.isEmpty ? nil : request
    }
}

/// What the addressee check knows about an utterance besides its words.
public struct AddressContext: Sendable, Equatable {
    public var utterance: String
    /// The app in front, by name.
    public var frontmostApp: String?
    /// Its bundle ID, for the call-app rule.
    public var frontmostBundleID: String?
    /// The request of the task under way, when one is.
    public var activeTask: String?
    /// Since the last utterance that was taken as said to Superdive, nil before the first.
    public var secondsSinceLastCommand: Int?
    /// A call or meeting is on, though maybe not in front: a call app or a browser holds the microphone
    /// (`AddressPolicy.inCall(micHolders:)`), like a Zoom call behind the deck being shared or Meet in a browser.
    public var inCall: Bool

    public init(utterance: String, frontmostApp: String? = nil, frontmostBundleID: String? = nil,
                activeTask: String? = nil, secondsSinceLastCommand: Int? = nil, inCall: Bool = false) {
        self.utterance = utterance
        self.frontmostApp = frontmostApp
        self.frontmostBundleID = frontmostBundleID
        self.activeTask = activeTask
        self.secondsSinceLastCommand = secondsSinceLastCommand
        self.inCall = inCall
    }
}

/// When an utterance counts as said to Superdive: the Jev `addressed` Noul at 0.65, or 0.85 while a call or meeting app
/// is in front or holds the microphone (the user is far more likely to be talking to someone else). 20/20 right on the
/// measured set.
public enum AddressPolicy {
    public static let threshold = 0.65
    public static let callThreshold = 0.85

    /// Call and meeting apps, by bundle ID prefix.
    public static let callApps = ["us.zoom.xos", "com.microsoft.teams", "com.apple.FaceTime", "com.hnc.Discord",
                                  "com.cisco.webex", "com.tinyspeck.slackmacgap", "com.skype.skype", "com.ringcentral",
                                  "com.whatsapp", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "com.apple.mobilephone"]

    public static func isCallApp(_ bundleID: String?) -> Bool {
        guard let bundleID = bundleID?.lowercased() else { return false }
        return callApps.contains { bundleID.hasPrefix($0.lowercased()) }
    }

    /// Browsers, by the bundle ID prefix of the process that records for them (Chrome's and Edge's helpers, WebKit's GPU
    /// process): one holding the microphone is most likely a Meet, Teams or Zoom call in a tab.
    public static let browsers = ["com.google.chrome", "com.microsoft.edgemac", "com.apple.safari", "com.apple.webkit",
                                  "org.mozilla", "company.thebrowser", "com.brave.browser", "com.operasoftware",
                                  "com.vivaldi"]

    /// Whether a call is on, from the bundle IDs of the other processes recording from a microphone now: a call app
    /// (any of Zoom's processes) or a browser.
    public static func inCall(micHolders: [String]) -> Bool {
        micHolders.contains { holder in
            let id = holder.lowercased()
            return isCallApp(id) || id.hasPrefix("us.zoom") || browsers.contains { id.hasPrefix($0) }
        }
    }

    public static func threshold(for context: AddressContext) -> Double {
        isCallApp(context.frontmostBundleID) || context.inCall ? callThreshold : threshold
    }

    public static func isAddressed(_ probability: Double, context: AddressContext) -> Bool {
        probability >= threshold(for: context)
    }
}
