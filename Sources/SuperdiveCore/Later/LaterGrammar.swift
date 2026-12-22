import Foundation

/// What the user asked for, when it is about later.
public enum LaterCommand: Sendable, Equatable {
    case schedule(request: String, when: SpokenTime.When, estonian: Bool)
    case watch(WatchRequest)
    /// "What's scheduled", "what are you watching".
    case list(estonian: Bool)
    case cancel(schedules: [Schedule.ID], watches: [Watch.ID], estonian: Bool)
    /// Several fit what the user wants cancelled: say which.
    case whichOne([Schedule.ID], estonian: Bool)
    /// "Stop all schedules": off, not deleted. "Start all schedules" turns them on again.
    case turnAll(on: Bool, estonian: Bool)
    case stopWatching(estonian: Bool)
}

/// "Tell me when the export finishes", "when the build is done, open the log".
public struct WatchRequest: Sendable, Equatable {
    public var condition: String
    public var followUp: String?
    public var estonian: Bool

    public init(condition: String, followUp: String? = nil, estonian: Bool = false) {
        self.condition = condition
        self.followUp = followUp.flatMap { $0.isEmpty ? nil : $0 }
        self.estonian = estonian
    }

    /// A download can be followed in the Downloads folder, without looking at the screen.
    public var isDownload: Bool { LaterWords(condition).keys.contains { Self.downloads.contains($0) } }
    /// "The downloads", "all files": every one of them.
    public var waitsForAllDownloads: Bool {
        LaterWords(condition).keys.contains { ["downloads", "files", "all", "both", "allalaadimised", "failid", "kõik"].contains($0) }
    }

    private static let downloads: Set<String> = [
        "download", "downloads", "downloaded", "downloading", "allalaadimine", "allalaadimised", "allalaadimise",
        "allalaaditud", "alla",
    ]
}

/// A sentence as words, each with its place in the text.
struct LaterWords {
    let text: String
    private(set) var ranges: [Range<String.Index>] = []
    /// Lowercase, without the punctuation around them.
    private(set) var keys: [String] = []
    /// A comma or another pause stands right after the word.
    private(set) var pauses: [Bool] = []

    init(_ text: String) {
        self.text = text
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isWhitespace { index = text.index(after: index); continue }
            var end = index
            while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
            let raw = text[index..<end]
            let key = raw.lowercased().replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",;:!?.\"“”„()–—-"))
            if key.isEmpty {
                if !pauses.isEmpty { pauses[pauses.count - 1] = true }
            } else {
                ranges.append(index..<end)
                keys.append(key)
                pauses.append(raw.last.map { ",;:–—".contains($0) } ?? false)
            }
            index = end
        }
    }

    var count: Int { keys.count }

    /// The user's own text of these words, without the punctuation at its ends.
    func text(_ range: Range<Int>, dropping: Set<String> = []) -> String {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count else { return "" }
        let words = dropping.isEmpty ? String(text[ranges[range.lowerBound].lowerBound..<ranges[range.upperBound - 1].upperBound])
            : range.filter { !dropping.contains(keys[$0]) }.map { String(text[ranges[$0]]) }.joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t.,;:!?–—-"))
    }

    func text(from index: Int) -> String { index < count ? text(index..<count) : "" }

    /// Whether these words stand at `index`.
    func has(_ words: [String], at index: Int) -> Bool {
        index >= 0 && index + words.count <= count && Array(keys[index..<index + words.count]) == words
    }
}

/// Reads what the user wants done later: at a time ("every Friday at four, do my weekly report") or when something
/// happens ("when the build is done, open the log"), in English and Estonian.
///
/// A time alone makes nothing a schedule: only an instruction to do something does. "Add a meeting every Friday" is for the
/// calendar, "remind me to …" a reminder, "tell Anna I'm there in 20 minutes" a message. When in doubt it isn't one, and the
/// request goes where it always went.
public enum LaterGrammar {
    /// `taskRunning`: what may be a correction of the task ("when it's done, close the window") is left to it.
    public static func parse(_ request: String, book: LaterBook = LaterBook(), taskRunning: Bool = false,
                             now: Date = .now, calendar: Calendar = .current) -> LaterCommand? {
        guard request.count < 600, Grammar.typedText(request) == nil else { return nil }
        let words = stripFillers(LaterWords(request))
        guard words.count > 1 else { return nil }
        return manage(words, book: book, taskRunning: taskRunning, calendar: calendar)
            ?? watch(words, taskRunning: taskRunning)
            ?? schedule(words, taskRunning: taskRunning, now: now, calendar: calendar)
    }

