import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct WindowCommandTests {
    static let apps = ["Safari", "Google Chrome", "Notes", "TextEdit", "Image Capture", "Slack", "Mail", "Finder", "Photos", "Calendar",
                       "Visual Studio Code", "Microsoft Outlook", "Terminal", "T3 Code (Nightly)", "Maps", "Reminders", "System Settings"]

    private static func one(_ app: String, _ place: WindowPlace) -> WindowCommand { .arrange([WindowPlacement(.app(app), place)]) }
    private static func front(_ place: WindowPlace) -> WindowCommand { .arrange([WindowPlacement(.front, place)]) }
    private static let halves = WindowCommand.arrange([WindowPlacement(.app("Safari"), .left), WindowPlacement(.app("Notes"), .right)])

    static let said: [(String, WindowCommand)] = [
        ("Safari left, Notes right", halves), ("Safari left and Notes right.", halves), ("put Safari on the left and Notes on the right", halves),
        ("Safari to the left, Notes to the right", halves), ("Safari and Notes side by side", halves), ("put Safari and Notes next to each other", halves),
        ("Safari left, Slack middle, Notes right", .arrange([.init(.app("Safari"), .leftThird), .init(.app("Slack"), .middleThird), .init(.app("Notes"), .rightThird)])),
        ("this left, Safari right", .arrange([.init(.front, .left), .init(.app("Safari"), .right)])),
        ("Safari left two thirds, Notes right third", .arrange([.init(.app("Safari"), .leftTwoThirds), .init(.app("Notes"), .rightThird)])),
        ("move this to the right half", front(.right)), ("move this window to the left", front(.left)), ("put it in the top left corner", front(.topLeft)),
        ("move this window to the bottom right", front(.bottomRight)), ("make it full size", front(.full)), ("make this window full size", front(.full)),
        ("maximize", front(.full)), ("maximise the window", front(.full)), ("centre it", front(.center)), ("center this window", front(.center)),
        ("move this to the other screen", front(.otherScreen)), ("please move this window to the other monitor", front(.otherScreen)),
        ("put this on the left third", front(.leftThird)), ("move it to the left half of the screen", front(.left)),
        ("move Safari to the right", one("Safari", .right)), ("put Chrome on the left", one("Google Chrome", .left)),
        ("move VS Code to the top half", one("Visual Studio Code", .top)), ("put Outlook in the middle", one("Microsoft Outlook", .center)),
        ("put the Photos window on the left", one("Photos", .left)), ("maximize Slack", one("Slack", .full)), ("centre Notes", one("Notes", .center)),
        ("move Slack to the other screen", one("Slack", .otherScreen)), ("put T3 Code on the right", one("T3 Code (Nightly)", .right)),
        ("swap these", .swap([])), ("swap the windows", .swap([])), ("swap Safari and Notes", .swap(["Safari", "Notes"])),
        ("swap Slack with Safari", .swap(["Slack", "Safari"])), ("put the windows back", .restore), ("restore my windows", .restore),
        // Estonian
        ("Safari vasakule, Notes paremale", halves), ("pane Safari vasakule ja Notes paremale", halves), ("Safari ja Notes kõrvuti", halves),
        ("pane see paremasse serva", front(.right)), ("liiguta see aken vasakule", front(.left)), ("tee see täissuuruseks", front(.full)),
        ("pane see aken keskele", front(.center)), ("liiguta see teisele ekraanile", front(.otherScreen)), ("pane Slack paremale", one("Slack", .right)),
        ("pane Slacki vasakule", one("Slack", .left)), ("pane see ülemisse vasakusse nurka", front(.topLeft)), ("pane Mail vasakule kolmandikule", one("Mail", .leftThird)),
        ("vaheta need", .swap([])), ("vaheta Safari ja Notes ära", .swap(["Safari", "Notes"])), ("pane aknad tagasi", .restore),
    ]

    @Test(arguments: said)
    func reads(said: String, wanted: WindowCommand) {
        #expect(WindowCommand.phrase(said, apps: Self.apps, recentlyArranged: false) == wanted)
        #expect(Grammar.parse(said, apps: Self.apps) == .mac(.windows(wanted)))
    }

    @Test(arguments: [
        // Something on the page, or a sentence.
        "move this to the left", "put it on the right", "put the picture on the left", "move the text to the right", "align this left",
        "text left, image right", "put the photos on the left", "put the calendar on the right", "center the text", "centre", "center",
        "Notes, right?", "Notes right", "that's right", "is Safari on the left", "turn left", "go left", "swipe right", "what is on the right",
        // Other commands.
        "scroll to the top", "go to the bottom", "jump to the top", "top of the page", "back to top", "click the button on the left", "click Mail on the left",
        "open Mail on the left", "right click Safari", "full screen", "make it full screen", "toggle full screen", "minimize this window", "close this window",
        "next window", "switch window", "open Safari", "open Safari and Notes", "show the Wi-Fi menu", "open notification center", "undo",
        // Nothing arranged, so these are about something else.
        "put them back", "put it back", "move it back", "put everything back",
        "swap the first two rows", "swap Safari for Chrome", "swap", "swap these two words", "arrange the meeting on the left",
        "Safari left, Safari right", "Safari left, the news right", "send this to Anna", "move this file to the other folder",
        "move this email to the bottom of the list", "restore the file", "make it bigger", "make it a third",
        "type Safari left, Notes right", "remember Safari left, Notes right", "left", "right", "keep going", "stop",
        "pane tagasi", "pane see tagasi", "keri üles", "mine üles", "võta tagasi", "pane pilt vasakule", "kliki vasakul", "pööra paremale", "vaheta parool",
        "ava Safari vasakul", "pane see vasakule", "aken kinni",
    ])
    func leavesOtherWordsAlone(said: String) {
        #expect(WindowCommand.phrase(said, apps: Self.apps, recentlyArranged: false) == nil)
        if case .mac(.windows)? = Grammar.parse(said, apps: Self.apps) { Issue.record("\(said) is a window command") }
    }

    @Test(arguments: ["put them back", "put it back", "put them back where they were", "pane tagasi", "pane need tagasi"])
    func themAreTheWindowsJustAfterArranging(said: String) {
        #expect(WindowCommand.phrase(said, apps: Self.apps, recentlyArranged: true) == .restore)
    }

    /// Without the list of apps, a name could be anything.
    @Test func namesNeedTheInstalledApps() {
        #expect(WindowCommand.phrase("Safari left, Notes right", apps: []) == nil)
        #expect(WindowCommand.phrase("make it full size", apps: []) == Self.front(.full))
        #expect(Grammar.isFastCommand("swap these") && Grammar.isFastCommand("make it full size"))
        #expect(!Grammar.isFastCommand("Safari left"), "Notes may still come")
    }

    @Test(arguments: said.map(\.1) + [.arrange(WindowPlace.allCases.prefix(6).enumerated().map { .init(.app("App \($0.offset)"), $0.element) })])
    func aSpecReadsBack(command: WindowCommand) {
        #expect(WindowCommand(spec: command.spec) == command)
        #expect(MacCommand(spec: command.spec) == .windows(command))
        #expect(!command.summary.isEmpty)
    }

    @Test func specs() {
        #expect(WindowCommand(spec: "arrange Visual Studio Code left-two-thirds | this right-third")
            == .arrange([.init(.app("Visual Studio Code"), .leftTwoThirds), .init(.front, .rightThird)]))
        #expect(WindowCommand(spec: "Arrange Safari CENTRE") == Self.one("Safari", .center))
        #expect(WindowCommand(spec: "arrange back") == .restore && WindowCommand(spec: "arrange swap") == .swap([]))
        for bad in ["arrange", "arrange Safari", "arrange Safari sideways", "arrange | Safari left", "arrange Safari left |  | Notes right", "Safari left",
                    "arrange left", "arrange " + Array(repeating: "Safari left", count: 7).joined(separator: " | ")] {
            #expect(WindowCommand(spec: bad) == nil, "\(bad)")
        }
        for place in WindowPlace.allCases { #expect(MacCommand.brainHelp.contains(place.rawValue)) }
        #expect(Self.halves.summary == "Put Safari on the left, Notes on the right")
    }

    // MARK: Beside a task

    @Test func whatRunsBesideATask() {
        func beside(_ said: String, front: Bool = true) -> MacCommand? { MacCommand.besideTask(said, apps: Self.apps, taskInFront: front) }
        #expect(beside("louder") == .sound(.volumeBy(10)))
        #expect(beside("pause the music") == .sound(.media(.pause)))
        #expect(beside("Safari left, Notes right") == .windows(Self.halves))
        for said in ["use the other one", "scroll down", "open Safari", "stop", "turn it down", "make it shorter", "louder and send it to Anna",
                     "no, the left one", "again"] {
            #expect(beside(said) == nil, "\(said) is about the task")
        }
    }

    /// The words may be about the title it wrote, the two pictures it placed, or which Mail it asked about.
    @Test(arguments: [
        "center it", "centre this", "swap them", "swap these", "swap these two", "Mail on the left", "Mail to the right", "Safari in the middle", "center Notes", "make it full size", "maximize",
        "move this to the right half", "put it in the top left corner", "maximize it",
        "tsentreeri see", "vaheta need", "vaheta need kaks", "Mail vasakul", "Safari paremal", "pane see keskele", "pane see paremasse serva", "tee see täissuuruseks", "liiguta see ülemisse vasakusse nurka",
        "tsentreeri Notes",
    ])
    func whatMayBeACorrectionGoesToTheTask(said: String) {
        guard case .mac(.windows)? = Grammar.parse(said, apps: Self.apps) else {
            // Without a task these are the Brain's already.
            #expect(["pane see keskele"].contains(said), "\(said) isn't about windows at all")
            return
        }
        #expect(MacCommand.besideTask(said, apps: Self.apps, taskInFront: true) == nil)
    }

    @Test(arguments: [
        "put Safari on the left", "Safari left, Notes right", "Safari and Notes side by side", "maximize Slack", "swap Safari and Notes", "swap the windows", "put the Photos window on the left", "center this window",
        "put the windows back",
        "pane Safari vasakule", "Safari vasakule, Notes paremale", "Safari ja Notes kõrvuti", "maksimeeri Slack", "vaheta Safari ja Notes ära", "vaheta aknad", "pane see aken keskele", "pane aknad tagasi",
    ])
    func whatNamesItsWindowsRunsBesideATask(said: String) {
        for front in [true, false] {
            guard case .windows? = MacCommand.besideTask(said, apps: Self.apps, taskInFront: front) else { Issue.record("\(said) goes to the task"); return }
        }
    }

    /// Behind the user's windows the task has nothing that "it" could be in front of them. An answer it asked for is still one.
    @Test func aTaskInTheBackgroundLeavesTheWindowInFrontToTheUser() {
        func beside(_ said: String) -> MacCommand? { MacCommand.besideTask(said, apps: Self.apps, taskInFront: false) }
        #expect(beside("move this to the right half") == .windows(Self.front(.right)))
        #expect(beside("Mail on the left") == nil && beside("swap them") == nil)
    }

    /// `Grammar.parse` runs on every partial transcript.
    @Test func otherSentencesAreRejectedInMicroseconds() {
        let sentences = ["reply to Anna that I'm running late", "open Calculator and compute 12 times 7", "click the Send button",
                         "what does this error mean", "kirjuta Annale et ma hilinen", "find the cheapest flight to Berlin next week"]
        _ = sentences.map { MacCommand.phrase($0, apps: Self.apps) }
        let rounds = 2000
        let took = ContinuousClock().measure {
            for _ in 0..<rounds {
                for sentence in sentences {
                    _ = SoundCommand.phrase(sentence)
                    _ = WindowCommand.phrase(sentence, apps: Self.apps)
                }
            }
        }
        // Each takes about 2 µs in a debug build's release-grade code; a busy machine gets room.
        #expect(took / (rounds * sentences.count) < .microseconds(200))
    }
}

