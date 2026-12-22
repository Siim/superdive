import Foundation

/// What "send" sends, and to whom. A time after it says when to send only when that is all there is: "send the report to
/// Anna | tomorrow at nine", "saada kiri Annale | kell viis". With more after the recipient it may be what the message says:
/// "saada kiri Annale, kohtume | homme kell üheksa", "send a message to Mark new time | tomorrow at ten".
enum Sending {
    /// Whether `request` is a thing, and at most who gets it.
    static func isAll(_ request: LaterWords) -> Bool {
        guard let sent = Sent(request) else { return false }
        return sent.hasAThing && !sent.hasMore
    }

    /// Whether it is a message with its words after it.
    static func hasItsWords(_ request: LaterWords) -> Bool { Sent(request).map { $0.isAMessage && $0.hasMore } ?? false }

    static func isAMessage(_ request: LaterWords) -> Bool { Sent(request)?.isAMessage ?? false }

    /// "Save a note call Anna | at three", "avalda postitus pood avatakse | reedel kell kümme", "update my status to back | at
    /// three": the time is most likely in what it says. "Publish the post on LinkedIn" says where.
    static func isANoteWithItsWords(_ request: LaterWords) -> Bool {
        let keys = request.keys
        guard let verb = keys.first, ["save", "publish", "post", "update", "do", "put", "change", "salvesta", "avalda", "uuenda", "tee", "pane"].contains(verb),
              let index = keys.indices.dropFirst().first(where: { notes.contains(keys[$0]) }), index + 1 < keys.count else { return false }
        let after = keys[(index + 1)...], next = keys[index + 1]
        if verb.last == "a" || ["tee", "pane"].contains(verb) {
            return !after.allSatisfy { key in ["ära", "üles", "uuesti", "välja", "valmis", "kinni", "kausta", "lahti"].contains(key) || ["sse", "s", "le", "l"].contains(where: key.hasSuffix) }
        }
        // "The post draft", "the note app"
        if copies.contains(next) || ["app", "file", "page", "document", "window"].contains(next) { return false }
        guard ["on", "in", "to", "for", "from", "with", "again", "about", "and", "back", "up", "away"].contains(next) else { return true }
        return ["status", "title", "headline"].contains(keys[index]) && next == "to" || after.contains(where: LaterGrammar.verbs.contains)
    }

    private struct Sent {
        /// A letter, a message: it has words of its own. A report has them already.
        var isAMessage = false
        /// What is sent was said in a way that can't be a part of the message ("the slides", "aruanne").
        var hasAThing = false
        /// Something follows that is neither.
        var hasMore = false

        init?(_ request: LaterWords) {
            guard let verb = request.keys.first, ["send", "saada"].contains(verb) else { return nil }
            let request = Sending.withoutItsWay(request)
            if verb == "send" { readEnglish(request) } else { readEstonian(request) }
        }

        // MARK: English

        private mutating func readEnglish(_ words: LaterWords) {
            let keys = words.keys
            guard keys.count > 1 else { return }
            hasAThing = determiners.contains(keys[1])
            if !hasAThing, let start = keys.indices.dropFirst(2).prefix(2).first(where: { determiners.contains(keys[$0]) }), start == 2 || words.isName(2) {
                // "Send Karin the report". "Send Anna a message" has no words yet: the time may be one of them.
                isAMessage = keys[start...].contains(where: letters.contains)
                hasAThing = !isAMessage && keys.count - start <= 5 && !keys[start...].contains { notInARecipient.contains($0) || LaterGrammar.verbs.contains($0) }
                hasMore = words.pauses.dropFirst().dropLast().contains(true) || isAMessage && keys.last.map(letters.contains) != true
                return
            }
            let to = keys.firstIndex(of: "to") ?? keys.count
            // "The message draft" is a draft.
            let letter = keys[1..<to].indices.first { letters.contains(keys[$0]) && !($0 + 1 < to && copies.contains(keys[$0 + 1])) }
            isAMessage = letter != nil
            if let letter, letter + 1 < to, keys[letter + 1] != "with" { hasMore = true }
            // "The report, the slides and the invoice" is a list.
            if (1..<to).contains(where: { words.pauses[$0] && $0 + 1 < keys.count && keys[$0 + 1] != "to" && !determiners.contains(keys[$0 + 1]) && !LaterGrammar.joiners.contains(keys[$0 + 1]) }) { hasMore = true }
            guard to < keys.count else { return }
            // "Send an email to Karin | with the report"
            var words = words
            if let with = keys[to...].firstIndex(of: "with"), with > to + 1, with + 2 < keys.count, keys.count - with <= 4, determiners.contains(keys[with + 1]),
               !keys[(with + 1)...].contains(where: notInARecipient.contains) {
                words = LaterWords(words.text(0..<with))
            }
            hasMore = hasMore || !isARecipient(words, from: to + 1)
        }

