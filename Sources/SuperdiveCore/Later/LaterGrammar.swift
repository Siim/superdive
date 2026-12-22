import Foundation

/// What the user asked for, when it is about later.
public enum LaterCommand: Sendable, Equatable {
    case schedule(request: String, when: SpokenTime.When, estonian: Bool)
    /// "Do this every morning at nine", "tee sama homme": the user's last task, whose words the session knows. `more`: what
    /// else they said to do then ("and send it to Anna").
    case again(more: String?, when: SpokenTime.When, estonian: Bool)
    /// "Do the same for Anna every Friday": those words mean nothing by then, and the last task isn't quite what was asked.
    case unclear(estonian: Bool)
    case watch(WatchRequest)
    /// "Tell me when it's done" while a task of Superdive's own runs: it is about that task, and no window is watched.
    case tellOfTask(reminder: String?, estonian: Bool)
    /// "What's scheduled", "what are you watching".
    case list(estonian: Bool)
    case cancel(schedules: [Schedule.ID], watches: [Watch.ID], estonian: Bool)
    /// Several fit what the user wants cancelled: say which.
    case whichOne([Schedule.ID], estonian: Bool)
    /// "Stop all schedules": off, not deleted. "Start all schedules" turns them on again.
    case turnAll(on: Bool, estonian: Bool)
    case stopWatching(estonian: Bool)

    /// Said in Estonian: the answer is too.
    public var isEstonian: Bool {
        switch self {
        case .watch(let request): request.estonian
        case .schedule(_, _, let estonian), .again(_, _, let estonian), .unclear(let estonian), .tellOfTask(_, let estonian), .list(let estonian),
             .cancel(_, _, let estonian), .whichOne(_, let estonian), .turnAll(_, let estonian), .stopWatching(let estonian): estonian
        }
    }
}

/// "Tell me when the export finishes", "when the build is done, open the log".
public struct WatchRequest: Sendable, Equatable {
    public var condition: String
    public var followUp: String?
    /// What to remind the user of then: told, never done. "Remind me when the build is done to email Anna".
    public var reminder: String?
    public var estonian: Bool

