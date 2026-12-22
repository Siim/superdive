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

/// A short spoken command for the task under way. Stopping and pausing act at once, with no addressee check: they are
/// never the wrong way to be safe. A standalone resume phrase ("resume", "continue", "go ahead") resumes a paused task
/// when no review card is waiting; from the open mic without the name it is checked first (`VoiceRouting.heard`), as a
/// colleague's "go ahead" mustn't restart work.
public enum SpokenControl: Sendable, Equatable {
    case stop
    case pause
    case resume

    /// The control that `utterance` is (the whole utterance, punctuation and case ignored), or nil. Panic comes out in
    /// many ways ("stop stop stop", "no, stop", "okay stop please", "wait a second"): an utterance counts when every
    /// word is a stop or wait word or a filler around one. A stop word wins over a wait word. Resume phrases are
    /// matched strictly as standalone short utterances (at most 4 words, fillers stripped) so requests like
    /// "continue to checkout" or "go ahead and open Mail" never collide. Anything else in it ("stop the music",
    /// "wait for the page") makes it a request.
    public static func parse(_ utterance: String) -> SpokenControl? {
        let words = EchoFilter.normalized(utterance)
        guard !words.isEmpty else { return nil }
        let phrase = words.joined(separator: " ")
        if stopPhrases.contains(phrase) { return .stop }
        if pausePhrases.contains(phrase) { return .pause }
        if words.count <= 6,
           words.allSatisfy({ stopWords.contains($0) || pauseWords.contains($0) || fillers.contains($0) }) {
            if words.contains(where: stopWords.contains) { return .stop }
            if words.contains(where: pauseWords.contains) { return .pause }
        }
        if words.count <= 4, isResume(words) { return .resume }
        return nil
    }

    private static func isResume(_ words: [String]) -> Bool {
        var slice = words[...]
        while let first = slice.first, resumeLeadingFillers.contains(first) {
            slice = slice.dropFirst()
        }
        while let last = slice.last, resumeTrailingFillers.contains(last) {
            slice = slice.dropLast()
        }
        guard !slice.isEmpty else { return false }
        return resumePhrases.contains(slice.joined(separator: " "))
    }

    static let stopPhrases: Set<String> = [
        "never mind", "nevermind",
        "ära tee", "jäta pooleli", "unusta ära",
    ]
    static let pausePhrases: Set<String> = [
        "one second", "one sec", "one moment", "one minute", "just a second",
        "just a sec", "just a moment", "just a minute",
        "üks hetk", "hetkeks", "oota hetk", "üks sekund", "oota korra", "üks moment",
    ]
    static let resumePhrases: Set<String> = [
        "resume", "continue", "go ahead", "keep going", "carry on", "resume task", "keep working",
        "jätka", "mine edasi", "lase edasi", "tee edasi",
    ]
    static let resumeLeadingFillers: Set<String> = [
        "okay", "ok", "please", "hey", "superdive", "now", "just",
        "okei", "palun", "kuule", "nüüd", "kohe",
    ]
    static let resumeTrailingFillers: Set<String> = [
        "please", "now", "superdive",
        "palun", "kohe", "nüüd",
    ]
    static let stopWords: Set<String> = [
        "stop", "cancel", "abort",
        "peata", "stopp", "katkesta", "lõpeta", "tühista", "seis",
    ]
    static let pauseWords: Set<String> = [
        "wait", "pause", "hold", "hang",
        "oota", "paus", "hoia",
    ]
    /// Words said around a stop or wait that don't make it a request.
    static let fillers: Set<String> = [
        "no", "please", "okay", "ok", "oh", "hey", "just", "now", "it", "that", "on", "a",
        "one", "second", "sec", "minute", "moment", "superdive",
        "ei", "palun", "okei", "kuule", "kohe", "korra", "hetk", "nüüd", "see", "seda",
    ]
}

/// The wake phrase: "Superdive, open Notes" or "Hey Superdive open Notes".
public enum WakePhrase {
    public static let names = ["superdive", "super dive", "superdrive", "super drive"]

    /// Whether `utterance` is the name and nothing else ("Superdive.", "Hey Superdive").
    public static func isNameAlone(_ utterance: String) -> Bool {
        var words = EchoFilter.normalized(utterance)
        if words.count > 1, let first = words.first, ["hey", "ok", "okay", "hi"].contains(first) { words.removeFirst() }
        return names.contains(words.joined(separator: " "))
    }

    /// Whether `utterance` has the name in it anywhere ("Superdive, continue", "keep going, Superdive").
    public static func isNamed(in utterance: String) -> Bool {
        let words = " " + EchoFilter.normalized(utterance).joined(separator: " ") + " "
        return names.contains { words.contains(" \($0) ") }
    }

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
    /// The request of the task under way or, once it has ended, the last one: what "the other one" is about.
    public var lastRequest: String?
    /// Since the last utterance that was taken as said to Superdive, nil before the first.
    public var secondsSinceLastCommand: Int?
    /// A call or meeting is on, though maybe not in front: a call app or a browser holds the microphone
    /// (`AddressPolicy.inCall(micHolders:)`), like a Zoom call behind the deck being shared or Meet in a browser.
    public var inCall: Bool
    /// The words only tell a paused `activeTask` to go on ("resume", "go ahead"): work starts again on them.
    public var resumesTask: Bool
    /// The open mic heard clear side talk within `AddressPolicy.conversationWindow`: a conversation is under way.
    public var amidSideTalk: Bool