        /// "Anna", "Anna Tamm", "my new boss", "Anna and Mark". Said about a message, a second word has to be a part of the
        /// name: "Mark free" is Mark, and what to tell him.
        private func isARecipient(_ words: LaterWords, from start: Int) -> Bool {
            let keys = words.keys[start...]
            guard (1...5).contains(keys.count), !keys.contains(where: notInARecipient.contains),
                  !keys.dropFirst().contains(where: { ["her", "him", "them", "me", "us", "you"].contains($0) }) else { return false }
            for index in keys.indices.dropFirst() {
                if words.pauses[index - 1], !words.isName(index) { return false }
                if LaterGrammar.verbs.contains(keys[index]), !words.isName(index) { return false }
            }
            let isNamed = ["the", "my", "our", "all", "everyone"].contains(keys[start])
            guard isAMessage else { return isNamed || keys.count <= 2 || keys.indices.dropFirst().allSatisfy { words.isName($0) || LaterGrammar.joiners.contains(keys[$0]) } }
            if isNamed, keys.count <= 2 || keys.count == 3 && groups.contains(keys[start + 2]) { return true }
            // "My best friend", "my sister Karin"
            if isNamed, let person = keys.indices.dropFirst().last(where: { people.contains(keys[$0]) }), keys[(person + 1)...].indices.allSatisfy(words.isName) { return true }
            return keys.indices.dropFirst().allSatisfy { words.isName($0) || LaterGrammar.joiners.contains(keys[$0]) || LaterGrammar.joiners.contains(keys[$0 - 1]) }
        }

        // MARK: Estonian

        private mutating func readEstonian(_ words: LaterWords) {
            let keys = words.keys
            var end = keys.count
            // "Saada kiri ära"
            while end > 2, ["ära", "edasi", "teele", "uuesti", "välja"].contains(keys[end - 1]) { end -= 1 }
            guard end > 1 else { return }
            let letter = keys[1..<end].firstIndex(where: estonianLetters.contains)
            isAMessage = letter != nil
            hasMore = (1..<end - 1).contains { words.pauses[$0] && !LaterGrammar.joiners.contains(keys[$0 + 1]) && !isAThing([keys[$0 + 1]]) }
            guard let first = (1..<end).first(where: { isARecipient(keys[$0]) }) else {
                hasAThing = letter != nil || isAThing(keys[1..<end])
                if let letter { hasMore = hasMore || letter + 1 < end } else { hasMore = hasMore || end > 6 }
                return
            }
            let last = lastRecipient(keys[..<end], from: first)
            if first == 1 || last + 1 < end, letter.map({ $0 > last }) ?? !isAThing(keys[1..<first]) {
                // "Saada Annale kiri", "saada Karinile nädala aruanne"
                let thing = keys[(last + 1)..<end]
                hasAThing = !thing.isEmpty && (letter != nil || isAThing(thing.suffix(1)))
                hasMore = hasMore || thing.count > 4 || letter.map { $0 + 1 < end } ?? false
            } else {
                // "Saada kiri Annale", "saada see meie tiimile"
                hasAThing = letter != nil || isAThing(keys[1..<first])
                hasMore = hasMore || last + 1 < end || first > 6
                    || letter.map { ($0 + 1..<max(first, $0 + 1)).contains { !words.isName($0) && !ownersInEstonian.contains(keys[$0]) } } ?? false
            }
        }

        private func isARecipient(_ key: String) -> Bool { key.count > 3 && key.hasSuffix("le") && !["selle", "peale", "alle", "tule", "ütle", "mõtle", "kuule"].contains(key) }

        /// "Annale ja Karinile", "Anna Tammele".
        private func lastRecipient(_ keys: ArraySlice<String>, from first: Int) -> Int {
            var last = first
            while last + 1 < keys.endIndex {
                if isARecipient(keys[last + 1]) { last += 1; continue }
                guard LaterGrammar.joiners.contains(keys[last + 1]), let next = keys[(last + 2)...].prefix(2).firstIndex(where: isARecipient) else { break }
                last = next
            }
            return last
        }

        private func isAThing(_ keys: ArraySlice<String>) -> Bool {
            keys.first.map(determinersInEstonian.contains) == true || keys.contains { key in estonianThings.contains(where: key.contains) }
        }
    }

