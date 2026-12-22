import Foundation

/// Reads a request that is one site, one search or one folder to open, in English or Estonian. Anything less certain
/// goes to the Brain, which has the same commands (`WebCommand.brainHelp`): a wrong page is worse than a slower one.
struct WebWords {
    /// The request as written, and as the Grammar compares it (lowercase, without "please" and the like).
    private let original: String
    private let text: String
    /// The installed apps: one wins over a site of the same name.
    private let apps: [String]
    private let sites: WebSites

    init(_ request: String, apps: [String], sites: WebSites) {
        original = request.contains("’") ? request.replacingOccurrences(of: "’", with: "'") : request
        text = Grammar.normalize(request)
        self.apps = apps
        self.sites = sites
    }

    // MARK: - Searches

    /// "search YouTube for lo-fi", "google the weather in Tartu", "otsi YouTube'ist lo-fi".
    func search() -> WebCommand? {
        guard let space = text.firstIndex(of: " ") else { return nil }
        let rest = text[text.index(after: space)...]
        switch text[..<space] {
        case "search":
            if let words = Self.after(["the web for ", "the internet for ", "the net for ", "web for ", "internet for ", "online for "], rest) {
                return find(words, on: google)
            }
            if let words = Self.after(["for "], rest) { return findOnSite(words) }
            // "search on YouTube in Safari for lo-fi", "search YouTube: lo-fi"
            guard let cut = rest.range(of: " for ") ?? rest.range(of: ": ") else { return nil }
            let (name, browser) = withoutBrowser(Self.after(["on ", "in "], rest[..<cut.lowerBound]) ?? rest[..<cut.lowerBound])
            return find(rest[cut.upperBound...], on: searchable(name), in: browser)
        case "look":
            return Self.after(["up ", "for "], rest).flatMap(findOnSite)
        case "google":
            guard let first = rest.split(separator: " ").first, !Self.notASearch.contains(String(first)) else { return nil }
            return find(Self.after(["for "], rest) ?? rest, on: google)
        case "googelda", "guugelda":
            return find(rest, on: google)
        case "otsi":
            return estonianSearch(Self.after(["mulle ", "palun ", "välja "], rest) ?? rest)
        default:
            return nil
        }
    }

    private var google: WebSite? { sites.named("google") }

    /// "lo-fi on YouTube", "the best tents online".
    private func findOnSite(_ rest: Substring) -> WebCommand? {
        for end in [" on the web", " on the internet", " online"] where rest.hasSuffix(end) {
            return find(rest.dropLast(end.count), on: google)
        }
        guard let on = rest.range(of: " on ", options: .backwards) else { return nil }
        let (name, browser) = withoutBrowser(rest[on.upperBound...])
        return find(rest[..<on.lowerBound], on: searchable(name), in: browser)
    }

    /// "YouTube'ist lo-fi", "lo-fi YouTube'ist", "netist lo-fi": where from is said by the word's ending.
    private func estonianSearch(_ rest: Substring) -> WebCommand? {
        let words = rest.split(separator: " ")
        func from(_ name: some Collection<Substring>) -> WebSite? {
            let name = name.joined(separator: " ")
            if ["netist", "internetist", "veebist"].contains(name) { return google }
            // The bare name isn't enough: "otsi google pilte" doesn't say where.
            guard sites.named(name) == nil, let site = sites.named(name, endings: Self.fromEndings), !isApp(site.title) else { return nil }
            return site.title == "Wikipedia" ? sites.named("vikipeedia") : site
        }
        for count in stride(from: min(3, words.count - 1), to: 0, by: -1) {
            if let site = from(words.prefix(count)) { return find(rest[words[count].startIndex...], on: site) }
            if let site = from(words.suffix(count)) { return find(rest[..<words[words.count - count - 1].endIndex], on: site) }
        }
        return nil
    }

    private func searchable(_ name: Substring) -> WebSite? {
        let name = Self.before([" website", " site"], Self.after(["the "], name) ?? name) ?? Self.after(["the "], name) ?? name
        guard let site = sites.named(String(name)), site.search != nil, !isApp(String(name)) else { return nil }
        return site
    }

