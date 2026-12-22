import Foundation
import Synchronization

/// One window, as the user names it.
public enum WindowName: Sendable, Equatable {
    /// The window in front ("this", "it").
    case front
    case app(String)

    /// "this" can't be an app's name, so it stands for the window in front in a spec.
    var spec: String {
        switch self {
        case .front: "this"
        case .app(let name): name
        }
    }

    init(spec: String) { self = ["this", "front"].contains(spec.lowercased()) ? .front : .app(spec) }
}

public struct WindowPlacement: Sendable, Equatable {
    public var window: WindowName
    public var place: WindowPlace

    public init(_ window: WindowName, _ place: WindowPlace) {
        self.window = window
        self.place = place
    }
}

/// Puts windows somewhere (`arrange Safari left | Notes right`), without the pointer.
public enum WindowCommand: Sendable, Equatable {
    case arrange([WindowPlacement])
    /// Two apps' windows change places. No names: the two windows in front.
    case swap([String])
    /// Undoes the last `arrange` or `swap`.
    case restore

    static let most = 6

    public init?(spec: String) {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("arrange ") else { return nil }
        let rest = trimmed.dropFirst("arrange ".count).trimmingCharacters(in: .whitespaces)
        let parts = rest.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first, parts.count <= Self.most, !parts.contains("") else { return nil }
        switch rest.lowercased() {
        case "back": self = .restore; return
        case "swap": self = .swap([]); return
        default: break
        }
        if first.lowercased().hasPrefix("swap "), parts.count == 2 {
            self = .swap([first.dropFirst("swap ".count).trimmingCharacters(in: .whitespaces), parts[1]])
            return
        }
        var placements: [WindowPlacement] = []
        for part in parts {
            guard let space = part.lastIndex(of: " "),
                  let place = WindowPlace(rawValue: part[part.index(after: space)...].lowercased().replacing("centre", with: "center"))
            else { return nil }
            placements.append(WindowPlacement(WindowName(spec: part[..<space].trimmingCharacters(in: .whitespaces)), place))
        }
        self = .arrange(placements)
    }

    /// The specs the Brain may write, one a line, with what each does.
    static let brainHelp = """
          arrange Safari left | Notes right: puts windows in place, one "app place" each; "this" is the window in front. \
        Places: \(WindowPlace.allCases.map(\.rawValue).joined(separator: ", ")). full fills the screen and isn't macOS \
        full screen. An app that isn't running is opened first.
          arrange swap Safari | Notes: they change places. arrange back: undoes the last arrange.
        """

    public var spec: String {
        switch self {
        case .arrange(let placements): "arrange " + placements.map { "\($0.window.spec) \($0.place.rawValue)" }.joined(separator: " | ")
        case .swap(let names): names.isEmpty ? "arrange swap" : "arrange swap " + names.joined(separator: " | ")
        case .restore: "arrange back"
        }
    }

    public var summary: String {
        switch self {
        case .arrange(let placements):
            "Put " + placements.map { "\($0.window == .front ? "this window" : $0.window.spec) \($0.place.words)" }.joined(separator: ", ")
        case .swap(let names): names.isEmpty ? "Swap the two windows" : "Swap \(names.joined(separator: " and "))"
        case .restore: "Put the windows back"
        }
    }
}

extension WindowPlace {
    /// "on the left", after what goes there.
    var words: String {
        switch self {
        case .left: "on the left"
        case .right: "on the right"
        case .top: "at the top"
        case .bottom: "at the bottom"
        case .topLeft: "at the top left"
        case .topRight: "at the top right"
        case .bottomLeft: "at the bottom left"
        case .bottomRight: "at the bottom right"
        case .leftThird: "in the left third"
        case .middleThird: "in the middle third"
        case .rightThird: "in the right third"
        case .leftTwoThirds: "in the left two thirds"
        case .rightTwoThirds: "in the right two thirds"
        case .full: "at full size"
        case .center: "in the middle"
        case .otherScreen: "on the other screen"
        }
    }
}

/// When windows were last arranged. "Put them back" and "pane tagasi" are about the windows for a while after that, until
/// Superdive does something else; at any other time they mean something else, and go on to the Brain.
public enum WindowMemory {
    static let window: Duration = .seconds(600)
    private static let arrangedAt = Mutex<ContinuousClock.Instant?>(nil)

