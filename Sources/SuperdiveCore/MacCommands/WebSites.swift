import Foundation
import Synchronization

/// A site known by name: where it is, and where its search page is.
struct WebSite: Sendable, Equatable {
    var title: String
    /// What it is called, as `WebSites.key` writes it. The first is the one its spec uses.
    var names: [String]
    var home: URL
    /// The address of a search, with `{}` where the words go. Nil when it can't be searched by address.
    var search: String?

    /// The page that searches the site for `words`.
    func searchPage(for words: String) -> URL? {
        guard let search, let words = words.addingPercentEncoding(withAllowedCharacters: Self.plain), !words.isEmpty else { return nil }
        return URL(string: search.replacingOccurrences(of: OwnSite.blank, with: words))
    }

    /// The letters, digits and signs that mean nothing in an address. All else is encoded, so no words end the search
    /// and begin another part of the address.
    private static let plain = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

/// A site the user added in Settings › Websites: a name to say and an address, with `{}` where search words go.
public struct OwnSite: Codable, Sendable, Equatable {
    public var name: String
    public var address: String

    public static let blank = "{}"
    static let maxNameLength = 40

    public init(name: String, address: String) {
        self.name = name
        self.address = address
    }

    /// Why `name` and `address` can't be added next to `sites`, in words for the user. Nil when they can.
    public static func problem(name: String, address: String, among sites: [OwnSite] = []) -> String? {
        let key = WebSites.key(name)
        guard !key.isEmpty else { return "Give it a name you will say." }
        guard name.count <= maxNameLength, key.split(separator: " ").count <= WebSites.maxNameWords else {
            return "Use a shorter name: up to \(WebSites.maxNameWords) words."
        }
        guard !Grammar.isDeictic(key), key.count > 1 else { return "Use a name that can't mean something else." }
        // These have a meaning in a spec ("search wiki: words | in Safari").
        guard !name.contains(where: ":|{}\n".contains) else { return "Use a name of letters and numbers." }
        guard !sites.contains(where: { WebSites.key($0.name) == key }) else { return "You already have a site with that name." }
        guard OwnSite(name: name, address: address).site != nil else {
            return "That isn't a web address. It looks like https://example.com, or https://example.com/search?q={} to search it."
        }
        return nil
    }

    /// The site it names, or nil when the address isn't one. The search words can't choose the host.
    var site: WebSite? {
        let key = WebSites.key(name), title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let word = "superdive0words"
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let sample = address.replacingOccurrences(of: Self.blank, with: word)
        let own = Self.host(of: sample).map { Set([$0]) } ?? []
        guard !key.isEmpty, let page = WebAddress.url(sample, sure: true, hosts: own),
              let host = WebAddress.host(of: page), !host.contains(word) else { return nil }
        guard sample != address else { return WebSite(title: title, names: [key], home: page, search: nil) }
        var home = URLComponents()
        home.scheme = page.scheme
        home.encodedHost = host
        home.port = page.port
        home.path = "/"
        guard let front = home.url else { return nil }
        return WebSite(title: title, names: [key], home: front,
                       search: page.absoluteString.replacingOccurrences(of: word, with: Self.blank))
    }

    /// The host of an address written in full: the user may add one without a real ending ("http://intranet/").
    private static func host(of address: String) -> String? {
        guard let parsed = URLComponents(string: address), let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parsed.encodedHost?.lowercased(), !host.isEmpty,
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 0x2D || $0 == 0x2E }) else { return nil }
        return host
    }
}

/// The sites that open and are searched by name: the user's own first, then the built-in ones.
public struct WebSites: Sendable {
    /// The longest name, in words.
    static let maxNameWords = 4

    /// The user's own sites, by the names they gave them.
    let own: [WebSite]
    private let byName: [String: WebSite]
    /// The hosts of all of them, with and without "www.".
    private let hosts: Set<String>
    let ownHosts: Set<String>