    /// Whether words still being said may become one, so nothing is planned ahead for them: "every Friday at four do" isn't
    /// something to do now.
    public static func mayBecome(_ partial: String, now: Date = .now, calendar: Calendar = .current) -> Bool {
        let words = stripFillers(LaterWords(partial))
        guard let first = words.keys.first else { return false }
        if noticeLead(words) != nil { return true }
        if whenWords.contains(first), words.count > 1, !questionWords.contains(words.keys[1]) { return true }
        guard timeOpeners.contains(first) else { return false }
        return leadingTime(words, now: now, calendar: calendar) != nil
    }

    // MARK: Words

    private static let fillers: [[String]] = [
        ["hey", "superdive"], ["superdive"], ["okay"], ["ok"], ["please"], ["and"], ["so"], ["now"], ["then"], ["also"],
        ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["i", "want", "you", "to"], ["i'd", "like", "you", "to"],
        ["you", "should"], ["to"],
        ["kuule"], ["okei"], ["palun"], ["siis"], ["ja"], ["ning"], ["kas", "sa", "saaksid"], ["kas", "sa", "saad"], ["kas", "saaksid"], ["kas", "saad"],
    ]
    private static let politeness: Set<String> = ["please", "palun", "thanks", "aitäh"]

    private static func stripFillers(_ words: LaterWords) -> LaterWords {
        let start = skipFillers(words, from: 0)
        var end = words.count
        while end > start, politeness.contains(words.keys[end - 1]) { end -= 1 }
        guard start > 0 || end < words.count else { return words }
        // A question stays one without its "please".
        return LaterWords(words.text(start..<end) + (words.text.hasSuffix("?") ? "?" : ""))
    }

    private static func skipFillers(_ words: LaterWords, from index: Int) -> Int {
        var index = index
        var moved = true
        while moved {
            moved = false
            for filler in fillers where words.has(filler, at: index) && index + filler.count < words.count {
                index += filler.count
                moved = true
                break
            }
        }
        return index
    }

    /// Verbs an instruction may start with.
    private static let verbs: Set<String> = {
        let english = """
        do open launch start run play pause stop close quit restart relaunch refresh reload check read summarize summarise show \
        send write draft reply respond answer email mail message text post publish share upload download export import save print \
        copy paste move rename sort organize organise clean tidy clear empty delete remove archive back sync update upgrade \
        install turn switch set mute unmute lock lower raise make create prepare generate build compile test deploy push pull \
        commit fetch merge go click press type tap scroll find search look get give tell ask call join leave record take fill \
        submit log sign book order buy pay review compare translate count list track compute calculate collect gather put add \
        bring hide minimize maximize arrange enable disable connect disconnect finish continue resume analyze analyse visit \
        browse change edit format attach forward mark scan listen use skip schedule plan invite cancel
        """
        let estonian = """
        tee ava käivita alusta jooksuta mängi peata lõpeta sulge pane taaskäivita värskenda kontrolli vaata loe näita saada \
        kirjuta vasta postita avalda jaga laadi ekspordi impordi salvesta prindi trüki kopeeri kleebi liiguta nimeta sorteeri \
        korrasta puhasta tühjenda kustuta eemalda arhiveeri varunda sünkrooni uuenda paigalda lülita keera vaigista lukusta loo \
        koosta valmista genereeri ehita testi mine klõpsa kliki vajuta otsi leia võta anna ütle küsi helista liitu lahku täida \
        logi telli osta maksa võrdle tõlgi loetle arvuta kogu lisa too peida jätka analüüsi külasta muuda vorminda edasta märgi \
        skaneeri kuula planeeri broneeri kutsu tühista
        """
        return Set((english + " " + estonian).split(separator: " ").map(String.init))
    }()

