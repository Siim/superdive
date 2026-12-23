import Foundation

/// Why a watch can't start.
public enum WatchRefusal: Error, Sendable, Equatable {
    case tooMany
    case sensitive(app: String)
    /// The user hides the app from Superdive. Never with its name: what is said may go to the voice service.
    case hidden
    case minimized(app: String)
    case noWindow(app: String?)
    case noVision
    case noScreenRecording
}

/// What Superdive says about schedules and watches, in the language they were asked in.
public struct LaterCopy: Sendable {
    public var estonian: Bool
    public var calendar: Calendar
    /// "4:00 PM" instead of "16:00", as the Mac is set. Estonian always says 16:00.
    public var twelveHours: Bool

    public init(estonian: Bool = false, calendar: Calendar = .current, twelveHours: Bool = LaterCopy.macUsesTwelveHours) {
        self.estonian = estonian
        self.calendar = calendar
        self.twelveHours = twelveHours && !estonian
    }

    public static var macUsesTwelveHours: Bool { [.oneToTwelve, .zeroToEleven].contains(Locale.current.hourCycle) }

    private func pick(_ english: @autoclosure () -> String, _ estonian: @autoclosure () -> String) -> String {
        self.estonian ? estonian() : english()
    }

    // MARK: Names

    static let titleLength = 48