    public init(condition: String, followUp: String? = nil, reminder: String? = nil, estonian: Bool = false) {
        self.condition = condition
        self.followUp = followUp.flatMap { $0.isEmpty ? nil : $0 }
        self.reminder = reminder.flatMap { $0.isEmpty ? nil : $0 }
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
    /// A comma, a full stop or another pause stands right after the word.
    private(set) var pauses: [Bool] = []
    /// A sentence ends with the word, and another one follows.
    private(set) var stops: [Bool] = []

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
                stops.append(false)
                // "Mrs. Smith" and "9 a.m. Then" are one sentence, or can't be told from one.
                if raw.last.map({ ".!?".contains($0) }) == true, key.count > 1, key.first?.isLetter == true, !Self.abbreviations.contains(key), !key.contains("."),
                   text[end...].first(where: { !$0.isWhitespace })?.isUppercase == true {
                    (pauses[pauses.count - 1], stops[stops.count - 1]) = (true, true)
                }
            }
            index = end
        }
    }

    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "st", "jr", "sr", "no", "nr", "vs", "etc", "inc", "ltd", "dept", "approx", "jne", "tel", "lk", "hr"]

    var count: Int { keys.count }

    /// The user's own text of these words, without the punctuation at its ends.
    func text(_ range: Range<Int>, dropping: Set<String> = []) -> String {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count else { return "" }
        let words = dropping.isEmpty ? String(text[ranges[range.lowerBound].lowerBound..<ranges[range.upperBound - 1].upperBound])
            : range.filter { !dropping.contains(keys[$0]) }.map { String(text[ranges[$0]]) }.joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t.,;:!?–—-"))
    }

    func text(from index: Int) -> String { index < count ? text(index..<count) : "" }

    /// Written with a capital inside a sentence: "Anna and Mark".
    func isName(_ index: Int) -> Bool { index > 0 && !stops[index - 1] && text[ranges[index].lowerBound].isUppercase }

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
            ?? watch(words, taskRunning: taskRunning, now: now, calendar: calendar)
            ?? again(words, taskRunning: taskRunning, now: now, calendar: calendar)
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

    /// `dropsTo`: "to" goes too ("I'd like you | to"). After what is waited for it says what for ("ready to install").
    private static func skipFillers(_ words: LaterWords, from index: Int, dropsTo: Bool = true) -> Int {
        var index = index
        var moved = true
        while moved {
            moved = false
            for filler in fillers where words.has(filler, at: index) && index + filler.count < words.count && (dropsTo || filler != ["to"]) {
                index += filler.count
                moved = true
                break
            }
        }
        return index
    }

    /// Verbs an instruction may start with.
    static let verbs = englishVerbs.union(estonianVerbs)
    private static let englishVerbs = Set("""
        do open launch start run play pause stop close quit restart relaunch refresh reload check read summarize summarise show \
        send write draft reply respond answer email mail message text post publish share upload download export import save print \
        copy paste move rename sort organize organise clean tidy clear empty delete remove archive back sync update upgrade \
        install turn switch set mute unmute lock lower raise make create prepare generate build compile test deploy push pull \
        commit fetch merge go click press type tap scroll find search look get give tell ask call join leave record take fill \
        submit log sign book order buy pay review compare translate count list track compute calculate collect gather put add \
        bring hide minimize maximize arrange enable disable connect disconnect finish continue resume analyze analyse visit \
        browse change edit format attach forward mark scan listen use skip schedule plan invite cancel shut eject dim
        """.split(separator: " ").map(String.init))
    private static let estonianVerbs = Set("""
        tee ava käivita alusta jooksuta mängi peata lõpeta sulge pane taaskäivita värskenda kontrolli vaata loe näita saada \
        kirjuta vasta postita avalda jaga laadi ekspordi impordi salvesta prindi trüki kopeeri kleebi liiguta nimeta sorteeri \
        korrasta puhasta tühjenda kustuta eemalda arhiveeri varunda sünkrooni uuenda paigalda lülita keera vaigista lukusta loo \
        koosta valmista genereeri ehita testi mine klõpsa kliki vajuta puuduta otsi leia võta anna ütle küsi helista liitu lahku täida \
        logi telli osta maksa võrdle tõlgi loetle arvuta kogu lisa too peida jätka analüüsi külasta muuda vorminda edasta märgi \
        skaneeri kuula planeeri broneeri kutsu tühista
        """.split(separator: " ").map(String.init))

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
    /// These make or remove other things too: "create the meeting notes".
    private static let makers: Set<String> = ["create", "make", "delete", "remove", "find", "loo", "tee", "kustuta", "eemalda", "kirjuta"]
    /// What may come before a time that says when to do it: "open Mail tomorrow at 8". Other verbs' times mostly belong to
    /// what they are about: "tell Anna I'm there in 20 minutes", "find a train tomorrow at 8".
    private static let timedVerbs: Set<String> = [
        "do", "open", "launch", "start", "run", "play", "pause", "stop", "close", "quit", "restart", "relaunch", "refresh", "reload",
        "turn", "switch", "mute", "unmute", "lock", "join", "download", "upload", "export", "back", "empty", "send", "print", "save",
        "sync", "update", "publish", "archive", "put", "generate", "build", "deploy", "push", "resume", "hide", "clean", "press", "click", "tap",
        "shut", "eject", "dim", "vajuta", "kliki", "klõpsa", "puuduta",
        "tee", "ava", "käivita", "alusta", "sulge", "mängi", "peata", "pane", "lülita", "keera", "vaigista", "lukusta", "taaskäivita",
        "lõpeta", "värskenda", "laadi", "ekspordi", "salvesta", "prindi", "saada", "uuenda", "sünkrooni", "tühjenda", "varunda", "liitu", "avalda",
    ]
    private static let clickVerbs: Set<String> = ["click", "tap", "press", "vajuta", "kliki", "klõpsa", "puuduta"]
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
        "subject", "inviting", "asking", "telling", "confirming", "reminding", "letting", "thanking", "explaining", "informing", "offering", "suggesting",
        "proposing", "wishing", "requesting", "announcing", "mentioning", "regarding", "starts", "begins", "moved",
        "et", "kus", "mis", "mida", "mille", "kelle", "keda", "saatis", "jagas", "kirjutas", "ütles", "andis", "tegi", "sain", "kes", "kas", "oli", "olen", "oleme", "tulen", "tuleme", "tuleb", "ma", "kohta", "kuni", "nimega", "teemal", "milles", "millega",
    ]
    /// "The link Anna sent me", and not "the shared folder".
    private static let past: Set<String> = ["sent", "shared", "wrote", "said", "told", "gave", "got", "made", "saved", "received", "mentioned", "posted", "left"]
    private static let questionWords: Set<String> = [
        "is", "are", "was", "were", "do", "does", "did", "can", "could", "will", "would", "should", "has", "have", "exactly",
        "on", "oli", "saab", "kas",
    ]

    // MARK: Schedules

    private static let timeOpeners: Set<String> = SpokenTime.englishMonths.union([
        "every", "each", "daily", "everyday", "hourly", "in", "at", "on", "today", "tonight", "tomorrow", "next", "this", "day", "weekday", "weekdays", "workday", "workdays", "weekends",
        "half", "quarter", "mornings", "afternoons", "evenings", "nights",
        "iga", "igal", "igapäev", "igapäevaselt", "täna", "homme", "ülehomme", "kell", "kella", "kl", "järgmisel", "järgmine", "järgmise", "ülejärgmisel", "sel", "see",
        "tunni", "poole", "pool", "veerand", "kolmveerand", "keskööl",
        "tööpäeviti", "tööpäeval", "tööpäeva", "tööpäevadel", "argipäeviti", "argipäeval", "argipäeva", "argipäevadel", "nädalavahetuseti", "nädalavahetusel", "hommikuti", "õhtuti", "öösiti", "hommikul", "lõunal", "pärastlõunal", "õhtul", "öösel", "noon", "midnight",
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
        "sundays", "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays",
        "pühapäeval", "esmaspäeval", "teisipäeval", "kolmapäeval", "neljapäeval", "reedel", "laupäeval",
        "pühapäeviti", "esmaspäeviti", "teisipäeviti", "kolmapäeviti", "neljapäeviti", "reedeti", "laupäeviti",
        "pühapäeva", "esmaspäeva", "teisipäeva", "kolmapäeva", "neljapäeva", "reede", "laupäeva",
    ])

    private struct Timed {
        /// Nil for "today" alone, which needs its hour: nine o'clock may be over.
        var when: SpokenTime.When?
        /// The words that said it.
        var said: String
        var rest: LaterWords
    }

    private static func mayOpenTime(_ words: LaterWords, at index: Int) -> Bool {
        let key = words.keys[index]
        if timeOpeners.contains(key) || key.first?.isNumber == true { return true }
        // "The day after tomorrow", "the 5th of January"
        return key == "the" && index + 1 < words.count && (words.keys[index + 1] == "day" || words.keys[index + 1].first?.isNumber == true)
    }

    /// "Kahe nädala pärast" and "an hour from now" may begin with any number.
    private static func hasDelay(_ words: LaterWords) -> Bool {
        words.keys.contains("pärast") || zip(words.keys, words.keys.dropFirst()).contains { $0 == "from" && $1 == "now" }
    }

    private static func schedule(_ words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterCommand? {
        // In an addition the time is when the reminder is due or the event is on. And in a sentence that is another command
        // from its first word to its last there is none: "put the volume at 20".
        let text = words.text(from: 0)
        guard words.count >= 3, !CalendarCommand.isAddition(text) else { return nil }
        if let words = withItsTimeInFront(words, taskRunning: taskRunning, now: now, calendar: calendar) { return schedule(words, taskRunning: taskRunning, now: now, calendar: calendar) }
        let leading = leadingTime(words, now: now, calendar: calendar)
        guard var timed = leading ?? trailingTime(words, now: now, calendar: calendar), !MacCommand.isWhole(text) else { return nil }
        let start = skipFillers(timed.rest, from: 0)
        if start > 0 { timed.rest = LaterWords(timed.rest.text(from: start)) }
        guard let verb = timed.rest.keys.first, verbs.contains(verb), !notToDo.contains(where: { timed.rest.has($0, at: 0) }) else { return nil }
        // "Tap every day", "vajuta tuleta meelde tunni pärast", "kliki koosolekule kell üheksa": the time is in what is clicked.
        // Said first, it is when to click: "homme kell üheksa kliki koosolekule".
        if clickVerbs.contains(verb), timed.rest.count == 1
            || leading == nil && (SpokenTime.remindButtons.contains(timed.rest.keys[1]) || timed.rest.keys.last.map(SpokenTime.appointments.contains) == true) { return nil }
        let isLeading = leading != nil
        if case .every(let recurrence) = timed.when, hasALimit(timed.rest, on: recurrence) { return nil }
        if isLeading {
            guard !hasAnotherTime(timed.rest, now: now, calendar: calendar), let whole = withItsEnd(timed, now: now, calendar: calendar) else { return nil }
            timed = whole
        } else {
            guard saysWhenToDo(timed, taskRunning: taskRunning) else { return nil }
            if case .every = timed.when, isAboutStopping(timed.rest) { return nil }
        }
        if case .every(let recurrence) = timed.when, hasALimit(timed.rest, on: recurrence) { return nil }
        guard let when = timed.when, !isForCalendar(timed.rest, isLeading: isLeading), !(isLeading && isAPlan(timed.rest, when: when)) else { return nil }
        // "Every morning at nine I want you to | do this", "every Friday do the same | and send it to Anna"
        if pointsBack(timed.rest.keys) { return .again(more: nil, when: when, estonian: isEstonian(words)) }
        if let more = afterPointingBack(timed.rest) { return .again(more: more, when: when, estonian: isEstonian(words)) }
        if variesWhatWasDone(timed.rest) { return .unclear(estonian: isEstonian(words)) }
        return .schedule(request: timed.rest.text(from: 0), when: when, estonian: isEstonian(words))
    }

    // MARK: What was done before

    /// "Do this | every morning at nine", "in an hour | do it again", "tee | homme kell üheksa | seda": a time, and around it
    /// nothing but words that point back.
    private static func again(_ words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterCommand? {
        // "Do this every morning at nine from now on"
        if let index = words.keys.indices.first(where: { words.has(["from", "now", "on"], at: $0) }), words.count > 5 {
            return again(LaterWords([words.text(0..<index), words.text(from: index + 3)].joined(separator: " ")), taskRunning: taskRunning, now: now, calendar: calendar)
        }
        if let command = wholeAgain(words, taskRunning: taskRunning, now: now, calendar: calendar) { return command }
        // "Do the same thing every Friday | and send it to Anna". "… | and at five" is another time.
        guard let first = words.keys.first, repeating.contains(first), let joint = words.keys.indices.dropFirst(2).first(where: { joiners.contains(words.keys[$0]) }),
              case let more = LaterWords(words.text(from: joint)), verbs.contains(more.keys[skipFillers(more, from: 0)]), !SpokenTime.saysMore(more.keys),
              case .again(_, let when, let estonian)? = wholeAgain(LaterWords(words.text(0..<joint)), taskRunning: taskRunning, now: now, calendar: calendar) else { return nil }
        return .again(more: more.text(from: 0), when: when, estonian: estonian)
    }

    private static func wholeAgain(_ words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterCommand? {
        let keys = words.keys, count = keys.count
        guard (2...16).contains(count), keys.contains(where: { repeating.contains($0) || theSame.contains($0) || $0 == "doing" }), keys.contains(where: { pointers.contains($0) || repeatsByItself.contains($0) || $0 == "what" }) else { return nil }
        // Every word that can't point back is the time's, so there are few places for it.
        let others = keys.indices.filter { !mayPointBack(keys[$0]) }
        let places = (0...min(others.first ?? count - 1, count - 1)).flatMap { start in (max(others.last ?? 0, start) + 1...count).map { start..<$0 } }
        // The longest time first: "do it | this evening at eight".
        for place in places.sorted(by: { $0.count > $1.count }) {
            let around = Array(keys[..<place.lowerBound] + keys[place.upperBound...])
            guard pointsBack(around) else { continue }
            let said = (place.count == 1 && SpokenTime.isWrittenHour(keys[place.lowerBound]) ? "at " : "") + words.text(place)
            var when = SpokenTime.whole(said, now: now, calendar: calendar)
            if case .once(_, timed: false)? = when { when = nil }
            // "The same tomorrow" may ask for tomorrow's weather.
            guard let when = when ?? (around.contains(where: repeating.contains) ? SpokenTime.whole(said + usualHour, now: now, calendar: calendar) : nil) else { continue }
            // "Start it tomorrow at nine" is a correction of what the task fills in; "do it again tomorrow at nine" isn't.
            if case .once = when, taskRunning, place.lowerBound > 0, !keys.contains(where: { repeatsByItself.contains($0) || onceMore.contains($0) || theSame.contains($0) }) { return nil }
            return .again(more: nil, when: when, estonian: isEstonian(words))
        }
        return nil
    }

    /// Whether the words only point at something done before: "do this", "run it again", "do the same thing", "tee seda",
    /// "korda seda". "Do my weekly report" and "tee see korda" say what to do.
    public static func pointsBack(_ request: String) -> Bool { pointsBack(LaterWords(request).keys) }

    private static func pointsBack(_ said: [String]) -> Bool {
        // "Start doing this", "keep doing it"
        let keys = said.count > 2 && ["start", "keep", "begin"].contains(said[0]) && said[1] == "doing" ? ["do"] + said.dropFirst(2) : said
        guard !keys.isEmpty, keys.count <= 9 else { return false }
        // "Ära tee seda" is "don't do it". "Tee see ära" gets it done.
        if let no = keys.firstIndex(of: "ära"), !keys[..<no].contains(where: repeating.contains) { return false }
        let verbs = keys.filter(repeating.contains).count
        guard verbs > 0 else { return theSameAlone.contains(keys.joined(separator: " ")) }
        // "Do what you just did", "… again"
        if keys.contains("what"), keys.last(where: { !onceMore.contains($0) }) == "did", keys.allSatisfy({ onceMore.contains($0) || ["do", "repeat", "exactly", "what", "you", "just", "did"].contains($0) }) { return true }
        guard verbs == 1, keys.allSatisfy(mayPointBack), !keys.contains("what"), !keys.contains("did") else { return false }
        // "One more time", and not "at the same time". "For me", and not "the same for Monday".
        if keys.contains("time"), !keys.contains("more") { return false }
        if let index = keys.firstIndex(of: "for"), index + 1 == keys.count || !["me", "us"].contains(keys[index + 1]) { return false }
        return keys.contains(where: { pointers.contains($0) || repeatsByItself.contains($0) }) || keys.contains("veel") && keys.contains("kord")
    }

    private static func mayPointBack(_ key: String) -> Bool { repeating.contains(key) || pointers.contains(key) || aroundPointers.contains(key) || ["what", "you", "did", "doing", "keep", "begin"].contains(key) }

    /// What comes after words that point back: "do the same | and send it to Anna". "Do this: open Mail and reply to Anna" says
    /// itself what this is.
    private static func afterPointingBack(_ request: LaterWords) -> String? {
        guard let joint = request.keys.indices.dropFirst().first(where: { joiners.contains(request.keys[$0]) }), pointsBack(Array(request.keys[..<joint])) else { return nil }
        let more = LaterWords(request.text(from: joint))
        return verbs.contains(more.keys[skipFillers(more, from: 0)]) ? more.text(from: 0) : nil
    }

    /// "Do the same | for Anna", "do this | with the invoices", "tee sama | Karinile": what was done before, with something else
    /// about it. "Do the same report" and "do this: open Mail" say what to do.
    public static func variesWhatWasDone(_ request: String) -> Bool { variesWhatWasDone(stripFillers(LaterWords(request))) }

    private static func variesWhatWasDone(_ request: LaterWords) -> Bool {
        let keys = request.keys
        guard let first = keys.first, ["do", "repeat", "redo", "rerun", "tee", "teha", "korda", "korrata"].contains(first),
              let pointer = keys.indices.dropFirst().first(where: { !["the", "all", "of", "exactly", "just", "täpselt"].contains(keys[$0]) }),
              pointsAtAThing.contains(keys[pointer]) || theSame.contains(keys[pointer]) else { return false }
        var last = pointer
        while last + 1 < keys.count, !request.pauses[last], onceMore.contains(keys[last + 1]) || ["thing", "things", "one", "asi", "asja", "asju"].contains(keys[last + 1]) { last += 1 }
        guard last + 1 < keys.count else { return false }
        let next = keys[last + 1]
        guard !request.pauses[last] else { return !verbs.contains(next) }
        return ["for", "with", "without", "in", "on", "to", "from", "at", "by", "but", "using", "like", "as", "aga", "kuid", "ilma"].contains(next)
            || estonianVerbs.contains(first) && (["le", "ga", "sse"].contains(where: next.hasSuffix) || ["ka", "teise", "teiste", "järgmise"].contains(next))
    }

    /// The user's last request as one for another time, without the "and" or "please" in front. Nil when it means nothing
    /// without what came before it: "send it to Anna", "do that again". `isContinuation`: it carried on another task, so it
    /// has to say what to do by itself ("and open Notes", and not "only the unread ones").
    public static func repeatable(_ request: String, isContinuation: Bool = false) -> String? {
        let words = stripFillers(LaterWords(request))
        guard let first = words.keys.first, !pointsBack(words.keys), !variesWhatWasDone(words), !isContinuation || verbs.contains(first) else { return nil }
        // "Yes", "the second one", "try again"
        if words.keys.allSatisfy(saidToAQuestion.contains) || words.keys.last == "one" && !verbs.contains(first) { return nil }
        // "Send | it | to Anna", "turn | this | off", "saada | see | Annale", "send | the same | to Mark". "Read | this | page to me"
        // says what it is.
        for index in words.keys.indices.dropFirst().prefix(3) where theSame.contains(words.keys[index]) || index < 3 && pointsAtAThing.contains(words.keys[index]) {
            let isThing = index + 1 < words.count && !words.pauses[index] && theSame.contains(words.keys[index]) && ["thing", "one", "asi", "asja"].contains(words.keys[index + 1])
            let last = isThing ? index + 1 : index
            guard !["it", "them"].contains(words.keys[index]), last + 1 < words.count, !words.pauses[last] else { return nil }
            let next = words.keys[last + 1]
            if afterAName.contains(next) || lastWords.contains(next) || estonianVerbs.contains(first) && ["le", "ga", "sse"].contains(where: next.hasSuffix) { return nil }
        }
        return words.text(from: 0)
    }

    private static let repeating: Set<String> = [
        "do", "repeat", "redo", "run", "rerun", "start", "execute", "perform", "tee", "teha", "korda", "korrata", "käivita", "alusta", "jooksuta",
    ]
    /// These need no "it": "repeat every day at nine".
    private static let repeatsByItself: Set<String> = ["repeat", "redo", "rerun", "korda", "korrata"]
    private static let onceMore: Set<String> = ["again", "uuesti", "jälle", "taas", "veelkord"]
    /// Or about what was just done. Alone they ask for nothing that can be done again.
    private static let saidToAQuestion: Set<String> = [
        "yes", "yeah", "yep", "no", "nope", "ok", "okay", "sure", "please", "again", "try", "continue", "go", "on", "ahead", "keep", "going", "undo", "the", "one", "ones", "first", "second", "third", "last", "other", "both", "more",
        "jah", "jaa", "ei", "uuesti", "proovi", "jätka", "edasi", "esimene", "teine", "kolmas", "viimane", "mõlemad", "see",
    ]
    private static let theSame: Set<String> = ["same", "sama", "samu", "sedasama", "seesama"]
    /// Said without a verb. "Same time tomorrow" is about the time.
    private static let theSameAlone: Set<String> = ["same", "the same", "same thing", "the same thing", "same again", "the same again", "sama", "sama asi", "sama asja", "sedasama"]
    private static let pointers = onceMore.union(theSame).union([
        "this", "that", "it", "these", "those", "them", "so", "last", "previous", "above", "see", "seda", "selle", "sellega", "nii", "need", "neid", "viimast", "viimane", "eelmist", "eelmine",
    ])
    private static let aroundPointers: Set<String> = [
        "the", "thing", "things", "task", "tasks", "one", "stuff", "all", "just", "exactly", "for", "me", "us", "too", "also", "always", "as", "well", "once", "more", "time", "of", "automatically",
        "asja", "asi", "asju", "asjad", "töö", "tööd", "ülesanne", "ülesannet", "automaatselt", "mulle", "meile", "ka", "samuti", "edaspidi", "alati", "nüüdsest", "nüüd", "veel", "üks", "kord", "palun", "please", "täpselt", "kõik", "ära",
    ]
    private static let pointsAtAThing: Set<String> = ["it", "them", "this", "that", "these", "those", "see", "seda", "selle", "need", "neid"]

    /// "Ava homme kell üheksa | Mail", "kontrolli iga tund | postkasti": Estonian puts the time right after the verb as often as
    /// in front, or before the last word of what to do: "lülita tuled | kell kümme | välja". Read as "homme kell üheksa ava
    /// Mail". A bare day needs its hour at the end ("ava homme Mail | kell üheksa"): "ava homme kalender" may be tomorrow's.
    private static func withItsTimeInFront(_ words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterWords? {
        guard words.count > 2, let verb = words.keys.first, estonianVerbs.contains(verb), !neverTimedLast.contains(verb), !onlyPlanners.contains(verb) else { return nil }
        let start = ["mulle", "palun"].contains(words.keys[1]) ? 2 : 1
        guard words.count > start + 1 else { return nil }
        guard mayOpenTime(words, at: start) || hasDelay(words) && SpokenTime.startsADelay(words.keys[start]) else {
            return withItsTimeInFront(ofItsLastWord: words, taskRunning: taskRunning, now: now, calendar: calendar)
        }
        for end in stride(from: min(words.count - 1, start + 8), through: start + 1, by: -1) {
            let said = words.text(start..<end)
            guard let when = SpokenTime.whole(said, now: now, calendar: calendar) ?? SpokenTime.whole(said + usualHour, now: now, calendar: calendar) else { continue }
            switch when {
            // "Lõpeta igal hommikul | Slacki avamine"
            case .every: guard !isAboutStopping(LaterWords(verb + " " + words.text(from: end))) else { return nil }
            case .once:
                guard !taskRunning, timedVerbs.contains(verb) || delayedVerbs.contains(verb) || timedAfterADay.contains(verb) else { return nil }
                // "Ava reede | aruanne kell viis"
                guard !["reede", "päeva", "päev", "juuni", "juuli", "mai"].contains(where: words.keys[end - 1].hasSuffix), let front = SpokenTime.said(said, now: now, calendar: calendar) else { return nil }
                let rest = LaterWords(words.text(from: end))
                let hasItsHour = lastTime(rest, now: now, calendar: calendar).flatMap { SpokenTime.said($0.said, now: now, calendar: calendar) }?.hour == true
                guard front.hour || front.partOfDay || front.isLength || hasItsHour else { return nil }
            }
            // "Kella viie | paiku Mail", "kell viis | või kuus Mail"
            guard !["paiku", "ringis", "kandis", "ajal", "või", "ja", "kuni", "läbi", "järel", "tagant"].contains(words.keys[end]) else { return nil }
            return LaterWords(said + " " + words.text(0..<start) + " " + words.text(from: end))
        }
        return withItsTimeInFront(ofItsLastWord: words, taskRunning: taskRunning, now: now, calendar: calendar)
    }

    /// "Lülita tuled | kell kümme | välja", "saada aruanne | homme kell neli | Karinile": with that word after it, the time can't
    /// be a part of anything.
    private static func withItsTimeInFront(ofItsLastWord words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterWords? {
        guard words.count > 3, let verb = words.keys.first, let last = words.keys.last, lastWords.contains(last) || verb == "saada" && last.count > 3 && last.hasSuffix("le"),
              let timed = lastTime(LaterWords(words.text(0..<words.count - 1)), now: now, calendar: calendar), timed.rest.count > 1, !SpokenTime.saysMore(timed.rest.keys), !belongs(to: timed.rest) else { return nil }
        if case .once(_, let hasAnHour)? = timed.when { guard hasAnHour, !taskRunning, timedVerbs.contains(verb) else { return nil } }
        let request = LaterWords(timed.rest.text(from: 0) + " " + words.text(from: words.count - 1))
        // "Saada link koosolekule | kell kolm | Annale", "saada kiri kohtume | kell neli | Annale"
        if verb == "saada", !Sending.isAll(request) || names(timed.rest, { key in isAnAppointment(key) || ["koosolek", "kohtumi"].contains(where: key.hasPrefix) }) { return nil }
        return LaterWords(timed.said + " " + request.text)
    }
    /// They end what to do: "pane arvuti … magama", "keera heli … maha".
    private static let lastWords: Set<String> = [
        "välja", "sisse", "kinni", "lahti", "maha", "peale", "üles", "alla", "ära", "magama", "käima", "mängima", "põlema", "kustu", "tööle", "seisma", "lukku", "valmis", "vaiksemaks", "valjemaks",
    ]

    /// The time in front with its other half, when that stands at the end: "tomorrow open Mail | at four", "kell neli saada
    /// aruanne | reedel". A whole time there may be what the request is about ("tell Anna that dinner is | at seven", "open the
    /// tasks due | Friday"), and stays in it. When it could as well say when to do it, there are two, and nobody but the user
    /// knows which: "every Thursday at four send the agenda to Karin | on Monday". Nil then.
    private static func withItsEnd(_ timed: Timed, now: Date, calendar: Calendar) -> Timed? {
        guard let end = lastTime(timed.rest, now: now, calendar: calendar) else {
            // "Tomorrow open Mail | in the evening", "kell üheksa ava Netflix | õhtul"
            let count = timed.rest.count, tails = (max(1, count - 3)..<max(1, count)).map { $0..<count }
            // "Homme ava | õhtul | Netflix"
            for place in tails + (count > 2 && isEstonian(timed.rest) ? [1..<2] : []) {
                let part = timed.rest.text(place)
                guard SpokenTime.isWhenInTheDay(part, now: now, calendar: calendar) else { continue }
                let rest = [timed.rest.text(0..<place.lowerBound), timed.rest.text(from: place.upperBound)].filter { !$0.isEmpty }.joined(separator: " ")
                let both = Timed(when: SpokenTime.whole(timed.said + " " + part, now: now, calendar: calendar), said: part, rest: LaterWords(rest))
                // "Late | in the evening"
                if both.when != nil, !SpokenTime.saysAnUnreadHour(both.rest.keys), saysWhenToDo(both, taskRunning: false, dayIsSaid: true) { return both }
                return belongs(to: both.rest) ? timed : nil
            }
            let front = SpokenTime.said(timed.said, now: now, calendar: calendar), hasItsHour = front?.hour == true || front?.isLength == true
            // "Homme lülita tuled | kell kümme | välja"
            if !hasItsHour, let front, let moved = withItsTimeInFront(timed.rest, taskRunning: false, now: now, calendar: calendar), let hour = leadingTime(moved, now: now, calendar: calendar),
               let back = SpokenTime.said(hour.said, now: now, calendar: calendar), front.isCompleted(by: back), let when = SpokenTime.whole(timed.said + " " + hour.said, now: now, calendar: calendar) {
                return Timed(when: when, said: hour.said, rest: hour.rest)
            }
            // "Tomorrow open Mail | around five": not at nine.
            if !hasItsHour, !belongs(to: timed.rest), timedVerbs.contains(timed.rest.keys[0]), SpokenTime.saysAnUnreadHour(timed.rest.keys) { return nil }
            // "Tomorrow send the report | at four | to Karin": not at nine, and not whenever that is.
            let isElsewhere = SpokenTime.saysAnHour(timed.rest.keys) && !belongs(to: timed.rest) && (timedVerbs.contains(timed.rest.keys[0]) || front?.hour != true)
            return isElsewhere ? nil : timed
        }
        // "Play Manic | Monday"
        if SpokenTime.isBareDay(end.said), ["play", "mängi"].contains(end.rest.keys.first) { return timed }
        if let front = SpokenTime.said(timed.said, now: now, calendar: calendar), let back = SpokenTime.said(end.said, now: now, calendar: calendar), front.isCompleted(by: back) {
            if let when = SpokenTime.whole(timed.said + " " + end.said, now: now, calendar: calendar) {
                let both = Timed(when: when, said: end.said, rest: end.rest)
                if saysWhenToDo(both, taskRunning: false, dayIsSaid: true) { return both }
            }
            return belongs(to: end.rest) ? timed : nil
        }
        if SpokenTime.isBareDay(end.said) || belongs(to: end.rest) { return timed }
        // "At nine open Mail, Slack at ten | at noon"
        let isAnother = saysWhenToDo(end, taskRunning: false) || timedVerbs.contains(end.rest.keys[0]) && SpokenTime.saysMore(end.rest.keys)
        return isAnother ? nil : timed
    }

    /// "At 9 open Mail | and at 10 open Slack", "… | and at 10 Slack", "… | and at five", "… | and on Friday Slack" is two of
    /// them, and both would be done at nine. "Tell me the weather today | and tomorrow" is one.
    private static func hasAnotherTime(_ request: LaterWords, now: Date, calendar: Calendar) -> Bool {
        request.keys.indices.dropFirst(2).contains { index in
            guard request.pauses[index - 1] || joiners.contains(request.keys[index - 1]) else { return false }
            // "Ja kümnest Slack": from ten on.
            if request.keys[index].hasSuffix("st"), SpokenNumber.single(request.keys[index].dropLast(2)) != nil { return true }
            guard mayOpenTime(request, at: index) else { return false }
            let more = LaterWords(request.text(from: index))
            for count in stride(from: min(more.count, 8), through: 1, by: -1) {
                guard let said = SpokenTime.said(more.text(0..<count), now: now, calendar: calendar) else { continue }
                // "The Monday report and Friday report"
                if count == 1, SpokenTime.isBareDay(more.keys[0]) { return more.count > count && verbs.contains(more.keys[count]) }
                return more.count > count || said.hour || said.isLength || !tellers.contains(request.keys[0])
            }
            return false
        }
    }

    /// A question, and what isn't to be done: "do not open Mail at nine".
    private static let notToDo: [[String]] = [["do", "i"], ["do", "you"], ["do", "not"], ["do", "we"]]

    /// "Stop opening Mail | every morning" calls off what comes back, and is nothing to do each time. What goes on by itself
    /// is stopped each time: "stop recording | every evening at ten".
    private static func isAboutStopping(_ request: LaterWords) -> Bool {
        guard request.count > 1, let verb = request.keys.first, ["stop", "cancel", "quit", "lõpeta", "tühista", "peata"].contains(verb) else { return false }
        if request.keys[1].count > 4, request.keys[1].hasSuffix("ing") { return !goingOn.contains(request.keys[1]) }
        return request.keys.contains { key in (key.hasSuffix("mine") || key.hasSuffix("mist")) && !goingOnInEstonian.contains(where: key.contains) }
    }
    private static let goingOn: Set<String> = [
        "everything", "anything", "something", "downloading", "uploading", "recording", "streaming", "sharing", "playing", "syncing", "broadcasting", "presenting", "dictating", "listening",
        "charging", "scrolling",
    ]
    private static let goingOnInEstonian = ["salvesta", "jaga", "mängi", "esita", "sünk", "striimi", "voogedasta", "kuula", "lindista", "laadimi"]

    /// Whether the request is to put something in the calendar, or to change what is there.
    private static func isForCalendar(_ request: LaterWords, isLeading: Bool) -> Bool {
        // "Start the standup | every weekday at 9:30" joins it.
        guard let verb = request.keys.first, planners.contains(verb), isLeading || verb != "start" else { return false }
        if makers.contains(verb) ? names(request, calendarWords.contains) : request.keys.contains(where: calendarWords.contains) { return true }
        if CalendarCommand.isAddition(request.text(from: 0)) { return true }
        // "Create a schedule to open Mail | every day at nine"
        if makers.contains(verb), names(request, ["schedule", "ajastus", "ajastuse"].contains) { return true }
        // "Add dentist to my work calendar". "Put Calendar on the left" is about its window.
        guard let place = request.keys.lastIndex(where: { ["calendar", "agenda", "diary"].contains($0) }) else { return false }
        return request.keys[..<place].suffix(3).contains { ["to", "in", "into", "on", "onto", "from"].contains($0) }
    }

    /// "On Friday at ten | schedule dentist", "| book a table for two", "| put lunch with Anna", "| add yoga", "| cancel lunch
    /// with Anna": the time is most likely when it is on. "In 20 minutes book a taxi" and "every Monday at nine book a desk"
    /// say when to do it, and so does "tomorrow at nine add milk to my shopping list".
    private static func isAPlan(_ request: LaterWords, when: SpokenTime.When) -> Bool {
        guard !isDelay(when), let verb = request.keys.first else { return false }
        let repeats = if case .every = when { true } else { false }
        switch verb {
        // "Arrange my windows", "planeeri mu päev"
        case "schedule", "book", "plan", "arrange", "invite", "planeeri", "broneeri", "kutsu": return !repeats && !(request.keys.last.map(["day", "week", "windows", "päev", "päeva", "nädal", "nädalat"].contains) == true)
        case "add", "lisa": return !isAddedToSomething(request)
        case "put", "set", "push", "do", "pane", "tee", "märgi":
            // "Märgi trenn tehtuks"
            if verb == "märgi", request.keys.last?.hasSuffix("tuks") == true { return false }
            // "Pane jooga kirja"
            return !repeats && (verb == "pane" && request.keys.contains("kirja") || isAboutAnAppointment(request, repeats: false))
        case "cancel", "tühista", "change", "muuda": return names(request, isAnAppointment)
        case "move", "liiguta":
            // "Move the movie to the archive", "liiguta esitlus töölauale"
            let hasAPlace = verb == "liiguta" ? request.count > 2 : request.keys.dropLast().contains("to")
            return names(request, isAnAppointment) && (!names(request, isAWork) || !hasAPlace || movesInTime(request))
        // "Delete the training" may be a file. "Delete the call with Anna" isn't.
        case "delete", "remove", "kustuta", "eemalda":
            let isWithSomeone = request.keys.contains("with") || verb.hasSuffix("a") && request.count > 2 && request.keys.last?.hasSuffix("ga") == true
            return names(request) { isAnAppointment($0) && (!isAWork($0) || isWithSomeone) }
        default: return false
        }
    }

    /// "Move the presentation | to ten", "| to Friday", "| kella kümneks", "| reedele".
    private static func movesInTime(_ request: LaterWords) -> Bool {
        if SpokenTime.saysMore(request.keys) || request.keys.contains(where: { $0.hasSuffix("le") && SpokenTime.isDayOrPart(String($0.dropLast(2))) }) { return true }
        guard let to = request.keys.lastIndex(of: "to"), let what = request.keys[(to + 1)...].first(where: { !["the", "my", "next", "this"].contains($0) }) else { return false }
        return SpokenTime.isAnHour([what]) || SpokenTime.isDayOrPart(what) || what.first?.isNumber == true
    }

    /// "Add milk | to my shopping list", "lisa piim ostunimekirja". A day or a place where people meet isn't something: "add
    /// lunch to Friday", "add dinner in Tallinn".
    private static func isAddedToSomething(_ request: LaterWords) -> Bool {
        let isAppointment = names(request, isAnAppointment), keys = request.keys
        if let to = keys.lastIndex(where: { ["to", "into", "onto"].contains($0) || !isAppointment && ["in", "on"].contains($0) }) {
            guard let what = keys[(to + 1)...].first(where: { !["the", "my", "our", "a", "this", "next"].contains($0) }) else { return false }
            return !SpokenTime.isDayOrPart(what) && !SpokenTime.isAnHour([what]) && what.first?.isNumber != true && !["week", "month", "day", "schedule", "plans"].contains(what)
        }
        let places = ["nimekirja", "loendi", "loendisse", "kausta", "faili", "korvi", "juurde", "külge", "dokumenti", "tabelisse", "märkmetesse", "gruppi"]
        // "Lisa pilt | esitlusse"
        return keys.dropFirst().contains { key in places.contains(where: key.hasSuffix) || key.hasSuffix("sse") && key != "kalendrisse" && (!isAppointment || isAWork(key)) }
    }

    /// "Play Manic Monday": the day is part of its name.
    private static func isATitle(_ request: LaterWords) -> Bool {
        request.count > 2 && ["play", "mängi"].contains(request.keys[0]) && request.isName(request.count - 2) && SpokenTime.isBareDay(request.keys[request.count - 1])
    }

    /// Whether the words before a time say outright that it is theirs: "tell Anna that dinner is | at seven", "open the
    /// report from | Friday".
    private static func belongs(to request: LaterWords) -> Bool {
        // "Turn the lights on | at eight", "pane küte peale | kell kuus" is whole.
        let isSwitched = request.count > 2 && (["on", "in"].contains(request.keys.last) && ["turn", "switch", "put", "plug"].contains(request.keys.first)
            || request.keys.last == "peale" && ["pane", "lülita", "keera", "sea"].contains(request.keys.first))
        return request.keys.contains(where: clauseWords.contains) || !isSwitched && request.keys.last.map(openEnds.contains) == true
            // "On" is "is" in Estonian, and "me" is "we".
            || request.keys.contains(where: ["on", "me"].contains) && isEstonian(request)
            // "Open Mail. Open Slack | at ten"
            || request.stops.contains(true)
            // "Open the link Anna sent me | at nine"
            || request.keys.indices.dropFirst(2).contains { index in
                past.contains(request.keys[index]) && !["the", "a", "an", "my", "our"].contains(request.keys[index - 1])
                    && (index + 1 == request.count || ["me", "us", "you", "it", "him", "her", "them"].contains(request.keys[index + 1]))
            }
    }

    /// Whether a time after the request is when to do it. Anything that could also be about the message, the appointment or
    /// the thing in it isn't: "push lunch with Anna to | Friday at one". `dayIsSaid`: the day stood in front, so only the
    /// hour is in question.
    private static func saysWhenToDo(_ timed: Timed, taskRunning: Bool, dayIsSaid: Bool = false) -> Bool {
        // "Mute Slack until morning | every evening at ten"
        let shorter = withoutItsHour(timed.rest)
        let request = shorter.count < timed.rest.count && SpokenTime.said(timed.said)?.hour == true ? shorter : timed.rest
        guard let when = timed.when, let verb = request.keys.first, dayIsSaid ? !aboutTheirTimes.contains(verb) : !neverTimedLast.contains(verb) && !onlyPlanners.contains(verb),
              !request.text.contains(where: { "\"“”„:".contains($0) }), !belongs(to: request), !SpokenTime.saysMore(isATitle(request) ? request.keys.dropLast() : request.keys),
              let last = lastThingToDo(request) else { return false }
        let repeats = if case .every = when { true } else { false }
        guard !saysAStretchOfDays(request), !isAboutAnAppointment(last, repeats: repeats), !Sending.hasItsWords(last), !Sending.isANoteWithItsWords(last) else { return false }
        guard !repeats else { return true }
        guard !taskRunning, request.count >= 2 else { return false }
        if !attending.contains(verb), names(request, calendarWords.contains) { return false }
        guard timedVerbs.contains(verb) || (isDelay(when) && delayedVerbs.contains(verb)) || (dayIsSaid && timedAfterADay.contains(verb)) else { return false }
        let end = LaterWords(timed.said)
        if ["at", "kell", "kl"].contains(end.keys.first), end.count == 2, let word = request.keys.last {
            // "Turn the brightness at 20" is how bright, and "play the video at 2:45" where in it. "Open Zoom at two" is an app.
            let isALevel = levels.contains(word) && !opening.contains(verb) && !request.keys.contains(where: ["on", "off", "up", "down", "sisse", "välja"].contains)
            if isALevel || word == "zoom" && adjusting.contains(verb) { return false }
            let isPlayed = recordings.contains(word) || ["play", "mängi"].contains(verb) && ["it", "this", "see", "seda"].contains(word)
            if isPlayed, end.text.contains(where: { ":.".contains($0) }) { return false }
        }
        // "Saada aruanne 24.12 kell 9"
        if ["kell", "kella", "kl"].contains(end.keys.first), let word = request.keys.last, word.contains("."), word.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        switch last.keys.first {
        case "send", "saada": return Sending.isAll(last)
        // "Put lunch with Anna | on Friday" plans it. What is put somewhere says where.
        case "put": return last.keys.contains(where: placeWords.contains)
        // "Push the launch | Friday at one" puts it off.
        case "push": return last.keys.contains(where: pushed.contains)
        default: return true
        }
    }

    /// The last of several things to do is what the time stands next to: "open Mail and send the report to Anna | on Friday".
    /// Nil when that isn't something with a time of its own ("… and invite Anna to dinner | on Friday"), or when it may be
    /// what a message says ("send a message to Anna, open the door | at three").
    private static func lastThingToDo(_ request: LaterWords) -> LaterWords? {
        var start = 0
        for index in request.keys.indices.dropFirst(2) where request.pauses[index - 1] || joiners.contains(request.keys[index - 1]) {
            guard verbs.contains(request.keys[index]), !request.isName(index) else { continue }
            guard timedVerbs.contains(request.keys[index]) else { return nil }
            let before = LaterWords(request.text(start..<index))
            if Sending.hasItsWords(before) || Sending.isANoteWithItsWords(before) || request.pauses[index - 1] && Sending.isAMessage(before) { return nil }
            start = index
        }
        return start == 0 ? request : LaterWords(request.text(from: start))
    }

    /// Whether the request is about something people do at a time, which "on Friday at seven" after it is then about: "do lunch
    /// with Anna", "print the tickets for the concert", "open the menu for dinner". Joining, starting or stopping one is done at
    /// its time. The thing itself has none: "open the presentation", "send the demo to Karin", "run the sync". And what comes back
    /// every week isn't the time of one dinner. `repeats`: only what is done together then ("put gym | every Monday at six").
    private static func isAboutAnAppointment(_ request: LaterWords, repeats: Bool) -> Bool {
        guard let verb = request.keys.first, !attending.contains(verb) else { return false }
        let plans = ["put", "pane", "push", "do", "tee", "set", "märgi"].contains(verb)
        guard !repeats || plans else { return false }
        // "Pane laud kinni | reedel kell seitse" books it.
        if verb == "pane", request.keys.contains("kinni"), request.keys.contains(where: ["laud", "laua", "aeg", "aja", "pilet", "piletid", "tuba", "toa", "koht", "koha", "ruum", "ruumi", "saal", "saali"].contains) { return true }
        return request.keys.indices.dropFirst().contains { index in
            let key = request.keys[index]
            guard names(request, at: index, isAnAppointment) else { return false }
            let isTheThing = switch verb {
            // "Put on the movie", "pane film käima"
            case "put", "pane": isAWork(key) && request.keys.contains { ["on", "up", "peale", "käima", "mängima"].contains($0) }
            // "Tee kohvi" makes it. "Tee kohvi Annaga" doesn't.
            case "do", "tee": isObject(request, at: index) && (["sync", "sünk"].contains(where: key.hasPrefix)
                || verb == "tee" && key.hasPrefix("kohv") && !request.keys.contains { $0.count > 3 && $0.hasSuffix("ga") })
            case "set": isAWork(key) && request.keys[1] == "up" && !request.keys.contains("with")
            default: !plans && isAWork(key) && isObject(request, at: index)
            }
            return !isTheThing
        }
    }

    /// Whether the word at `index` is what the verb is about, and not what something else is for: "the slides | for the
    /// presentation", "slaidid | esitluseks".
    private static func isObject(_ request: LaterWords, at index: Int) -> Bool {
        let before = request.keys[1..<index], key = request.keys[index]
        if before.contains(where: ["for", "about", "of", "at", "from", "to", "in", "with", "before", "after", "during"].contains) { return false }
        return !["le", "ks", "ga", "sse", "lt", "est", "ni"].contains(where: key.hasSuffix)
            && !(index + 1 < request.count && estonianPostpositions.contains(request.keys[index + 1]))
    }

    /// Whether one of the words that `test` knows is named, on its own. In "the meeting notes", "the call summary" and
    /// "koosoleku märkmed" it only says which notes.
    private static func names(_ request: LaterWords, _ test: (String) -> Bool) -> Bool {
        request.keys.indices.dropFirst().contains { names(request, at: $0, test) }
    }

    private static func names(_ request: LaterWords, at index: Int, _ test: (String) -> Bool) -> Bool {
        let key = request.keys[index]
        guard test(key) else { return false }
        // "Call the dentist", "send the agenda to the dentist", "saada kiri arstile"
        if isAPerson(key), !planners.contains(request.keys[0]) || key.hasSuffix("le") || request.keys[..<index].suffix(3).contains("to") { return false }
        // "Send the slides to the class"
        if key == "class", request.keys[0] == "send", request.keys[..<index].suffix(2).contains("to") { return false }
        guard index + 1 < request.count, !request.pauses[index] else { return true }
        let next = request.keys[index + 1]
        return afterAName.contains(next) || estonianPostpositions.contains(next) || SpokenTime.saysMore([next])
            || ["ga", "le", "st", "ks", "sse"].contains(where: next.hasSuffix) && (estonianVerbs.contains(request.keys[0]) || isEstonian(request))
    }

    static func isAnAppointment(_ key: String) -> Bool { appointments.contains(key) || estonianAppointments.contains { key.hasPrefix($0) && isStillOne(key.dropFirst($0.count)) } }
    /// Whether a word is still the appointment with `ending` after its stem: "jooga | sse", "arsti | aeg", "lõuna | söögile". A
    /// "joogavideo", a "lõunamenüü" and "pulmapildid" are things.
    private static func isStillOne(_ ending: Substring) -> Bool {
        if ending.wholeMatch(of: /(ne|se|eut|eudi|k|g|d|di|gi|ki)?[aeiou]{0,2}(t|d|s|sse|st|l|le|lt|ks|ni|na|ta|ga|id|de|te|tele|dele)?/) != nil { return true }
        return !ending.contains("kava") && ["tun", "trenn", "matš", "mäng", "pidu", "peo", "vastuvõt", "aeg", "aja", "söö", "paus", "visii", "kohtum", "koosolek", "kontser", "etendus", "eksam", "reis", "sõi"].contains(where: ending.contains)
    }
    /// Something one goes to at its time. "Helistada arstile" is a call to a person.
    static func isAnEvent(_ key: String) -> Bool { isAnAppointment(key) && !(isAPerson(key) && key.hasSuffix("le")) }
    private static func isAPerson(_ key: String) -> Bool { visited.contains(where: key.hasPrefix) }
    /// A presentation, a movie or a call can be opened, played or sent; a dinner can't.
    private static func isAWork(_ key: String) -> Bool { works.contains(key) || estonianWorks.contains(where: key.hasPrefix) || ["matš", "matši", "mäng", "mängu"].contains(where: key.hasSuffix) }

    static let joiners: Set<String> = ["and", "then", "ja", "siis", "ning"]
    private static let attending: Set<String> = [
        "join", "start", "stop", "pause", "resume", "mute", "unmute", "close", "quit", "liitu", "alusta", "lõpeta", "peata", "vaigista", "sulge",
    ]
    /// What follows a name that isn't part of it: "lunch | with Anna", "the launch | of the site".
    private static let afterAName: Set<String> = [
        "with", "to", "for", "at", "in", "on", "of", "from", "by", "off", "up", "down", "into", "onto", "and", "or", "then", "again", "is", "are", "back", "away", "out", "over",
        "ja", "või", "ning", "siis", "kirja", "ära", "kinni", "käima", "peale", "üles", "paika", "uuesti",
    ]
    private static let estonianPostpositions: Set<String> = ["jaoks", "kohta", "ajaks", "ajal", "eel", "järel", "juurde", "juures"]
    /// These say how much of something there is.
    private static let adjusting: Set<String> = ["turn", "switch", "set", "put", "pane", "keera", "change"]
    private static let opening: Set<String> = ["open", "launch", "close", "quit", "print", "send", "ava", "sulge", "prindi", "saada"]
    /// They tell or show something about a time: "the weather today and tomorrow".
    private static let tellers: Set<String> = ["tell", "show", "read", "give", "check", "find", "get", "list", "ütle", "näita", "loe", "vaata", "kontrolli", "otsi", "leia"]
    /// With one of these at the end the request isn't whole: what follows belongs to it.
    private static let openEnds: Set<String> = [
        "to", "by", "for", "until", "till", "past", "at", "in", "on", "of", "from", "with", "before", "after", "about", "around", "than", "and", "or", "the", "a", "an",
        "my", "our", "over", "under", "between", "since", "as", "is", "due",
        "ja", "või", "ning", "kuni", "enne", "peale", "umbes", "alates", "et", "paari", "mõne", "kui",
    ]
    /// With the day said first, an hour behind these is still about something else: "tomorrow find a train at eight".
    private static let aboutTheirTimes: Set<String> = [
        "type", "write", "search", "find", "look", "translate", "add", "schedule", "book", "plan", "arrange", "invite", "tell", "ask", "message", "text",
        "email", "mail", "reply", "respond", "answer", "show", "set", "order", "buy", "get", "check", "sign", "reserve",
        "kirjuta", "otsi", "leia", "tõlgi", "lisa", "planeeri", "broneeri", "märgi", "kutsu", "ütle", "küsi", "vasta", "näita", "telli", "osta", "kontrolli",
    ]
    private static let timedAfterADay: Set<String> = [
        "call", "read", "delete", "remove", "move", "copy", "rename", "cancel", "change", "make", "create", "install", "test", "merge", "commit", "review",
        "helista", "loe", "vaata", "kustuta", "eemalda", "liiguta", "kopeeri", "tühista", "muuda", "loo", "koosta", "paigalda", "testi",
    ]
    private static let placeWords: Set<String> = [
        "to", "on", "off", "in", "into", "onto", "away", "back", "up", "down", "left", "right", "asleep", "out", "full", "next",
    ]
    private static let pushed: Set<String> = ["branch", "code", "commit", "commits", "change", "changes", "repo", "repository", "tag", "tags", "build", "release", "fix", "it", "everything", "update", "button"]
    /// "At 20" after one of these is how much.
    private static let levels: Set<String> = [
        "volume", "brightness", "opacity", "size", "speed", "temperature", "heating", "thermostat", "contrast", "level", "scale", "width", "height",
        "font", "helitugevus", "helitugevust", "heledus", "heledust", "kiirus", "kiirust", "suurus", "suurust", "temperatuur", "temperatuuri",
    ]
    private static let recordings: Set<String> = [
        "video", "clip", "movie", "film", "episode", "podcast", "song", "track", "recording", "audiobook",
        "videot", "filmi", "klipp", "klippi", "salvestis", "salvestist", "saade", "saadet", "lugu",
    ]
    private static let appointments: Set<String> = [
        "lunch", "dinner", "breakfast", "brunch", "coffee", "drinks", "call", "calls", "dentist", "doctor", "haircut", "gym", "training", "practice", "party",
        "interview", "date", "visit", "trip", "flight", "train", "bus", "ferry", "class", "lesson", "session", "sync", "catch-up", "catchup", "one-on-one", "1:1",
        "concert", "show", "movie", "match", "game", "wedding", "funeral", "exam", "webinar", "workshop", "conference", "demo", "presentation", "launch",
        "yoga", "pilates", "massage", "theatre", "theater", "cinema", "opera", "ballet", "workout", "swimming", "football", "tennis", "sauna", "hairdresser", "physio", "therapy", "picnic",
        "kohv", "kohvi", "kohvile", "kõne", "kõnet", "kõnele", "trenn", "trenni", "pidu", "peo", "peole", "rong", "rongi", "rongile", "buss", "bussi", "bussile", "lend", "lennu",
        "lennule", "kutse", "kutset", "kutsega",
        "kino", "kinno", "kinos", "saun", "sauna", "tennis",
    ]
    private static let estonianAppointments = [
        "lõuna", "õhtusöö", "hommikusöö", "arst", "hambaarst", "silmaarst", "perearst", "lastearst", "nahaarst", "naistearst", "loomaarst", "juuksur", "intervjuu", "loeng", "kohting",
        "visiit", "esitlus", "kontser", "etendus", "eksam", "pulm", "jooga", "massaaž", "teatr", "teater", "ujumi", "jalgpall", "maniküür", "füsioterap", "koolitus", "seminar", "treening",
    ]
    /// People one goes to, and writes to.
    private static let visited = ["dentist", "doctor", "hairdresser", "arst", "hambaarst", "silmaarst", "perearst", "lastearst", "nahaarst", "naistearst", "loomaarst", "juuksur"]
    private static let works: Set<String> = [
        "presentation", "demo", "movie", "show", "game", "match", "sync", "session", "training", "practice", "class", "lesson", "webinar", "workshop", "concert", "interview", "call", "calls",
        "launch", "kõne", "kõnet",
    ]
    private static let estonianWorks = ["esitlus", "intervjuu", "loeng", "kontser", "etendus", "koolitus", "seminar"]

    /// "In 20 minutes" counts from now, which has seconds; a time of day has none.
    private static func isDelay(_ when: SpokenTime.When) -> Bool {
        guard case .once(let date, _) = when else { return false }
        return date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) != 0
    }

    /// The hour for a day without one: "every Friday, do my weekly report". Said back like any other time.
    private static let usualHour = " at 9:00 am"

    /// A time at the start. The day alone is enough there: "tomorrow open Mail".
    private static func leadingTime(_ words: LaterWords, now: Date, calendar: Calendar) -> Timed? {
        guard !words.keys.isEmpty, mayOpenTime(words, at: 0) || hasDelay(words) else { return nil }
        // The longest time at the start. It is read on its own, so the words after it can't confuse it.
        // "17.30 ava Mail": at the very start a number like that is the hour.
        let isWritten = SpokenTime.isWrittenHour(words.keys[0])
        for count in stride(from: min(words.count, 12), through: 1, by: -1) {
            let said = (isWritten ? "at " : "") + words.text(0..<count)
            guard let when = SpokenTime.whole(said, now: now, calendar: calendar) else { continue }
            if case .once(_, timed: false) = when { break }
            return Timed(when: when, said: said, rest: LaterWords(words.text(from: count)))
        }
        for count in stride(from: min(words.count, 8), through: 1, by: -1) {
            let said = words.text(0..<count)
            // Today's nine o'clock may be over, so it takes an hour with it: "today open Mail at four".
            let isToday = count == 1 && ["today", "täna"].contains(words.keys[0])
            let when = isToday ? nil : SpokenTime.whole(said + usualHour, now: now, calendar: calendar)
            guard isToday || when != nil else { continue }
            // Without an hour, only an instruction right after it counts: "Friday report" is a name.
            let rest = LaterWords(words.text(from: count))
            guard rest.count == 0 || verbs.contains(rest.keys[skipFillers(rest, from: 0)]) else { return nil }
            return Timed(when: when, said: said, rest: rest)
        }
        return nil
    }

    /// A time at the end. A bare day there mostly belongs to what is asked ("open the report from Friday"), so it needs an
    /// hour, or "every". "In two weeks" says when by itself.
    private static func trailingTime(_ words: LaterWords, now: Date, calendar: Calendar) -> Timed? {
        guard var timed = lastTime(words, now: now, calendar: calendar) else { return nil }
        if case .once(_, timed: false) = timed.when {
            guard hasDelay(words) || timed.said.hasPrefix("in ") else { return nil }
            timed.when = SpokenTime.whole(timed.said + usualHour, now: now, calendar: calendar)
        }
        return timed
    }

    /// The longest time the words end with, also a day alone.
    private static func lastTime(_ words: LaterWords, now: Date, calendar: Calendar) -> Timed? {
        guard words.count > 1 else { return nil }
        let hasDelay = hasDelay(words)
        for start in max(1, words.count - 12)..<words.count where hasDelay || mayOpenTime(words, at: start) {
            if isABareHour(words, at: start), let when = SpokenTime.whole("at " + words.keys[start], now: now, calendar: calendar) {
                return Timed(when: when, said: "at " + words.keys[start], rest: LaterWords(words.text(0..<start)))
            }
            // "Read John 3:16"
            if words.keys[start].contains(":"), words.keys[start].last?.isNumber == true { continue }
            let said = words.text(from: start)
            var when = SpokenTime.whole(said, now: now, calendar: calendar)
            if when == nil, case .every(let recurrence)? = SpokenTime.whole(said + usualHour, now: now, calendar: calendar) { when = .every(recurrence) }
            guard let when else { continue }
            // "Play Ruby | Tuesday at eight", "mängi laulu | Homme kell üheksa": the day may be a part of the name.
            if ["play", "mängi"].contains(words.keys[0]), words.isName(start), !SpokenTime.isBareDay(words.keys[start]) || words.isName(start - 1), words.text != words.text.uppercased() { return nil }
            if SpokenTime.startsEarlier(words.keys, before: start) { return nil }
            // "Start the backup exactly | at nine"
            let end = start > 1 && ["exactly", "täpselt"].contains(words.keys[start - 1]) ? start - 1 : start
            return Timed(when: when, said: said, rest: LaterWords(words.text(0..<end)))
        }
        return nil
    }

    /// "Open Mail | 9:30", "ava Mail | 17.30": an hour without the "at" before it. "John 3:16", "play the podcast 8:15" and
    /// "download Python 3.13" look the same.
    private static func isABareHour(_ words: LaterWords, at index: Int) -> Bool {
        let key = words.keys[index]
        guard index > 1, index + 1 == words.count, key.last == "0" || key.last == "5", words.keys[index - 1].last?.isLetter == true, !openEnds.contains(words.keys[index - 1]),
              !["at", "kell", "kella", "kl"].contains(words.keys[index - 1]), timedVerbs.contains(words.keys[0]),
              !["play", "mängi", "download", "laadi", "update", "uuenda"].contains(words.keys[0]) else { return false }
        if key.contains(":") { return key.wholeMatch(of: /[0-9]{1,2}:[0-5][0-9]/) != nil }
        return isEstonian(words) && SpokenTime.isWrittenHour(key) && (Int(key.prefix { $0 != "." }) ?? 0) > 5
    }

    // MARK: Watches

    private static let whenWords: Set<String> = ["when", "once", "as", "kui", "niipea"]

    /// All of them ask only to be told.
    private static let noticeLeads: [(words: [String], mayAsk: Bool)] = [
        (["tell", "me"], true), (["let", "me", "know"], false), (["notify", "me"], false), (["alert", "me"], false),
        (["ping", "me"], false), (["warn", "me"], false), (["remind", "me"], true), (["give", "me", "a", "shout"], false),
        (["anna", "teada"], false), (["anna", "mulle", "teada"], false), (["anna", "märku"], false), (["anna", "mulle", "märku"], false),
        (["ütle"], false), (["ütle", "mulle"], false), (["teavita"], false), (["teavita", "mind"], false), (["teata"], false),
        (["teata", "mulle"], false), (["hoiata"], false), (["hoiata", "mind"], false),
        (["give", "me", "a", "heads", "up"], false), (["send", "me", "a", "notification"], false), (["send", "me", "an", "alert"], false),
        (["saada", "mulle", "teade"], false), (["saada", "mulle", "teavitus"], false),
    ]
    private static let connectors: [[String]] = [
        ["as", "soon", "as"], ["niipea", "kui"], ["siis", "kui"], ["kohe", "kui"], ["when"], ["once"], ["if"], ["kui"],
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

    private static func watch(_ words: LaterWords, taskRunning: Bool, now: Date, calendar: Calendar) -> LaterCommand? {
        let command = watch(words, taskRunning: taskRunning)
        guard case .watch(let watch)? = command else { return command }
        // "When the export is done, send it to Anna | tomorrow at nine" would send it when the export is done.
        if let followUp = watch.followUp.map(LaterWords.init),
           (again(followUp, taskRunning: false, now: now, calendar: calendar) ?? schedule(followUp, taskRunning: false, now: now, calendar: calendar)) != nil { return nil }
        return .watch(watch)
    }

    private static func watch(_ words: LaterWords, taskRunning: Bool) -> LaterCommand? {
        let estonian = isEstonian(words)
        if let lead = noticeLead(words) {
            let parts = splitNotice(words, from: lead.count, mayAsk: lead.mayAsk, isIf: lead.isIf, estonian: estonian)
            // More to do once it is done is a correction of the task.
            if taskRunning, let hasMore = endOfTheTask(parts.condition, isIf: lead.isIf) { return hasMore || parts.followUp != nil ? nil : .tellOfTask(reminder: parts.reminder, estonian: estonian) }
            guard isWaitable(parts.condition, mayAsk: lead.mayAsk, isIf: lead.isIf) else { return nil }
            return .watch(WatchRequest(condition: parts.condition.text(from: 0), followUp: parts.followUp, reminder: parts.reminder, estonian: estonian))
        }
        let joints = connectors.filter { $0 != ["if"] && $0 != ["siis", "kui"] }
        // "When it's done, tell me", "kui valmis, anna teada"
        if taskRunning, let opener = joints.first(where: { words.has($0, at: 0) }), let (condition, followUp, reminder) = split(words, from: opener.count, estonian: estonian),
           followUp == nil, isAboutTheTask(condition, isIf: false) { return .tellOfTask(reminder: reminder, estonian: estonian) }
        // From here on it is an instruction with a "when" in it, which during a task is about that task.
        guard !taskRunning, let first = words.keys.first else { return nil }
        for opener in joints where words.has(opener, at: 0) {
            guard words.count > opener.count, !questionWords.contains(words.keys[opener.count]), !words.text.hasSuffix("?") else { return nil }
            guard let (condition, followUp, reminder) = split(words, from: opener.count, estonian: estonian),
                  isWaitable(condition, mayAsk: false, isIf: false),
                  // "When the site is back up, tell me" may take hours.
                  !isAboutPage(condition) || followUp == nil && condition.keys.indices.contains(where: { isReturn(condition, at: $0, from: 0) }) else { return nil }
            return .watch(WatchRequest(condition: condition.text(from: 0), followUp: followUp, reminder: reminder, estonian: estonian))
        }
        // "Open the log when the build is done"
        guard timedVerbs.contains(first), !words.text.contains(where: { "\"“”„:".contains($0) }) else { return nil }
        for index in 2..<max(2, words.count - 1) {
            for joint in joints where words.has(joint, at: index) {
                let condition = LaterWords(words.text(from: index + joint.count))
                let request = LaterWords(words.text(0..<index))
                guard isWaitable(condition, mayAsk: false, isIf: false), !isAboutPage(condition), !belongs(to: request) else { return nil }
                return .watch(WatchRequest(condition: condition.text(from: 0), followUp: request.text(from: 0), estonian: estonian))
            }
        }
        return nil
    }

    /// What the user asked to be told about, and what else they asked for in so many words: "the export finishes | and open
    /// the folder". All else after "tell me when" only says more about what is waited for: "the update is ready to install",
    /// "the PR is ready to review and merge", "the scan and clean up is done". It is never done.
    private static func splitNotice(_ words: LaterWords, from start: Int, mayAsk: Bool, isIf: Bool, estonian: Bool)
        -> (condition: LaterWords, followUp: String?, reminder: String?) {
        let reminds = words.has(["remind", "me"], at: 0)
        for index in start + 1..<max(start + 1, words.count) {
            let condition = LaterWords(words.text(start..<index))
            let pause = words.pauses[index - 1], isOver = pause || endsWithPredicate(words, at: index - 1, from: start, estonian: estonian)
            // "Remind me when the build is done | to email Anna": what to say then.
            if reminds, isOver, words.keys[index] == "to", index + 1 < words.count, pause || !mayBeDone.contains(words.keys[index - 1]),
               verbs.contains(words.keys[index + 1]) || !answering.contains(words.keys[index - 1]) {
                return (condition, nil, words.text(from: index + 1))
            }
            // "Remind me once it is done | that I have to call Anna"
            if reminds, isOver, words.keys[index] == "that", index + 1 < words.count { return (condition, nil, words.text(from: index + 1)) }
            // "… is done, so I can install it"
            if isOver, reasons.contains(words.keys[index]) { return (condition, nil, nil) }
            guard pause || joiners.contains(words.keys[index]), isWaitable(condition, mayAsk: mayAsk, isIf: isIf) else { continue }
            let verb = skipFillers(words, from: index, dropsTo: false)
            if isNotice(words, from: verb) { return (condition, nil, nil) }
            // "Ready to review and merge" goes on; "ready to merge, then deploy it" doesn't.
            let isThen = words.stops[index - 1] || ["then", "siis"].contains(words.keys[index]) || words.has(["and", "then"], at: index) || words.has(["ja", "siis"], at: index)
            // "Test" and "deploy" are nouns in Estonian: "ja deploy on tehtud".
            guard isThen || !isReadyTo(condition), (estonian ? estonianVerbs : verbs).contains(words.keys[verb]), verb + 1 < words.count,
                  !isClause(words, from: verb, estonian: estonian) else { continue }
            return (condition, words.text(from: verb), nil)
        }
        return (LaterWords(words.text(from: start)), nil, nil)
    }

    /// What is waited for, and what to do then: "the build is done, open the log", also without the comma speech leaves out.
    /// "When it's done, tell me" has no follow-up: the watch itself tells. Nil when there is nothing to do or to tell.
    private static func split(_ words: LaterWords, from start: Int, estonian: Bool) -> (condition: LaterWords, followUp: String?, reminder: String?)? {
        for index in start + 1..<max(start + 1, words.count) {
            let condition = LaterWords(words.text(start..<index))
            let pause = words.pauses[index - 1], isJoined = pause || joiners.contains(words.keys[index])
            let verb = skipFillers(words, from: index, dropsTo: false)
            if isNotice(words, from: verb) { return (condition, nil, nil) }
            guard isJoined || endsWithPredicate(words, at: index - 1, from: start, estonian: estonian) else { continue }
            // "When it is done, tell me and open the file": telling is what a watch does anyway.
            if let more = afterNotice(words, from: verb) { return verbs.contains(words.keys[more]) ? (condition, words.text(from: more), nil) : nil }
            if let lead = reminderLeads.first(where: { words.has($0, at: verb) && verb + $0.count < words.count }) {
                return (condition, nil, words.text(from: verb + lead.count))
            }
            // "Anna writes | back, tell me", "the price comes | close to 100, tell me"
            if !pause, isReturn(words, at: index, from: start) || words.has(["close", "to"], at: index) { continue }
            // "When it is ready to review and merge, …" goes on until the pause.
            guard verbs.contains(words.keys[verb]), pause || !isReadyTo(condition), isJoined || !endings.contains(words.keys[verb]),
                  !isClause(words, from: verb, estonian: estonian, onlyNext: pause) else { continue }
            return (condition, words.text(from: verb), nil)
        }
        return nil
    }

    private static func isNotice(_ words: LaterWords, from index: Int) -> Bool {
        notices.contains { words.has($0, at: index) && index + $0.count == words.count }
    }

    /// Where what else there is to do starts, after "tell me and".
    private static func afterNotice(_ words: LaterWords, from index: Int) -> Int? {
        guard let notice = notices.first(where: { words.has($0, at: index) && index + $0.count + 1 < words.count && joiners.contains(words.keys[index + $0.count]) }) else { return nil }
        return skipFillers(words, from: index + notice.count, dropsTo: false)
    }

    private static let notices: [[String]] = [
        ["tell", "me"], ["let", "me", "know"], ["notify", "me"], ["ping", "me"], ["alert", "me"], ["remind", "me"],
        ["anna", "teada"], ["anna", "mulle", "teada"], ["anna", "märku"], ["anna", "mulle", "märku"], ["ütle"], ["ütle", "mulle"], ["teavita", "mind"],
        ["teata"], ["teata", "mulle"],
    ]
    private static let reminderLeads: [[String]] = [["remind", "me", "to"], ["tuleta", "mulle", "meelde"], ["tuleta", "meelde"]]
    /// "Ready to install" is still what is waited for.
    private static let mayBeDone: Set<String> = ["ready", "available", "live", "online", "approved", "green"]
    /// "Replies to my email" is still what is waited for.
    private static let answering: Set<String> = ["replies", "replied", "reply", "answers", "answered", "responds", "responded"]
    private static let reasons: Set<String> = ["so", "because", "but", "et", "sest", "aga", "kuid"]

    /// "The PR is ready to review": whatever follows with "and" may be part of that.
    private static func isReadyTo(_ condition: LaterWords) -> Bool {
        zip(condition.keys, condition.keys.dropFirst()).contains { $0 == "to" && verbs.contains($1) }
    }

    /// Whether the words from `index` on say what something does ("sync finishes", "build is done"), and not what to do.
    /// `onlyNext`: just the word after the first, as after a pause an instruction may have such a word further on.
    private static func isClause(_ words: LaterWords, from index: Int, estonian: Bool, onlyNext: Bool = false) -> Bool {
        for next in index + 1..<max(index + 1, onlyNext ? min(index + 2, words.count) : words.count) {
            let key = words.keys[next]
            if next > index + 1, words.pauses[next - 1] || clauseOpeners.contains(key) { return false }
            if copulas.contains(key) || happening.contains(key) || estonian && estonianCopulas.contains(key) { return true }
            // "Deploy started", and not "open the finished file".
            if happened.contains(key), next == index + 1 || next + 1 == words.count || words.pauses[next] || joiners.contains(words.keys[next + 1]) { return true }
        }
        return false
    }

    /// Whether the word at `index` ends what is waited for: "the build is done", "the export finishes". In "my online order"
    /// and "the failed build" such a word is part of the name.
    private static func endsWithPredicate(_ words: LaterWords, at index: Int, from start: Int, estonian: Bool) -> Bool {
        let key = words.keys[index]
        guard index > start else { return false }
        // "The mail arrives", "kiri saabub"
        if happening.contains(key) { return true }
        // "Anna writes back", "the server is back up", "kiri tuleb tagasi"
        if isReturn(words, at: index, from: start) || key == "up" && isReturn(words, at: index - 1, from: start) { return true }
        // "The files have finished downloading", "Xcode finishes building"
        if key.hasSuffix("ing"), key.count > 4, ["finished", "finishes", "finish", "stopped", "stops", "done"].contains(words.keys[index - 1]) { return true }
        // "Kui eksport valmis on", "kui testid läbi lähevad"
        if estonian, index - 1 > start, estonianCopulas.contains(key), endings.contains(words.keys[index - 1]) { return true }
        guard endings.contains(key) else { return false }
        var before = index - 1
        // "Is finally done", "on alla laaditud", "the tests all pass"
        while before > start, degrees.contains(words.keys[before]) || estonian && particles.contains(words.keys[before]) { before -= 1 }
        // "Comes back online", "muutub tagasi roheliseks"
        if isReturn(words, at: before, from: start) { return true }
        let verb = words.keys[before]
        // "All uploads finish", "they finish"
        if pluralEndings.contains(key), several.contains(verb) || verb.count > 3 && verb.hasSuffix("s") { return true }
        // "It says done", "the status changes to done"
        let turned = isReturn(words, at: before - 1, from: start) ? before - 2 : before - 1
        if saying.contains(verb) || verb == "to" && turned > start && changing.contains(words.keys[turned]) { return true }
        return copulas.contains(verb) || verb.hasSuffix("'s") || verb.hasSuffix("'re") || estonian && estonianCopulas.contains(verb)
    }

    /// "Anna writes | back", "the server is | back up", "kiri tuleb | tagasi": the word at `index` says that something comes
    /// again. "Back up the project" is what to do then, also right after "the mail comes".
    private static func isReturn(_ words: LaterWords, at index: Int, from start: Int) -> Bool {
        guard index > start, index < words.count, ["back", "tagasi"].contains(words.keys[index]), !words.pauses[index - 1] else { return false }
        let verb = words.keys[index - 1]
        guard returning.contains(verb) || verb.hasSuffix("'s") || verb.hasSuffix("'re") else { return false }
        guard words.has(["back", "up"], at: index), index + 2 < words.count, !words.pauses[index], !words.pauses[index + 1] else { return true }
        let next = words.keys[index + 2]
        return verbs.contains(next) || joiners.contains(next) || notices.contains { $0.first == next } || ["again", "now", "online", "in", "on", "at", "for"].contains(next)
    }
    private static let returning = writingBack.union([
        "comes", "come", "came", "goes", "go", "gone", "went", "changes", "changed", "is", "are", "was", "were", "been", "turns", "turned", "switches", "switched", "moves", "moved",
        "starts", "start", "started", "boots", "booted", "powers", "powered", "wakes", "woke",
        "tuleb", "tulevad", "tuli", "tulnud", "on", "oli", "olnud", "läheb", "läks", "läinud", "muutub", "muutus", "muutunud", "jõuab", "jõudis", "saab", "sai",
    ])
    /// What a person does back is an answer: "tell me when Anna writes back" doesn't ask for a time.
    private static let writingBack: Set<String> = [
        "writes", "write", "wrote", "written", "calls", "call", "called", "answers", "answered", "replies", "replied", "responds", "responded", "gets", "get", "got", "texts", "texted", "pings", "reports",
        "kirjutab", "kirjutas", "kirjutanud", "helistab", "helistas", "helistanud", "vastab", "vastas", "vastanud",
    ]

    /// Whether something else is asked for too ("it's done | and how it went"), when the condition is the end of the task. "It's
    /// done | , I'll be in the kitchen" asks for nothing more. Nil for any other condition.
    private static func endOfTheTask(_ condition: LaterWords, isIf: Bool) -> Bool? {
        guard let end = condition.keys.indices.dropLast().first(where: { condition.pauses[$0] || joiners.contains(condition.keys[$0 + 1]) }) else { return isAboutTheTask(condition, isIf: isIf) ? false : nil }
        guard isAboutTheTask(LaterWords(condition.text(0..<end + 1)), isIf: isIf) else { return nil }
        return joiners.contains(condition.keys[end + 1]) || verbs.contains(condition.keys[end + 1])
    }

    /// "It's done", "you're finished", "see on valmis": nothing else is named, so with a task of Superdive's own running it is
    /// that one. `isIf`: "let me know if it's done" asks how it is now.
    private static func isAboutTheTask(_ condition: LaterWords, isIf: Bool) -> Bool {
        let keys = condition.keys
        guard let first = keys.first, keys.count <= 8, !condition.stops.contains(true), itself.contains(first) || over.contains(first), keys.contains(where: over.contains),
              !isIf || !keys.contains(where: { ["is", "are", "it's", "that's", "you're", "you", "on", "oled"].contains($0) }) else { return false }
        return keys.allSatisfy { itself.contains($0) || over.contains($0) || copulas.contains($0) || estonianCopulas.contains($0) || degrees.contains($0) || ["or", "if", "või", "kui"].contains($0) }
    }
    private static let itself: Set<String> = [
        "it", "it's", "this", "that", "that's", "you", "you're", "you've", "your", "the", "task", "with", "see", "ta", "sa", "sina", "oled", "saad", "asi", "töö", "ülesanne", "sellega",
    ]
    /// How a task ends. "Uploaded", "green" and "live" say what something on the screen becomes.
    private static let over: Set<String> = [
        "done", "ready", "finished", "finishes", "finish", "complete", "completes", "completed", "over", "through", "ends", "ended", "stops", "stopped", "fails", "failed", "succeeds", "succeeded",
        "valmis", "tehtud", "läbi", "kukub", "kukkus", "lõpetab", "lõpetad", "lõpetas", "lõpetanud", "lõpeb", "lõppeb", "lõppes", "lõppenud", "valmib", "ebaõnnestub", "ebaõnnestus", "ebaõnnestunud", "õnnestub", "õnnestus",
    ]

    private static let copulas: Set<String> = ["is", "are", "was", "were", "be", "been", "has", "have", "had", "gets", "got", "goes", "went", "turns", "turned", "becomes", "will"]
    private static let estonianCopulas: Set<String> = [
        "on", "oli", "saab", "sai", "olnud", "läheb", "läks", "muutub", "muutus", "olid", "saavad", "said", "lähevad", "läksid", "muutuvad", "muutusid",
    ]
    /// They go with the word that ends it: "alla laaditud", "üles laaditud", "läbi lähevad".
    private static let particles: Set<String> = ["alla", "üles", "ära", "valmis", "läbi", "maha", "kätte", "kohale", "sisse", "välja", "lõpuni", "edukalt"]
    private static let several: Set<String> = ["they", "all", "both", "them", "these", "those"]
    private static let saying: Set<String> = ["says", "shows", "reads", "said"]
    private static let changing: Set<String> = ["changes", "changed", "switches", "switched", "turns", "turned", "goes", "went", "moves", "moved"]
    private static let degrees: Set<String> = ["fully", "completely", "finally", "all", "already", "now", "just", "successfully", "täiesti", "lõpuks", "juba", "kõik", "päris"]
    private static let clauseOpeners: Set<String> = [
        "and", "then", "that", "what", "which", "who", "whose", "if", "when", "how", "where", "why", "because", "ja", "siis", "et", "mis", "mida", "kes", "kas", "kus", "kui", "kuidas",
    ]
    /// What something does when it happens. An instruction has none of these.
    private static let happening: Set<String> = [
        "finishes", "completes", "fails", "succeeds", "passes", "replies", "answers", "responds", "crashes", "stops", "ends", "starts", "begins", "arrives",
        "appears", "comes", "loads", "writes", "changes",
        "kirjutab", "kirjutas", "tuleb", "tuli", "lõpetab", "lõpetavad", "lõpetas", "lõpeb", "lõpevad", "lõppeb", "lõppevad", "lõppes", "lõppesid", "vastab", "vastavad", "vastas", "valmivad", "ebaõnnestuvad", "ebaõnnestub", "ebaõnnestus", "ebaõnnestusid", "õnnestub", "õnnestuvad", "õnnestus", "õnnestusid", "valmib", "peatub", "peatus",
        "algab", "algas", "saabub", "saabus", "ilmub", "ilmus", "läbib", "läbis", "läbivad", "läbisid", "jookseb",
    ]
    private static let happened: Set<String> = [
        "finished", "completed", "failed", "passed", "succeeded", "stopped", "crashed", "started", "ended", "began", "opened", "closed", "arrived", "appeared",
        "changed", "loaded", "uploaded", "downloaded", "exported", "rendered", "installed", "deployed", "merged", "published", "delivered", "done", "ready",
        "lõpetanud", "lõppenud", "vastanud", "alanud", "saabunud", "laaditud", "valmis",
    ]
    private static let pluralEndings: Set<String> = ["finish", "complete", "fail", "succeed", "pass"]

    /// Words that say something came to its end or showed up: a condition needs one.
    private static let endings: Set<String> = [
        "done", "ready", "finished", "finishes", "finish", "complete", "completes", "completed", "over", "fails", "fail", "failed", "succeeds",
        "succeed", "passes", "pass", "passed", "replies", "replied", "reply", "answers", "answered", "responds", "responded", "crashes",
        "rendered", "exported", "uploaded", "downloaded", "installed", "built", "deployed", "merged", "approved", "published", "processed",
        "delivered", "available", "online", "live", "green", "red", "stops", "stopped", "loaded", "through",
        "lõpetavad", "lõpeb", "lõpevad", "lõppevad", "lõppesid", "õnnestuvad", "õnnestusid", "ebaõnnestusid", "läbinud", "allalaaditud", "allalaetud", "üleslaaditud", "üleslaetud", "vastavad", "valmivad", "ebaõnnestuvad", "läbib", "läbis", "läbivad", "läbisid",
        "valmis", "lõpetab", "lõpetas", "lõpetanud", "lõppeb", "lõppes", "lõppenud", "läbi", "vastab", "vastas", "vastanud", "ebaõnnestub",
        "ebaõnnestus", "õnnestub", "õnnestus", "laetud", "laaditud", "avaldatud", "kinnitatud", "valmib", "eksporditud", "installitud",
        "paigaldatud", "renderdatud", "ehitatud", "roheline", "rohelised", "roheliseks", "punaseks", "peatub", "peatus", "kohal", "tehtud", "kopeeritud", "salvestatud", "saadetud",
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
        "status", "render", "export", "build", "deploy", "stream", "comment", "page", "number", "counter", "progress", "check", "checkmark", "tick", "icon",
        "button", "error", "result", "results", "banner",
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
        guard !condition.stops.contains(true), (2...16).contains(condition.count), let first = condition.keys.first, !amounts.contains(first), !questionWords.contains(first) else { return false }
        // "When I get a reply": nobody does it, it comes. "Anna gets back to me" is an answer.
        if ["get", "gets", "receive", "saan", "saame"].contains(condition.keys[1]) && !isReturn(condition, at: 2, from: 0) || first == "saan" {
            return condition.keys.contains(where: onScreen.contains)
        }
        guard !people.contains(first) else { return false }
        let later = condition.keys.dropFirst()
        if condition.keys.indices.dropFirst().contains(where: { isEnding(condition, at: $0) }) {
            // "Let me know if it's ready" asks how it is now; "if it fails" waits.
            return !isIf || !condition.keys.contains(where: { ["is", "are", "it's", "on"].contains($0) })
        }
        let back = condition.keys.indices.first { isReturn(condition, at: $0, from: 0) }
        guard back != nil || later.contains(where: beginnings.contains) else { return false }
        // "Let me know if Anna is back" asks how it is now.
        if isIf, back != nil, condition.keys.contains(where: { ["is", "are", "it's", "on"].contains($0) }) { return false }
        return !mayAsk || back.map { writingBack.contains(condition.keys[$0 - 1]) || condition.has(["up"], at: $0 + 1) } == true || condition.keys.contains(where: onScreen.contains)
    }

    /// An ending that isn't part of a name: "my order is ready", and not "my online order".
    private static func isEnding(_ condition: LaterWords, at index: Int) -> Bool {
        guard endings.contains(condition.keys[index]) else { return false }
        guard index + 1 < condition.count, !condition.pauses[index], !happening.contains(condition.keys[index]),
              ["the", "a", "an", "my", "our", "your", "his", "her", "their", "any", "every", "last", "next", "first", "new", "latest", "minu", "mu", "meie", "uus", "viimane"]
                .contains(condition.keys[index - 1]) else { return true }
        return ["to", "for", "in", "on", "at", "by", "from", "with", "and", "or", "again", "ja", "või"].contains(condition.keys[index + 1])
            || condition.keys.contains(where: { ["there", "there's"].contains($0) })
    }

    // MARK: Lists and cancelling

    private static func manage(_ words: LaterWords, book: LaterBook, taskRunning: Bool, calendar: Calendar) -> LaterCommand? {
        guard let first = words.keys.first else { return nil }
        if lists.contains(words.keys.joined(separator: " ")) { return .list(estonian: isEstonian(words)) }
        if let command = callOff(words, book: book, calendar: calendar) { return command }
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

    /// "Stop doing my weekly report every Friday", "don't open Mail every morning any more", "ära tee enam igal reedel
    /// aruannet": what comes back is called off for good. Only when all of it fits a schedule there is: "stop opening Slack
    /// every morning" with none is still no schedule, and the Brain's.
    private static func callOff(_ words: LaterWords, book: LaterBook, calendar: Calendar) -> LaterCommand? {
        let keys = words.keys
        // "Don't do the weekly report" is about this time: its name says how often, and nothing says for good.
        guard !book.schedules.isEmpty, let first = keys.first, endingIt.contains(first), comesBack(keys) || !isBase(first) && keys.contains(where: cadences.contains) else { return nil }
        // "This week" and "for now" aren't for good either.
        if words.has(["for", "now"], at: keys.count - 2) || zip(keys, keys.dropFirst()).contains(where: { $0 == "this" && (["week", "month", "time"].contains($1) || SpokenTime.isDayOrPart($1)) }) { return nil }
        let estonian = isEstonian(words), rest = keys.dropFirst()
        let isForGood = keys.contains(where: forGood.contains) || words.has(["any", "more"], at: keys.count - 2)
        let fitting = book.schedules.filter { schedule in
            let request = LaterWords(schedule.request), name = nameWords(of: request), moments = times(of: schedule, calendar: calendar).union(everyTimes(of: schedule))
            guard let verb = request.keys.first else { return false }
            func isTheVerb(_ key: String) -> Bool { (isBase(first) ? key == verb : isDoing(key, verb)) || ["do", "doing", "tee", "tegemine", "tegemist"].contains(key) }
            // "Stop the music every night at ten" does something each time. "Stop playing music every night" ends that.
            guard estonian ? rest.contains(where: isTheVerb) : rest.first.map(isTheVerb) == true else { return false }
            var saysWhen = false, saysWhat = false
            for key in rest where !isTheVerb(key) && !aroundAnEnd.contains(key) {
                let isWhat = name.contains { isForm(key, of: $0, estonian: estonian) }, isWhen = isMoment(key, moments)
                guard isWhat || isWhen else { return false }
                if isWhat { saysWhat = true }
                // "The weekly report" is a name, and says how often.
                if isWhen, !isWhat || cadences.contains(key) { saysWhen = true }
            }
            return saysWhen || saysWhat && isForGood
        }
        switch fitting.count {
        case 0: return nil
        case 1: return .cancel(schedules: fitting.map(\.id), watches: [], estonian: estonian)
        default: return .whichOne(fitting.map(\.id), estonian: estonian)
        }
    }

    /// `text` with "it" where it calls `schedule` by its name, or says what it does: "skip the weekly report" is "skip it", "don't
    /// send it" is "don't do it", "ära saada aruannet Annale" is "ära tee seda". Nil when it does neither, and for one that means
    /// every time ("don't do the report on Fridays").
    /// `isWhole`: all of the schedule's own words were in it.
    static func withoutItsName(_ text: String, _ schedule: Schedule, calendar: Calendar) -> (text: String, isWhole: Bool)? {
        let words = LaterWords(text), request = LaterWords(schedule.request), keys = words.keys
        guard (2...16).contains(keys.count), !text.hasSuffix("?"), !comesBack(keys), let verb = request.keys.first else { return nil }
        let estonian = isEstonian(words) || schedule.estonian, name = nameWords(of: request), moments = times(of: schedule, calendar: calendar)
        let it = estonian ? "seda" : "it"
        func isNamed(_ key: String) -> Bool { name.contains { isForm(key, of: $0, estonian: estonian) } || ["schedule", "ajastus", "ajastuse", "ajastust"].contains(key) }
        func isPart(_ key: String) -> Bool { isNamed(key) || moments.contains(key) || isDoing(key, verb) || ["doing", "tegemine", "tegemist"].contains(key) }
        /// Only small words stand between `index` and a part of the name: "the | report", "to | Anna".
        func leadsToIt(_ index: Int) -> Bool { keys[index...].first { !aroundAName.contains($0) }.map(isPart) == true }
        guard keys.contains(where: { isNamed($0) || $0 == verb }) else { return nil }
        var said: [String] = []
        for (index, key) in keys.enumerated() {
            let pause = words.pauses[index] ? "," : ""
            if isPart(key) {
                if said.last == it { said.removeLast() }
                said.append(it + pause)
            } else if aroundAName.contains(key), leadsToIt(index) {
                continue
            } else if let day = ["today's": "today", "tonight's": "tonight", "tänane": "täna", "tänast": "täna"][key], leadsToIt(index + 1) {
                said.append(day)
            } else if key == verb, !["start", "run", "alusta", "käivita", "jooksuta"].contains(key) {
                said.append(estonian ? "tee" : "do")
            } else {
                said.append(key + pause)
            }
        }
        // Every single word, and not two in one ("nädalaaruanne").
        let isWhole = name.filter(request.keys.contains).allSatisfy { own in keys.contains { isForm($0, of: own, estonian: estonian) } }
        return (said.joined(separator: " "), isWhole)
    }

    /// The words a schedule goes by: "do my | weekly report", "saada | aruanne Annale". A word made of two of them counts too:
    /// "nädala aruanne", "nädalaaruanne".
    private static func nameWords(of request: LaterWords) -> [String] {
        let own = request.keys.dropFirst(request.keys.first.map(verbs.contains) == true ? 1 : 0).filter { !aroundAName.contains($0) && !aroundAnEnd.contains($0) }
        return own + zip(own, own.dropFirst()).map(+)
    }

    /// "Reports" and "Friday's" for "report" and "friday", "aruannet" and "aruande" for "aruanne".
    private static func isForm(_ key: String, of word: String, estonian: Bool) -> Bool {
        if key == word || key == word + "s" || key == word + "'s" || word == key + "s" { return true }
        guard estonian else { return false }
        let same = zip(key, word).prefix { $0 == $1 }.count
        return same >= 3 && same * 10 >= max(key.count, word.count) * 6
    }

    /// "Sending", "saatmine" for what `verb` says.
    private static func isDoing(_ key: String, _ verb: String) -> Bool {
        if key.hasSuffix("ing"), key.count > 4 { return key == verb + "ing" || key == verb.dropLast() + "ing" || verb.last.map { key == verb + String($0) + "ing" } == true }
        guard ["mine", "mist", "mise"].contains(where: key.hasSuffix) else { return false }
        return verb == "tee" ? key.hasPrefix("tege") : key.hasPrefix(verb) || verb == "saada" && key.hasPrefix("saatmi")
    }

    /// "Don't open", "ära ava": the verb itself follows. "Stop opening", "lõpeta avamine".
    private static func isBase(_ first: String) -> Bool { ["don't", "dont", "never", "ära", "ärge"].contains(first) }

    /// Whether it is about every time: "every Friday", "on Fridays", "any more", "reedeti", "enam".
    private static func comesBack(_ keys: [String]) -> Bool {
        keys.contains { everyTime.contains($0) || forGood.contains($0) || $0.hasSuffix("päeviti") } || zip(keys, keys.dropFirst()).contains { $0 == "any" && $1 == "more" }
    }

    private static func isMoment(_ key: String, _ moments: Set<String>) -> Bool {
        moments.contains(key) || SpokenNumber.single(key[...]).map { moments.contains("\($0)") } == true
            // "Reedel", "esmaspäeviti"
            || estonianDays.contains { key.hasPrefix($0) && moments.contains($0) }
    }

    /// What "every …" may say of a schedule, besides `times`.
    private static func everyTimes(of schedule: Schedule) -> Set<String> {
        func part(_ hour: Int) -> Set<String> {
            switch hour {
            case 4..<12: ["mornings", "hommik", "hommikul", "hommikuti"]
            case 12..<18: ["afternoons", "noon", "pärastlõuna", "pärastlõunal", "pärastlõunati", "lõunal"]
            default: ["evenings", "night", "nights", "midnight", "õhtu", "õhtul", "õhtuti", "öö", "öösel", "öösiti"]
            }
        }
        switch schedule.when {
        case .every(.daily(let hour, _)): return part(hour).union(["day", "days", "päev", "päeval"])
        case .every(.weekly(let days, let hour, _)): return part(hour).union(days == Recurrence.weekdays ? ["weekdays", "workday", "workdays", "tööpäev", "tööpäeval", "tööpäeviti", "argipäeval"] : ["week", "nädal"])
        case .every(.monthly(_, let hour, _)): return part(hour).union(["month", "kuu"])
        case .every(.interval(let minutes)): return ["hour", "hours", "tund", "tunni", "minutes", "minuti", "järel", "\(minutes)", "\(minutes / 60)"]
        case .clock, .moment: return []
        }
    }

    private static let endingIt: Set<String> = ["stop", "quit", "cancel", "delete", "remove", "don't", "dont", "never", "ära", "ärge", "lõpeta", "tühista", "kustuta", "eemalda"]
    private static let forGood: Set<String> = ["anymore", "enam"]
    private static let everyTime: Set<String> = [
        "every", "each", "iga", "igal", "sundays", "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays", "weekdays", "mornings", "afternoons", "evenings", "nights",
        "reedeti", "hommikuti", "pärastlõunati", "õhtuti", "öösiti",
    ]
    private static let estonianDays = ["pühapäev", "esmaspäev", "teisipäev", "kolmapäev", "neljapäev", "reede", "laupäev"]
    /// They say nothing of which one it is.
    private static let aroundAnEnd: Set<String> = [
        "the", "a", "an", "my", "our", "me", "i", "you", "it", "this", "that", "these", "those", "every", "each", "any", "more", "at", "on", "in", "for", "to", "of", "and", "with", "from", "is", "are", "what", "what's", "now", "please", "all", "o'clock",
        "anymore", "enam", "iga", "igal", "minu", "mu", "meie", "see", "seda", "selle", "mulle", "ja", "kell", "kella", "kl", "palun",
    ]
    /// Between a verb and a name, or inside one.
    private static let aroundAName: Set<String> = ["the", "a", "an", "my", "our", "your", "this", "that", "to", "for", "of", "with", "on", "in", "minu", "mu", "meie", "see", "seda", "selle"]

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
        "kl", "pool", "veerand", "lukusta", "prindi", "laadi", "helista", "kustuta", "liiguta", "salvesta", "liitu", "keera", "kirjuta", "uuenda", "ekspordi", "otsi", "loe", "tuleta", "sel",
    ]

    static func isEstonian(_ words: LaterWords) -> Bool {
        words.text.contains(where: { "õäöüÕÄÖÜ".contains($0) }) || words.keys.indices.contains { index in
            let key = words.keys[index]
            // "The pool lights", "the tee times"
            if key == "tee", index > 0, ["the", "a", "my", "our"].contains(words.keys[index - 1]) { return false }
            if key == "pool" { return index + 1 < words.count && (SpokenTime.isClock(words.keys[index + 1]) || SpokenTime.minutes(in: words.keys[index + 1]) != nil) }
            return estonianWords.contains(key)
        }
    }
}