    /// Verbs that put something in a calendar when that is what they are about.
    private static let planners: Set<String> = [
        "add", "create", "make", "schedule", "book", "set", "put", "plan", "arrange", "move", "change", "invite", "cancel", "delete",
        "remove", "find", "start",
        "lisa", "loo", "tee", "pane", "planeeri", "broneeri", "märgi", "kutsu", "liiguta", "muuda", "tühista", "kustuta", "eemalda", "kirjuta",
    ]
    /// Those that hardly do anything else, when the time comes last: "book a table on Friday at seven".
    private static let onlyPlanners: Set<String> = [
        "add", "schedule", "book", "plan", "arrange", "invite", "cancel", "set", "move", "change",
        "lisa", "planeeri", "broneeri", "märgi", "kutsu", "tühista", "muuda", "liiguta",
    ]
    private static let calendarWords: Set<String> = [
        "meeting", "meetings", "appointment", "appointments", "event", "events", "reminder", "reminders", "alarm", "alarms", "timer",
        "timers", "standup", "deadline", "invite", "invitation", "birthday", "reservation", "booking",
        "koosolek", "koosoleku", "koosolekut", "koosolekud", "kohtumine", "kohtumise", "kohtumist", "sündmus", "sündmuse", "sündmust",
        "üritus", "ürituse", "üritust", "meeldetuletus", "meeldetuletuse", "meeldetuletust", "äratus", "äratuse", "äratust", "taimer",
        "taimeri", "taimerit", "broneering", "broneeringu", "tähtaeg", "tähtaja", "sünnipäev", "kalendrisse",
    ]
    /// What may come before a time that says when to do it: "open Mail tomorrow at 8". Other verbs' times mostly belong to
    /// what they are about: "tell Anna I'm there in 20 minutes", "find a train tomorrow at 8".
    private static let timedVerbs: Set<String> = [
        "do", "open", "launch", "start", "run", "play", "pause", "stop", "close", "quit", "restart", "relaunch", "refresh", "reload",
        "turn", "switch", "mute", "unmute", "lock", "join", "download", "upload", "export", "back", "empty", "send", "print", "save",
        "sync", "update", "publish", "archive", "put", "generate", "build", "deploy", "push", "resume", "hide", "clean", "press", "click",
        "tee", "ava", "käivita", "alusta", "sulge", "mängi", "peata", "pane", "lülita", "keera", "vaigista", "lukusta", "taaskäivita",
        "värskenda", "laadi", "ekspordi", "salvesta", "prindi", "saada", "uuenda", "sünkrooni", "tühjenda", "varunda", "liitu", "avalda",
    ]
    /// "Check the build in 20 minutes" says when; "check the trains tomorrow at 8" doesn't.
    private static let delayedVerbs: Set<String> = ["check", "read", "kontrolli", "vaata", "loe"]
    /// With "every …" at the end, only these are about something else: "search for yoga every Friday at six".
    private static let neverTimedLast: Set<String> = [
        "type", "write", "search", "find", "look", "translate", "call", "kirjuta", "otsi", "leia", "tõlgi", "helista",
    ]
    /// The time belongs to a clause, a quote or a name in the request.
    private static let clauseWords: Set<String> = [
        "that", "saying", "says", "i", "i'm", "i'll", "i've", "we", "we're", "we'll", "we've", "let's", "he's", "she's", "they", "is", "are",
        "was", "were", "will", "be", "where", "which", "who", "whether", "if", "from", "between", "until", "about", "called", "named", "titled",
        "subject",
        "et", "kus", "mis", "kes", "kas", "on", "oli", "olen", "oleme", "tulen", "tuleme", "tuleb", "ma", "me", "kohta", "kuni", "nimega", "teemal",
    ]
    private static let questionWords: Set<String> = [
        "is", "are", "was", "were", "do", "does", "did", "can", "could", "will", "would", "should", "has", "have", "exactly",
        "on", "oli", "saab", "kas",
    ]

    // MARK: Schedules

    private static let timeOpeners: Set<String> = [
        "every", "each", "daily", "hourly", "in", "at", "on", "today", "tonight", "tomorrow", "next", "this", "day", "weekdays", "weekends",
        "iga", "igal", "igapäev", "igapäevaselt", "täna", "homme", "ülehomme", "kell", "kella", "järgmisel", "järgmine", "sel", "tunni", "poole",
        "tööpäeviti", "tööpäeval", "nädalavahetuseti", "nädalavahetusel", "hommikuti", "õhtuti", "noon",
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
        "sundays", "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays",
        "pühapäeval", "esmaspäeval", "teisipäeval", "kolmapäeval", "neljapäeval", "reedel", "laupäeval",
        "pühapäeviti", "esmaspäeviti", "teisipäeviti", "kolmapäeviti", "neljapäeviti", "reedeti", "laupäeviti",
    ]
    /// How an Estonian delay may begin: "kahe tunni pärast".
    private static let numberWords: Set<String> = [
        "kahe", "kolme", "nelja", "viie", "kuue", "seitsme", "kümne", "viieteistkümne", "kahekümne", "kolmekümne", "neljakümne",
    ]

