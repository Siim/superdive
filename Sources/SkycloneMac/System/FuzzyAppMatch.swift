import Foundation

/// Picks the installed app a spoken or typed name means.
///
/// Tiers, first hit wins: an exact match, then a prefix match ("note" → "Notes"), then a token match where every
/// query word starts a word of the name ("chrome" → "Google Chrome"). Case, diacritics, a trailing ".app" and extra
/// spaces are ignored. Within a tier, several hits are resolved to the one with the fewest words
/// ("chrome" → "Google Chrome" over "Google Chrome Canary"). A remaining tie is ambiguous and returns nil.
public func fuzzyMatchApp(_ query: String, in names: [String]) -> String? {
    let wanted = AppNameKey(query)
    guard !wanted.normalized.isEmpty else { return nil }

    var seen = Set<String>()
    let candidates = names.map(AppNameKey.init).filter { !$0.normalized.isEmpty && seen.insert($0.normalized).inserted }

    let tiers: [(AppNameKey) -> Bool] = [
        { $0.normalized == wanted.normalized },
        { $0.normalized.hasPrefix(wanted.normalized) },
        { candidate in wanted.tokens.allSatisfy { word in candidate.tokens.contains { $0.hasPrefix(word) } } },
    ]
    for matches in tiers {
        let hits = candidates.filter(matches)
        guard !hits.isEmpty else { continue }
        let fewest = hits.map(\.tokens.count).min()!
        let best = hits.filter { $0.tokens.count == fewest }
        return best.count == 1 ? best[0].original : nil
    }
    return nil
}

struct AppNameKey {
    let original: String
    let normalized: String
    let tokens: [String]

    init(_ name: String) {
        original = name
        var text = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix(".app") { text.removeLast(4) }
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" || $0 == "." })
            .map(String.init)
        tokens = words
        normalized = words.joined(separator: " ")
    }
}
