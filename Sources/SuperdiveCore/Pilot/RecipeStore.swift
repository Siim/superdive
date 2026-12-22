import Foundation

/// The steps that once finished a Brain-planned task, kept so the same request asked from the same app runs them again
/// without the Brain (`Pilot.plan`). Each step still finds its target on the screen as it is then, and the first one
/// that doesn't fit hands the task to the Brain. Local only, never synced or logged.
public struct Recipe: Codable, Sendable, Equatable {
    /// The request as `Recipe.key(for:)` reads it.
    public var key: String
    /// The app in front when it was asked (`Recipe.appKey(for:)`).
    public var app: String
    public var steps: [Step]
    /// Replays that finished without the Brain.
    public var uses: Int
    public var savedAt: Date
    public var usedAt: Date

    public init(key: String, app: String, steps: [Step], uses: Int = 0, savedAt: Date = Date(), usedAt: Date? = nil) {
        self.key = key
        self.app = app
        self.steps = steps
        self.uses = uses
        self.savedAt = savedAt
        self.usedAt = usedAt ?? savedAt
    }

    /// The Pilot's note when it runs a recipe. The HUD says so, quietly.
    public static let reusedNote = "Reusing the steps that worked last time"
    /// Most steps a recipe keeps; a longer task is the Brain's to plan.
    public static let maxSteps = 24
    /// Wildcard app key used for `open_app`-first recipes that apply regardless of which app was frontmost.
    public static let anyApp = "*"

    private static let leadingFillers = [
        "hey superdive ", "superdive ", "okay ", "ok ", "please ", "can you please ", "could you please ",
        "can you ", "could you ", "would you ", "go ahead and ", "just ", "now ",
        "palun ", "kas sa saaksid ", "kas saaksid ", "kas saad ",
    ]
    private static let trailingFillers = [" please", " for me", " thanks", " thank you", " palun", " aitäh"]

    /// The request in a form that reads the same however it was punctuated, capitalised or politely padded: lowercase,
    /// letters, digits and single spaces, without "please", "can you" or "hey Superdive" around it.
    public static func key(for request: String) -> String {
        let lowered = request.lowercased().replacingOccurrences(of: "’", with: "'")
        var words = ""
        var pendingSpace = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" {
                if pendingSpace, !words.isEmpty { words.append(" ") }
                pendingSpace = false
                words.unicodeScalars.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        var text = words
        var changed = true
        while changed {
            changed = false
            for filler in leadingFillers where text.hasPrefix(filler) {
                text.removeFirst(filler.count)
                changed = true
            }
            for filler in trailingFillers where text.hasSuffix(filler) {
                text.removeLast(filler.count)
                changed = true
            }
        }
        return text
    }

    private static let answerOpeners: Set<String> = [
        "what", "what's", "whats", "when", "where", "who", "whom", "whose", "which", "why", "how", "is", "are", "am",
        "was", "were", "do", "does", "did", "can", "could", "will", "would", "should", "has", "have", "tell", "read",
        "check", "find", "look", "search", "summarize", "summarise", "explain", "describe", "translate", "count",
        "compare", "list",
        "mis", "mida", "millal", "kus", "kes", "miks", "kuidas", "kas", "milline", "millised", "mitu", "ütle", "loe",
        "kontrolli", "leia", "otsi", "selgita", "kirjelda", "tõlgi", "võrdle",
    ]

    /// Whether `request` asks for something to be read or found out rather than done ("what's my next meeting",
    /// "check if it's sent", "summarize this page"): its answer comes from the screen as it is then, which a replay
    /// can't give, so it is never kept.
    public static func asksForAnAnswer(_ request: String) -> Bool {
        let first = key(for: request).split(separator: " ").first.map(String.init) ?? ""
        return answerOpeners.contains(first)
    }