    init(own sites: [OwnSite] = []) {
        let own = sites.compactMap(\.site)
        var byName = Self.builtInByName, hosts = Self.builtInHosts, ownHosts: Set<String> = []
        for site in own {
            for name in site.names { byName[name] = site; byName[Self.joined(name)] = site }
            if let host = WebAddress.host(of: site.home) { ownHosts.insert(host) }
        }
        hosts.formUnion(ownHosts)
        self.own = own
        self.byName = byName
        self.hosts = hosts
        self.ownHosts = ownHosts
    }

    private static let shared = Mutex<WebSites?>(nil)

    /// The sites in use: the built-in ones and those in the user's Settings (`use`).
    static var current: WebSites {
        shared.withLock { sites in
            if let sites { return sites }
            let builtIn = WebSites()
            sites = builtIn
            return builtIn
        }
    }

    /// Takes the user's own sites from Settings.
    public static func use(_ own: [OwnSite]) {
        let sites = WebSites(own: own)
        shared.withLock { $0 = sites }
    }

    /// The site called `name`, also as one word or by its host ("You Tube", "stack overflow.com").
    func named(_ name: String) -> WebSite? {
        let key = Self.key(name)
        guard !key.isEmpty else { return nil }
        return byName[key] ?? byName[Self.joined(key)]
    }

    /// The site an Estonian word names in one of its cases: "YouTube'ist", "Delfisse", "Postimehe", "ERR-i".
    func named(_ name: String, endings: [String]) -> WebSite? {
        if let site = named(name) { return site }
        let key = Self.key(name)
        for ending in endings where key.hasSuffix(ending) {
            var stem = key.dropLast(ending.count)
            let marked = stem.last == "'" || stem.last == "-"
            if marked { stem = stem.dropLast() }
            if marked || stem.count >= 3, let site = named(String(stem)) { return site }
        }
        return nil
    }

    /// Whether `host` is a known site's.
    func knows(_ host: String) -> Bool { hosts.contains(host.lowercased()) }

