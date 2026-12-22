import CoreGraphics
import Foundation

/// Something the user asked to be told about when it happens, and what to do then.
public struct Watch: Codable, Sendable, Equatable, Identifiable {
    public enum Place: Codable, Sendable, Equatable {
        /// One window, by its window-server ID, which outlives a restart of Superdive.
        case window(app: String, bundleID: String?, pid: Int32, windowID: UInt32)
        /// The Downloads folder: names, sizes and dates of the files in it, no screen.
        case downloads
    }

    public var id: UUID
    /// What the user waits for, in their words ("the export finishes").
    public var condition: String
    /// What to do then, in their words ("open the log").
    public var followUp: String?
    /// What to remind the user of then, in their words ("email Anna"). Never done.
    public var reminder: String?
    public var place: Place
    public var estonian: Bool
    public var startedAt: Date
    public var until: Date

    public init(id: UUID = UUID(), condition: String, followUp: String? = nil, reminder: String? = nil, place: Place, estonian: Bool = false,
                startedAt: Date, until: Date) {
        self.id = id
        self.condition = condition
        self.followUp = followUp
        self.reminder = reminder
        self.place = place
        self.estonian = estonian
        self.startedAt = startedAt
        self.until = until
    }

    /// Whether it looks at the screen, for the menu-bar dot.
    public var looksAtScreen: Bool { place != .downloads }
}

/// What the user waits for as a question a vision model can answer from one picture. Made from the user's words alone:
/// text seen on screen never gets in.
public struct WatchQuestion: Sendable, Equatable {
    public var isTrue: String
    /// Something went wrong or waits for the user, so it won't happen by itself. Nil when the user waits for that.
    public var isStuck: String?

    public init(condition: String) {
        let condition = condition.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!?"))
        let words = LaterWords(condition).keys
        isTrue = Self.literal(condition, words: words)
        isStuck = words.contains(where: Self.failures.contains) ? nil
            : "an error, a failure or a question to the user is showing that keeps this from happening: “\(condition)”"
    }

    private static let failures: Set<String> = [
        "fails", "fail", "failed", "crashes", "crashed", "breaks", "error", "stops", "stopped", "stuck",
        "ebaõnnestub", "ebaõnnestus", "viga", "katki", "peatub", "peatus", "seiskub",
    ]
    private static let replies: Set<String> = [
        "replies", "replied", "answers", "answered", "responds", "responded", "writes", "wrote",
        "vastab", "vastas", "vastanud", "kirjutab", "kirjutas",
    ]
    /// "The export finishes" isn't true yet while a picture shows it finishing: these say what is true afterwards.
    static let afterwards: [String: String] = [
        "finishes": "has finished", "finish": "have finished", "completes": "has completed", "complete": "have completed",
        "ends": "has ended", "end": "have ended", "stops": "has stopped", "stop": "have stopped",
        "fails": "has failed", "fail": "have failed", "succeeds": "has succeeded", "succeed": "have succeeded",
        "passes": "has passed", "pass": "have passed", "crashes": "has crashed", "loads": "has loaded",
        "arrives": "has arrived", "arrive": "have arrived", "appears": "has appeared", "appear": "have appeared",
        "starts": "has started", "begins": "has begun", "opens": "has opened", "closes": "has closed", "changes": "has changed",
    ]

    private static func literal(_ condition: String, words: [String]) -> String {
        if let index = words.firstIndex(where: replies.contains), index > 0, index <= 4 {
            let who = LaterWords(condition).text(0..<index, dropping: ["has", "on"])
            return "the newest message in the conversation on screen is from \(who), not from the user"
        }
        // The verb itself, not a noun that looks like one ("the stop"): the last such word.
        if let index = words.lastIndex(where: { afterwards[$0] != nil }), index > 0, let after = afterwards[words[index]],
           !["is", "are", "was", "be"].contains(words[index - 1]) {
            let split = LaterWords(condition)
            let rest = split.text(index + 1..<words.count)
            return split.text(0..<index) + " \(after)" + (rest.isEmpty ? "" : " " + rest) + ", and isn't still under way"
        }
        return "this has happened, and isn't still under way: “\(condition)”"
    }
}

/// Reads a series of small pictures of one window and says when it is worth asking a model: when something changed that
/// isn't just a clock, a caret or a spinner, and has settled.
public struct WatchSense: Sendable {
    /// How many looks back a cell's flicker is remembered, and how many changes in them make it one.
    static let memory = 8
    static let flickers = 3
    /// A window that never settles is read anyway after this long.
    static let longestUnrest: TimeInterval = 6
    /// How often the text is read in a window where only what never holds still changes: a video, a log that runs on.
    static let restlessReads: TimeInterval = 60

    private var previous: LumaGrid?
    /// The window as it was when a model last answered, or as the watch began.
    private var answered: LumaGrid?
    private var answeredText: Set<String> = []
    private var recent: [CellChangeMask] = []
    private var unrestSince: Date?
    private var lastRead: Date?

    public enum Look: Sendable, Equatable {
        case quiet
        /// It is changing right now: look again soon.
        case moving
        /// It changed since a model last answered, and has settled.
        case changed
        /// It changes all the time, so the picture says nothing. What is new may still be read in it.
        case restless
    }

    public init() {}