    /// The app a recipe belongs to: its bundle ID, or its name when it has none.
    public static func appKey(for app: AppInfo?) -> String? {
        guard let app, !app.isHiddenApp else { return nil }
        if let bundleID = app.bundleID, !bundleID.isEmpty { return bundleID }
        let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// `step` as a recipe keeps it, or nil when it can't be one: where the target was on an old screenshot goes (it is
    /// found again on the screen as it is then), and steps that only show something, drag or draw aren't kept. Text
    /// typed is kept only when it is the user's own words from `request`: text the Brain wrote for the screen as it was
    /// then (a summary, a reply) would be stale.
    public static func replayable(_ step: Step, request: String) -> Step? {
        switch step.kind {
        case .openApp, .click, .doubleClick, .rightClick, .key, .scroll, .wait:
            break
        case .type:
            guard let text = step.text, !text.isEmpty else { return nil }
            let typed = key(for: text)
            guard !typed.isEmpty, (" " + key(for: request) + " ").contains(" " + typed + " ") else { return nil }
        default:
            return nil
        }
        // Sends, deletes and purchases are never replayed: with automatic approval nobody would be asked.
        guard !step.risky, step.sensitiveFindings.isEmpty else { return nil }
        var kept = withoutPlaces(step)
        // A branch for a blocker (a dialog in the way) keeps only steps a recipe could keep, or goes.
        kept.unless = step.unless.compactMap { contingency in
            let steps = contingency.steps.map { replayable($0, request: request) }
            guard !steps.isEmpty, steps.allSatisfy({ $0 != nil }) else { return nil }
            return Contingency(when: contingency.when, steps: steps.compactMap { $0 })
        }
        return kept
    }

    /// Whether it was asked in `app`, or one of its steps opens it.
    func concerns(_ app: HiddenApp) -> Bool {
        if app.covers(self.app) { return true }
        return steps.contains { step in
            guard let opened = step.app?.trimmingCharacters(in: .whitespaces) else { return false }
            return opened.caseInsensitiveCompare(app.name) == .orderedSame || app.covers(opened)
        }
    }

    private static func withoutPlaces(_ step: Step) -> Step {
        var kept = step
        kept.at = nil
        kept.toAt = nil
        kept.path = nil
        kept.display = nil
        return kept
    }
}

/// Where recipes are kept (`RecipeStore`; tests use their own).
public protocol RecipeStoring: Sendable {
    func recipe(key: String, app: String) async -> Recipe?
    func save(_ recipe: Recipe) async
    /// A replay that finished without the Brain.
    func noteUse(key: String, app: String) async
    func remove(key: String, app: String) async
    func removeAll() async
    /// Drops every recipe asked in one of `apps`, or that opens one: the user hides them from Superdive now.
    func remove(about apps: [HiddenApp]) async
    func count() async -> Int
}

extension RecipeStoring {
    public func remove(about apps: [HiddenApp]) async {}
}

/// Recipes in a JSON file only the user can read (0600), newest-used kept when there are more than `capacity`.
/// With no file, in memory only.
public actor RecipeStore: RecipeStoring {
    public static let capacity = 200
    /// Debounce interval coalescing rapid disk writes off the hot path.
    public static let persistDebounce: Duration = .milliseconds(50)
    /// The app's store, in `defaultFileURL`.
    public static let shared = RecipeStore(fileURL: RecipeStore.defaultFileURL)

    private struct IndexKey: Hashable, Sendable {
        var key: String
        var app: String
    }

    private let fileURL: URL?
    private var index: [IndexKey: Recipe] = [:]
    private var loaded = false
    private var dirty = false
    private var persistGeneration: UInt64 = 0
    private var persistTask: Task<Void, Never>?
    private var inFlightWrite: Task<Void, Never>?

    public init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    /// `~/Library/Application Support/Superdive/recipes.json`.
    public static var defaultFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Superdive", isDirectory: true)
            .appendingPathComponent("recipes.json")
    }

    /// Idempotently pre-loads recipes from disk off the task hot path.
    public func preload() async {
        load()
    }

    public func recipe(key: String, app: String) async -> Recipe? {
        load()
        if let exact = index[IndexKey(key: key, app: app)] {
            return exact
        }
        if app != Recipe.anyApp, let wildcard = index[IndexKey(key: key, app: Recipe.anyApp)] {
            return wildcard
        }
        return nil
    }