    private struct Timed {
        var when: SpokenTime.When
        var rest: LaterWords
        var isLeading: Bool
    }

    private static func mayOpenTime(_ key: String) -> Bool {
        timeOpeners.contains(key) || key.first?.isNumber == true || numberWords.contains(key)
    }

    private static func schedule(_ words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterCommand? {
        // Its time is when the reminder is due or the event is on.
        guard words.count >= 3, !CalendarCommand.isAddition(words.text(from: 0)),
              let timed = leadingTime(words, now: now, calendar: calendar) ?? trailingTime(words, now: now, calendar: calendar)
        else { return nil }
        let start = skipFillers(timed.rest, from: 0)
        let rest = start == 0 ? timed.rest : LaterWords(timed.rest.text(from: start))
        guard let verb = rest.keys.first, verbs.contains(verb), !rest.has(["do", "i"], at: 0), !rest.has(["do", "you"], at: 0) else { return nil }
        let isAboutCalendar = rest.keys.contains(where: calendarWords.contains)
        if isAboutCalendar, planners.contains(verb), !(verb == "start" && !timed.isLeading) { return nil }
        if !timed.isLeading {
            guard !neverTimedLast.contains(verb), !onlyPlanners.contains(verb), !rest.text.contains(where: { "\"“”„:".contains($0) }),
                  !rest.keys.contains(where: clauseWords.contains) else { return nil }
            if case .once = timed.when {
                guard !taskRunning, rest.count >= 2, !isAboutCalendar || ["join", "start", "liitu", "alusta"].contains(verb) else { return nil }
                guard timedVerbs.contains(verb) || (isDelay(timed.when) && delayedVerbs.contains(verb)) else { return nil }
                // "Send Anna a message in 20 minutes": with a person right after "send", the time may be what is said.
                if ["send", "saada"].contains(verb), !sendable.contains(rest.keys[1]) { return nil }
            }
        }
        return .schedule(request: rest.text(from: 0), when: timed.when, estonian: isEstonian(words))
    }

    private static let sendable: Set<String> = [
        "the", "my", "this", "it", "a", "an", "our", "see", "seda", "selle", "minu", "mu", "meie", "aruanne", "aruande",
        "kiri", "kirja", "mustand",
    ]

    /// "In 20 minutes" counts from now, which has seconds; a time of day has none.
    private static func isDelay(_ when: SpokenTime.When) -> Bool {
        guard case .once(let date, _) = when else { return false }
        return date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) != 0
    }

    /// The hour for a day without one: "every Friday, do my weekly report". Said back like any other time.
    private static let usualHour = " at 9:00 am"

    /// A time at the start. The day alone is enough there: "tomorrow open Mail".
    private static func leadingTime(_ words: LaterWords, now: Date, calendar: Calendar) -> Timed? {
        guard let first = words.keys.first, mayOpenTime(first) else { return nil }
        // The longest time at the start. It is read on its own, so the words after it can't confuse it.
        for count in stride(from: min(words.count, 12), through: 1, by: -1) {
            guard let match = SpokenTime.find(in: words.text(0..<count), now: now, calendar: calendar), match.rest.isEmpty else { continue }
            if case .once(_, timed: false) = match.when { break }
            return Timed(when: match.when, rest: LaterWords(words.text(from: count)), isLeading: true)
        }
        for count in stride(from: min(words.count, 8), through: 1, by: -1) where !["today", "täna"].contains(words.keys[count - 1]) {
            guard let match = SpokenTime.find(in: words.text(0..<count) + usualHour, now: now, calendar: calendar), match.rest.isEmpty else { continue }
            // Without an hour, only an instruction right after it counts: "Friday report" is a name.
            let rest = LaterWords(words.text(from: count))
            guard rest.count == 0 || verbs.contains(rest.keys[skipFillers(rest, from: 0)]) else { return nil }
            return Timed(when: match.when, rest: rest, isLeading: true)
        }
        return nil
    }