@Suite struct WindowLayoutTests {
    typealias Screen = WindowLayout.Screen
    /// A notched MacBook with the Dock at the bottom.
    static let laptop = Screen(frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), visible: CGRect(x: 0, y: 33, width: 1728, height: 1037))
    /// A display to its right, a little higher, with the Dock on its left.
    static let display = Screen(frame: CGRect(x: 1728, y: -300, width: 2560, height: 1440), visible: CGRect(x: 1808, y: -275, width: 2480, height: 1415))
    /// One to the left, portrait.
    static let portrait = Screen(frame: CGRect(x: -1080, y: 0, width: 1080, height: 1920), visible: CGRect(x: -1080, y: 25, width: 1080, height: 1895))
    static let window = CGRect(x: 200, y: 200, width: 800, height: 600)

    func place(_ place: WindowPlace, _ window: CGRect = Self.window, on index: Int? = nil, in screens: [Screen] = [Self.laptop]) -> CGRect? {
        WindowLayout.frame(for: place, of: window, on: index, in: screens)
    }

    @Test func halvesAndQuartersFillTheVisibleArea() {
        #expect(place(.left) == CGRect(x: 0, y: 33, width: 864, height: 1037))
        #expect(place(.right) == CGRect(x: 864, y: 33, width: 864, height: 1037))
        #expect(place(.full) == Self.laptop.visible)
        #expect(place(.topRight) == CGRect(x: 864, y: 33, width: 864, height: 519))
        #expect(place(.bottomRight) == CGRect(x: 864, y: 552, width: 864, height: 518))
    }

    @Test(arguments: [laptop, display, portrait, Screen(frame: CGRect(x: 0, y: 0, width: 1511, height: 983), visible: CGRect(x: 71, y: 37, width: 1440, height: 946))])
    func neighboursMeetWithoutAGapOrAnOverlap(screen: Screen) throws {
        let inside = CGRect(x: screen.frame.midX, y: screen.frame.midY, width: 100, height: 100)
        for row in [[WindowPlace.left, .right], [.leftThird, .middleThird, .rightThird], [.leftTwoThirds, .rightThird], [.leftThird, .rightTwoThirds]] {
            let frames = try row.map { try #require(place($0, inside, in: [screen])) }
            #expect(frames.first?.minX == screen.visible.minX && frames.last?.maxX == screen.visible.maxX)
            for (a, b) in zip(frames, frames.dropFirst()) { #expect(a.maxX == b.minX) }
        }
        for place in WindowPlace.allCases where place != .otherScreen {
            let frame = try #require(self.place(place, inside, in: [screen]))
            #expect(screen.visible.contains(frame), "\(place) is clear of the menu bar and the Dock")
        }
    }

    @Test func aWindowStaysOnTheScreenMostOfItIsOn() {
        let screens = [Self.laptop, Self.display]
        #expect(place(.left, CGRect(x: 1600, y: 100, width: 900, height: 600), in: screens)?.minX == 1808)
        #expect(place(.left, CGRect(x: 1000, y: 100, width: 900, height: 600), in: screens)?.minX == 0)
        #expect(place(.right, on: 1, in: screens) == CGRect(x: 3048, y: -275, width: 1240, height: 1415), "or goes where its neighbour is")
        #expect(WindowLayout.screen(of: CGRect(x: 9000, y: 0, width: 10, height: 10), in: screens) == 1, "off every screen: the nearest")
    }

    @Test func centringKeepsTheSizeUnlessItDoesNotFit() {
        #expect(place(.center) == CGRect(x: 464, y: 252, width: 800, height: 600))
        #expect(place(.center, CGRect(x: 0, y: 0, width: 4000, height: 3000)) == Self.laptop.visible)
    }

    @Test func theOtherScreen() throws {
        #expect(place(.otherScreen) == nil, "there is only one")
        let screens = [Self.laptop, Self.display, Self.portrait]
        // From left to right and round again: portrait, laptop, display.
        let onDisplay = try #require(place(.otherScreen, in: screens))
        #expect(Self.display.visible.contains(onDisplay) && onDisplay.size == Self.window.size)
        let onPortrait = try #require(place(.otherScreen, onDisplay, in: screens))
        #expect(Self.portrait.visible.contains(onPortrait) && onPortrait.size == Self.window.size)
        let half = try #require(place(.left, in: screens))
        #expect(place(.otherScreen, half, in: screens) == CGRect(x: 1808, y: -275, width: 1240, height: 1415), "a half stays a half")
        let wide = CGRect(x: 1900, y: 0, width: 2000, height: 1000)
        #expect(place(.otherScreen, wide, in: screens)?.width == 1080, "no wider than the screen it goes to")
    }

    @Test func howAWindowCameOut() {
        let wanted = CGRect(x: 864, y: 33, width: 864, height: 1037), before = Self.window
        func fit(_ got: CGRect) -> WindowLayout.Fit { WindowLayout.fit(got, wanted: wanted, before: before) }
        #expect(fit(wanted.offsetBy(dx: 1, dy: 0)) == .placed)
        #expect(fit(CGRect(x: 864, y: 33, width: 860, height: 1022)) == .placed, "Terminal goes by whole lines")
        #expect(fit(CGRect(x: 864, y: 33, width: 1000, height: 1037)) == .tooBig)
        #expect(fit(before) == .stayed)
        #expect(fit(CGRect(x: 864, y: 33, width: 500, height: 500)) == .off)
        #expect(WindowLayout.fit(before, wanted: before, before: before) == .placed, "already there")
    }

    @Test func aWindowThatIsTooBigStaysOnTheScreen() {
        #expect(WindowLayout.inside(CGRect(x: 864, y: 33, width: 1000, height: 1037), of: [Self.laptop]) == CGRect(x: 728, y: 33, width: 1000, height: 1037))
        #expect(WindowLayout.inside(CGRect(x: 2000, y: 0, width: 800, height: 600), of: [Self.laptop]) == CGRect(x: 928, y: 33, width: 800, height: 600),
                "its display is gone")
        #expect(WindowLayout.inside(Self.window, of: [Self.laptop]) == Self.window)
    }

    @Test func appKitsCoordinatesTurnOver() {
        #expect(WindowLayout.flipped(CGRect(x: 0, y: 47, width: 1728, height: 1037), primaryHeight: 1117) == Self.laptop.visible)
        #expect(WindowLayout.flipped(CGRect(x: 1728, y: -23, width: 2560, height: 1440), primaryHeight: 1117) == Self.display.frame)
    }
}
