import Foundation
import Testing
@testable import SuperdiveCore

/// Who takes a sentence. Each family of commands reads the user's words on its own, and the app asks them one after another
/// (`LiveSessionController.submit`): a family that reads a sentence that belongs to another takes it away from it, or runs
/// something else when the order changes. So every sentence here is read by exactly one of them, or by none: then it is the
/// Brain's.
@Suite struct PhraseOwnershipTests {
    enum Owner: String, Sendable {
        case dictation, voice, later, t3, rule, sound, windows, calendar, web, memory, app, scroll, keys, click, type, point, brain
    }

    static let apps = ["Mail", "Safari", "Notes", "Calendar", "Finder", "Terminal", "Music", "Spotify", "Google Chrome", "Messages",
                       "Reminders", "Preview", "Numbers", "Slack", "TextEdit", "Calculator", "System Settings", "Photos", "Maps"]

    /// Every family that reads `text`, in the order the app asks them.
    static func readers(_ text: String) -> [Owner] {
        var found: [Owner] = []
        if DictationSetting.parse(text) != nil { found.append(.dictation) }
        if VoiceReplyCommand.parse(text) != nil { found.append(.voice) }
        if LaterGrammar.parse(text) != nil { found.append(.later) }
        if T3CodeVoiceCommand.parse(text) != nil { found.append(.t3) }
        if Grammar.parseStandingRule(text) != nil { found.append(.rule) }
        if SoundCommand.phrase(text) != nil { found.append(.sound) }
        if WindowCommand.phrase(text, apps: apps) != nil { found.append(.windows) }
        if CalendarCommand.phrase(text, now: .now, calendar: .current) != nil { found.append(.calendar) }
        if WebCommand.phrase(text, apps: apps) != nil { found.append(.web) }
        guard let command = Grammar.parse(text, apps: apps) else { return found }
        let owner: Owner? = switch command {
        case .mac(.web): .web
        case .mac(.sound): .sound
        case .mac(.windows): .windows
        case .mac(.calendar): .calendar
        case .openApp: .app
        case .click: .click
        case .type: .type
        case .keys: .keys
        case .scroll: .scroll
        case .point, .clearDrawings, .restyle: .point
        case .remember, .forget, .resetMemory: .memory
        }
        if let owner, !found.contains(owner) { found.append(owner) }
        return found
    }

    @Test(arguments: [
        // Later
        ("every Friday at four, do my weekly report", Owner.later), ("in 20 minutes check the build", .later), ("tomorrow at 8 open Mail", .later),
        ("every weekday at 9 open Calendar", .later), ("in 10 minutes mute the sound", .later), ("every day at 6 pm turn the volume down", .later),
        ("in an hour open youtube.com", .later), ("tell me when the export finishes", .later), ("tell me when the download finishes", .later),
        ("let me know when Anna replies", .later), ("when the build is done, open the log", .later), ("remind me when the build is done", .later),
        ("when the upload is done, pause the music", .later), ("what's scheduled", .later), ("stop all schedules", .later),
        ("igal reedel kell neli tee nädala aruanne", .later), ("anna teada, kui eksport on valmis", .later),
        // Calendar and reminders
        ("remind me to call mum tomorrow at nine", .calendar), ("remind me every Friday at four to send the report", .calendar),
        ("remind me in 20 minutes to check the oven", .calendar), ("add lunch with Anna to my calendar on Friday at noon", .calendar),
        ("what's on my calendar tomorrow", .calendar), ("what's my next meeting", .calendar), ("am I free on Friday afternoon", .calendar),
        ("tuleta mulle homme kell üheksa meelde emale helistada", .calendar), ("mis mul homme kalendris on", .calendar),
        // Sound and media
        ("louder", .sound), ("volume to 30%", .sound), ("mute the sound", .sound), ("next song", .sound), ("pause the music", .sound), ("play some music", .sound),
        ("vaiksemaks", .sound), ("järgmine lugu", .sound),
        // Windows
        ("put Safari left and Notes right", .windows), ("swap them", .windows), ("Safari left, Notes right", .windows),
        // The web and folders
        ("open youtube.com", .web), ("google the weather in Tallinn", .web), ("open the Downloads folder", .web), ("search YouTube for lofi beats", .web),
        // Dictation
        ("add Haugas to my words", .dictation), ("remove Haugas from my vocabulary", .dictation),
        ("dikteeri inglise keeles", .dictation), ("lisa Haugas minu sõnadesse", .dictation),
        // What was there before
        ("open Mail", .app), ("open Calendar", .app), ("ava Safari", .app), ("open System Settings", .app), ("scroll down", .scroll),
        ("when I snap, send the draft", .rule), ("list sound rules", .rule), ("turn on voice replies", .voice), ("list t3 threads", .t3),
        ("remember that I work on Fridays", .memory), ("click Save", .click), ("type hello there", .type), ("press command S", .keys), ("next page", .keys),
    ])
    func oneFamilyReadsIt(text: String, owner: Owner) {
        #expect(Self.readers(text) == [owner], "\(text)")
    }

    /// "Dictate" also types what follows it. The setting is asked first, and "dictate: in English" still types.
    @Test func dictatingInALanguageComesBeforeTypingItsName() {
        #expect(Self.readers("dictate in English") == [.dictation, .type])
        #expect(Self.readers("dictate: in English") == [.type])
        #expect(Self.readers("dictate see you soon") == [.type])
    }

    /// Words of several families in one sentence, or about something in an app: the Brain's.
    @Test(arguments: [
        "reply to Anna that the meeting is on Friday at four", "open Mail and reply to Anna", "find the invoice from the hotel and forward it",
        "tell Anna I'm there in 20 minutes", "turn up the brightness", "add a comment that says ship it", "mute this conversation",
        "play the second video", "open the second email", "pause the subscription", "search for the invoice in Mail", "move this file to the Downloads folder",
        "put the title on the left and the date on the right", "mute", "play", "summarize what's on the screen", "book a table for two on Friday at seven",
        "close the tab with the calendar", "set the volume of the clip to 30%", "kirjuta Annale, et koosolek on reedel kell neli",
        "when's the next train to Tartu", "make a playlist called Friday", "what does this error mean", "add this to my dictionary",
    ])
    func theBrainKeepsItsOwn(text: String) {
        #expect(Self.readers(text).isEmpty, "\(text): \(Self.readers(text).map(\.rawValue))")
    }
}