    public func save(_ recipe: Recipe) async {
        load()
        index[IndexKey(key: recipe.key, app: recipe.app)] = recipe
        if index.count > Self.capacity {
            let overflow = index.count - Self.capacity
            let oldestKeys = index
                .sorted { $0.value.usedAt < $1.value.usedAt }
                .prefix(overflow)
                .map(\.key)
            for evicted in oldestKeys {
                index.removeValue(forKey: evicted)
            }
        }
        schedulePersist()
    }

    public func noteUse(key: String, app: String) async {
        load()
        let exactKey = IndexKey(key: key, app: app)
        let matchedKey: IndexKey
        if index[exactKey] != nil {
            matchedKey = exactKey
        } else if app != Recipe.anyApp, index[IndexKey(key: key, app: Recipe.anyApp)] != nil {
            matchedKey = IndexKey(key: key, app: Recipe.anyApp)
        } else {
            return
        }
        index[matchedKey]?.uses += 1
        index[matchedKey]?.usedAt = Date()
        schedulePersist()
    }

    public func remove(key: String, app: String) async {
        load()
        if index.removeValue(forKey: IndexKey(key: key, app: app)) != nil {
            schedulePersist()
        }
    }

    public func removeAll() async {
        loaded = true
        index.removeAll()
        dirty = true
        await flush()
    }

    public func remove(about apps: [HiddenApp]) async {
        load()
        let gone = index.filter { _, recipe in apps.contains { recipe.concerns($0) } }.map(\.key)
        guard !gone.isEmpty else { return }
        for key in gone { index.removeValue(forKey: key) }
        dirty = true
        await flush()
    }

    public func count() async -> Int {
        load()
        return index.count
    }

    /// Cancels any pending debounce wait and flushes the latest recipe snapshot to disk immediately.
    public func flush() async {
        persistGeneration &+= 1
        persistTask?.cancel()
        persistTask = nil
        if let pending = inFlightWrite {
            await pending.value
        }
        guard dirty else { return }
        await writeSnapshotNow()
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder.recipes.decode([Recipe].self, from: data) else { return }
        index.reserveCapacity(decoded.count)
        for recipe in decoded {
            index[IndexKey(key: recipe.key, app: recipe.app)] = recipe
        }
    }

    private func schedulePersist() {
        guard fileURL != nil else { return }
        dirty = true
        persistGeneration &+= 1
        let generation = persistGeneration
        persistTask?.cancel()
        persistTask = Task {
            do {
                try await Task.sleep(for: Self.persistDebounce)
            } catch {
                return
            }
            await self.runScheduledPersist(generation: generation)
        }
    }

    private func runScheduledPersist(generation: UInt64) async {
        guard generation == persistGeneration else { return }
        persistTask = nil
        if let pending = inFlightWrite {
            await pending.value
        }
        guard generation == persistGeneration, dirty else { return }
        await writeSnapshotNow()
    }

    private func writeSnapshotNow() async {
        guard let fileURL else {
            dirty = false
            return
        }
        let snapshot = Array(index.values)
        let writeGen = persistGeneration
        dirty = false
        let task = Task.detached(priority: .utility) {
            Self.persistToDisk(snapshot, fileURL: fileURL)
        }
        inFlightWrite = task
        await task.value
        if inFlightWrite == task {
            inFlightWrite = nil
        }
        if persistGeneration != writeGen, dirty, persistTask == nil {
            schedulePersist()
        }
    }

    private static func persistToDisk(_ recipes: [Recipe], fileURL: URL) {
        let manager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        if recipes.isEmpty {
            try? manager.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder.recipes.encode(recipes) else { return }
        do {
            try data.write(to: fileURL, options: [.atomic])
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // A recipe that couldn't be kept only means the Brain plans that task next time.
        }
    }
}

private extension JSONEncoder {
    static let recipes: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

private extension JSONDecoder {
    static let recipes: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