    /// A time at the end. A bare day there mostly belongs to what is asked ("open the report from Friday"), so it needs an
    /// hour, or "every".
    private static func trailingTime(_ words: LaterWords, now: Date, calendar: Calendar) -> Timed? {
        for start in max(1, words.count - 12)..<words.count where mayOpenTime(words.keys[start]) {
            let tail = words.text(from: start)
            if let match = SpokenTime.find(in: tail, now: now, calendar: calendar), match.rest.isEmpty {
                if case .once(_, timed: false) = match.when { return nil }
                return Timed(when: match.when, rest: LaterWords(words.text(0..<start)), isLeading: false)
            }
            if let match = SpokenTime.find(in: tail + usualHour, now: now, calendar: calendar), match.rest.isEmpty, case .every = match.when {
                return Timed(when: match.when, rest: LaterWords(words.text(0..<start)), isLeading: false)
            }
        }
        return nil
    }

    // MARK: Watches

    private static let whenWords: Set<String> = ["when", "once", "as", "kui", "niipea"]

    private static let noticeLeads: [(words: [String], mayAsk: Bool)] = [
        (["tell", "me"], true), (["let", "me", "know"], false), (["notify", "me"], false), (["alert", "me"], false),
        (["ping", "me"], false), (["warn", "me"], false), (["remind", "me"], true), (["give", "me", "a", "shout"], false),
        (["anna", "teada"], false), (["anna", "mulle", "teada"], false), (["anna", "märku"], false), (["anna", "mulle", "märku"], false),
        (["ütle"], false), (["ütle", "mulle"], false), (["teavita"], false), (["teavita", "mind"], false), (["teata"], false),
        (["teata", "mulle"], false), (["hoiata"], false), (["hoiata", "mind"], false),
    ]
    private static let connectors: [[String]] = [
        ["as", "soon", "as"], ["niipea", "kui"], ["siis", "kui"], ["when"], ["once"], ["if"], ["kui"],
    ]

    /// "Tell me when", "anna teada, kui": how many words, and whether it may be a question ("tell me when the shop opens").
    private static func noticeLead(_ words: LaterWords) -> (count: Int, mayAsk: Bool, isIf: Bool)? {
        for lead in noticeLeads where words.has(lead.words, at: 0) {
            let index = lead.words.count
            for connector in connectors where words.has(connector, at: index) {
                return (index + connector.count, lead.mayAsk, connector == ["if"])
            }
        }
        return nil
    }

    private static func watch(_ words: LaterWords, taskRunning: Bool) -> LaterCommand? {
        let estonian = isEstonian(words)
        if let lead = noticeLead(words) {
            let (condition, followUp) = split(words, from: lead.count)
            guard isWaitable(condition, mayAsk: lead.mayAsk, isIf: lead.isIf) else { return nil }
            return .watch(WatchRequest(condition: condition.text(from: 0), followUp: followUp, estonian: estonian))
        }
        // From here on it is an instruction with a "when" in it, which during a task is about that task.
        guard !taskRunning, let first = words.keys.first else { return nil }
        let joints = connectors.filter { $0 != ["if"] && $0 != ["siis", "kui"] }
        for opener in joints where words.has(opener, at: 0) {
            guard words.count > opener.count, !questionWords.contains(words.keys[opener.count]), !words.text.hasSuffix("?") else { return nil }
            let (condition, followUp) = split(words, from: opener.count)
            guard let followUp, isWaitable(condition, mayAsk: false, isIf: false), !isAboutPage(condition) else { return nil }
            return .watch(WatchRequest(condition: condition.text(from: 0), followUp: followUp, estonian: estonian))
        }
        // "Open the log when the build is done"
        guard timedVerbs.contains(first), !words.text.contains(where: { "\"“”„:".contains($0) }) else { return nil }
        for index in 2..<max(2, words.count - 1) {
            for joint in joints where words.has(joint, at: index) {
                let condition = LaterWords(words.text(from: index + joint.count))
                let request = LaterWords(words.text(0..<index))
                guard isWaitable(condition, mayAsk: false, isIf: false), !isAboutPage(condition),
                      !request.keys.contains(where: clauseWords.contains) else { return nil }
                return .watch(WatchRequest(condition: condition.text(from: 0), followUp: request.text(from: 0), estonian: estonian))
            }
        }
        return nil
    }