    public static func arranged() { arrangedAt.withLock { $0 = .now } }
    public static func forget() { arrangedAt.withLock { $0 = nil } }

    static var isRecent: Bool {
        arrangedAt.withLock { $0.map { $0.duration(to: .now) < window } ?? false }
    }
}

// MARK: - Words

extension WindowCommand {
    /// Reads "Safari left, Notes right", "move this to the right half", "centre it", "pane Safari vasakule".
    ///
    /// An app has to be named as it is called: "text left, image right" isn't TextEdit and Image Capture. A window that
    /// isn't named ("this", "it") may be a picture on the page instead, so then the words have to say that a window or
    /// a part of the screen is meant.
    static func phrase(_ request: String, apps: [String], recentlyArranged: @autoclosure () -> Bool = WindowMemory.isRecent)
        -> WindowCommand? {
        let text = Grammar.normalize(request)
        // Runs on every partial transcript: most sentences go here, on their last word and their first.
        let last = text[(text.lastIndex(of: " ").map(text.index(after:)) ?? text.startIndex)...]
        let first = text.prefix { $0 != " " }
        guard Phrases.enders.contains(last) || Phrases.starters.contains(first), text.utf8.count <= 160 else { return nil }

        if Phrases.restore.contains(text) { return .restore }
        if Phrases.restoreIfArranged.contains(text) { return recentlyArranged() ? .restore : nil }
        if Phrases.swap.contains(text) { return .swap([]) }

        if ["swap", "vaheta"].contains(first) { return swapping(clauses(of: text, joiners: ["and", "with", "ja", "ning"]), apps: apps) }
        if let beside = sideBySide(text, apps: apps) { return beside }
        let clauses = clauses(of: text, joiners: ["and", "ja", "ning"])
        guard (1...most).contains(clauses.count) else { return nil }
        let read = clauses.map { clause($0, apps: apps, alone: clauses.count == 1) }
        guard !read.contains(where: { $0 == nil }) else { return nil }
        return arranging(read.compactMap { $0 })
    }

    /// Whether `request`, said while a task works, may be about what the task makes rather than about windows: "center it" the
    /// title it just wrote, "swap them" its two pictures, "Mail on the left" the answer to which Mail. `taskInFront`: "it"
    /// is what the task has in front of the user, whose window can't move now anyway.
    func mayCorrect(_ request: String, taskInFront: Bool) -> Bool {
        let words = Grammar.normalize(request).split { $0 == " " || $0 == "," }
        if words.contains(where: Phrases.windowNouns.contains) || words.contains(where: { $0 == "aknad" || $0 == "aknaid" }) { return false }
        switch self {
        case .swap(let names): return names.isEmpty
        case .restore: return true
        case .arrange(let placements):
            if placements.contains(where: { $0.window == .front }) { return taskInFront }
            // One app without a verb ("Mail on the left"), or centred, as a title of that name may be.
            guard placements.count == 1, let first = words.first, !Phrases.verbs.contains(first) else { return false }
            return Phrases.placeVerbs[first].map { $0 == .center } ?? true
        }
    }

    /// The same window twice is a sentence about something else. A middle one between a left and a right one makes thirds.
    private static func arranging(_ placements: [WindowPlacement]) -> WindowCommand? {
        guard !placements.isEmpty,
              placements.indices.allSatisfy({ index in !placements[..<index].contains { $0.window == placements[index].window } })
        else { return nil }
        let places = placements.map(\.place)
        guard placements.count == 3, places.contains(.left), places.contains(.center), places.contains(.right) else {
            return .arrange(placements)
        }
        let thirds: [WindowPlace: WindowPlace] = [.left: .leftThird, .center: .middleThird, .right: .rightThird]
        return .arrange(placements.map { WindowPlacement($0.window, thirds[$0.place] ?? $0.place) })
    }

    /// The words between commas, "and" and "ja".
    private static func clauses(of text: String, joiners: Set<Substring>) -> [[Substring]] {
        var clauses: [[Substring]] = [[]]
        for word in text.split(separator: " ") {
            if joiners.contains(word) {
                clauses.append([])
            } else if let end = word.last, end == "," || end == ";" {
                clauses[clauses.count - 1].append(word.dropLast())
                clauses.append([])
            } else {
                clauses[clauses.count - 1].append(word)
            }
        }
        return clauses.filter { !$0.isEmpty }
    }