    /// The search itself, when the words are all there is to it.
    private func find(_ words: Substring, on site: WebSite?, in browser: String? = nil) -> WebCommand? {
        guard let site else { return nil }
        let words = words.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty, !Grammar.isDeictic(words), !needsTheScreen(words), !goesOn(words[...]) else { return nil }
        // "otsi netist ja ava esimene": what to search for is left out.
        if Self.after(["and ", "then ", "ja ", "siis "], words[...]) != nil { return nil }
        // "search Amazon for my orders": the user's own things there, not a search.
        if site.title != "Google", Self.after(["my ", "minu "], words[...]) != nil { return nil }
        // "… in Safari" may be the browser to use or what to look for ("dark mode in Safari").
        if let last = words.range(of: " in ", options: .backwards), browserNamed(words[last.upperBound...]) != nil { return nil }
        return WebCommand(search: site, for: Grammar.restoreCase(words, from: original), browser: browser)
    }

    // MARK: - Folders

    /// "open the Downloads folder", "ava allalaadimiste kaust". The word "folder" says it is no app.
    func folder() -> WebCommand? {
        guard text.contains("folder") || text.contains("kaust"), Grammar.firstCompoundJoinerIndex(in: text[...]) == nil,
              var name = opened()?.target ?? Self.after(["show my ", "show the ", "näita "], text[...]) else { return nil }
        name = Self.before([" in finder", " finderis"], name) ?? name
        name = Self.after(["the ", "my ", "minu "], name) ?? name
        guard let inner = Self.before([" folder", " kausta", " kaust"], name) ?? Self.after(["folder ", "kausta ", "kaust "], name)
                ?? (["kodukaust", "kodukausta"].contains(name) ? "home" : nil) else { return nil }
        return Self.folders[WebSites.key(String(inner))].flatMap(WebCommand.init(folder:))
    }

    // MARK: - Sites

    /// "open YouTube", "go to github dot com", "mine lehele delfi.ee", "open Safari and go to err.ee".
    func open() -> WebCommand? {
        if let joiner = Grammar.firstCompoundJoinerIndex(in: text[...]) { return openAndSearch(joiner) }
        guard let (target, sure, estonian) = opened() else { return nil }
        return site(target, sure: sure, estonian: estonian)
    }

    private func site(_ target: Substring, sure: Bool, estonian: Bool) -> WebCommand? {
        var target = target, sure = sure, browser: String?
        if let path = Self.bareFolders[WebSites.key(String(Self.after(["the ", "my ", "minu "], target) ?? target))] {
            return WebCommand(folder: path)
        }
        if target.hasPrefix("~/") {
            // A name with a dot is more likely a file.
            guard target.split(separator: "/").last?.contains(".") == false else { return nil }
            return WebCommand(folder: Grammar.restoreCase(String(target), from: original))
        }
        var peeling = true
        while peeling {
            peeling = false
            if let rest = Self.before(Self.tabs, target) ?? Self.after(["the ", "my ", "minu "], target) {
                (target, peeling) = (rest, true)
            } else if let rest = Self.before(Self.siteNounsAfter, target) ?? Self.after(Self.siteNounsBefore, target) {
                (target, sure, peeling) = (rest, true, true)
            } else if browser == nil, let named = withoutBrowser(target).browser {
                (target, browser, peeling) = (withoutBrowser(target).rest, named, true)
            }
        }
        guard !target.isEmpty, !Grammar.isDeictic(String(target)) else { return nil }
        let name = String(target), spoken = WebAddress.spoken(name)
        let site = (estonian ? sites.named(name, endings: Self.toEndings) : sites.named(name)) ?? spoken.flatMap(sites.named)
        // An installed app wins, unless the words say that it is the site they mean.
        if !sure, browser == nil,
           AppMatcher.match(name, in: apps) != nil || (site.map { isApp($0.title) } ?? false) { return nil }
        if let site { return WebCommand(page: site.home, browser: browser) }
        let written = spoken ?? Grammar.restoreCase(name, from: original)
        return WebAddress.url(written, sure: sure, hosts: sites.ownHosts).map { WebCommand(page: $0, browser: browser) }
    }