    /// What is waited for, and what to do then: "the build is done, open the log", also without the comma speech leaves out.
    /// "When it's done, tell me" has an empty follow-up: the watch itself tells.
    private static func split(_ words: LaterWords, from start: Int) -> (condition: LaterWords, followUp: String?) {
        for index in start + 1..<max(start + 1, words.count) {
            let previous = words.keys[index - 1]
            let isJoined = words.pauses[index - 1] || ["and", "then", "ja", "siis", "ning"].contains(words.keys[index])
            guard isJoined || endings.contains(previous) else { continue }
            let verb = skipFillers(words, from: index)
            if notices.contains(where: { words.has($0, at: verb) && verb + $0.count == words.count }) { return (LaterWords(words.text(start..<index)), "") }
            guard verbs.contains(words.keys[verb]), isJoined || !endings.contains(words.keys[verb]) else { continue }
            return (LaterWords(words.text(start..<index)), words.text(from: verb))
        }
        return (LaterWords(words.text(from: start)), nil)
    }

    private static let notices: [[String]] = [
        ["tell", "me"], ["let", "me", "know"], ["notify", "me"], ["anna", "teada"], ["anna", "mulle", "teada"], ["ütle"], ["ütle", "mulle"], ["teavita", "mind"],
    ]

    /// Words that say something came to its end or showed up: a condition needs one.
    private static let endings: Set<String> = [
        "done", "ready", "finished", "finishes", "finish", "complete", "completes", "completed", "over", "fails", "fail", "failed", "succeeds",
        "succeed", "passes", "pass", "passed", "replies", "replied", "reply", "answers", "answered", "responds", "responded", "crashes",
        "rendered", "exported", "uploaded", "downloaded", "installed", "built", "deployed", "merged", "approved", "published", "processed",
        "delivered", "available", "online", "live", "green", "red", "stops", "stopped", "loaded",
        "valmis", "lõpetab", "lõpetas", "lõpetanud", "lõppeb", "lõppes", "lõppenud", "läbi", "vastab", "vastas", "vastanud", "ebaõnnestub",
        "ebaõnnestus", "õnnestub", "õnnestus", "laetud", "laaditud", "avaldatud", "kinnitatud", "valmib", "eksporditud", "installitud",
        "paigaldatud", "renderdatud", "ehitatud", "roheline", "peatub", "peatus", "kohal",
    ]
    /// These may ask for a time instead ("tell me when the shop opens"), so with "tell me when" they need something that
    /// happens on a screen.
    private static let beginnings: Set<String> = [
        "ends", "end", "ended", "starts", "start", "started", "begins", "begin", "opens", "opened", "closes", "closed", "arrives", "arrive",
        "arrived", "lands", "appears", "appear", "appeared", "comes", "come", "changes", "changed", "updates", "shows", "pops", "drops", "rises",
        "reaches", "hits", "exceeds", "turns", "goes", "joins", "writes", "loads",
        "algab", "avaneb", "sulgub", "saabub", "saabus", "saabunud", "ilmub", "ilmus", "tuleb", "tuli", "muutub", "muutus", "jõuab", "kirjutab", "kirjutas",
    ]
    private static let onScreen: Set<String> = [
        "email", "emails", "mail", "message", "messages", "reply", "response", "answer", "file", "files", "download", "upload", "notification", "price",
        "status", "render", "export", "build", "deploy", "stream", "comment", "page", "number", "counter", "progress",
        "kiri", "kirja", "sõnum", "sõnumi", "vastus", "vastuse", "fail", "faili", "teade", "teate", "hind",
    ]
    /// Whose doing it is: the user's own ("when you're done", "when I say so") can't be seen coming.
    private static let people: Set<String> = [
        "i", "i'm", "i've", "you", "you're", "you've", "we", "we're", "to", "ma", "mina", "sa", "sina", "me", "meie", "te", "teie", "oled",
        "olen", "oleme", "saad",
    ]
    /// "Kui palju", "kui kaua": how much, how long.
    private static let amounts: Set<String> = [
        "palju", "kaua", "suur", "suure", "suured", "vana", "kiire", "kiiresti", "kaugel", "kaugele", "tihti", "sageli", "mitu", "hea", "hästi",
        "pikk", "kõrge", "kõrgel", "raske", "kallis", "kallid", "much", "many", "long", "far",
    ]
    /// A page or a dialog is there in seconds, and what follows is one task the Brain does in one go.
    private static let pages: Set<String> = [
        "page", "site", "website", "window", "app", "dialog", "menu", "popup", "pop-up", "tab", "form", "leht", "aken", "rakendus", "dialoog", "menüü",
    ]