    private static func clause(_ words: [Substring], apps: [String], alone: Bool) -> WindowPlacement? {
        var words = words[...]
        // "maximize Safari", "centre it": the verb is the place.
        if let verb = words.first, let place = Phrases.placeVerbs[verb] {
            words = words.dropFirst()
            if words.isEmpty { return place == .full ? WindowPlacement(.front, place) : nil }
            guard let target = target(words, apps: apps) else { return nil }
            return WindowPlacement(target.window, place)
        }
        var moves = false
        if let verb = words.first, Phrases.verbs.contains(verb) {
            words = words.dropFirst()
            moves = true
        }
        // The place is as many of the last words as make one; the window is what comes before it.
        let kept = words.indices.filter { !Phrases.articles.contains(words[$0]) }
        for start in kept.indices.dropFirst() {
            guard let place = Phrases.places[kept[start...].map { String(words[$0]) }.joined(separator: " ")] else { continue }
            var named = words[..<kept[start]]
            while let last = named.last, Phrases.articles.contains(last) { named = named.dropLast() }
            guard let target = target(named, apps: apps) else { return nil }
            if alone {
                // "Move this to the left" may be about a picture, and "Notes right" may be "Notes, right?".
                guard target.window == .front ? target.saysWindow || place.sure == .partOfScreen : moves || place.sure != .bare
                else { return nil }
            }
            return WindowPlacement(target.window, place.place)
        }
        return nil
    }

    /// The window `words` name. `saysWindow`: they say that it is one.
    private static func target(_ words: ArraySlice<Substring>, apps: [String]) -> (window: WindowName, saysWindow: Bool)? {
        var words = words
        let article = words.first.map(Phrases.articles.contains) == true
        if article { words = words.dropFirst() }
        var saysWindow = false, saysApp = false
        while let last = words.last {
            if Phrases.windowNouns.contains(last) { saysWindow = true } else if Phrases.appNouns.contains(last) { saysApp = true } else { break }
            words = words.dropLast()
        }
        guard let first = words.first else { return saysWindow ? (.front, true) : nil }
        if words.count == 1, Phrases.these.contains(first) { return (.front, saysWindow) }
        // "Put the photos on the left" is about photos, "put the Photos window on the left" about the app.
        guard !article || saysWindow || saysApp else { return nil }
        return app(words.joined(separator: " "), in: apps).map { (.app($0), saysWindow) }
    }

    private static func swapping(_ clauses: [[Substring]], apps: [String]) -> WindowCommand? {
        guard clauses.count == 2, clauses[0].count > 1 else { return nil }
        var second = clauses[1][...]
        while let last = second.last, ["around", "ära", "omavahel", "windows", "places", "kohad"].contains(last) { second = second.dropLast() }
        guard case .app(let one)? = target(clauses[0].dropFirst(), apps: apps)?.window,
              case .app(let other)? = target(second, apps: apps)?.window, one != other else { return nil }
        return .swap([one, other])
    }

    /// "Safari and Notes side by side", "pane Safari ja Notes kõrvuti".
    private static func sideBySide(_ text: String, apps: [String]) -> WindowCommand? {
        guard let ending = [" side by side", " next to each other", " kõrvuti", " kõrvu"].first(where: text.hasSuffix) else { return nil }
        var names = clauses(of: String(text.dropLast(ending.count)), joiners: ["and", "ja", "ning"])
        if let verb = names.first?.first, Phrases.verbs.contains(verb) || verb == "show" || verb == "näita" { names[0].removeFirst() }
        let places: [WindowPlace] = names.count == 2 ? [.left, .right] : [.leftThird, .middleThird, .rightThird]
        guard names.count == places.count else { return nil }
        var placements: [WindowPlacement] = []
        for (name, place) in zip(names, places) {
            guard case .app(let app)? = target(name[...], apps: apps)?.window else { return nil }
            placements.append(WindowPlacement(.app(app), place))
        }
        return arranging(placements)
    }