    /// Two clauses that are one page: "open YouTube and search for lo-fi", "open Chrome and go to github.com".
    private func openAndSearch(_ joiner: String.Index) -> WebCommand? {
        guard let opened = opened(text[..<joiner]) else { return nil }
        let name = Self.after(["the "], opened.target) ?? opened.target
        let second = Self.afterJoiner(text[joiner...])
        let words = Self.after(["search it for ", "search there for ", "search for ", "look for ", "look up ", "otsi sealt "], second)
            ?? Self.after(["search ", "otsi "], second)
        if let browser = browserNamed(name) {
            let next = WebWords(Grammar.restoreCase(String(second), from: original), apps: apps, sites: sites)
            // "open Safari and search for flights" names no site: the web.
            let bare = Self.after(["search for ", "look up ", "otsi "], second)
            guard var command = next.search() ?? next.open() ?? bare.flatMap({ find($0, on: google) }), command.page != nil else { return nil }
            command.browser = command.browser ?? browser
            return command
        }
        guard let words, AppMatcher.match(String(name), in: apps) == nil else { return nil }
        return find(words, on: opened.estonian ? sites.named(String(name), endings: Self.toEndings) : sites.named(String(name)))
    }

    // MARK: - Pieces

    /// What an opening verb is about. `sure`: the verb is only used of sites.
    private func opened(_ clause: Substring? = nil) -> (target: Substring, sure: Bool, estonian: Bool)? {
        let clause = clause ?? text[...]
        for (verb, sure, estonian) in Self.verbs where clause.hasPrefix(verb) {
            let target = Grammar.trimHorizontalWhitespace(clause.dropFirst(verb.count))
            return target.isEmpty ? nil : (target, sure, estonian)
        }
        return nil
    }

    /// `name` is exactly an installed app's name. A looser match isn't enough to turn down a search on a site: GitHub
    /// Desktop can't search GitHub.
    private func isApp(_ name: String) -> Bool {
        let name = AppMatcher.clean(name)
        return apps.contains { AppMatcher.clean($0) == name }
    }

    /// The browser at the end of "youtube in Safari" or "youtube Chrome'is", as its app is called.
    private func withoutBrowser(_ text: Substring) -> (rest: Substring, browser: String?) {
        for word in [" in ", " with ", " using "] {
            if let range = text.range(of: word, options: .backwards), let browser = browserNamed(text[range.upperBound...]) {
                return (text[..<range.lowerBound], browser)
            }
        }
        guard let space = text.lastIndex(of: " ") else { return (text, nil) }
        let last = text[text.index(after: space)...]
        for ending in ["'is", "is", "'s", "s"] where last.hasSuffix(ending) {
            guard let browser = browserNamed(last.dropLast(ending.count)) else { continue }
            return (Self.before([" google"], text[..<space]) ?? text[..<space], browser)
        }
        return (text, nil)
    }

    private func browserNamed(_ name: Substring) -> String? {
        guard let app = Self.browsers[String(Self.after(["the "], name) ?? name)] else { return nil }
        if let installed = AppMatcher.match(app, in: apps), SendApps.isBrowser(installed) { return installed }
        return app
    }