    /// "By email", "on WhatsApp", "Slackis", "meiliga", "for review" say how and what for, and leave the rest as it is.
    private static func withoutItsWay(_ request: LaterWords) -> LaterWords {
        guard request.count > 3, let last = request.keys.last else { return request }
        // "Send it to Karin | too", "send the draft to Karin | for review", "saada leping Karinile | allkirjastamiseks"
        if ["too", "again", "also", "instead"].contains(last) || purposes.contains(last) && last.hasSuffix("ks") { return withoutItsWay(LaterWords(request.text(0..<request.count - 1))) }
        if request.has(["as", "well"], at: request.count - 2) || purposes.contains(last) && request.keys[request.count - 2] == "for" { return withoutItsWay(LaterWords(request.text(0..<request.count - 2))) }
        if ways.contains(last), ["by", "via", "in", "on", "over", "with", "through", "using"].contains(request.keys[request.count - 2]) { return LaterWords(request.text(0..<request.count - 2)) }
        if ["is", "ga"].contains(where: last.hasSuffix), ways.contains(where: last.hasPrefix) { return LaterWords(request.text(0..<request.count - 1)) }
        return request
    }

    private static let ways: Set<String> = [
        "email", "e-mail", "mail", "gmail", "outlook", "slack", "whatsapp", "teams", "messages", "messenger", "signal", "telegram", "imessage", "sms", "text", "meili", "e-kirja", "teamsi",
    ]
    private static let determiners: Set<String> = ["the", "my", "this", "it", "a", "an", "our", "these", "those", "all"]
    private static let letters: Set<String> = ["message", "email", "e-mail", "mail", "text", "note", "letter", "reply", "sms", "dm", "answer", "response"]
    private static let copies: Set<String> = ["draft", "drafts", "attachment", "attachments", "template", "thread", "list", "export"]
    private static let groups: Set<String> = ["team", "group", "boss", "manager", "class", "channel", "family", "board", "department", "list", "client", "clients", "customer", "customers"]
    private static let people: Set<String> = [
        "friend", "friends", "sister", "brother", "wife", "husband", "mother", "father", "mum", "mom", "dad", "son", "daughter", "partner", "girlfriend", "boyfriend", "cousin", "aunt", "uncle",
        "grandma", "grandmother", "grandfather", "parents", "colleague", "colleagues", "coworker", "assistant", "boss", "manager", "landlord", "accountant", "lawyer", "neighbour", "neighbor", "teacher",
        "doctor", "dentist", "client", "customer",
    ]
    private static let purposes: Set<String> = [
        "review", "approval", "feedback", "comments", "signing", "signature", "information", "reference", "checking", "editing", "printing",
        "ülevaatamiseks", "läbivaatamiseks", "allkirjastamiseks", "allkirjaks", "kinnitamiseks", "kinnituseks", "kommenteerimiseks", "kontrollimiseks", "kontrolliks", "tutvumiseks",
        "parandamiseks", "täiendamiseks", "toimetamiseks", "trükkimiseks", "printimiseks", "teadmiseks",
    ]
    /// They have words of their own, and are put somewhere, not sent.
    private static let notes: Set<String> = [
        "note", "post", "tweet", "status", "comment", "headline", "title", "caption", "announcement",
        "märge", "märkme", "märget", "märkus", "märkuse", "märkust", "postitus", "postituse", "postitust", "staatus", "staatuse", "staatust", "kommentaar", "kommentaari", "pealkiri", "pealkirja", "teadaanne",
    ]
    private static let notInARecipient: Set<String> = [
        "to", "for", "with", "about", "regarding", "at", "in", "on", "by", "if", "so", "but", "because", "when", "no", "not",
    ]
    private static let estonianLetters: Set<String> = [
        "kiri", "kirja", "sõnum", "sõnumi", "sõnumit", "meil", "meili", "e-kiri", "e-kirja", "email", "emaili", "teade", "teate", "vastus", "vastuse", "sms", "tekst",
    ]
    private static let determinersInEstonian: Set<String> = ["see", "seda", "selle", "need", "neid", "nende", "minu", "mu", "meie", "kõik"]
    private static let ownersInEstonian: Set<String> = ["minu", "mu", "meie", "oma", "kogu", "terve", "kõigile"]
    private static let estonianThings = [
        "aruan", "raport", "fail", "arve", "link", "lingi", "pilt", "pildi", "foto", "video", "leping", "pakkumi", "slaid", "dokument", "tabel", "esitlus", "märkme",
        "protokoll", "kokkuvõt", "nimekir", "kaust", "mustand", "salvesti", "plaan", "eelarve", "ettekan", "kviitung", "pilet", "materjal", "andme", "ülevaa", "statistika", "ekraanipil", "tulemus",
        "numbrid", "kirjad", "kaart", "kaardi", "logi",
    ]
}