    /// The installed app called `name`: its whole name, a common other name ("Chrome"), or all of it but the maker's and
    /// such words ("Outlook" for Microsoft Outlook). Estonian puts the name in a case: "pane Slacki vasakule".
    private static func app(_ name: String, in apps: [String]) -> String? {
        guard !apps.isEmpty, name.split(separator: " ").count <= 4 else { return nil }
        func called(_ name: String) -> String? {
            if let exact = AppMatcher.matchExactOrBase(name, in: apps) { return exact }
            guard let near = AppMatcher.match(name, in: apps) else { return nil }
            if Phrases.nicknames.contains(name) { return near }
            let words = Set(AppMatcher.clean(near).split(separator: " "))
            let said = Set(AppMatcher.clean(name).split(separator: " "))
            let rest = words.subtracting(said)
            return said.isSubset(of: words) && rest.allSatisfy { Phrases.makers.contains($0) || Int($0) != nil } ? near : nil
        }
        if let found = called(name) { return found }
        for ending in ["'it", "'i", "it", "i", "t"] where name.hasSuffix(ending) && name.count > ending.count + 2 {
            if let found = called(String(name.dropLast(ending.count))) { return found }
        }
        return nil
    }

    private enum Phrases {
        /// How surely a place is one on the screen: "left", "to the left", "to the left half".
        enum Sure { case bare, directed, partOfScreen }

        static let articles: Set<Substring> = ["the", "a", "my"]
        static let windowNouns: Set<Substring> = ["window", "windows", "aken", "akna", "akent"]
        static let appNouns: Set<Substring> = ["app", "äpp", "äpi", "rakendus", "rakenduse"]
        static let these: Set<Substring> = ["this", "it", "that", "current", "front", "see", "seda", "selle", "praegune", "praeguse"]
        static let verbs: Set<Substring> = [
            "move", "put", "place", "snap", "send", "arrange", "set", "tile", "make", "shift", "keep",
            "pane", "liiguta", "tõsta", "vii", "aseta", "paiguta", "sea", "nihuta", "tee", "saada",
        ]
        static let placeVerbs: [Substring: WindowPlace] = [
            "maximize": .full, "maximise": .full, "maksimeeri": .full,
            "center": .center, "centre": .center, "tsentreeri": .center,
        ]
        static let nicknames: Set<String> = [
            "vs code", "vscode", "visual studio", "chrome", "iterm", "settings", "system preferences", "calc", "teams",
            "excel", "word", "powerpoint", "power point", "sätted", "seaded", "süsteemisätted",
        ]
        static let makers: Set<Substring> = [
            "google", "microsoft", "adobe", "apple", "mozilla", "browser", "desktop", "player", "us", "app",
        ]

        static let restore: Set<String> = Set(PhraseTable.expand([
            "(put|move) (the|my|) windows back", "put (the|my) windows back (where they were|how they were)",
            "restore (the|my|) windows", "(pane|vii|liiguta) aknad tagasi", "taasta aknad", "aknad tagasi",
        ]))
        /// These may be about anything unless windows were just arranged.
        static let restoreIfArranged: Set<String> = Set(PhraseTable.expand([
            "(put|move) (them|it|this|everything) back", "put (them|it) back (where they were|how they were|where it was)",
            "pane (need|see|kõik|) tagasi",
        ]))
        static let swap: Set<String> = Set(PhraseTable.expand([
            "swap (these|them|these two|windows|the windows|these windows|the two windows|both windows) (around|)",
            "vaheta (need|aknad|need aknad|need kaks|kaks akent) (ära|omavahel|)",
        ]))

