import Foundation

/// Reads Codex CLI's local model catalog (`~/.codex/models_cache.json`) and resolves retired or invalid model slugs
/// to valid replacements.
public enum CodexModelCatalog {
    /// Relative path inside the user's home directory where Codex CLI caches its model catalog.
    public static let cacheRelativePath = ".codex/models_cache.json"
    private static let maxCacheBytes = 8 << 20
    private static let genericTokens: Set<String> = ["gpt", "openai"]

    /// A service tier advertised for a Codex model (for example `priority` / "Fast" or `ultrafast` / "Ultrafast").
    public struct ServiceTier: Sendable, Equatable {
        public let id: String
        public let name: String
        public let description: String?

        public init(id: String, name: String, description: String? = nil) {
            self.id = id
            self.name = name
            self.description = description
        }
    }

    /// Visible model metadata decoded from Codex's `models_cache.json` or `model/list` payload.
    public struct ModelInfo: Sendable, Equatable {
        public let slug: String
        public let defaultEffort: String?
        public let supportedEfforts: [String]
        public let serviceTiers: [ServiceTier]

        public init(
            slug: String,
            defaultEffort: String? = nil,
            supportedEfforts: [String] = [],
            serviceTiers: [ServiceTier] = []
        ) {
            self.slug = slug
            self.defaultEffort = defaultEffort
            self.supportedEfforts = supportedEfforts
            self.serviceTiers = serviceTiers
        }

        /// Whether this model advertises a service tier with `id` (case-insensitive, e.g. `"priority"`, `"ultrafast"`).
        public func supportsServiceTier(_ id: String) -> Bool {
            serviceTiers.contains { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        }

        public var supportsPriorityTier: Bool { supportsServiceTier("priority") }
        public var supportsUltrafastTier: Bool { supportsServiceTier("ultrafast") }
    }

    private struct CachePayload: Decodable {
        let models: [LossyModel]?
        let data: [LossyModel]?

        private enum CodingKeys: String, CodingKey {
            case models
            case data
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            models = try? container.decode([LossyModel].self, forKey: .models)
            data = try? container.decode([LossyModel].self, forKey: .data)
        }
    }

    private struct LossyModel: Decodable {
        let entry: CacheModel?

        init(from decoder: any Decoder) throws {
            entry = try? CacheModel(from: decoder)
        }
    }

    private struct RawEffort: Decodable {
        let value: String?

        private enum CodingKeys: String, CodingKey {
            case effort
            case reasoningEffort
            case reasoning_effort
        }

        init(from decoder: any Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let text = try? single.decode(String.self) {
                value = text
                return
            }
            if let container = try? decoder.container(keyedBy: CodingKeys.self) {
                value = (try? container.decode(String.self, forKey: .effort))
                    ?? (try? container.decode(String.self, forKey: .reasoningEffort))
                    ?? (try? container.decode(String.self, forKey: .reasoning_effort))
                return
            }
            value = nil
        }
    }

    private struct RawServiceTier: Decodable {
        let tier: ServiceTier?

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case description
        }

        init(from decoder: any Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let rawID = try? single.decode(String.self) {
                let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                tier = id.isEmpty ? nil : ServiceTier(id: id, name: CodexModelCatalog.defaultTierName(for: id))
                return
            }
            if let container = try? decoder.container(keyedBy: CodingKeys.self),
               let rawID = try? container.decode(String.self, forKey: .id) {
                let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else {
                    tier = nil
                    return
                }
                let rawName = (try? container.decode(String.self, forKey: .name))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let name: String
                if let rawName, !rawName.isEmpty {
                    name = rawName
                } else {
                    name = CodexModelCatalog.defaultTierName(for: id)
                }
                let rawDescription = (try? container.decode(String.self, forKey: .description))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let description: String? = (rawDescription?.isEmpty == false) ? rawDescription : nil
                tier = ServiceTier(id: id, name: name, description: description)
                return
            }
            tier = nil
        }
    }

    private struct CacheModel: Decodable {
        let slug: String?
        let visibility: String?
        let hidden: Bool?
        let defaultEffort: String?
        let supportedEfforts: [RawEffort]?
        let serviceTiers: [RawServiceTier]?