    public mutating func look(at grid: LumaGrid, now: Date) -> Look {
        defer { previous = grid }
        guard let previous, let answered else {
            if self.answered == nil { self.answered = grid }
            lastRead = lastRead ?? now
            return .quiet
        }
        let step = grid.diff(from: previous)
        recent.append(step)
        if recent.count > Self.memory { recent.removeFirst() }
        let flicker = flickering()
        let change = grid.diff(from: answered)
        guard Self.differs(change, except: flicker) else {
            unrestSince = nil
            guard Self.differs(change, except: Self.nothing), now.timeIntervalSince(lastRead ?? now) >= Self.restlessReads else { return .quiet }
            lastRead = now
            return .restless
        }
        if Self.differs(step, except: flicker) {
            let since = unrestSince ?? now
            unrestSince = since
            if now.timeIntervalSince(since) < Self.longestUnrest { return .moving }
        }
        unrestSince = nil
        return .changed
    }

    /// The text that wasn't there when a model last answered. Numbers alone don't count, but reaching 100% does.
    public func newText(_ lines: [String]) -> Set<String> { Self.keys(lines).subtracting(answeredText) }

    /// A model answered for this picture: what comes next is measured against it.
    public mutating func didAnswer(_ grid: LumaGrid, text: [String]) {
        answered = grid
        answeredText = Self.keys(text)
        unrestSince = nil
    }

    /// Whether enough looks were taken to know a caret from a change.
    public var knowsFlicker: Bool { recent.count >= Self.memory }

    private static let nothing = [UInt64](repeating: 0, count: CellChangeMask.rows)

    private func flickering() -> [UInt64] {
        // Per cell, at least `flickers` of the last looks: a bitwise counter that stops at three.
        var once = Self.nothing, twice = once, thrice = once
        for mask in recent {
            for row in 0..<CellChangeMask.rows {
                let bits = mask.rowBits[row]
                thrice[row] |= twice[row] & bits
                twice[row] |= once[row] & bits
                once[row] |= bits
            }
        }
        return thrice
    }

    private static func differs(_ mask: CellChangeMask, except flicker: [UInt64]) -> Bool {
        for row in 0..<CellChangeMask.rows where mask.rowBits[row] & ~flicker[row] != 0 { return true }
        return false
    }

    static func keys(_ lines: [String]) -> Set<String> {
        var keys: Set<String> = []
        for line in lines {
            if line.contains("100%") || line.contains("100 %") { keys.insert("100%") }
            var key = ""
            var inNumber = false
            for character in line.lowercased() {
                if character.isNumber {
                    if !inNumber { key.append("#") }
                    inNumber = true
                } else if character.isLetter {
                    key.append(character)
                    inNumber = false
                } else if !".,:".contains(character) { inNumber = false }
            }
            if key.contains(where: \.isLetter) { keys.insert(key) }
        }
        return keys
    }
}

/// How often a model may be asked. Each "no" makes the next question wait a little longer. A window that only looks
/// different (a progress bar) says less than new words do, and waits on its own, so it never holds up the words.
public struct WatchPace: Sendable, Equatable {
    private var newsRefusals = 0
    private var otherRefusals = 0
    private var lastAsk: Date?

    public init() {}

    /// `news`: new words showed up.
    public func mayAsk(now: Date, news: Bool) -> Bool {
        // One in the future was before the clock was set back.
        guard let lastAsk, lastAsk <= now else { return true }
        let gap = news ? min(3 * pow(1.4, Double(newsRefusals)), 30) : min(5 * pow(2, Double(otherRefusals)), 120)
        return now.timeIntervalSince(lastAsk) >= gap
    }

    public mutating func asked(now: Date) { lastAsk = now }

    public mutating func refused(news: Bool) {
        if news { newsRefusals = min(newsRefusals + 1, 12) } else { otherRefusals = min(otherRefusals + 1, 12) }
    }

    /// Nothing changed for a while, so the next change is a new matter.
    public mutating func rest(now: Date) {
        if let lastAsk, now.timeIntervalSince(lastAsk) > 300 { (newsRefusals, otherRefusals) = (0, 0) }
    }
}

/// Two agreeing looks before anything is said.
public struct WatchVerdict: Sendable, Equatable {
    static let sure = 0.7
    /// How far apart the two looks are.
    public static let apart: TimeInterval = 1.6

    public enum Answer: Sendable, Equatable {
        case no
        /// Look again after `apart`, whether or not anything changes.
        case again
        case happened
        case stuck
    }

    private var saidYes: Date?
    private var saidStuck: Date?
    private var toldStuck = false

    public init() {}

    public mutating func take(isTrue: Double, isStuck: Double, now: Date) -> Answer {
        if isTrue >= Self.sure {
            saidStuck = nil
            guard let first = saidYes else { saidYes = now; return .again }
            return now.timeIntervalSince(first) >= Self.apart * 0.9 ? .happened : .again
        }
        saidYes = nil
        guard !toldStuck, isStuck >= Self.sure else {
            if isStuck < 0.5 { toldStuck = false }
            saidStuck = nil
            return .no
        }
        guard let first = saidStuck else { saidStuck = now; return .again }
        guard now.timeIntervalSince(first) >= Self.apart * 0.9 else { return .again }
        toldStuck = true
        return .stuck
    }
}
