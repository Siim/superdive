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

    /// Every family that reads `text`, in the order the app asks them. Times are read on `LaterFixture`'s Tuesday: what a
    /// time like "next Friday" is depends on the day ("next Friday" on a Friday is a week later, `nextFridayOnAFriday`).
    static func readers(_ text: String) -> [Owner] {
        var found: [Owner] = []
        if DictationSetting.parse(text) != nil { found.append(.dictation) }
        if VoiceReplyCommand.parse(text) != nil { found.append(.voice) }
        if LaterFixture.parse(text) != nil { found.append(.later) }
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
        // Between two families: a number, a day or a verb that both know.
        ("put the volume at 20", .sound), ("turn the volume at 10", .sound), ("put the volume at 30", .sound), ("mute the sound in 20 minutes", .later),
        ("turn the volume down at ten at night", .later), ("pane heli 20 peale", .sound), ("vaigista heli 20 minuti pärast", .later), ("pane muusika pausile kell kümme õhtul", .later),
        ("remind me to print pages 5 to 10", .calendar), ("remind me to mute the sound tomorrow at nine", .calendar), ("remind me to open Mail in 3 days", .calendar),
        ("add a reminder to my calendar to call mum tomorrow at nine", .calendar), ("tuleta mulle kolme päeva pärast meelde Mail avada", .calendar),
        ("lisa kalendrisse hambaarst kahe nädala pärast kell 10", .calendar), ("open Calendar tomorrow at 8", .later), ("homme ava Mail kell neli", .later),
        ("put Safari on the left tomorrow at nine", .later), ("scroll back two pages", .scroll), ("keri kaks lehekülge tagasi", .scroll), ("scroll again", .scroll), ("keri veel", .scroll), ("put the windows back", .windows),
        ("tell me when the update is ready to install", .later), ("let me know when the failed build passes", .later), ("anna teada, kui uuendus on valmis paigaldamiseks", .later),
        ("remind me when the build is done to email Anna", .later), ("when the build is done, remind me to email Anna", .later), ("turn off Bluetooth at ten at night", .later),
        ("google cats and dogs", .web), ("search the web for tents in two sizes", .web), ("google what to do on Friday at seven in Tallinn", .web),
        ("remember that I work on Fridays", .memory), ("click Save", .click), ("push the Save button", .click), ("push the button to continue", .click), ("click the Friday tab", .click), ("press next week", .click), ("click send tomorrow at nine", .later), ("vajuta saada poole tunni pärast", .later), ("vajuta avalda kui üleslaadimine on valmis", .later), ("type hello there", .type), ("press command S", .keys), ("next page", .keys),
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

    /// A level is no time of day, whatever hour it looks like, and where a window goes isn't one either.
    @Test func whatMacOSDoesItselfIsNeverForLater() {
        for level in 0...24 {
            for said in ["put the volume at \(level)", "turn the volume at \(level)", "change the sound at \(level)", "bring the volume to \(level)", "volume at \(level)", "turn the volume down to \(level)",
                         "pane heli \(level) peale", "keera heli \(level) peale", "helitugevus \(level)", "sea helitugevus \(level) protsenti", "tee heli \(level)"] {
                #expect(Self.readers(said) == [.sound], "\(said)")
            }
        }
        for (said, _) in WindowCommandTests.said { #expect(LaterGrammar.parse(said) == nil, "\(said)") }
    }

    /// The guide's examples of doing something later are read as they say there. (Its other sections have tests of their own.)
    @Test func theGuidesExamplesOfLaterWork() throws {
        let guide = try String(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../docs/user-guide.md"), encoding: .utf8)
        let section = try #require(guide.components(separatedBy: "### Later\n").last?.components(separatedBy: "\n## ").first)
        let starts = /["“]((?:every|tomorrow at|in \d|do this|do it again|tee sama|igal|homme|tell me when|let me know when|when the|open the log when|anna teada|kui) [^"”…]+)["”]/
        let examples = section.matches(of: starts).map { String($0.1) }.filter { $0.split(separator: " ").count > 2 }
        #expect(examples.count >= 10)
        for example in examples { #expect(Self.readers(example) == [.later], "\(example)") }
    }

    /// Words of several families in one sentence, or about something in an app: the Brain's.
    @Test(arguments: [
        "reply to Anna that the meeting is on Friday at four", "open Mail and reply to Anna", "find the invoice from the hotel and forward it",
        "tell Anna I'm there in 20 minutes", "turn up the brightness", "add a comment that says ship it", "mute this conversation",
        "play the second video", "open the second email", "pause the subscription", "search for the invoice in Mail", "move this file to the Downloads folder",
        "put the title on the left and the date on the right", "mute", "play", "summarize what's on the screen", "book a table for two on Friday at seven",
        "close the tab with the calendar", "set the volume of the clip to 30%", "kirjuta Annale, et koosolek on reedel kell neli",
        "when's the next train to Tartu", "make a playlist called Friday", "what does this error mean", "add this to my dictionary",
        // Half in one family and half in another, or a time that isn't all read.
        "on Friday at ten add dentist to my calendar", "tomorrow at 3 put lunch with Anna in my calendar", "reedel kell kümme lisa hambaarst kalendrisse", "homme kell kolm pane lõuna Annaga mu kalendrisse",
        "push the meeting to Friday at one", "push the launch to next week", "push the meeting back an hour", "push the call back",
        "put lunch with Anna on Friday at one", "push lunch with Anna to Friday at one", "send the report by Friday at five", "send an email to Anna to confirm lunch tomorrow at one",
        "pane lõuna Annaga reedel kell üks", "saada kiri Annale kutsega õhtusöögile reedel kell seitse", "print pages 5 to 10", "download Python 3.12", "prindi leheküljed 5 kuni 10", "laadi alla Python 3.12",
        "do my weekly report every other Friday at four", "tee nädala aruanne igal teisel reedel kell neli", "remind me to call mum by nine", "tuleta mulle meelde emale helistada paari päeva pärast",
        "search YouTube for lo-fi and pause the music", "otsi YouTube'ist lo-fi ja keera heli valjemaks", "search the web for reviews of this restaurant", "guugelda kuidas seda viga parandada",
        "scroll back a bit", "keri natuke tagasi", "click publish next Friday at nine", "put the brightness at 20", "tonight at four turn off the music", "täna õhtul kell kolm ava Mail",
        "add a reminder to my to-do list", "lisa meeldetuletus ostude nimekirja osta piima",
    ])
    func theBrainKeepsItsOwn(text: String) {
        #expect(Self.readers(text).isEmpty, "\(text): \(Self.readers(text).map(\.rawValue))")
    }
}