    public init(utterance: String, frontmostApp: String? = nil, frontmostBundleID: String? = nil,
                activeTask: String? = nil, lastRequest: String? = nil, secondsSinceLastCommand: Int? = nil,
                inCall: Bool = false, resumesTask: Bool = false, amidSideTalk: Bool = false) {
        self.utterance = utterance
        self.frontmostApp = frontmostApp
        self.frontmostBundleID = frontmostBundleID
        self.activeTask = activeTask
        self.lastRequest = lastRequest ?? activeTask
        self.secondsSinceLastCommand = secondsSinceLastCommand
        self.inCall = inCall
        self.resumesTask = resumesTask
        self.amidSideTalk = amidSideTalk
    }
}

/// When an utterance counts as said to Superdive: the Jev `addressed` Noul at 0.50, or 0.85 while a dedicated call or
/// meeting app is in front or any call/chat/browser app actively holds the microphone (the user is far more likely to
/// be talking to someone else). Reading or chatting in Slack/Discord/WhatsApp/Telegram without an active call keeps
/// the standard bar so questions about messages aren't dropped. While a task is under way and no call is on, the
/// bar is 0.45: corrections and "keep going" said then scored 0.49–0.52 live and were dropped as side talk, so the user
/// had to say them again (2026-12-18), while side talk said mid-task scores 0.06–0.14 on the live fixtures
/// (`OpenMicLiveTests`). Only while the task runs: just after one, side talk scored 0.45 there, so the standard bar
/// stays. It stays too for a bare "resume" or "go ahead" to a paused task, which people say to each other as well; in
/// the middle of side talk those need the bar of a call.
///
/// The standard bar was 0.65 until 2026-12-22, when a live session had 37 of 65 sentences dropped, most of them commands
/// at 0.40–0.64. Jev now also knows the last request, and is told that fragments and follow-ups count: commands and side
/// talk come out further apart, with 0.50 between them (`OpenMicLiveTests`).
public enum AddressPolicy {
    public static let threshold = 0.50
    public static let callThreshold = 0.85
    public static let taskUnderWayThreshold = 0.45
    /// How long after clear side talk a bare "go ahead" may still belong to that conversation.
    public static let conversationWindow: Duration = .seconds(20)

    /// Dedicated call and meeting apps whose frontmost window implies a live call, by bundle ID prefix.
    public static let callApps = ["us.zoom.xos", "com.microsoft.teams", "com.apple.FaceTime",
                                  "com.cisco.webex", "com.skype.skype", "com.ringcentral", "com.apple.mobilephone"]

    /// Messaging apps that can also host voice/video calls: they only raise the threshold while actively holding the
    /// microphone (`inCall(micHolders:)`), never merely because their chat window is in front.
    public static let chatCallApps = ["com.hnc.Discord", "com.tinyspeck.slackmacgap",
                                      "com.whatsapp", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram"]

    public static func isCallApp(_ bundleID: String?) -> Bool {
        guard let bundleID = bundleID?.lowercased() else { return false }
        return callApps.contains { bundleID.hasPrefix($0.lowercased()) }
    }

    public static func isChatCallApp(_ bundleID: String?) -> Bool {
        guard let bundleID = bundleID?.lowercased() else { return false }
        return chatCallApps.contains { bundleID.hasPrefix($0.lowercased()) }
    }

    /// Browsers, by the bundle ID prefix of the process that records for them (Chrome's and Edge's helpers, WebKit's GPU
    /// process): one holding the microphone is most likely a Meet, Teams or Zoom call in a tab.
    public static let browsers = ["com.google.chrome", "com.microsoft.edgemac", "com.apple.safari", "com.apple.webkit",
                                  "org.mozilla", "company.thebrowser", "com.brave.browser", "com.operasoftware",
                                  "com.vivaldi"]

    /// Whether a call is on, from the bundle IDs of the other processes recording from a microphone now: a meeting app
    /// (any of Zoom's processes), a messaging app on a call/huddle, or a browser.
    public static func inCall(micHolders: [String]) -> Bool {
        micHolders.contains { holder in
            let id = holder.lowercased()
            return isCallApp(id) || isChatCallApp(id) || id.hasPrefix("us.zoom") || browsers.contains { id.hasPrefix($0) }
        }
    }

    public static func threshold(for context: AddressContext) -> Double {
        if isCallApp(context.frontmostBundleID) || context.inCall { return callThreshold }
        if context.resumesTask { return context.amidSideTalk ? callThreshold : threshold }
        return context.activeTask != nil ? taskUnderWayThreshold : threshold
    }

    public static func isAddressed(_ probability: Double, context: AddressContext) -> Bool {
        probability >= threshold(for: context)
    }
}