    /// What a schedule is called: "do my weekly report" is "Weekly report".
    public static func title(_ request: String) -> String {
        let words = LaterWords(request)
        var start = 0
        for lead in [["do", "my"], ["do", "the"], ["do", "a"], ["tee", "minu"], ["tee", "mu"], ["tee"]] where words.has(lead, at: 0) && words.count > lead.count {
            start = lead.count
            break
        }
        let title = capitalized(words.text(from: start))
        guard title.count > titleLength else { return title }
        let cut = title.prefix(titleLength)
        return (cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)).trimmingCharacters(in: .punctuationCharacters) + "…"
    }

    public static func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    // MARK: Times

    public func time(hour: Int, minute: Int) -> String {
        let minutes = (minute < 10 ? "0" : "") + "\(minute)"
        guard twelveHours else { return (hour < 10 ? "0" : "") + "\(hour):\(minutes)" }
        return "\(hour % 12 == 0 ? 12 : hour % 12):\(minutes) \(hour < 12 ? "AM" : "PM")"
    }

    private func at(_ hour: Int, _ minute: Int) -> String { pick("at ", "kell ") + time(hour: hour, minute: minute) }

    private static let englishDays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let estonianDays = ["pühapäeval", "esmaspäeval", "teisipäeval", "kolmapäeval", "neljapäeval", "reedel", "laupäeval"]
    private static let englishMonths = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
                                        "November", "December"]
    private static let estonianMonths = ["jaanuaril", "veebruaril", "märtsil", "aprillil", "mail", "juunil", "juulil", "augustil", "septembril",
                                         "oktoobril", "novembril", "detsembril"]

    private func day(_ weekday: Int) -> String { (estonian ? Self.estonianDays : Self.englishDays)[max(0, min(6, weekday - 1))] }

    /// "tomorrow at 08:00", "Friday, 25 December at 16:00".
    public func date(_ date: Date, now: Date) -> String {
        let parts = calendar.dateComponents([.month, .day, .weekday, .hour, .minute], from: date)
        let time = at(parts.hour ?? 0, parts.minute ?? 0)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        switch days {
        case 0: return pick("today ", "täna ") + time
        case 1: return pick("tomorrow ", "homme ") + time
        case -1: return pick("yesterday ", "eile ") + time
        default:
            let month = max(0, min(11, (parts.month ?? 1) - 1))
            return day(parts.weekday ?? 1) + pick(", \(parts.day ?? 1) \(Self.englishMonths[month]) ", ", \(parts.day ?? 1). \(Self.estonianMonths[month]) ") + time
        }
    }

    /// "every Friday at 16:00", "tomorrow at 08:00".
    public func when(_ when: LaterWhen, now: Date) -> String {
        switch when {
        case .moment(let date): return self.date(date, now: now)
        case .clock(let wall): return wall.date(in: calendar).map { self.date($0, now: now) } ?? ""
        case .every(.daily(let hour, let minute)): return pick("every day ", "iga päev ") + at(hour, minute)
        case .every(.weekly(let days, let hour, let minute)):
            let named: String = switch days {
            case Recurrence.weekdays: pick("weekday", "tööpäeval")
            case Recurrence.weekend: pick("Saturday and Sunday", "laupäeval ja pühapäeval")
            default: list(days.sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }.map(day))
            }
            return pick("every ", "igal ") + named + " " + at(hour, minute)
        case .every(.monthly(let day, let hour, let minute)):
            return pick("every month on the \(day)\(Self.ordinalEnding(day)) ", "iga kuu \(day). kuupäeval ") + at(hour, minute)
        case .every(.interval(let minutes)):
            if minutes == 60 { return pick("every hour", "iga tund") }
            if minutes % 60 == 0 { return pick("every \(minutes / 60) hours", "iga \(minutes / 60) tunni järel") }
            return pick("every \(minutes) minutes", "iga \(minutes) minuti järel")
        }
    }

    private static func ordinalEnding(_ day: Int) -> String {
        if (11...13).contains(day) { return "th" }
        return switch day % 10 { case 1: "st" case 2: "nd" case 3: "rd" default: "th" }
    }

    private func list(_ items: [String]) -> String {
        guard let last = items.last, items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + pick(" and ", " ja ") + last
    }

    private func hours(_ hours: Int) -> String {
        hours == 1 ? pick("1 hour", "1 tund") : pick("\(hours) hours", "\(hours) tundi")
    }

    private func next(_ date: Date?, now: Date) -> String { date.map { pick(" Next: ", " Järgmine: ") + self.date($0, now: now) + "." } ?? "" }

    // MARK: Schedules

    /// Said back as it was understood, with the next time.
    public func added(_ schedule: Schedule, now: Date) -> String {
        let line = Self.capitalized(when(schedule.when, now: now)) + ": " + schedule.request + "."
        guard schedule.when.repeats else { return line }
        return line + next(schedule.next(after: now, calendar: calendar), now: now)
    }

    /// "Do this every morning", and nobody can tell any more what "this" was, or it stays in its task (a sensitive app, the
    /// calendar).
    public var sayItInFull: String {
        pick("Superdive can't tell what to do then: say it in full, like “every weekday at 9 open Calendar”.",
             "Superdive ei tea, mida siis teha: ütle see täies pikkuses, näiteks „igal tööpäeval kell 9 ava Kalender“.")
    }

    public var tooOften: String { pick("Superdive can do something every 5 minutes at most.", "Superdive saab midagi teha kõige rohkem iga 5 minuti järel.") }
    public var tooMany: String {
        pick("There are \(LaterBook.maxSchedules) schedules already. Delete one in Settings › Later first.",
             "Ajastusi on juba \(LaterBook.maxSchedules). Kustuta mõni enne: Settings › Later.")
    }
    /// This copy of Superdive leaves schedules and watches to another one that is open (`SoleCopy`).
    public var elsewhere: String {
        pick("Another copy of Superdive is open and keeps your schedules and watches. Quit it first, or tell that one.",
             "Teine Superdive'i koopia on avatud ning hoiab sinu ajastusi ja jälgimisi. Sulge enne see või ütle sellele.")
    }
    public var notYours: String { pick("Only you can schedule something.", "Ajastada saad ainult sina ise.") }
    public var notSaved: String {
        pick("It couldn't be saved, so it wasn't started. Is the disk full?", "Seda ei saanud salvestada, seega jäi see tegemata. Kas ketas on täis?")
    }

    public func countdown(_ title: String, seconds: Int) -> String {
        pick("\(title) starts in \(seconds) s", "\(title) algab \(seconds) s pärast")
    }

    public func waiting(_ title: String, for hold: LaterHold) -> String {
        switch hold {
        case .typing: pick("\(title) waits until you stop typing", "\(title) ootab, kuni lõpetad tippimise")
        case .talking: pick("\(title) waits until you stop talking", "\(title) ootab, kuni lõpetad rääkimise")
        case .task: pick("\(title) waits for the running task", "\(title) ootab käimasoleva töö lõppu")
        case .locked: pick("\(title) waits until the Mac is unlocked", "\(title) ootab, kuni Mac on lukust lahti")
        }
    }

    /// An hour went by before it could start.
    public func skippedLate(due: Date, hold: LaterHold?, next: Date?, now: Date) -> String {
        let why = switch hold {
        case .locked: pick("the Mac was locked", "Mac oli lukus")
        case .typing, .talking: pick("you were busy", "sul oli tegemist")
        case .task: pick("another task was running", "teine töö käis")
        case nil: pick("the Mac was asleep or Superdive wasn't open", "Mac magas või Superdive polnud avatud")
        }
        return pick("Skipped. It was due \(date(due, now: now)), but \(why) for more than an hour after that.",
                    "Jäi vahele. See pidi algama \(date(due, now: now)), aga \(why) kauem kui tund aega pärast seda.") + self.next(next, now: now)
    }

    /// `next`: when it comes up again. A one-time one doesn't.
    public func skippedByUser(next: Date?, now: Date) -> String {
        next == nil ? pick("Skipped. It won't run.", "Jäi vahele. Seda enam ei tehta.") : pick("Skipped.", "Jäi vahele.") + self.next(next, now: now)
    }

    /// `next`: when one that repeats comes up again after that.
    public func putOff(until date: Date, next: Date? = nil, now: Date) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let isToday = calendar.isDate(date, inSameDayAs: now)
        let english = isToday ? time(hour: parts.hour ?? 0, minute: parts.minute ?? 0) : self.date(date, now: now)
        return pick("Put off until \(english).", "Lükatud edasi: \(isToday ? at(parts.hour ?? 0, parts.minute ?? 0) : english).") + self.next(next, now: now)
    }

    public var interrupted: String {
        pick("Superdive closed in the middle of it. It wasn't started again.", "Superdive sulgus poole pealt. Uuesti seda ei alustatud.")
    }

    /// How it went, with its reply, for a user who isn't looking at the HUD.
    public func ended(_ outcome: Outcome?) -> String {
        switch outcome {
        case .done(let reply?) where !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: return shortened(reply)
        case .done: return pick("Done.", "Tehtud.")
        case .failed(let reason): return shortened(reason)
        case .stopped(let text): return text.isEmpty ? pick("Stopped.", "Peatatud.") : text
        case nil: return pick("Ended.", "Lõppes.")
        }
    }

    /// How it went, as it is kept (`LaterRecord`): that it was done or why it wasn't. Its reply isn't kept: it may be the
    /// day's calendar, or a message it read out.
    public func kept(_ outcome: Outcome?) -> String {
        if case .done = outcome { return ended(.done(nil)) }
        return ended(outcome)
    }

    private func shortened(_ text: String) -> String {
        let text = SensitiveDataScanner.redact(in: text)
        return text.count > 240 ? text.prefix(240) + "…" : text
    }

    /// `step`: what the card is about. Nil for one that isn't about a risky step (an app that has to come to the front, or
    /// one the user hides, which goes without its name).
    public func needsOK(_ step: String?) -> String {
        step.map { pick("Waits for your OK: \($0)", "Ootab sinu luba: \($0)") } ?? pick("Waits for your OK.", "Ootab sinu luba.")
    }

    public func cancelled(_ titles: [String]) -> String { pick("Cancelled: ", "Tühistatud: ") + titles.joined(separator: ", ") + "." }

    public func whichOne(_ schedules: [Schedule], now: Date) -> String {
        pick("Several fit. Say which one, or cancel it in Settings › Later:", "Sobib mitu. Ütle, milline, või tühista see: Settings › Later:")
            + schedules.map { "\n• " + Self.capitalized(when($0.when, now: now)) + ": " + $0.request }.joined()
    }

    public func turnedAll(on: Bool, count: Int) -> String {
        guard count > 0 else { return pick("Nothing is scheduled.", "Midagi pole ajastatud.") }
        if on { return count == 1 ? pick("Your schedule is on.", "Ajastus on sees.") : pick("All \(count) schedules are on.", "Kõik \(count) ajastust on sees.") }
        return (count == 1 ? pick("Your schedule is off.", "Ajastus on väljas.") : pick("All \(count) schedules are off.", "Kõik \(count) ajastust on väljas."))
            + pick(" Say “start all schedules” to turn them on again.", " Ütle „käivita kõik ajastused“, et need uuesti sisse lülitada.")
    }

    public func overview(_ book: LaterBook, now: Date) -> String {
        guard !book.isEmpty else {
            return pick("Nothing is scheduled. Say something like “every weekday at 9 open Calendar”.",
                        "Midagi pole ajastatud. Ütle näiteks „igal tööpäeval kell 9 ava Kalender“.")
        }
        let schedules = book.schedules.map { schedule in
            "• " + Self.capitalized(when(schedule.when, now: now)) + ": " + schedule.request + (schedule.isOn ? "" : pick(" (off)", " (väljas)"))
        }
        return (schedules + book.watches.map { "• " + watching($0, now: now) }).joined(separator: "\n")
    }

    // MARK: Watches

    private func place(_ watch: Watch.Place) -> String {
        switch watch {
        case .window(let app, _, _, _): app
        case .downloads: pick("Downloads", "Allalaadimised")
        }
    }

    /// The user's words about themselves, said to them: "my order" is "your order".
    func echoed(_ text: String) -> String {
        let said = ["i": "you", "my": "your", "me": "you", "mine": "yours", "i've": "you've", "minu": "sinu", "mu": "su", "mulle": "sulle", "saan": "saad"]
        return text.split(separator: " ", omittingEmptySubsequences: false).map { said[$0.lowercased()] ?? String($0) }.joined(separator: " ")
    }

    public func watchStarted(_ watch: Watch, hours count: Int) -> String {
        let what = pick("Watching \(place(watch.place)) until \(echoed(watch.condition)), for \(hours(count)) at most.",
                        "Jälgin: \(place(watch.place)), kuni \(echoed(watch.condition)), kõige rohkem \(hours(count)).")
        return what + (watch.followUp.map { pick(" Then: ", " Siis: ") + $0 + "." } ?? "") + reminder(of: watch)
    }

    /// Told as a reminder, so nobody takes it for something Superdive does.
    private func reminder(of watch: Watch) -> String { reminder(watch.reminder) }

    public func reminder(_ words: String?) -> String {
        words.map { pick(" Reminder: ", " Meeldetuletus: ") + echoed($0) + "." } ?? ""
    }

    /// "Tell me when it's done" about Superdive's own task: no window is watched for that.
    public func willTell(reminder words: String?) -> String {
        pick("I'll tell you when it's done.", "Ütlen sulle, kui see on valmis.") + reminder(words)
    }

    /// The line in the menu and on the HUD: "Watching Final Cut Pro, 12 min".
    public func watching(_ watch: Watch, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(watch.startedAt) / 60))
        let time = minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
        return pick("Watching ", "Jälgin: ") + place(watch.place) + ", " + time
    }

    /// What became true, said as a fact: "the export finishes" is "The export has finished."
    public func fact(_ condition: String) -> String {
        let words = LaterWords(condition)
        let now = ["replies": "has replied", "answers": "has answered", "responds": "has responded", "writes": "has written", "get": "got", "comes": "has come", "goes": "has gone", "calls": "has called",
                   "vastab": "vastas", "kirjutab": "kirjutas", "lõpetab": "lõpetas", "lõpeb": "lõppes", "lõpevad": "lõppesid", "lõppeb": "lõppes", "saabub": "saabus", "ilmub": "ilmus", "tuleb": "tuli", "helistab": "helistas",
                   "muutub": "muutus", "ebaõnnestub": "ebaõnnestus", "õnnestub": "õnnestus", "peatub": "peatus", "algab": "algas", "valmib": "sai valmis",
                   "avaneb": "avanes", "sulgub": "sulgus", "jõuab": "jõudis"]
        var said = echoed(condition)
        if let index = words.keys.lastIndex(where: { now[$0] != nil || WatchQuestion.afterwards[$0] != nil }), index > 0,
           !["is", "are", "was", "be"].contains(words.keys[index - 1]), let after = now[words.keys[index]] ?? WatchQuestion.afterwards[words.keys[index]] {
            let rest = words.text(from: index + 1)
            said = echoed(words.text(0..<index)) + " " + after + (rest.isEmpty ? "" : " " + echoed(rest))
        }
        return Self.capitalized(said) + "."
    }

    /// What to tell with a follow-up that needs it: "send it to Anna" says nothing without the export it is about.
    public func context(for watch: Watch) -> String? {
        guard let followUp = watch.followUp, Self.needsContext(followUp) else { return nil }
        let fact = fact(watch.condition)
        guard case .window(let app, _, _, _) = watch.place else { return fact }
        return fact.dropLast() + " (\(app))."
    }

    /// "Send it to Anna", and not "do the same thing", which is about something else.
    public static func needsContext(_ followUp: String) -> Bool {
        let pointing: Set<String> = ["it", "this", "that", "them", "its", "see", "seda", "selle", "sellele", "need", "neid", "nende", "ta"]
        return LaterWords(followUp).keys.contains(where: pointing.contains)
    }

    /// The request as it is submitted: with its context in front, when it has one.
    public func submitted(_ schedule: Schedule) -> String {
        schedule.context.map { $0 + pick(" Now ", " Nüüd ") + schedule.request } ?? schedule.request
    }

    /// `file`: the finished download's name, for the screen only. What is said may go to the voice service, and what is
    /// kept stays in a file: both go without it.
    public func watchEnded(_ watch: Watch, _ end: WatchEnd, file: String? = nil, now: Date) -> String {
        let place = place(watch.place)
        switch end {
        case .happened(let already):
            let fact = file.map { pick("\($0) has finished downloading.", "\($0) on alla laaditud.") } ?? fact(watch.condition)
            return (already ? pick("Already so: ", "Juba nii: ") : "") + fact + (watch.followUp.map { pick(" Next: ", " Järgmisena: ") + $0 + "." } ?? "")
                + reminder(of: watch)
        case .gaveUp:
            return pick("The download stopped before it finished.", "Allalaadimine katkes enne lõppu.")
        case .closed:
            return pick("Stopped watching \(place): its window closed. It hadn't happened yet, as far as Superdive saw: \(echoed(watch.condition)).",
                        "Jälgimine lõppes, sest akent (\(place)) enam pole. Superdive ei näinud, et see oleks juhtunud: \(echoed(watch.condition)).")
        case .notAllowed:
            return watch.looksAtScreen
                ? pick("Stopped watching \(place): Superdive needs Screen Recording. Allow it in Setup.", "Jälgimine lõppes: Superdive vajab ekraani salvestamise luba. Anna see aknas Setup.")
                : pick("macOS doesn't let Superdive see your Downloads folder. Allow it in System Settings › Privacy & Security › Files and Folders.",
                       "macOS ei luba Superdive'il allalaadimiste kausta näha. Luba see: System Settings › Privacy & Security › Files and Folders.")
        case .appHidden:
            return pick("Stopped watching: that app is hidden from Superdive now.", "Jälgimine lõppes: see rakendus on nüüd Superdive'i eest peidetud.")
        case .appSensitive:
            return pick("Stopped watching \(place): it is on the list of sensitive apps now.", "Jälgimine lõppes (\(place)): see on nüüd tundlike rakenduste nimekirjas.")
        case .expired:
            return pick("Stopped watching \(place) after \(lasted(watch)). It hasn't happened: \(echoed(watch.condition)).",
                        "Jälgimine lõppes (\(place), \(lasted(watch))). Seda ei juhtunud: \(echoed(watch.condition)).")
        case .unseen:
            return pick("Stopped watching \(place) after \(lasted(watch)). Superdive couldn't look at the end, so it may have happened: \(echoed(watch.condition)).",
                        "Jälgimine lõppes (\(place), \(lasted(watch))). Superdive ei saanud lõpus vaadata, seega võis see juhtuda: \(echoed(watch.condition)).")
        }
    }

    private func lasted(_ watch: Watch) -> String { hours(max(1, Int((watch.until.timeIntervalSince(watch.startedAt) / 3600).rounded()))) }

    public func watchNews(_ watch: Watch, _ news: WatchNews) -> String {
        let place = place(watch.place)
        return switch news {
        case .stuck: pick("\(place) seems to show an error or a question. Superdive keeps watching.", "\(place): paistab viga või küsimus. Superdive jälgib edasi.")
        case .hidden: pick("Superdive can't see \(place)'s window: it is minimized. Open it, and watching goes on.",
                           "Superdive ei näe akent (\(place)): see on minimeeritud. Ava see, siis jälgimine jätkub.")
        case .unanswered: pick("The vision service isn't answering, so Superdive can't tell yet. It keeps trying.",
                               "Pildituvastus ei vasta, seega Superdive ei tea veel. See proovib edasi.")
        }
    }

    public func watchLost(_ watch: Watch) -> String {
        pick("Stopped watching \(place(watch.place)): its window closed while Superdive was restarting.",
             "Jälgimine lõppes (\(place(watch.place))): aken sulgus, kui Superdive taaskäivitus.")
    }

    public func refused(_ refusal: WatchRefusal) -> String {
        switch refusal {
        case .tooMany: pick("Superdive watches \(LaterBook.maxWatches) things at most. Say “stop watching”, or stop one in the menu bar.",
                            "Superdive jälgib korraga kuni \(LaterBook.maxWatches) asja. Ütle „lõpeta jälgimine“ või lõpeta mõni menüüribal.")
        case .sensitive(let app): pick("Superdive doesn't watch \(app): it is on the list of sensitive apps.", "Superdive ei jälgi rakendust \(app): see on tundlike rakenduste nimekirjas.")
        case .hidden: pick("That app is hidden from Superdive, so it can't watch it. You can change that in Settings › Hidden apps.",
                           "See rakendus on Superdive'i eest peidetud, seega ei saa seda jälgida. Muuda seda: Settings › Hidden apps.")
        case .minimized(let app): pick("\(app)'s window is minimized, so Superdive can't see it. Open it, then ask again.",
                                       "Aken (\(app)) on minimeeritud, seega Superdive ei näe seda. Ava see ja küsi uuesti.")
        case .noWindow(let app?): pick("\(app) has no window to watch.", "Rakendusel \(app) pole akent, mida jälgida.")
        case .noWindow(nil): pick("There is no window to watch. Click the app you mean, then ask again.", "Pole akent, mida jälgida. Klõpsa rakendusel, mida mõtled, ja küsi uuesti.")
        case .noVision: pick("Watching needs a vision engine. Add your Jev key in Setup first.", "Jälgimiseks on vaja pildituvastust. Lisa enne Jev võti aknas Setup.")
        case .noScreenRecording: pick("Superdive needs Screen Recording to watch a window. Allow it in Setup.", "Akna jälgimiseks vajab Superdive ekraani salvestamise luba. Anna see aknas Setup.")
        }
    }

    public func stoppedWatching(_ count: Int) -> String {
        count == 0 ? pick("Superdive isn't watching anything.", "Superdive ei jälgi praegu midagi.") : pick("Stopped watching.", "Jälgimine lõpetatud.")
    }
}

extension WatchLoop {
    /// Asks the vision engine the user chose: both questions in one request, about one picture.
    public static func asking(_ reflexes: @escaping @Sendable () async -> (any Reflexes)?) -> Ask {
        { question, observation in
            guard let reflexes = await reflexes() else { throw SuperdiveError.missingKey("Jev") }
            let answers = try await reflexes.check([question.isTrue] + (question.isStuck.map { [$0] } ?? []), in: observation).probabilities
            guard let isTrue = answers.first else { throw SuperdiveError.invalidOutput("no answer") }
            return (isTrue, answers.count > 1 ? answers[1] : 0)
        }
    }
}
