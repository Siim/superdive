import Foundation

/// The words for the calendar and the reminders, in English and Estonian. Only what reads with certainty, every word of
/// it: anything else ("remind me to call mum when I get home", "add this to my calendar") goes to the Brain, which writes
/// the same specs.
extension CalendarCommand {
    static func phrase(_ request: String, now: Date, calendar: Calendar) -> CalendarCommand? {
        guard let words = Word.command(request), let first = words.first?.key else { return nil }
        // Whole seconds, as the specs have them ("in 20 minutes").
        let reader = Reader(now: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)), calendar: calendar)
        if let addition = Addition(words) {
            return reader.command(addition)
        }
        return Word.estonianQuestions.contains(first) ? reader.estonianQuestion(words) : reader.englishQuestion(words)
    }

    /// Whether the request sets a reminder or adds to the calendar, also when only the Brain can read the rest of it. A
    /// time in it is when the reminder is due or the event is on, not when to carry the request out.
    public static func isAddition(_ request: String) -> Bool {
        Word.command(request).flatMap(Addition.init) != nil
    }

    // MARK: - Words

    fileprivate struct Word {
        /// As it was said, for titles.
        var said: Substring
        /// Lowercase, without the punctuation around it.
        var key: String

        /// The request without "please" and "can you" around it, or nil when its first word starts none of these commands.
        /// The first word alone decides for nearly everything else said, as this runs on every partial transcript.
        static func command(_ request: String) -> [Word]? {
            guard let first = request.split(maxSplits: 1, whereSeparator: \.isWhitespace).first, openers.contains(key(first)) else { return nil }
            var words = request.split(whereSeparator: \.isWhitespace).map { Word(said: $0, key: key($0)) }.filter { !$0.key.isEmpty }
            while let padding = leading.first(where: { $0[0] == words.first?.key && zip($0, words).allSatisfy { $0 == $1.key } && $0.count <= words.count }) {
                words.removeFirst(padding.count)
            }
            while let padding = trailing.first(where: { $0.last == words.last?.key && $0.count <= words.count && zip($0, words.suffix($0.count)).allSatisfy { $0 == $1.key } }) {
                words.removeLast(padding.count)
            }
            return words.isEmpty ? nil : words
        }

        static func key(_ word: Substring) -> String {
            word.lowercased().replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",;:!?.\"“”„«»()"))
        }

        private static let leading: [[String]] = [
            ["hey", "superdive"], ["superdive"], ["please"], ["can", "you"], ["could", "you"], ["would", "you"], ["just"], ["ok"],
            ["okay"], ["go", "ahead", "and"], ["palun"], ["okei"], ["kuule"], ["kas", "sa", "saaksid"], ["kas", "saaksid"],
            ["kas", "sa", "saad"], ["kas", "saad"],
        ]
        private static let trailing: [[String]] = [["please"], ["for", "me"], ["thanks"], ["thank", "you"], ["palun"], ["aitäh"]]

        static let estonianQuestions: Set<String> = ["mis", "mida", "millal", "kas", "olen", "loe", "millised", "missugused"]
        private static let englishQuestions: Set<String> = ["what", "what's", "whats", "when", "when's", "whens", "am", "do", "any", "how",
                                                            "how's", "tell", "read"]
        private static let additions: Set<String> = ["remind", "add", "put", "set", "create", "make", "tuleta", "tuletada", "lisa", "lisada",
                                                     "pane", "märgi", "kanna"]
        private static let openers = estonianQuestions.union(englishQuestions).union(additions).union(leading.compactMap(\.first))
    }

    // MARK: - Adding

    /// What a request adds, split into the words that name it and the ones that say when.
    fileprivate enum Addition {
        /// `when`: said before what to be reminded of ("tuleta mulle homme meelde …"). `what` may start or end with more of it.
        case reminder(when: [Word], what: [Word], Language)
        /// "Remind me at ten to five to call mum": only reading the time tells which "to" ends it.
        case reminderAfterTime([Word])
        /// `when`: said after "to my calendar".
        case event(when: [Word], what: [Word], Language)
        /// It adds something, but where to or what isn't sure: the Brain reads it.
        case unclear

        init?(_ words: [Word]) {
            let keys = words.map(\.key)
            switch keys[0] {
            case "remind" where keys.count > 2 && keys[1] == "me":
                guard let addition = Self.reminder(words[2...]) else { return nil }
                self = addition
            case "add", "set", "create", "make", "put":
                let start = keys.dropFirst().first.map { ["a", "me"].contains($0) } == true ? (keys.dropFirst(2).first == "a" ? 3 : 2) : 1
                if keys[0] != "put", keys.dropFirst(start).first == "reminder", keys.count > start + 1 {
                    guard let addition = Self.placedReminder(Array(words[(start + 1)...])) else { return nil }
                    self = addition
                    return
                }
                guard ["add", "put"].contains(keys[0]),
                      let end = keys.lastIndex(where: { $0 == "calendar" }), end >= 3, ["my", "the"].contains(keys[end - 1]),
                      ["to", "on", "onto", "in", "into"].contains(keys[end - 2]) else { return nil }
                self = Self.event(words, verb: 1, place: (end - 2)...end, .english)
            case "tuleta", "tuletada":
                guard let end = keys.firstIndex(of: "meelde") else { return nil }
                var what = words[(end + 1)...]
                if what.first?.key == "et" { what = what.dropFirst() }
                // "Tuleta meelde, mis ma eile tegin" asks something.
                guard !["mis", "mida", "kuidas", "kes", "keda", "kus", "miks", "millal", "kas"].contains(what.first?.key ?? "") else { return nil }
                self = .reminder(when: words[1..<end].filter { !["mulle", "mul", "palun"].contains($0.key) }, what: Array(what), .estonian)
            case "lisa", "lisada", "pane", "märgi", "kanna":
                if ["lisa", "lisada", "pane"].contains(keys[0]), keys.count > 2, keys[1] == "meeldetuletus" {
                    var what = words[2...]
                    // "lisa meeldetuletus minu kalendrisse helistada emale"
                    if let place = what.prefix(2).firstIndex(where: { $0.key == "kalendrisse" }), place == 2 || Self.estonianMine.contains(words[2].key) {
                        what = words[(place + 1)...]
                    }
                    let isSure = !what.isEmpty && !what.contains { ["kalendrisse", "nimekirja", "loendisse", "loetellu", "meeldetuletustesse"].contains($0.key) }
                    self = isSure ? .reminder(when: [], what: Array(what), .estonian) : .unclear
                    return
                }
                guard let end = keys.firstIndex(of: "kalendrisse") else { return nil }
                self = Self.event(words, verb: 1, place: (Self.estonianMine.contains(keys[end - 1]) ? end - 1 : end)...end, .estonian)
            default: return nil
            }
        }

        /// "add dentist on Friday to my calendar on Friday" and "add to my calendar dentist on Friday".
        private static func event(_ words: [Word], verb: Int, place: ClosedRange<Int>, _ language: Language) -> Addition {
            let after = Array(words[(place.upperBound + 1)...])
            // "Add to my calendar a reminder to call mum": which of the two it is to be isn't said.
            let what = place.lowerBound <= verb ? after[...] : words[verb..<place.lowerBound]
            if what.prefix(2).contains(where: { ["reminder", "meeldetuletus"].contains($0.key) }) { return .unclear }
            return place.lowerBound <= verb ? .event(when: [], what: after, language)
                : .event(when: after, what: Array(words[verb..<place.lowerBound]), language)
        }

        /// After "remind me" and "set a reminder": "to call mum tomorrow", "tomorrow at nine to call mum".
        private static func reminder(_ words: ArraySlice<Word>) -> Addition? {
            // "Remind me what we agreed" asks something.
            guard let first = words.first?.key,
                  !["what", "who", "how", "why", "where", "which", "when", "of", "whose", "if", "whether"].contains(first) else { return nil }
            return joiners.contains(first) ? .reminder(when: [], what: Array(words.dropFirst()), .english) : .reminderAfterTime(Array(words))
        }

        /// After "add a reminder", which may say where it goes: "to my calendar to call mum" isn't what to be reminded of. The
        /// Reminders app has them all, and Calendar shows them. Another list, or a place after what it is about ("to add lunch
        /// to my calendar"), is for the Brain.
        private static func placedReminder(_ words: [Word]) -> Addition? {
            var words = words
            if let place = place(in: words) {
                let name = words[(place.lowerBound + 2)...place.upperBound].map(\.key)
                guard [["calendar"], ["reminders"], ["reminders", "app"], ["reminders", "list"]].contains(name),
                      !words[..<place.lowerBound].contains(where: { joiners.contains($0.key) }) else { return .unclear }
                words.removeSubrange(place)
            }
            if words.first?.key == "for" { words.removeFirst() }
            return words.isEmpty ? .unclear : reminder(words[...])
        }

        /// "to my calendar", "on my to-do list".
        private static func place(in words: [Word]) -> ClosedRange<Int>? {
            for start in words.indices.dropLast(2) where ["to", "in", "into", "on", "onto"].contains(words[start].key) && ["my", "the", "our"].contains(words[start + 1].key) {
                let end = words[(start + 2)...].prefix(3).lastIndex { ["calendar", "reminders", "list", "app"].contains($0.key) }
                if let end { return start...end }
            }
            return nil
        }

        static let joiners: Set<String> = ["to", "about"]
        private static let estonianMine: Set<String> = ["mu", "minu", "mulle"]
    }

    // MARK: - Reading

    fileprivate struct Reader {
        var now: Date
        var calendar: Calendar

        func command(_ addition: Addition) -> CalendarCommand? {
            switch addition {
            case .unclear: return nil
            case .reminderAfterTime(let words):
                guard let joint = words.indices.last(where: { Addition.joiners.contains(words[$0].key) && time(Array(words[..<$0])) != nil }) else { return nil }
                return command(.reminder(when: Array(words[..<joint]), what: Array(words[(joint + 1)...]), .english))
            case .reminder(let before, let what, let language):
                guard let (title, when) = split(what, before: before) else { return nil }
                switch when {
                case nil: return CalendarCommand(.reminder(ReminderDraft(title: title)), language: language)
                case .once(let date, let timed)?:
                    return CalendarCommand(.reminder(ReminderDraft(title: title, due: timed ? .at(date) : .on(CalendarDay(date, calendar: calendar)))), language: language)
                case .every(let recurrence)?:
                    guard let repeats = CalendarRepeat(recurrence), let first = recurrence.next(after: now, calendar: calendar) else { return nil }
                    return CalendarCommand(.reminder(ReminderDraft(title: title, due: .at(first), repeats: repeats)), language: language)
                }
            case .event(let after, let what, let language):
                let articles: Set<String> = ["a", "an", "the"]
                let named = articles.contains(what.first?.key ?? "") ? Array(what.dropFirst()) : what
                guard let (title, when) = split(named, before: [], after: after, isEvent: true), let when else { return nil }
                switch when {
                case .once(let date, true):
                    return CalendarCommand(.event(EventDraft(title: title, time: hour(from: date))), language: language)
                case .once(let date, false):
                    let day = CalendarDay(date, calendar: calendar)
                    return CalendarCommand(.event(EventDraft(title: title, time: .days(first: day, last: day))), language: language)
                case .every(let recurrence):
                    guard let repeats = CalendarRepeat(recurrence), let first = recurrence.next(after: now, calendar: calendar) else { return nil }
                    return CalendarCommand(.event(EventDraft(title: title, time: hour(from: first), repeats: repeats)), language: language)
                }
            }
        }

        private func hour(from start: Date) -> EventDraft.Time { .at(start: start, end: start.addingTimeInterval(EventDraft.usualLength)) }

        /// The title in `what`, and the time in the words around it. Nil when any of it is unsure.
        private func split(_ what: [Word], before: [Word], after: [Word] = [], isEvent: Bool = false) -> (title: String, when: SpokenTime.When?)? {
            var title = what, first = before, last = after
            // The time may stand around the name: "tomorrow call mum at nine". `cut` finds one end at a time.
            for _ in 0..<2 {
                guard let part = cut(title) else { break }
                if part.atStart {
                    let joined = first + part.cut
                    if first.isEmpty, last.isEmpty {
                        // "Friday" alone may belong to the name ("Friday dinner", "reede aruanne").
                        if part.cut.count == 1, Self.days.contains(part.cut[0].key) { return nil }
                    } else if time(joined + last) == nil { break }
                    first = joined
                } else {
                    last = part.cut + last
                }
                title = part.rest
            }
            // "Tuleta mulle meelde homme, | et pean Annale helistama"
            if title.count > 1, title[0].key == "et" { title.removeFirst() }
            let said = first + last
            // "Every Thursday at four | send the agenda to Karin | on Monday" has two days, and both would count.
            if !first.isEmpty, !last.isEmpty, let front = halves(first), let back = halves(last), !front.isCompleted(by: back) { return nil }
            let when = said.isEmpty ? nil : time(said)
            // "… for two weeks", "… but not on weekends": it would come back all the same.
            if case .every(let recurrence)? = when, LaterGrammar.hasALimit(LaterWords(Self.text(title)), on: recurrence) { return nil }
            // "Berlin trip for two days" isn't on for one.
            if isEvent, SpokenTime.saysHowLong(title.map(\.key)) { return nil }
            // "At five | or six", "kella viie | paiku": the time goes on, and the name would begin with the rest of it.
            if !first.isEmpty, let start = title.first?.key,
               Self.goingOn.contains(start) || start == "läbi" && title.count > 1 && SpokenNumber.single(title[1].key[...]) != nil { return nil }
            guard said.isEmpty || when != nil, let name = name(title, when: when) else { return nil }
            // "Buy tickets for the concert | on Friday at seven": then it starts, and nobody wants to be reminded only then.
            if !isEvent, first.isEmpty, when != nil, let last = title.last?.key, LaterGrammar.isAnEvent(last),
               title.contains(where: { ["for", "about"].contains($0.key) }) || last.hasSuffix("le") { return nil }
            return (name, when)
        }

        /// The words `SpokenTime` reads as a time at the start or the end of `words`, and the ones it leaves.
        private func cut(_ words: [Word]) -> (rest: [Word], cut: [Word], atStart: Bool)? {
            let text = Self.timeText(words)
            guard let match = SpokenTime.find(in: text, now: now, calendar: calendar) else { return nil }
            let kept = match.rest.split(separator: " ").count
            guard kept > 0, kept < words.count else { return nil }
            return text.hasPrefix(match.rest) ? (Array(words.prefix(kept)), Array(words.dropFirst(kept)), false)
                : (Array(words.suffix(kept)), Array(words.dropLast(kept)), true)
        }

        /// `words` when all of them are one time.
        private func time(_ words: [Word]) -> SpokenTime.When? {
            SpokenTime.whole(Self.timeText(words), now: now, calendar: calendar)
        }

        /// Which parts of a time `words` say.
        private func halves(_ words: [Word]) -> SpokenTime.Said? { SpokenTime.said(Self.timeText(words), now: now, calendar: calendar) }

        /// The words with "at" before a written hour that stands there without it: "call mum 17:30", "17.30 jaama minna". A
        /// verse and the size of a picture look the same: "read John 3:16".
        private static func timeText(_ words: [Word]) -> String {
            let text = text(words)
            if let first = words.first, SpokenTime.isWrittenHour(first.key) { return "at " + text }
            // "Call mum | ten to six", and not "chapters ten to twelve"
            let tail = words.suffix(3).map(\.key), before = words.dropLast(3).last?.key ?? ""
            if tail.count == 3, tail[1] == "to", ["five", "ten", "twenty"].contains(tail[0]), SpokenNumber.single(tail[2][...]).map({ (1...12).contains($0) }) == true,
               !numbered.contains(before), !["at", "for", "from", "between"].contains(before) {
                return Self.text(words.dropLast(3)) + " at " + Self.text(words.suffix(3))
            }
            guard words.count > 1, let last = words.last, last.key.wholeMatch(of: /[0-9]{1,2}:[0-5][0-9]/) != nil, !readers.contains(words[0].key),
                  words[words.count - 2].key.first?.isLetter == true, !["at", "kell", "kella", "kl"].contains(words[words.count - 2].key) else { return text }
            return Self.text(words.dropLast()) + " at " + last.said
        }
        private static let readers: Set<String> = ["read", "study", "learn", "watch", "play", "open", "export", "crop", "loe", "lugeda", "vaata", "vaadata", "ava", "avada", "õppida"]

        private static func text(_ words: some Sequence<Word>) -> String { words.map(\.said).joined(separator: " ") }

        /// The title these words make, or nil when they may say more than what to call it: a time that wasn't read, a
        /// condition, a second sentence, or something only the screen explains ("this").
        private func name(_ words: [Word], when: SpokenTime.When?) -> String? {
            let hasTime = when != nil
            // "Tomorrow at lunchtime", "homme lõunaks": the day alone would lose that.
            if case .once(_, timed: false)? = when, words.contains(where: { Self.mealtimes.contains($0.key) }) { return nil }
            guard let last = words.last, words.count <= 40, !Self.openEnds.contains(last.key), !SpokenTime.saysMore(words.map(\.key)) else { return nil }
            // "First thing | tomorrow", "nine | sharp": it says when, too.
            if Self.nearTimes.contains(last.key) || words.suffix(2).map(\.key) == ["first", "thing"] || Self.mayBeAnHour(words) { return nil }
            for (index, word) in words.enumerated() {
                let before = index > 0 ? words[index - 1].key : "", after = index + 1 < words.count ? words[index + 1].key : ""
                if Self.unsure.contains(word.key) { return nil }
                // "The Friday report" is a name; "on Friday" is a time.
                if Self.days.contains(word.key), !["the", "my", "our", "his", "her", "their"].contains(before), !Self.estonianDayNames.contains(word.key) { return nil }
                if ["this", "next", "järgmisel", "sel", "the"].contains(before), ["week", "month", "year", "weekend", "morning", "afternoon", "evening", "night",
                                                                         "nädalal", "kuul", "aastal"].contains(word.key) { return nil }
                // "By nine", "from twelve to one": a time this doesn't read.
                if Self.timeLeads.contains(before), word.key.first?.isNumber == true || Self.halves.contains(word.key) || SpokenNumber.single(word.key[...]) != nil { return nil }
                // "Feed the cat morning and evening". "Movie night" is a thing.
                let parts: Set<String> = ["morning", "noon", "afternoon", "evening", "night"]
                if parts.contains(word.key), ["and", "or"].contains(after), index + 2 < words.count, parts.contains(words[index + 2].key) { return nil }
                // Saved without a time, "call mum at Christmas" would never come up.
                if !hasTime, Self.occasions.contains(word.key) || ["at", "during", "over"].contains(before) && Self.partsOfADay.contains(word.key)
                    || word.key == "birthday" && index > 1 && words[index - 2].key == "on" { return nil }
                if word.key.first?.isNumber == true {
                    if SpokenTime.months.contains(before) || SpokenTime.months.contains(after) { return nil }
                    if word.key.contains(where: { ":.".contains($0) }) || word.key.last.map({ "mhdt".contains($0) }) == true { return nil }
                    if after.isEmpty == false, word.said.hasSuffix(".") { return nil }
                }
                // Two sentences, or a list of things to do.
                if index + 1 < words.count, let end = word.said.last, ".!?;".contains(end),
                   word.key.count > 3 || word.key.count == 3 && word.key != "mrs" && words[index + 1].said.first?.isUppercase == true { return nil }
            }
            let said = Self.text(words).trimmingCharacters(in: CharacterSet(charactersIn: " ,;:!?.–—-\"“”„«»"))
            guard let start = said.first, said.count > 1 else { return nil }
            return start.uppercased() + said.dropFirst()
        }

        /// Whether a number at an end of the name is most likely an hour: "call mum | five thirty", "call mum | 5 30", "9 | emale
        /// helistada", "koosolek | 10-11". "Two pizzas", "page 5" and "a table for seven" count or name something.
        private static func mayBeAnHour(_ words: [Word]) -> Bool {
            let keys = words.map(\.key)
            // "Laud neljale" is for four people.
            func isHour(_ word: String) -> Bool { !word.hasSuffix("le") && (Int(word) ?? SpokenNumber.single(word[...])).map { (0...59).contains($0) } ?? false }
            // "Call mum | 5 to 6", and not "pages 5 to 10"
            if keys.count > 3, keys[keys.count - 2] == "to", isHour(keys[keys.count - 3]), isHour(keys[keys.count - 1]), !numbered.contains(keys[keys.count - 4]) { return true }
            if keys.contains(where: { $0.wholeMatch(of: /[0-9]{1,2}[-–][0-9]{1,2}/) != nil }), !keys.contains(where: numbered.contains) { return true }
            if keys.count > 1, isHour(keys[0]), isHour(keys[1]) || keys[1].hasSuffix("le") && keys[1].count > 3 { return true }
            guard keys.count > 1, isHour(keys[keys.count - 1]) else { return false }
            let before = keys[keys.count - 2]
            // "Pay 50", "iPhone 17"
            if Int(keys[keys.count - 1]).map({ $0 > 24 }) == true, !isHour(before) { return false }
            if words[words.count - 2].said.dropFirst().contains(where: \.isUppercase), words[words.count - 2].said.first?.isLowercase == true { return false }
            return !numbered.contains(before) && !["for", "of", "with", "than", "and", "to", "ja", "kuni"].contains(before)
        }
        /// A number after one of these is its own.
        private static let numbered: Set<String> = [
            "page", "pages", "chapter", "chapters", "episode", "episodes", "season", "part", "number", "room", "level", "step", "version", "volume", "gate", "platform", "line", "bus",
            "tram", "lesson", "unit", "section", "question", "questions", "exercise", "exercises", "problem", "row", "track", "floor", "size", "form", "article", "block", "door", "building",
            "phase", "sprint", "task", "ticket", "issue", "invoice", "day", "week", "no",
            "lehekülg", "leheküljed", "lehed", "leht", "peatükk", "peatükid", "peatükki", "osa", "osad", "hooaeg", "hooaega", "tuba", "ruum", "number", "nr", "buss", "bussi", "ülesanne", "ülesanded", "samm",
            "arve", "korrus", "uks", "maja", "vihik", "tund", "klass", "tase",
        ]
        /// After a time in front these are more of it: "at five | or six", "kell viis | läbi viisteist".
        private static let goingOn: Set<String> = ["and", "or", "ja", "või", "paiku", "ringis", "kandis", "ajal", "ish", "sharp", "täpselt", "järel", "tagant"]

        /// Names of days in both languages, in the forms that say when and the ones that don't.
        private static let days: Set<String> = {
            let english = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
            let plain = estonianDayNames.map { $0 == "reede" ? $0 : String($0.dropLast()) }
            let when = estonianDayNames.flatMap { day in ["l", "ks", "ni", "st"].map { day + $0 } }
            return estonianDayNames.union(english + english.map { $0 + "s" } + plain + plain.map { $0 == "reede" ? "reedeti" : $0 + "iti" } + when)
        }()
        /// The forms without an ending belong to a name in Estonian ("reede aruanne").
        private static let estonianDayNames: Set<String> = ["esmaspäeva", "teisipäeva", "kolmapäeva", "neljapäeva", "reede", "laupäeva", "pühapäeva"]
        private static let timeLeads: Set<String> = ["at", "from", "till", "until", "by", "around", "about", "between", "in", "past", "kell", "kella", "kl", "umbes", "kuni", "alates"]
        /// "At half three".
        private static let halves: Set<String> = ["half", "quarter", "pool", "veerand", "kolmveerand"]
        private static let occasions: Set<String> = [
            "weekend", "weekends", "christmas", "xmas", "easter", "midsummer", "thanksgiving", "halloween", "bedtime", "lunchtime", "dinnertime", "dawn",
            "sunrise", "sunset", "dusk", "overnight", "twice", "often", "sometimes",
            "jõuludel", "jõuluks", "jõuludeks", "jõululaupäeval", "jaanipäeval", "jaanipäevaks", "jaaniõhtul", "sünnipäeval", "sünnipäevaks", "lõunaks", "lõunapausil",
            "vahel", "tihti", "korda", "kuskil", "magamaminekuks", "tööpäeva",
        ]
        private static let mealtimes: Set<String> = ["bedtime", "lunchtime", "dinnertime", "dawn", "sunrise", "sunset", "dusk", "overnight", "lõunaks", "lõunapausil"]
        private static let nearTimes: Set<String> = ["early", "late", "latest", "sharp", "exactly", "promptly", "vara", "varakult", "hilja", "täpselt"]
        private static let partsOfADay: Set<String> = ["lunch", "dinner", "breakfast", "work", "home", "school"]
        private static let openEnds: Set<String> = ["to", "past", "from", "at", "until", "till", "on", "in", "for", "by", "and", "or", "with", "the", "a", "an", "my",
                                                    "is", "are", "of", "about", "than", "that", "around", "umbes", "oli",
                                                    "ja", "või", "ning", "kuni", "kell", "et", "alates"]
        /// Words that say when, on what condition, or that point at the screen.
        private static let unsure: Set<String> = [
            "today", "tomorrow", "tonight", "yesterday", "noon", "midnight", "o'clock", "am", "pm", "a.m", "p.m", "every", "each", "daily", "weekly",
            "monthly", "yearly", "when", "whenever", "after", "before", "until", "till", "once", "if", "while", "unless", "then", "later", "soon",
            "minutes", "hours", "hour", "minute", "this", "these", "those", "it", "here", "them",
            "january", "february", "april", "june", "july", "september", "october", "november", "december",
            // "When I get home", in one word.
            "jõudes", "minnes", "tulles", "lahkudes", "ärgates", "lõpetades",
            "täna", "homme", "ülehomme", "eile", "homseks", "tänaseks", "kell", "kella", "kl", "hommikul", "hommikuks", "õhtul", "õhtuks", "lõunal", "öösel",
            "pärast", "enne", "peale", "kui", "kuni", "siis", "igal", "iga", "hiljem", "minuti", "minutit", "tunni", "tundi", "keskpäeval", "nädalavahetusel",
            "seda", "see", "selle", "need", "neid", "siia", "siin", "invite", "kutsu",
            "jaanuaril", "veebruaril", "märtsil", "aprillil", "juunil", "juulil", "augustil", "septembril", "oktoobril", "novembril", "detsembril",
        ]

        // MARK: Questions

        /// Every word must be one these questions are made of, or part of the time.
        private func rest(_ words: [Word], without fillers: Set<String>) -> [Word]? {
            let rest = words.filter { !fillers.contains($0.key) }
            return rest.count <= 8 ? rest : nil
        }

        func englishQuestion(_ words: [Word]) -> CalendarCommand? {
            let keys = words.map(\.key)
            switch keys[0] {
            case "am":
                guard keys.count >= 3, keys[1] == "i", ["free", "busy", "available"].contains(keys[2]) else { return nil }
                let said = Array(words[3...])
                return (said.isEmpty ? instant(now) : span(said)).map { CalendarCommand(.free($0)) }
            // "How do I schedule a meeting" wants to be shown.
            case "how" where !["does", "is"].contains(keys.dropFirst().first ?? ""): return nil
            case "do" where keys.dropFirst().first != "i": return nil
            default: break
            }
            let all = Set(keys)
            let calendar = !all.isDisjoint(with: ["calendar", "schedule", "agenda"])
            let things = !all.isDisjoint(with: ["meeting", "meetings", "event", "events", "appointment", "appointments", "plans"])
            let mine = !all.isDisjoint(with: ["my", "i"])
            let have = all.contains("i") && all.contains("have")
            let reminders = all.contains("reminders")
            let myDay = zip(keys, keys.dropFirst()).contains { $0 == "my" && ["day", "week"].contains($1) }
            guard calendar || things || have || reminders || myDay, !(all.contains("agenda") && things), var said = rest(words, without: Self.englishFillers) else { return nil }
            if myDay, let index = keys.firstIndex(where: { $0 == "day" || $0 == "week" }) {
                // "What does my week look like"
                guard keys[index - 1] == "my" else { return nil }
                said.removeAll { $0.key == "day" || $0.key == "week" }
                if keys[index] == "week" { return said.isEmpty ? CalendarCommand(.agenda(week(0), details: false)) : nil }
            }
            if said.contains(where: { $0.key == "next" }), said.count == 1 {
                let asked = ["what's", "whats", "what", "when", "when's", "whens"].contains(keys[0])
                return asked && (things || calendar) && mine ? CalendarCommand(.next) : nil
            }
            let time = said.isEmpty ? nil : span(said)
            guard said.isEmpty || time != nil else { return nil }
            if reminders {
                guard mine, !calendar, !things else { return nil }
                return CalendarCommand(.reminders(until: time?.end))
            }
            // "When is my meeting" wants one the Brain picks out, and "read my plans" may be about a page.
            guard !keys[0].hasPrefix("when"), calendar || !["read", "tell"].contains(keys[0]) else { return nil }
            guard calendar && (mine || time != nil) || things && mine || have && time != nil || myDay || things && keys[0] == "any" && time != nil else { return nil }
            return CalendarCommand(.agenda(time ?? day(0), details: false))
        }

        private static let englishFillers: Set<String> = [
            "what's", "whats", "what", "when", "when's", "whens", "how", "how's", "is", "are", "on", "in", "my", "the", "do", "does", "i", "have", "got", "there",
            "anything", "any", "for", "look", "like", "of", "tell", "me", "read", "out", "a", "an", "time", "due", "meeting", "meetings", "event", "events",
            "appointment", "appointments", "plans", "calendar", "schedule", "agenda", "scheduled", "planned", "reminders",
        ]

        func estonianQuestion(_ words: [Word]) -> CalendarCommand? {
            let keys = words.map(\.key)
            let all = Set(keys)
            let calendar = !all.isDisjoint(with: ["kalendris", "päevakavas", "plaanis", "kalender", "päevakava"])
            let things = !all.isDisjoint(with: ["koosolek", "koosolekut", "koosolekud", "koosolekuid", "kohtumine", "kohtumist", "kohtumised", "kohtumisi",
                                                "sündmus", "sündmust", "sündmused", "sündmusi"])
            let mine = !all.isDisjoint(with: ["mul", "mu", "minu"])
            let free = !all.isDisjoint(with: ["vaba", "hõivatud"])
            let reminders = !all.isDisjoint(with: ["meeldetuletused", "meeldetuletusi", "meeldetuletust"])
            guard calendar || things || free || reminders || mine && all.contains("on"), let said = rest(words, without: Self.estonianFillers) else { return nil }
            if free {
                guard keys[0] == "kas" || keys.starts(with: ["olen", "ma"]), all.contains("olen") || mine, !things, !calendar, !reminders else { return nil }
                return (said.isEmpty ? instant(now) : span(said)).map { CalendarCommand(.free($0), language: .estonian) }
            }
            if said.count == 1, ["järgmine", "järgmisena", "järgmist"].contains(said[0].key) {
                return (things || calendar) && ["mis", "millal"].contains(keys[0]) ? CalendarCommand(.next, language: .estonian) : nil
            }
            let time = said.isEmpty ? nil : span(said)
            guard said.isEmpty || time != nil, keys[0] != "millal" else { return nil }
            if reminders { return mine && !things && !calendar ? CalendarCommand(.reminders(until: time?.end), language: .estonian) : nil }
            guard calendar && (mine || time != nil) || things && mine || mine && time != nil else { return nil }
            return CalendarCommand(.agenda(time ?? day(0), details: false), language: .estonian)
        }

        private static let estonianFillers: Set<String> = [
            "mis", "mida", "millal", "kas", "loe", "millised", "missugused", "mul", "mu", "minu", "ma", "on", "olen", "kalendris", "päevakavas", "plaanis",
            "kalender", "päevakava", "midagi", "kõik", "veel", "ka", "ette", "aega", "vaba", "hõivatud", "mingeid", "mingi", "mõni",
            "koosolek", "koosolekut", "koosolekud", "koosolekuid", "kohtumine", "kohtumist", "kohtumised", "kohtumisi", "sündmus", "sündmust", "sündmused",
            "sündmusi", "meeldetuletused", "meeldetuletusi", "meeldetuletust",
        ]

        // MARK: Spans

        /// The time a question is about, when `words` are nothing but that: a day, a part of one, a week, or an hour from a
        /// time of day.
        private func span(_ words: [Word]) -> DateInterval? {
            let keys = words.map(\.key)
            let plain = keys.filter { !["on", "in", "the", "for", "over", "sel", "see"].contains($0) }
            switch plain {
            case ["this", "week"], ["nädalal"], ["nädal"]: return week(0)
            case ["next", "week"], ["järgmisel", "nädalal"], ["järgmine", "nädal"]: return week(1)
            case ["weekend"], ["this", "weekend"], ["nädalavahetusel"], ["nädalavahetus"]: return weekend()
            case ["now"], ["right", "now"], ["praegu"]: return instant(now)
            default: break
            }
            // "Tomorrow afternoon", "this evening". With a time of day ("at 8 in the evening") it is that time.
            if let index = plain.firstIndex(where: { Self.parts[$0] != nil }), let hours = Self.parts[plain[index]] {
                var other = plain
                other.remove(at: index)
                if other == ["this"] { other = [] }
                if let day = other.isEmpty ? day(0) : wholeDay(other) {
                    let middle = CalendarDay(day.start, calendar: calendar).start(in: calendar)
                    func at(_ hour: Int) -> Date { hour == 24 ? day.end : calendar.date(bySettingHour: hour, minute: 0, second: 0, of: middle) ?? middle }
                    return DateInterval(start: hours.lowerBound == 0 ? day.start : at(hours.lowerBound), end: at(hours.upperBound))
                }
            }
            if let day = wholeDay(plain) { return day }
            guard case .once(let date, true)? = time(words) ?? time(words.filter { plain.contains($0.key) }) else { return nil }
            return instant(date)
        }

        private func wholeDay(_ keys: [String]) -> DateInterval? {
            guard case .once(let date, false)? = SpokenTime.whole(keys.joined(separator: " "), now: now, calendar: calendar) else { return nil }
            return day(of: date)
        }

        /// "Afternoon" and "evening" of a day; the ones `CalendarAnswers` says by name.
        private static let parts: [String: ClosedRange<Int>] = [
            "morning": 0...12, "hommikul": 0...12, "hommik": 0...12, "afternoon": 12...18, "pärastlõunal": 12...18,
            "evening": 18...24, "tonight": 18...24, "õhtul": 18...24, "õhtu": 18...24,
        ]

        private func instant(_ date: Date) -> DateInterval { DateInterval(start: date, duration: EventDraft.usualLength) }
        private func day(_ offset: Int) -> DateInterval { day(of: calendar.date(byAdding: .day, value: offset, to: now) ?? now) }
        private func day(of date: Date) -> DateInterval {
            let day = CalendarDay(date, calendar: calendar)
            return DateInterval(start: day.start(in: calendar), end: day.adding(1, in: calendar).start(in: calendar))
        }

        /// This week from today on, or the whole one `offset` weeks from now.
        private func week(_ offset: Int) -> DateInterval {
            let date = calendar.date(byAdding: .weekOfYear, value: offset, to: now) ?? now
            guard let week = calendar.dateInterval(of: .weekOfYear, for: date) else { return day(offset * 7) }
            return offset == 0 ? DateInterval(start: day(0).start, end: week.end) : week
        }

        private func weekend() -> DateInterval? {
            if let weekend = calendar.dateIntervalOfWeekend(containing: now) { return DateInterval(start: day(0).start, end: weekend.end) }
            return calendar.nextWeekend(startingAfter: now)
        }
    }
}
