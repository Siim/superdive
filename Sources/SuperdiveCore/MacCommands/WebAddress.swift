import Foundation

/// Reads a web address as people type it, say it or a Brain writes it. Only http and https, never with a user name in
/// it ("https://bank.ee@evil.example" goes to evil.example), and only a host with a real ending (`TopLevelDomains`).
enum WebAddress {
    static let maxLength = 2_000

    /// `text` as an address, or nil. A bare name that could as well be a file's, an app's or a bundle's ("readme.md",
    /// "Notes.app", "com.apple.Music") is one only when `sure`: something else says it is a site ("visit …", "the …
    /// website"), or the text itself does (https://, www. or a path). `hosts`: other hosts that count, without a real
    /// ending (an intranet the user added in Settings).
    static func url(_ text: String, sure: Bool = false, hosts: Set<String> = []) -> URL? {
        let text = trimmed(text)
        guard !text.isEmpty, text.utf8.count <= maxLength,
              !text.unicodeScalars.contains(where: isUnwanted) else { return nil }
        // The part before the first slash is where a scheme, a user name and a port can be.
        var rest = text[...]
        var scheme: String?
        let head = rest.prefix { !"/?#".contains($0) }
        if head.last == ":" {
            scheme = head.dropLast().lowercased()
            guard scheme == "https" || scheme == "http", rest.dropFirst(head.count).hasPrefix("//") else { return nil }
            rest = rest.dropFirst(head.count + 2)
        }
        let authority = rest.prefix { !"/?#".contains($0) }
        let tail = rest.dropFirst(authority.count)
        guard !authority.contains("@") else { return nil }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = parts.first, parts.count <= 2 else { return nil }
        var port = ""
        if parts.count == 2 {
            guard let number = Int(parts[1]), (1...65_535).contains(number), parts[1].allSatisfy(\.isNumber) else { return nil }
            port = ":\(number)"
        }
        let host = (first.last == "." ? first.dropLast() : first).lowercased()
        let spelledOut = scheme != nil || host.hasPrefix("www.") || tail.count > 1
        let local = isThisMac(host) || (scheme != nil && isIPv4(host)) || hosts.contains(host)
        guard local || isPublicHost(host, sure: sure || spelledOut) else { return nil }
        let address = (scheme ?? (isThisMac(host) ? "http" : "https")) + "://" + host + port + tail
        // What will be opened is read back: a letter that folds into a dot or a slash can't smuggle in another host.
        guard let url = URL(string: address), let parsed = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parsed.user == nil, parsed.password == nil, let opened = self.host(of: url),
              opened.utf8.allSatisfy({ isHostByte($0) }),
              local ? opened == host : TopLevelDomains.contains(opened.split(separator: ".").last ?? "") else { return nil }
        return url
    }

    /// "github dot com slash features" as "github.com/features", and "delfi punkt ee" as "delfi.ee". Nil when no dot was
    /// said, or when more was said than an address.
    static func spoken(_ words: String) -> String? {
        let tokens = words.split(separator: " ").map(String.init)
        guard (2...14).contains(tokens.count) else { return nil }
        // Speech to text sometimes leaves a space at the dot: "github. com".
        if tokens.count == 2, tokens[0].hasSuffix(".") != tokens[1].hasPrefix(".") { return tokens.joined() }
        if tokens.count == 2, tokens[0] == "localhost", Int(tokens[1]) != nil { return tokens.joined(separator: ":") }
        guard let dot = tokens.firstIndex(where: { $0 == "dot" || $0 == "punkt" }), (1...3).contains(dot),
              dot < tokens.count - 1 else { return nil }
        guard !tokens[..<dot].contains(where: notInAName.contains) else { return nil }
        return tokens.map { signs[$0] ?? $0 }.joined()
    }

    /// The address without what doesn't tell sites apart, for showing: "github.com/features".
    static func shown(_ url: URL, limit: Int = 100) -> String {
        var text = url.absoluteString
        for scheme in ["https://", "http://"] where text.lowercased().hasPrefix(scheme) { text.removeFirst(scheme.count) }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/") { text.removeLast() }
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    /// The host as it is sent, letters beyond a–z encoded ("xn--…"), so one that only looks like another shows.
    static func host(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost?.lowercased()
    }

    /// Localhost: what a developer has running on this Mac.
    static func isThisMac(_ host: String) -> Bool { host == "localhost" || (host.hasPrefix("127.") && isIPv4(host)) }

    // MARK: - Pieces

    private static let signs = ["dot": ".", "punkt": ".", "slash": "/", "kaldkriips": "/", "dash": "-", "hyphen": "-",
                                "sidekriips": "-", "kriips": "-", "underscore": "_", "alakriips": "_"]

    /// Words that belong to a sentence, not to a name said with a dot in it ("open the file in word dot com").
    private static let notInAName: Set<String> = ["in", "on", "at", "with", "from", "for", "to", "the", "a", "an", "my",
                                                  "file", "fail", "faili", "minu"]

    /// Endings that are real ones, but that a bare name more likely has as a file or an app.
    private static let fileEndings: Set<String> = SendApps.fileExtensions.union(
        ["app", "zip", "mov", "ps", "pub", "cab", "java", "map", "cc", "mm", "mobi", "save", "sc", "so", "tf"])

    /// How bundle IDs begin: "com.apple.Music", "org.mozilla.firefox".
    private static let bundlePrefixes: Set<String> = ["com", "org", "net", "edu", "gov", "io", "co", "dev", "app", "ai", "me"]

    private static func isPublicHost(_ host: String, sure: Bool) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, host.utf8.count <= 253, let ending = labels.last,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                      && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }) else { return false }
        // An ending in letters beyond a–z is checked once it is encoded.
        guard !ending.allSatisfy(\.isASCII) || TopLevelDomains.contains(ending) else { return false }
        if sure { return true }
        return !fileEndings.contains(String(ending)) && !(labels.count > 2 && bundlePrefixes.contains(String(labels[0])))
    }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            (1...3).contains(part.count) && part.utf8.allSatisfy { (48...57).contains($0) } && (Int(part) ?? 256) <= 255
        }
    }

    private static func isHostByte(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || (48...57).contains(byte) || byte == 0x2D || byte == 0x2E
    }

    /// Spaces, line breaks, invisible characters, quotes and backslashes: never in an address, and a way to hide one.
    private static func isUnwanted(_ scalar: Unicode.Scalar) -> Bool {
        if "\\<>\"`".unicodeScalars.contains(scalar) || scalar.properties.isWhitespace { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned: return true
        default: return false
        }
    }

    /// Without the quotes, brackets and full stop a sentence puts around an address.
    private static func trimmed(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        while let first = text.first, "\"'“”„‘’<([".contains(first) { text.removeFirst() }
        while let last = text.last, "\"'“”„‘’>.,;:!?".contains(last)
            || (last == ")" && !text.contains("(")) || (last == "]" && !text.contains("[")) { text.removeLast() }
        return String(text)
    }
}