    /// A name as it is looked up: lowercase, õ as o, one space between words.
    static func key(_ name: String) -> String {
        var key = name.replacingOccurrences(of: "’", with: "'")
        key = key.utf8.allSatisfy({ $0 < 0x80 }) ? key.lowercased()
            : key.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return key.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func joined(_ key: String) -> String { key.replacingOccurrences(of: " ", with: "") }

    // MARK: - Built in

    /// Every site here was looked up at its address on 22 Dec 2026. A site gets a search address only when that is known
    /// to take the words. No name is an ordinary word: "open notes" and "open calendar" must never mean a site.
    static let builtIn: [WebSite] = [
        site("Google", "google", "https://www.google.com/", "https://www.google.com/search?q={}"),
        site("YouTube", "youtube", "https://www.youtube.com/", "https://www.youtube.com/results?search_query={}"),
        site("YouTube Music", "youtube music", "https://music.youtube.com/", "https://music.youtube.com/search?q={}"),
        site("Google Maps", "google maps", "https://www.google.com/maps", "https://www.google.com/maps/search/{}"),
        site("Google Images", "google images|google pildid", "https://www.google.com/imghp", "https://www.google.com/search?udm=2&q={}"),
        site("Gmail", "gmail|google mail", "https://mail.google.com/", nil),
        site("Google Drive", "google drive", "https://drive.google.com/", "https://drive.google.com/drive/search?q={}"),
        site("Google Docs", "google docs", "https://docs.google.com/document/", nil),
        site("Google Sheets", "google sheets", "https://docs.google.com/spreadsheets/", nil),
        site("Google Slides", "google slides", "https://docs.google.com/presentation/", nil),
        site("Google Calendar", "google calendar|google kalender", "https://calendar.google.com/", nil),
        site("Google Translate", "google translate|google tolge", "https://translate.google.com/", "https://translate.google.com/?text={}"),
        site("Google Photos", "google photos", "https://photos.google.com/", nil),
        site("Google Meet", "google meet", "https://meet.google.com/", nil),
        site("Wikipedia", "wikipedia", "https://en.wikipedia.org/", "https://en.wikipedia.org/w/index.php?search={}"),
        site("GitHub", "github", "https://github.com/", "https://github.com/search?q={}"),
        site("GitLab", "gitlab", "https://gitlab.com/", nil),
        site("Stack Overflow", "stack overflow", "https://stackoverflow.com/", "https://stackoverflow.com/search?q={}"),
        site("Reddit", "reddit", "https://www.reddit.com/", "https://www.reddit.com/search/?q={}"),
        site("Hacker News", "hacker news", "https://news.ycombinator.com/", "https://hn.algolia.com/?q={}"),
        site("X", "twitter", "https://x.com/", "https://x.com/search?q={}"),
        site("Facebook", "facebook", "https://www.facebook.com/", nil),
        site("Instagram", "instagram", "https://www.instagram.com/", nil),
        site("LinkedIn", "linkedin", "https://www.linkedin.com/", "https://www.linkedin.com/search/results/all/?keywords={}"),
        site("TikTok", "tiktok", "https://www.tiktok.com/", nil),
        site("Pinterest", "pinterest", "https://www.pinterest.com/", "https://www.pinterest.com/search/pins/?q={}"),
        site("Twitch", "twitch", "https://www.twitch.tv/", "https://www.twitch.tv/search?term={}"),
        site("Netflix", "netflix", "https://www.netflix.com/", nil),
        site("Spotify", "spotify", "https://open.spotify.com/", "https://open.spotify.com/search/{}"),
        site("IMDb", "imdb", "https://www.imdb.com/", "https://www.imdb.com/find/?q={}"),
        site("Amazon", "amazon", "https://www.amazon.com/", "https://www.amazon.com/s?k={}"),
        site("eBay", "ebay", "https://www.ebay.com/", "https://www.ebay.com/sch/i.html?_nkw={}"),
        site("AliExpress", "aliexpress", "https://www.aliexpress.com/", "https://www.aliexpress.com/wholesale?SearchText={}"),
        site("Booking.com", "booking.com", "https://www.booking.com/", nil),
        site("Airbnb", "airbnb", "https://www.airbnb.com/", nil),
        site("ChatGPT", "chatgpt|chat gpt", "https://chatgpt.com/", nil),
        site("Claude", "claude", "https://claude.ai/", nil),
        site("Perplexity", "perplexity", "https://www.perplexity.ai/", nil),
        site("Hugging Face", "hugging face", "https://huggingface.co/", nil),
        site("npm", "npm", "https://www.npmjs.com/", "https://www.npmjs.com/search?q={}"),
        site("DeepL", "deepl", "https://www.deepl.com/translator", nil),
        site("DuckDuckGo", "duckduckgo", "https://duckduckgo.com/", "https://duckduckgo.com/?q={}"),
        site("Bing", "bing", "https://www.bing.com/", "https://www.bing.com/search?q={}"),
        site("Notion", "notion", "https://www.notion.so/", nil),
        site("Figma", "figma", "https://www.figma.com/", nil),
        site("Dropbox", "dropbox", "https://www.dropbox.com/", nil),
        site("PayPal", "paypal", "https://www.paypal.com/", nil),
        site("BBC", "bbc|bbc news", "https://www.bbc.com/", nil),
        site("CNN", "cnn", "https://www.cnn.com/", nil),
        site("New York Times", "new york times|nytimes", "https://www.nytimes.com/", nil),
        // Estonian
        site("Delfi", "delfi", "https://www.delfi.ee/", "https://www.delfi.ee/otsing?search={}"),
        site("Postimees", "postimees|postimehe", "https://www.postimees.ee/", "https://www.postimees.ee/search?query={}"),
        site("ERR", "err", "https://www.err.ee/", "https://www.err.ee/search?phrase={}"),
        site("Jupiter", "err jupiter", "https://jupiter.err.ee/", nil),
        site("Õhtuleht", "ohtuleht|ohtulehe", "https://www.ohtuleht.ee/", nil),
        site("Äripäev", "aripaev|aripaeva", "https://www.aripaev.ee/", nil),
        site("Eesti Ekspress", "eesti ekspress|eesti ekspressi", "https://ekspress.delfi.ee/", nil),
        site("Vikipeedia", "vikipeedia", "https://et.wikipedia.org/", "https://et.wikipedia.org/w/index.php?search={}"),
        site("Sõnaveeb", "sonaveeb", "https://sonaveeb.ee/", "https://sonaveeb.ee/search/unif/dlall/dsall/{}"),
        site("Auto24", "auto24", "https://www.auto24.ee/", nil),
        site("KV.ee", "kv.ee", "https://www.kv.ee/", nil),
        site("City24", "city24", "https://www.city24.ee/", nil),
        site("Osta.ee", "osta.ee", "https://www.osta.ee/", nil),
        site("Okidoki", "okidoki", "https://www.okidoki.ee/", nil),
        site("Kuldne Börs", "kuldne bors", "https://www.kuldnebors.ee/", nil),
        site("Kaup24", "kaup24", "https://kaup24.ee/", nil),
        site("Hinnavaatlus", "hinnavaatlus|hinnavaatluse", "https://www.hinnavaatlus.ee/", "https://www.hinnavaatlus.ee/search/?query={}"),
        site("Selver", "selver|selveri", "https://www.selver.ee/", nil),
        site("Rimi", "rimi", "https://www.rimi.ee/", nil),
        site("Barbora", "barbora", "https://barbora.ee/", nil),
        site("Swedbank", "swedbank", "https://www.swedbank.ee/", nil),
        site("SEB", "seb", "https://www.seb.ee/", nil),
        site("LHV", "lhv", "https://www.lhv.ee/", nil),
        site("Luminor", "luminor", "https://luminor.ee/", nil),
        site("eesti.ee", "eesti.ee|riigiportaal|riigiportaali", "https://www.eesti.ee/", nil),
        site("e-MTA", "e-mta|emta|maksuamet|maksuameti", "https://www.emta.ee/", nil),
        site("Riigi Teataja", "riigi teataja", "https://www.riigiteataja.ee/", nil),
        site("Äriregister", "ariregister|ariregistri", "https://ariregister.rik.ee/", nil),
        site("Terviseportaal", "terviseportaal|terviseportaali|digilugu|digiloo", "https://www.terviseportaal.ee/", nil),
        site("Ilmateenistus", "ilmateenistus|ilmateenistuse", "https://www.ilmateenistus.ee/", nil),
        site("Elron", "elron", "https://elron.ee/", nil),
        site("Tpilet", "tpilet", "https://www.tpilet.ee/", nil),
        site("peatus.ee", "peatus.ee", "https://peatus.ee/", nil),
        site("Piletilevi", "piletilevi", "https://www.piletilevi.ee/", nil),
        site("Omniva", "omniva", "https://www.omniva.ee/", nil),
        site("eKool", "ekool", "https://www.ekool.eu/", nil),
        site("Stuudium", "stuudium|stuudiumi", "https://stuudium.com/", nil),
    ].compactMap(\.self)

    private static func site(_ title: String, _ names: String, _ home: String, _ search: String?) -> WebSite? {
        URL(string: home).map {
            WebSite(title: title, names: names.split(separator: "|").map(String.init), home: $0, search: search)
        }
    }

    private static let builtInByName: [String: WebSite] = {
        var byName: [String: WebSite] = [:]
        for site in builtIn {
            // A host names the site whose front page it is: "google.com" is Google, not its maps.
            var names = site.names
            if site.home.path().count <= 1, let host = WebAddress.host(of: site.home) { names.append(bare(host)) }
            for name in names {
                if byName[name] == nil { byName[name] = site }
                if byName[joined(name)] == nil { byName[joined(name)] = site }
            }
        }
        return byName
    }()

    private static let builtInHosts: Set<String> = {
        var hosts: Set<String> = []
        for site in builtIn {
            for page in [site.home, site.searchPage(for: "a")] {
                guard let host = page.flatMap(WebAddress.host(of:)).map(bare) else { continue }
                hosts.formUnion([host, "www." + host])
            }
        }
        return hosts
    }()

    private static func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
}