        private enum CodingKeys: String, CodingKey {
            case slug
            case model
            case id
            case visibility
            case hidden
            case defaultReasoningLevel = "default_reasoning_level"
            case defaultReasoningEffort = "default_reasoning_effort"
            case defaultReasoningEffortCamel = "defaultReasoningEffort"
            case defaultEffort
            case supportedReasoningLevels = "supported_reasoning_levels"
            case supportedReasoningEfforts = "supported_reasoning_efforts"
            case supportedReasoningEffortsCamel = "supportedReasoningEfforts"
            case serviceTiers = "service_tiers"
            case supportedServiceTiers = "supported_service_tiers"
            case serviceTiersCamel = "serviceTiers"
            case supportedServiceTiersCamel = "supportedServiceTiers"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            slug = (try? container.decode(String.self, forKey: .slug))
                ?? (try? container.decode(String.self, forKey: .model))
                ?? (try? container.decode(String.self, forKey: .id))
            visibility = try? container.decode(String.self, forKey: .visibility)
            hidden = try? container.decode(Bool.self, forKey: .hidden)
            defaultEffort = (try? container.decode(String.self, forKey: .defaultReasoningLevel))
                ?? (try? container.decode(String.self, forKey: .defaultReasoningEffort))
                ?? (try? container.decode(String.self, forKey: .defaultReasoningEffortCamel))
                ?? (try? container.decode(String.self, forKey: .defaultEffort))
            supportedEfforts = (try? container.decode([RawEffort].self, forKey: .supportedReasoningLevels))
                ?? (try? container.decode([RawEffort].self, forKey: .supportedReasoningEfforts))
                ?? (try? container.decode([RawEffort].self, forKey: .supportedReasoningEffortsCamel))
            serviceTiers = (try? container.decode([RawServiceTier].self, forKey: .serviceTiers))
                ?? (try? container.decode([RawServiceTier].self, forKey: .supportedServiceTiers))
                ?? (try? container.decode([RawServiceTier].self, forKey: .serviceTiersCamel))
                ?? (try? container.decode([RawServiceTier].self, forKey: .supportedServiceTiersCamel))
        }
    }