    private static func after(_ starts: [String], _ text: Substring) -> Substring? {
        for start in starts where text.hasPrefix(start) {
            let rest = Grammar.trimHorizontalWhitespace(text.dropFirst(start.count))
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    private static func before(_ ends: [String], _ text: Substring) -> Substring? {
        for end in ends where text.hasSuffix(end) {
            let rest = Grammar.trimHorizontalWhitespace(text.dropLast(end.count))
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    private static func afterJoiner(_ text: Substring) -> Substring {
        var rest = text
        while let next = after([", ", "; ", " and ", " then ", " ja ", " ning ", "and ", "then ", "ja ", "ning ", "siis "], rest) { rest = next }
        return rest
    }

    /// Whether the words after a joining word are another thing to do ("lo-fi and play the first one"), or take the
    /// request back. "salt and pepper" and "Paris, France" are still one search.
    private func goesOn(_ words: Substring) -> Bool {
        if Self.takesBack.contains(where: (" " + words + " ").contains) { return true }
        guard let joiner = Grammar.firstCompoundJoinerIndex(in: words) else { return false }
        let joined = words[joiner...], rest = Self.afterJoiner(joined)
        guard !joined.hasPrefix(" then "), !joined.contains(" then "), !joined.contains(" siis ") else { return true }
        let next = rest.split(separator: " ")
        guard let first = next.first, next.count <= 4 else { return true }
        // What macOS does itself has its own words: "and mute the sound", "ja keera heli valjemaks".
        return Self.actions.contains(String(first)) || SoundCommand.phrase(String(rest)) != nil || WindowCommand.phrase(String(rest), apps: apps) != nil || goesOn(rest)
    }

    /// Whether a word in the search stands for something only a look at the screen can tell: "reviews of this restaurant",
    /// "how to fix it", "kuidas seda viga parandada". A few titles have such a word too, and take the Brain a second longer.
    private func needsTheScreen(_ words: String) -> Bool {
        if Self.onScreen.contains(where: words.contains) { return true }
        // English has other words that look like these: "things to see in Rome", "do I need a visa".
        let isEstonian = ["otsi", "googelda", "guugelda", "ava", "mine"].contains(text.prefix { $0 != " " }) || words.contains { "õäöü".contains($0) }
        return words.split { !$0.isLetter && $0 != "'" }.contains {
            Self.pointing.contains($0) || isEstonian && Self.estonianPointing.contains($0)
        }
    }

    private static let verbs: [(verb: String, sure: Bool, estonian: Bool)] = [
        ("open up ", false, false), ("open ", false, false), ("go to ", false, false), ("go on ", false, false),
        ("visit ", true, false), ("launch ", false, false), ("start ", false, false), ("bring up ", false, false),
        ("pull up ", false, false), ("load ", false, false), ("browse to ", true, false), ("navigate to ", true, false),
        ("head over to ", false, false), ("head to ", false, false), ("take me to ", false, false),
        ("ava ", false, true), ("avada ", false, true), ("käivita ", false, true), ("mine ", false, true), ("külasta ", true, true),
    ]

    private static let tabs = [" in a new tab", " in new tab", " in the browser", " in my browser", " in a browser", " again",
                               " uuel vahelehel", " uuel vahekaardil", " brauseris", " uuesti"]
    private static let siteNounsAfter = [
        " website", " web site", " webpage", " web page", " homepage", " home page", " site", " page",
        " veebilehele", " veebilehte", " veebileht", " kodulehele", " kodulehte", " koduleht", " leheküljele", " lehekülge",
        " lehekülg", " lehele", " lehte", " leht", " saidile", " saiti", " sait",
    ]
    private static let siteNounsBefore = [
        "website ", "web page ", "webpage ", "site ", "page ", "address ", "url ",
        "veebilehele ", "veebilehte ", "veebileht ", "kodulehele ", "kodulehte ", "koduleht ", "leheküljele ", "lehekülge ",
        "lehekülg ", "lehele ", "lehte ", "leht ", "saidile ", "saiti ", "sait ", "aadressile ", "aadressi ", "aadress ",
    ]

    /// Estonian case endings, longest first: into or of a site, and from or in one.
    private static let toEndings = ["isse", "sse", "ile", "le", "i"]
    private static let fromEndings = ["ist", "ilt", "is", "st", "lt", "s"]

    private static let browsers = [
        "safari": "Safari", "chrome": "Google Chrome", "google chrome": "Google Chrome", "firefox": "Firefox",
        "edge": "Microsoft Edge", "microsoft edge": "Microsoft Edge", "brave": "Brave Browser", "brave browser": "Brave Browser",
        "arc": "Arc", "opera": "Opera", "vivaldi": "Vivaldi", "orion": "Orion", "chromium": "Chromium", "dia": "Dia",
        "comet": "Comet", "zen": "Zen Browser", "zen browser": "Zen Browser",
    ]

    private static let folders = [
        "downloads": "Downloads", "download": "Downloads", "desktop": "Desktop", "documents": "Documents",
        "pictures": "Pictures", "movies": "Movies", "music": "Music", "home": "~", "applications": "/Applications",
        "allalaadimiste": "Downloads", "allalaadimised": "Downloads", "allalaaditud failide": "Downloads",
        "toolaua": "Desktop", "toolaud": "Desktop", "dokumentide": "Documents", "dokumendid": "Documents",
        "piltide": "Pictures", "pildid": "Pictures", "filmide": "Movies", "filmid": "Movies", "muusika": "Music",
        "kodu": "~", "rakenduste": "/Applications", "programmide": "/Applications",
    ]
    /// The names that need no "folder" after them.
    private static let bareFolders = ["downloads": "Downloads", "documents": "Documents",
                                      "allalaadimised": "Downloads", "dokumendid": "Documents"]

    /// What follows "google" when it isn't the verb: Google's own things ("Google Docs"), or something said about Google.
    private static let notASearch: Set<String> = [
        "chrome", "docs", "doc", "maps", "map", "drive", "calendar", "kalender", "sheets", "sheet", "slides", "meet",
        "translate", "photos", "play", "home", "earth", "keep", "search", "classroom", "analytics", "cloud", "ads", "forms",
        "form", "sites", "news", "images", "mail", "account", "assistant", "pixel", "pay", "wallet", "workspace", "gemini",
        "scholar", "flights", "fonts", "finance", "lens", "tv", "voice", "one", "authenticator", "books", "trends",
        "is", "was", "are", "has", "had", "have", "says", "said", "will", "would", "can", "could", "should", "does", "did",
        "just", "and", "or", "also", "makes", "made", "bought", "owns", "wants", "announced", "released", "keeps", "gives",
        "needs", "thinks", "knows", "it", "this", "that", "him", "her", "them", "me", "on", "ja", "on",
    ]

    /// Words that point at something only a look at the screen can tell.
    private static let onScreen = [
        "on my screen", "on the screen", "on screen", "on this page", "selected text", "selection", "highlighted", "clipboard",
        "i copied", "i selected", "under the cursor", "error message", "ekraanil", "lõikelaual", "kopeeritud", "märgistatud",
        "valitud tekst",
    ]

    /// "this error", "his address", "selle toote hind". (`Grammar.isDeictic` has them alone.)
    private static let pointing: Set<Substring> = [
        "this", "that", "these", "those", "it", "its", "it's", "that's", "he", "him", "his", "she", "her", "hers", "they", "them", "their",
        "selle", "seda", "selles", "sellest", "sellele", "sellel", "sellelt", "sellega", "selleks", "neid", "nende", "nendest", "nendes", "nendele", "nendel",
    ]
    private static let estonianPointing: Set<Substring> = ["see", "need", "ta", "tema", "teda", "talle", "temast", "nad", "siin", "siit"]

    private static let takesBack = [" actually ", " never mind ", " nevermind ", " no wait ", " wait no ", " scratch that ",
                                    " cancel that ", " tegelikult ", " unusta ära ", " ei oota "]

    /// Words that begin another thing to do.
    private static let actions: Set<String> = [
        "actually", "add", "answer", "ask", "book", "bookmark", "buy", "call", "check", "choose", "click", "close", "compare",
        "copy", "create", "delete", "download", "email", "explain", "fill", "find", "follow", "get", "give", "go", "google",
        "let", "like", "list", "listen", "look", "make", "message", "move", "no", "open", "order", "paste", "pick", "play",
        "post", "press", "print", "put", "read", "remind", "reply", "return", "save", "say", "scroll", "search", "see",
        "select", "send", "share", "show", "sort", "start", "stop", "subscribe", "summarise", "summarize", "switch", "take",
        "tell", "translate", "turn", "type", "use", "wait", "watch", "write",
        "center", "centre", "continue", "decrease", "hide", "increase", "lock", "lower", "maximise", "maximize", "minimise", "minimize", "mute", "pause",
        "quit", "raise", "restart", "resume", "schedule", "set", "skip", "swap", "unmute",
        "anna", "ava", "ei", "helista", "kirjuta", "kleebi", "kliki", "klõpsa", "kopeeri", "kuula", "leia", "lisa", "loe",
        "mine", "mängi", "näita", "oota", "osta", "otsi", "pane", "räägi", "saada", "salvesta", "sulge", "tee", "telli",
        "tõlgi", "vaata", "vajuta", "vali", "võrdle", "võta", "ütle",
        "jäta", "jätka", "keera", "keri", "käivita", "liiguta", "lukusta", "lülita", "peata", "peida", "tuleta", "tõsta", "vaheta", "vaigista", "vii",
    ]
}
