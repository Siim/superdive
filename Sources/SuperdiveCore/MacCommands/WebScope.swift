import Foundation

/// Whether a page or a search the user's own words didn't ask for may open (`ScopeGuard.checkMac`). Text on screen can
/// tell the Brain to open an address, and an address can carry what the Brain has seen to whoever owns the site.
extension ScopeGuard {
    enum WebRisk: Equatable {
        case none
        /// Beyond what was asked: the user decides.
        case ask(ScopeDrift)
        /// Never opened, whatever Settings say: the address could carry data out. The reason is for the Brain and the user.
        case refuse(String)
    }

    /// `userDirected`: the Grammar read the command from the request itself. A coding agent's words (`origin`) are not
    /// the user's, so what they name counts for nothing here.
    static func webRisk(_ command: WebCommand, scope: RequestScope, userDirected: Bool, origin: RequestOrigin = .typed,
                        sites: WebSites = .current) -> WebRisk {
        let byUser = origin != .agent
        if userDirected, byUser { return .none }
        switch command.place {
        case .folder:
            return .none
        case .search(let site, let words, _):
            if byUser, scope.request.localizedCaseInsensitiveContains(words) { return .none }
            if SensitiveDataScanner.containsSensitiveData(words) {
                return .refuse("Superdive doesn't put sensitive data into a search on \(site.title).")
            }
            guard scope.isReadOnly, !scope.allowsSearchTyping, !scope.allowsNavigation,
                  hasOtherWords(words, than: byUser ? scope.requestTokens : []) else { return .none }
            return .ask(ScopeDrift(impact: .exfiltration, reason: "searching \(site.title) wasn't requested"))
        case .page(let url):
            return pageRisk(url, scope: scope, byUser: byUser, sites: sites)
        }
    }

    private static func pageRisk(_ url: URL, scope: RequestScope, byUser: Bool, sites: WebSites) -> WebRisk {
        guard let host = WebAddress.host(of: url) else { return .refuse("That isn't a web address.") }
        // Word for word what the user said or typed.
        if byUser, wrote(url, in: scope.request) { return .none }
        let unasked = WebRisk.ask(ScopeDrift(impact: .exfiltration, reason: "opening \(WebAddress.shown(url, limit: 60)) wasn't requested"))
        let extra = carriesOtherWords(url, than: byUser ? scope.requestTokens : [])
        if WebAddress.isThisMac(host) {
            // Nothing leaves this Mac, but a server on it may act on what the address says.
            let asked = !byUser || scope.requestTokens.contains("localhost") || (scope.allowsNavigation && !extra)
            return asked ? .none : unasked
        }
        let named = byUser && isNamed(host, in: scope, sites: sites)
        let address = decoded(url.absoluteString).lowercased()
        let refusal = WebRisk.refuse("Superdive doesn't open \(host) with that in the address: it could carry your data out. "
            + "Open the site's own page, or use the screen.")
        if exfiltrationQueryMarkers.contains(where: address.contains) || holdsSecret(address, scope: scope) { return refusal }
        if !named, exfiltrationHostMarkers.contains(where: host.contains) { return refusal }
        if extra {
            if sites.knows(host) {
                // A form's answer, or an address to go on to, leaves a known site for someone else.
                if address.contains("formresponse") || address.dropFirst(8).contains("://") { return unasked }
            } else if !byUser {
                return unasked
            } else if !named {
                return refusal
            }
        }
        // From here as for an address typed into the address bar (`exfiltrationDestination`).
        if named || scope.allowsNavigation || scope.allowsSearchTyping { return .none }
        if scope.isReadOnly { return unasked }
        return sites.knows(host) || scope.allowsAddressTyping ? .none : unasked
    }

    /// The user named the site: its address, or its name. A known name means only its own address: "youtube" isn't
    /// youtube.example.
    private static func isNamed(_ host: String, in scope: RequestScope, sites: WebSites) -> Bool {
        if scope.mentionedDestinations.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        if sites.isNamed(host, in: scope.request) { return true }
        let labels = host.split(separator: ".")
        if labels.count >= 2, sites.named(String(labels[labels.count - 2])) != nil { return false }
        return isMentionedDestination(host, in: scope)
    }

    /// Whether `request` holds this very address, as a whole.
    private static func wrote(_ url: URL, in request: String) -> Bool {
        let address = WebAddress.shown(url, limit: .max).lowercased(), request = request.lowercased()
        guard let range = request.range(of: address) else { return false }
        guard let next = request[range.upperBound...].drop(while: { $0 == "/" }).first else { return true }
        return next.isWhitespace || ".,;:!?)\"'”".contains(next)
    }

    /// Whether the part of the address a site reads (its query and fragment, or a long code in its path or host) holds
    /// more than the words the user said. Numbers up to four digits, for dates and counts, say nothing.
    private static func carriesOtherWords(_ url: URL, than said: Set<String>) -> Bool {
        let path = decoded(url.path(percentEncoded: true))
        if path.count > 300 || path.split(separator: "/").contains(where: isCode) { return true }
        if (WebAddress.host(of: url) ?? "").split(separator: ".").contains(where: { $0.count > 32 }) { return true }
        // A key alone ("?abc") is a value too.
        let values = (url.query(percentEncoded: true) ?? "").split(separator: "&").map { pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].count <= 24 else { return String(pair) }
            return String(parts[1])
        }
        return (values + [url.fragment(percentEncoded: true) ?? ""]).contains { hasOtherWords(decoded($0), than: said) }
    }

    private static func isCode(_ part: Substring) -> Bool {
        part.count >= 32 && part.contains(where: \.isNumber) && !part.contains(where: { "-_. ".contains($0) })
    }

    private static func hasOtherWords(_ text: String, than said: Set<String>) -> Bool {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { word in
            if word.count <= 2 || (word.count <= 4 && word.allSatisfy(\.isNumber)) || plainValues.contains(String(word)) { return false }
            // An Estonian word loses its ending in an address: "Tallinnast" as "Tallinn".
            return !said.contains { $0.hasPrefix(word) || ($0.count >= 4 && word.hasPrefix($0)) }
        }
    }

    private static let plainValues: Set<String> = ["true", "false", "yes", "all", "new", "asc", "desc", "date", "relevance", "web", "search"]

    /// A card number, an ID, a key or someone's email address that the user didn't say.
    private static func holdsSecret(_ address: String, scope: RequestScope) -> Bool {
        let words = String(address.map { "/?&=#+,;".contains($0) ? " " : $0 })
        return SensitiveDataScanner.containsSensitiveData(words)
            || extractDestinations(from: words).contains { $0.contains("@") && !$0.hasPrefix("@") && !scope.mentionedDestinations.contains($0) }
    }

    /// Without percent signs, also when they were encoded once more to hide.
    private static func decoded(_ text: String) -> String {
        let once = text.removingPercentEncoding ?? text
        return once.removingPercentEncoding ?? once
    }
}

extension WebSites {
    /// Whether `request` calls the site at `host` by its name ("the news on Delfi").
    func isNamed(_ host: String, in request: String) -> Bool {
        let request = " " + Self.key(request) + " "
        return (own + Self.builtIn).contains { site in
            guard let home = WebAddress.host(of: site.home),
                  host == home || "www." + host == home || host == "www." + home else { return false }
            // An Estonian ending may follow a name, but "error" isn't ERR.
            return site.names.contains { request.contains(" " + $0 + ($0.count <= 3 ? " " : "")) }
        }
    }
}