    private static func isAboutPage(_ condition: LaterWords) -> Bool { condition.keys.contains(where: pages.contains) }

    private static func isWaitable(_ condition: LaterWords, mayAsk: Bool, isIf: Bool) -> Bool {
        guard (2...16).contains(condition.count), let first = condition.keys.first, !amounts.contains(first), !questionWords.contains(first) else { return false }
        // "When I get a reply": nobody does it, it comes.
        if ["get", "gets", "receive", "saan", "saame"].contains(condition.keys[1]) || first == "saan" {
            return condition.keys.contains(where: onScreen.contains)
        }
        guard !people.contains(first) else { return false }
        let later = condition.keys.dropFirst()
        if later.contains(where: endings.contains) {
            // "Let me know if it's ready" asks how it is now; "if it fails" waits.
            return !isIf || !condition.keys.contains(where: { ["is", "are", "it's", "on"].contains($0) })
        }
        guard later.contains(where: beginnings.contains) else { return false }
        return !mayAsk || condition.keys.contains(where: onScreen.contains)
    }

    // MARK: Lists and cancelling

    private static func manage(_ words: LaterWords, book: LaterBook, taskRunning: Bool, calendar: Calendar) -> LaterCommand? {
        guard let first = words.keys.first else { return nil }
        if lists.contains(words.keys.joined(separator: " ")) { return .list(estonian: isEstonian(words)) }
        guard cancels.contains(first) || starts.contains(first) else { return nil }
        let estonian = isEstonian(words)
        let rest = words.keys.dropFirst().filter { !skipped.contains($0) }
        if (rest.count == 1 && ["schedules", "ajastused", "ajakavad"].contains(rest[0])) || rest == ["everything", "scheduled"] || rest == ["scheduled", "tasks"] {
            let turnsOff = words.keys.contains { ["off", "välja"].contains($0) }
            return .turnAll(on: starts.contains(first) || (["turn", "lülita"].contains(first) && !turnsOff), estonian: estonian)
        }
        guard cancels.contains(first), !["turn", "lülita"].contains(first), let subject = rest.first else { return nil }
        if ["watching", "watch", "watches", "jälgimine", "jälgimist", "jälgimised", "jälgi"].contains(subject) {
            let named = rest.dropFirst().filter { $0 != "for" }
            if named.isEmpty { return .stopWatching(estonian: estonian) }
            let fitting = book.watches.filter { watch in named.allSatisfy(names(of: watch).contains) }
            return fitting.isEmpty ? nil : .cancel(schedules: [], watches: fitting.map(\.id), estonian: estonian)
        }
        // Only what is scheduled can be cancelled here: "cancel the order" is a task.
        let named = rest.filter { !["schedule", "scheduled", "ajastus", "ajastatud"].contains($0) }
        guard !named.isEmpty else { return nil }
        let saysSchedule = named.count < rest.count
        // "Cancel the meeting" is the meeting, whatever is scheduled about it.
        guard saysSchedule || !named.contains(where: calendarWords.contains) else { return nil }
        let fitting = book.schedules.filter { schedule in
            let request = Set(LaterWords(schedule.request).keys), times = times(of: schedule, calendar: calendar)
            guard named.allSatisfy({ request.contains($0) || times.contains($0) }) else { return false }
            // "Stop the music" is the music that plays, also with "stop the music in half an hour" scheduled: such a verb
            // needs a word that only the schedule goes by, and so does every verb while a task runs.
            return saysSchedule || (clearCancels.contains(first) && !taskRunning)
                || named.contains { times.contains($0) && (!request.contains($0) || cadences.contains($0)) }
        }
        switch fitting.count {
        case 0: return nil
        case 1: return .cancel(schedules: fitting.map(\.id), watches: [], estonian: estonian)
        default: return .whichOne(fitting.map(\.id), estonian: estonian)
        }
    }