        static let places: [String: (place: WindowPlace, sure: Sure)] = {
            var places: [String: (place: WindowPlace, sure: Sure)] = [:]
            /// Articles are gone from the words before they are looked up here.
            func english(_ place: WindowPlace, _ sure: Sure, _ patterns: [String]) {
                for name in PhraseTable.expand(patterns) {
                    places[name] = (place, sure)
                    for before in ["to", "on", "in", "at", "onto", "into", "over to"] {
                        places["\(before) \(name)"] = (place, sure == .bare ? .directed : sure)
                    }
                }
                for (name, found) in places where found.place == place && !name.contains("screen") {
                    for screen in ["screen", "display", "monitor"] { places["\(name) of \(screen)"] = (place, .partOfScreen) }
                }
            }
            func estonian(_ place: WindowPlace, _ sure: Sure, _ patterns: [String]) {
                for name in PhraseTable.expand(patterns) {
                    places[name] = (place, sure)
                    places["ekraani \(name)"] = (place, .partOfScreen)
                }
            }
            for (side, place) in [("left", WindowPlace.left), ("right", .right)] {
                english(place, .bare, [side])
                english(place, .partOfScreen, ["\(side) (half|side|hand side|edge)", "\(side)-hand side"])
            }
            english(.top, .bare, ["top"])
            english(.top, .partOfScreen, ["(top|upper) half"])
            english(.bottom, .bare, ["bottom"])
            english(.bottom, .partOfScreen, ["(bottom|lower) half"])
            for (row, up, down) in [("(top|upper)", WindowPlace.topLeft, WindowPlace.topRight), ("(bottom|lower)", .bottomLeft, .bottomRight)] {
                english(up, .partOfScreen, ["\(row) left (corner|quarter|)"])
                english(down, .partOfScreen, ["\(row) right (corner|quarter|)"])
            }
            english(.leftThird, .partOfScreen, ["(left|first) third"])
            english(.middleThird, .partOfScreen, ["(middle|center|centre) third"])
            english(.rightThird, .partOfScreen, ["(right|last) third"])
            english(.leftTwoThirds, .partOfScreen, ["(left|first) two thirds"])
            english(.rightTwoThirds, .partOfScreen, ["(right|last) two thirds"])
            english(.center, .bare, ["(middle|center|centre)"])
            english(.full, .partOfScreen, ["full size", "(whole|entire) screen", "fill (whole|entire|) screen", "(maximized|maximised)"])
            english(.otherScreen, .partOfScreen, ["(other|next|another) (screen|display|monitor)"])

            for (side, half, corner, place) in [("vasakule", "vasakusse", "vasakusse", WindowPlace.left), ("paremale", "paremasse", "paremasse", .right)] {
                let left = place == .left
                estonian(place, .directed, [side, left ? "vasakul" : "paremal"])
                estonian(place, .partOfScreen, ["\(side) (poole|poolele|servale|küljele)", "\(half) (poolde|serva|äärde|külge)"])
                estonian(left ? .topLeft : .topRight, .partOfScreen, [
                    "üles \(side)", "\(side) üles", "ülemisse \(corner) nurka", "\(corner) (ülemisse nurka|ülanurka)", "üles \(corner) nurka"])
                estonian(left ? .bottomLeft : .bottomRight, .partOfScreen, [
                    "alla \(side)", "\(side) alla", "alumisse \(corner) nurka", "\(corner) (alumisse nurka|alanurka)", "alla \(corner) nurka"])
                estonian(left ? .leftThird : .rightThird, .partOfScreen, [
                    "\(side) kolmandikule", "\(half) kolmandikku", left ? "esimesse kolmandikku" : "viimasesse kolmandikku"])
                estonian(left ? .leftTwoThirds : .rightTwoThirds, .partOfScreen, ["\(side) kahele kolmandikule"])
            }
            estonian(.top, .directed, ["(üles|üleval)"])
            estonian(.top, .partOfScreen, ["ülemisse (poolde|serva|äärde)", "ülemisele poolele"])
            estonian(.bottom, .directed, ["(alla|all)"])
            estonian(.bottom, .partOfScreen, ["alumisse (poolde|serva|äärde)", "alumisele poolele"])
            estonian(.middleThird, .partOfScreen, ["keskmisele kolmandikule", "keskmisse kolmandikku"])
            estonian(.center, .directed, ["(keskele|keskel)"])
            estonian(.full, .partOfScreen, [
                "(täissuuruses|täissuuruseks|täissuurusesse|täissuurusse)", "üle (terve|kogu|) ekraani",
                "(terve|kogu) ekraani peale", "(tervele|kogu) ekraanile"])
            estonian(.otherScreen, .partOfScreen, [
                "(teisele|järgmisele) (ekraanile|monitorile|kuvarile)", "(teise|järgmise) (ekraani|monitori|kuvari) peale"])
            return places
        }()

        static let enders: Set<Substring> = {
            var enders = Set(places.keys.compactMap { $0.split(separator: " ").last })
            for phrase in restore.union(restoreIfArranged).union(swap) {
                if let last = phrase.split(separator: " ").last { enders.insert(last) }
            }
            // "side by side", "next to each other", "kõrvuti"
            return enders.union(["side", "other", "kõrvuti", "kõrvu"])
        }()
        static let starters: Set<Substring> = Set(placeVerbs.keys).union(["swap", "vaheta"])
    }
}