    /// Parses Codex's `models_cache.json` or `model/list` payload, returning visible model metadata in catalog order
    /// (deduplicated case-insensitively by slug). Entries with `visibility == "list"` or a missing/empty `visibility`
    /// (and `hidden != true`) are kept; hidden entries (e.g. `"hide"`) are excluded.
    public static func visibleModelInfos(from data: Data) -> [ModelInfo] {
        guard !data.isEmpty,
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data),
              let models = payload.models ?? payload.data else {
            return []
        }
        var seenSlugs: Set<String> = []
        var visible: [ModelInfo] = []
        for item in models {
            guard let model = item.entry,
                  let slug = model.slug?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !slug.isEmpty else {
                continue
            }
            if model.hidden == true { continue }
            if let rawVisibility = model.visibility?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !rawVisibility.isEmpty {
                guard rawVisibility == "list" else { continue }
            }
            guard seenSlugs.insert(slug.lowercased()).inserted else { continue }

            let trimmedDefaultEffort = model.defaultEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
            let defaultEffort = (trimmedDefaultEffort?.isEmpty == false) ? trimmedDefaultEffort : nil

            var seenEfforts: Set<String> = []
            var supportedEfforts: [String] = []
            for raw in model.supportedEfforts ?? [] {
                guard let effort = raw.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !effort.isEmpty else {
                    continue
                }
                if seenEfforts.insert(effort.lowercased()).inserted {
                    supportedEfforts.append(effort)
                }
            }

            var seenTiers: Set<String> = []
            var serviceTiers: [ServiceTier] = []
            for raw in model.serviceTiers ?? [] {
                guard let tier = raw.tier else { continue }
                if seenTiers.insert(tier.id.lowercased()).inserted {
                    serviceTiers.append(tier)
                }
            }

            visible.append(ModelInfo(
                slug: slug,
                defaultEffort: defaultEffort,
                supportedEfforts: supportedEfforts,
                serviceTiers: serviceTiers
            ))
        }
        return visible
    }

    /// Parses Codex's `models_cache.json` or `model/list` payload, returning visible model slugs in catalog order.
    public static func visibleModels(from data: Data) -> [String] {
        visibleModelInfos(from: data).map(\.slug)
    }

    /// Reads visible Codex model metadata from `home/.codex/models_cache.json`. Returns `[]` if the file is missing,
    /// unreadable, oversized, or malformed. Never reads credentials.
    public static func availableModelInfos(home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> [ModelInfo] {
        let url = home
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("models_cache.json", isDirectory: false)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxCacheBytes), data.count < maxCacheBytes else { return [] }
        return visibleModelInfos(from: data)
    }

    /// Reads visible Codex model slugs from `home/.codex/models_cache.json`. Returns `[]` if the file is missing,
    /// unreadable, oversized, or malformed. Never reads credentials.
    public static func availableModels(home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> [String] {
        availableModelInfos(home: home).map(\.slug)
    }

    /// Returns the service tiers advertised for `model` in `catalog` (case-insensitive), or `[]` when unknown.
    public static func supportedServiceTiers(for model: String, in catalog: [ModelInfo]) -> [ServiceTier] {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return catalog.first { $0.slug.caseInsensitiveCompare(trimmed) == .orderedSame }?.serviceTiers ?? []
    }

    /// Resolves `configured` against `available`.
    ///
    /// When `available` is non-empty and `configured` is non-empty and not present in `available` (case-insensitive),
    /// chooses the best valid replacement:
    /// 1. Closest family match in `available` (sharing non-version family tokens such as `astra`, `sol`, `luna`,
    ///    `terra`, preferring higher overlap, exact family match, newer version, then earlier catalog order).
    /// 2. Otherwise `fallback` if present in `available` (case-insensitive), else `available[0]`.
    ///
    /// Returns `(replacement, migratedFrom: configured)` when replaced, or `(configured, nil)` when already valid or
    /// when `available` or `configured` is empty.
    public static func resolve(
        _ configured: String,
        available: [String],
        fallback: String
    ) -> (model: String, migratedFrom: String?) {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !available.isEmpty, !trimmed.isEmpty else {
            return (configured, nil)
        }
        if available.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return (configured, nil)
        }
        if let familyMatch = bestFamilyMatch(for: trimmed, in: available) {
            return (familyMatch, configured)
        }
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFallback.isEmpty,
           let matchedFallback = available.first(where: { $0.caseInsensitiveCompare(trimmedFallback) == .orderedSame }) {
            return (matchedFallback, configured)
        }
        return (available[0], configured)
    }

    private static func defaultTierName(for id: String) -> String {
        switch id.lowercased() {
        case "priority": "Fast"
        case "ultrafast": "Ultrafast"
        default: id.capitalized
        }
    }

    private struct CandidateScore {
        let overlap: Int
        let extraTokens: Int
        let version: [Int]
        let index: Int

        func isBetter(than other: CandidateScore) -> Bool {
            if overlap != other.overlap { return overlap > other.overlap }
            if extraTokens != other.extraTokens { return extraTokens < other.extraTokens }
            let versionOrder = CodexModelCatalog.compareVersions(version, other.version)
            if versionOrder != 0 { return versionOrder > 0 }
            return index < other.index
        }
    }

    private static func bestFamilyMatch(for configured: String, in available: [String]) -> String? {
        let targetFamily = Set(familyTokens(of: configured))
        guard !targetFamily.isEmpty else { return nil }

        var best: (model: String, score: CandidateScore)?
        for (index, candidate) in available.enumerated() {
            let candidateFamily = Set(familyTokens(of: candidate))
            let overlap = targetFamily.intersection(candidateFamily).count
            guard overlap > 0 else { continue }
            let extra = candidateFamily.subtracting(targetFamily).count
            let score = CandidateScore(
                overlap: overlap,
                extraTokens: extra,
                version: versionComponents(of: candidate),
                index: index
            )
            if let current = best {
                if score.isBetter(than: current.score) {
                    best = (candidate, score)
                }
            } else {
                best = (candidate, score)
            }
        }
        return best?.model
    }

    private static func splitTokens(of slug: String) -> [String] {
        slug.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func familyTokens(of slug: String) -> [String] {
        splitTokens(of: slug).filter { token in
            !genericTokens.contains(token) && parseVersion(token) == nil
        }
    }

    private static func versionComponents(of slug: String) -> [Int] {
        for token in splitTokens(of: slug) {
            if let parsed = parseVersion(token) {
                return parsed
            }
        }
        return []
    }

    /// Parses pure version tokens such as `"6"`, `"6.1"`, `"5.6"`, or `"v2.1"`. Returns `nil` for non-version tokens
    /// like `"astra"`, `"o3"`, or `"4o"`.
    private static func parseVersion(_ token: String) -> [Int]? {
        var slice = Substring(token)
        if slice.first == "v", slice.count > 1 {
            slice = slice.dropFirst()
        }
        guard let first = slice.first, first.isASCII, first.isNumber else { return nil }
        var components: [Int] = []
        for part in slice.split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part) else {
                return nil
            }
            components.append(number)
        }
        return components.isEmpty ? nil : components
    }

    /// Compares two version arrays lexicographically, padding shorter arrays with trailing zeroes (`[6, 1] > [6]`).
    private static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> Int {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right ? 1 : -1 }
        }
        return 0
    }
}