    private static let skipped: Set<String> = [
        "the", "my", "all", "of", "every", "off", "on", "kõik", "minu", "mu", "enam", "välja", "sisse",
    ]
    private static let lists: Set<String> = [
        "what's scheduled", "whats scheduled", "what is scheduled", "what do you have scheduled", "what have you scheduled", "what have you got scheduled",
        "what's scheduled now", "list schedules", "list my schedules", "list all schedules", "list the schedules", "show schedules", "show my schedules",
        "show me my schedules", "show all schedules", "show the schedules", "what are my schedules", "what schedules do i have", "which schedules do i have",
        "what are you watching", "what are you watching for", "what are you waiting for", "list watches", "show watches",
        "mis on ajastatud", "mida oled ajastanud", "mis sul ajastatud on", "näita ajastusi", "loetle ajastused", "mis ajastused mul on",
        "mida sa jälgid", "mida jälgid", "mida sa ootad",
    ]
    private static let cancels: Set<String> = [
        "cancel", "stop", "delete", "remove", "forget", "drop", "pause", "turn", "disable", "tühista", "peata", "lõpeta", "kustuta", "eemalda", "unusta",
        "lülita", "ära",
    ]
    /// Of those, the ones that hardly mean anything but calling it off.
    private static let clearCancels: Set<String> = ["cancel", "tühista"]
    private static let cadences: Set<String> = [
        "hourly", "daily", "weekday", "weekly", "monthly", "igapäevane", "igapäevase", "tööpäeva", "iganädalane", "iganädalase", "igakuine", "igakuise",
    ]
    private static let starts: Set<String> = ["start", "resume", "enable", "käivita", "jätka"]

    /// What a schedule may be called by besides its own words: its days, its time and how often.
    private static func times(of schedule: Schedule, calendar: Calendar) -> Set<String> {
        var names: Set<String> = []
        func add(day: Int) {
            guard (1...7).contains(day) else { return }
            let english = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"][day - 1]
            let estonian = ["pühapäev", "esmaspäev", "teisipäev", "kolmapäev", "neljapäev", "reede", "laupäev"][day - 1]
            names.formUnion([english, english + "s", english + "'s", estonian, estonian + "ne", estonian + "ane", estonian + "ase", estonian + "se"])
        }
        func add(hour: Int, minute: Int) {
            let twelve = hour % 12 == 0 ? 12 : hour % 12
            names.formUnion(minute == 0 ? ["\(hour)", "\(twelve)", "\(twelve)\(hour < 12 ? "am" : "pm")", "\(hour):00"]
                : ["\(hour):" + (minute < 10 ? "0" : "") + "\(minute)"])
            names.formUnion([hour < 12 ? "morning" : hour < 18 ? "afternoon" : "evening", hour < 12 ? "hommikune" : hour < 18 ? "pärastlõunane" : "õhtune"])
        }
        switch schedule.when {
        case .every(.daily(let hour, let minute)):
            names.formUnion(["daily", "igapäevane", "igapäevase"])
            add(hour: hour, minute: minute)
        case .every(.weekly(let days, let hour, let minute)):
            if days == Recurrence.weekdays {
                names.formUnion(["weekday", "tööpäeva"])
            } else {
                names.formUnion(["weekly", "iganädalane", "iganädalase"])
                days.forEach(add(day:))
            }
            add(hour: hour, minute: minute)
        case .every(.monthly(_, let hour, let minute)):
            names.formUnion(["monthly", "igakuine", "igakuise"])
            add(hour: hour, minute: minute)
        case .every(.interval):
            names.insert("hourly")
        case .clock(let wall):
            if let date = wall.date(in: calendar) { add(day: calendar.component(.weekday, from: date)) }
            add(hour: wall.hour, minute: wall.minute)
        case .moment:
            break
        }
        return names
    }

    private static func names(of watch: Watch) -> Set<String> {
        var names = Set(LaterWords(watch.condition).keys)
        switch watch.place {
        case .window(let app, _, _, _): names.formUnion(LaterWords(app).keys)
        case .downloads: names.formUnion(["downloads", "allalaadimised"])
        }
        return names
    }

    // MARK: Language

    private static let estonianWords: Set<String> = [
        "iga", "igal", "kell", "kella", "homme", "täna", "pärast", "kui", "teada", "mis", "mida", "ja", "tee", "ava", "saada", "pane", "tühista", "peata",
        "lõpeta", "kustuta", "käivita", "näita", "loetle", "kõik", "reedel", "sulge", "kontrolli", "vaata", "lülita", "igapäev", "tunni", "minuti",
    ]

    static func isEstonian(_ words: LaterWords) -> Bool {
        words.text.contains(where: { "õäöüÕÄÖÜ".contains($0) }) || words.keys.contains(where: estonianWords.contains)
    }
}
