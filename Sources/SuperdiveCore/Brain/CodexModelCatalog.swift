import Foundation

/// The models Codex CLI offers, from its local catalog (`~/.codex/models_cache.json`), for the suggestions in Settings. A
/// model Codex no longer has stays as the user wrote it: Codex says it can't use it, and to pick another.
public enum CodexModelCatalog {
    private static let maxCacheBytes = 8 << 20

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

    private struct CacheModel: Decodable {
        let slug: String?
        let visibility: String?
        let hidden: Bool?

        private enum CodingKeys: String, CodingKey {
            case slug
            case model
            case id
            case visibility
            case hidden
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            slug = (try? container.decode(String.self, forKey: .slug))
                ?? (try? container.decode(String.self, forKey: .model))
                ?? (try? container.decode(String.self, forKey: .id))
            visibility = try? container.decode(String.self, forKey: .visibility)
            hidden = try? container.decode(Bool.self, forKey: .hidden)
        }
    }

    /// The model names in Codex's `models_cache.json` or `model/list` payload, in catalog order and each once whatever its
    /// case. Those with `visibility == "list"` or none (and `hidden != true`) are kept; hidden ones (e.g. `"hide"`) aren't.
    static func visibleModels(from data: Data) -> [String] {
        guard !data.isEmpty,
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data),
              let models = payload.models ?? payload.data else {
            return []
        }
        var seen: Set<String> = []
        return models.compactMap { item in
            guard let model = item.entry, model.hidden != true,
                  let slug = model.slug?.trimmingCharacters(in: .whitespacesAndNewlines), !slug.isEmpty else { return nil }
            let visibility = model.visibility?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard visibility.isEmpty || visibility == "list", seen.insert(slug.lowercased()).inserted else { return nil }
            return slug
        }
    }

    /// Reads visible Codex model names from `home/.codex/models_cache.json`. Returns `[]` if the file is missing,
    /// unreadable, oversized, or malformed. Never reads credentials.
    public static func availableModels(home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> [String] {
        let url = home
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("models_cache.json", isDirectory: false)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxCacheBytes), data.count < maxCacheBytes else { return [] }
        return visibleModels(from: data)
    }
}
