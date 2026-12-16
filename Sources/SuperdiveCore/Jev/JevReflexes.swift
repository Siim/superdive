import Foundation

/// `Reflexes` over Jev: one request per verdict, pick, route or follow-up.
public struct JevReflexes: Reflexes {
    public let client: JevClient

    public init(client: JevClient) {
        self.client = client
    }

    // MARK: - Verdict

    public func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        let batch = Self.batchTargetSlots(ask)
        let questions = Self.verdictQuestions(ask, batchSlots: batch.unique)
        var verdict = Verdict(frameSequence: observation.frame.sequence)
        guard !questions.isEmpty else { return verdict }
        let reply = try await client.ask(state: Self.verdictState(observation), image: observation.frame, questions: questions)

        verdict.done = reply["done"]?.noul
        if case .box(let box, let confidence)? = reply["target"] {
            verdict.target = box
            verdict.targetConfidence = confidence
        }
        verdict.targetVisible = reply["target_visible"]?.noul
        if let count = reply["target_count"]?.choice { verdict.targetCount = TargetCount(rawValue: count) }
        if Self.nonEmpty(ask.nextTarget) != nil {
            var next = TargetVerdict()
            if case .box(let box, let confidence)? = reply["next_target"] {
                next.box = box
                next.confidence = confidence
            }
            next.visible = reply["next_target_visible"]?.noul
            if let count = reply["next_target_count"]?.choice { next.count = TargetCount(rawValue: count) }
            next.risk = reply["next_risk"]?.noul
            verdict.nextTarget = next
            verdict.nextDone = reply["next_done"]?.noul
        }
        if !batch.unique.isEmpty {
            let decoded: [TargetVerdict] = batch.unique.indices.map { slot in
                var entry = TargetVerdict()
                if case .box(let box, let confidence)? = reply["target_\(slot)"] {
                    entry.box = box
                    entry.confidence = confidence
                }
                entry.visible = reply["target_\(slot)_visible"]?.noul
                if let count = reply["target_\(slot)_count"]?.choice { entry.count = TargetCount(rawValue: count) }
                entry.risk = reply["target_\(slot)_risk"]?.noul
                return entry
            }
            verdict.targets = batch.mapping.map { $0.map { decoded[$0] } ?? TargetVerdict() }
        }
        if let screen = reply["screen"] {
            verdict.screen = screen.choice.flatMap(ScreenState.init(rawValue:))
            verdict.screenConfidence = screen.confidence
            for (label, probability) in screen.probabilities {
                if let state = ScreenState(rawValue: label) { verdict.screenProbabilities[state] = probability }
            }
        }
        verdict.risk = reply["risk"]?.noul
        try Self.requireAnswers(questions, in: reply)
        verdict.usage = reply.usage
        verdict.latency = reply.latency
        return verdict
    }

    static func verdictState(_ observation: Observation) -> JevValue {
        ["screen": .image, "app": .string(observation.app?.name ?? "unknown")]
    }

    private struct BatchSlotKey: Hashable {
        var target: String
        var risk: String?
    }

    /// Deduplicates `ask.targets` (preserving first-seen order) so repeated keys in a sequence
    /// (e.g. "1", "1", "+", "1") are asked once in Jev and mapped back to every index in order.
    static func batchTargetSlots(_ ask: ReflexAsk) -> (unique: [(target: String, risk: String?)], mapping: [Int?]) {
        guard let targets = ask.targets, !targets.isEmpty else { return ([], []) }
        var seen: [BatchSlotKey: Int] = [:]
        var unique: [(target: String, risk: String?)] = []
        var mapping: [Int?] = []
        mapping.reserveCapacity(targets.count)
        for (index, raw) in targets.enumerated() {
            guard let target = nonEmpty(raw) else {
                mapping.append(nil)
                continue
            }
            let rawRisk: String? = if let risks = ask.targetRisks, index < risks.count { risks[index] } else { nil }
            let risk = nonEmpty(rawRisk)
            let key = BatchSlotKey(target: target, risk: risk)
            if let existing = seen[key] {
                mapping.append(existing)
            } else {
                let slot = unique.count
                seen[key] = slot
                unique.append((target, risk))
                mapping.append(slot)
            }
        }
        return (unique, mapping)
    }

    /// Ordered: done, target*, next_target*, target_0..N*, screen, risk. Only for fields the ask sets.
    static func verdictQuestions(_ ask: ReflexAsk) -> [JevNamedQuestion] {
        verdictQuestions(ask, batchSlots: batchTargetSlots(ask).unique)
    }

    private static func verdictQuestions(
        _ ask: ReflexAsk,
        batchSlots: [(target: String, risk: String?)]
    ) -> [JevNamedQuestion] {
        var questions: [JevNamedQuestion] = []
        if let doneWhen = nonEmpty(ask.doneWhen) {
            questions.append(JevNamedQuestion("done", .noul(instructions: "Is this true in `screen`: \(doneWhen)")))
        }
        if let target = nonEmpty(ask.target) {
            questions.append(JevNamedQuestion("target", .box(instructions: "\(target) in `screen`")))
            questions.append(JevNamedQuestion("target_visible", .noul(instructions: "Is \(target) visible in `screen`?")))
            if ask.count {
                questions.append(JevNamedQuestion("target_count", .choice(
                    instructions: "How many things in `screen` match this description: \(target)?",
                    options: countOptions)))
            }
        }
        if let nextTarget = nonEmpty(ask.nextTarget) {
            questions.append(JevNamedQuestion("next_target", .box(instructions: "\(nextTarget) in `screen`")))
            questions.append(JevNamedQuestion("next_target_visible", .noul(instructions: "Is \(nextTarget) visible in `screen`?")))
            if ask.nextCount {
                questions.append(JevNamedQuestion("next_target_count", .choice(
                    instructions: "How many things in `screen` match this description: \(nextTarget)?",
                    options: countOptions)))
            }
            if let nextRisk = nonEmpty(ask.nextRisk) {
                questions.append(JevNamedQuestion("next_risk", .noul(instructions:
                    "Would doing this send a message or email, delete or overwrite data, spend money, or post something publicly: \(nextRisk)?")))
            }
            if let nextDone = nonEmpty(ask.nextDoneWhen) {
                questions.append(JevNamedQuestion("next_done", .noul(instructions: "Is this true in `screen`: \(nextDone)")))
            }
        }
        for (slot, entry) in batchSlots.enumerated() {
            questions.append(JevNamedQuestion("target_\(slot)", .box(instructions: "\(entry.target) in `screen`")))
            questions.append(JevNamedQuestion("target_\(slot)_visible", .noul(instructions: "Is \(entry.target) visible in `screen`?")))
            if ask.count {
                questions.append(JevNamedQuestion("target_\(slot)_count", .choice(
                    instructions: "How many things in `screen` match this description: \(entry.target)?",
                    options: countOptions)))
            }
            if let risk = entry.risk {
                questions.append(JevNamedQuestion("target_\(slot)_risk", .noul(instructions:
                    "Would doing this send a message or email, delete or overwrite data, spend money, or post something publicly: \(risk)?")))
            }
        }
        if ask.screen {
            questions.append(JevNamedQuestion("screen", .choice(
                instructions: "Which of these best describes the app in `screen` right now?", options: screenOptions)))
        }
        if let risk = nonEmpty(ask.risk) {
            questions.append(JevNamedQuestion("risk", .noul(instructions:
                "Would doing this send a message or email, delete or overwrite data, spend money, or post something publicly: \(risk)?")))
        }
        return questions
    }

    /// `several` first so an ambiguous target is not read as a single match.
    static let countOptions: [JevOption] = [
        JevOption("several", "Two or more things match the description"),
        JevOption("none", "Nothing matches the description"),
        JevOption("one", "Exactly one thing matches the description"),
    ]

    /// `ready` last on purpose: Jev leans toward the first option, so leaning away from acting is the safe side.
    static let screenOptions: [JevOption] = [
        JevOption("loading", "A spinner, progress bar, blank or half-drawn page, or content that is still loading"),
        JevOption("dialog", "An alert, sheet, popover, permission prompt or modal window covers the app's content"),
        JevOption("error", "An error message, crash report or 'something went wrong' page is shown"),
        JevOption("ready", "The app shows its normal content and could take a click or typing now"),
    ]

    // MARK: - Pick

    public func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        let picked = try await pickWithUsage(candidates, for: target)
        return (picked.index, picked.probability)
    }

    func pickWithUsage(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double, usage: Usage) {
        guard !candidates.isEmpty else { throw SuperdiveError.invalidOutput("no candidates to pick from") }
        if candidates.count == 1 { return (0, 1, Usage()) }
        guard candidates.count <= JevQuestion.maxOptions else {
            throw SuperdiveError.invalidOutput("too many candidates (\(candidates.count))")
        }
        let (state, questions) = Self.pickRequest(candidates, for: target)
        let reply = try await client.ask(state: state, questions: questions)
        guard let answer = reply["candidate"], let label = answer.choice,
              label.hasPrefix("c"), let index = Int(label.dropFirst()), candidates.indices.contains(index) else {
            throw SuperdiveError.invalidOutput("Jev picked no known candidate")
        }
        return (index, answer.probabilities[label] ?? answer.confidence ?? 0, reply.usage)
    }

    static func pickRequest(_ candidates: [String], for target: String) -> (JevValue, [JevNamedQuestion]) {
        let labels = candidates.map { label in
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "(no label)" : trimmed
        }
        let state: JevValue = [
            "target": .string(target),
            "candidates": .object(labels.enumerated().map { JevField("c\($0.offset)", .string($0.element)) }),
        ]
        let options = labels.enumerated().map { JevOption("c\($0.offset)", $0.element) }
        return (state, [JevNamedQuestion("candidate", .choice(
            instructions: "Which candidate is the one described in `target`?", options: options))])
    }

    // MARK: - Route

    public func route(_ request: String, apps: [String]) async throws -> Route {
        let questions = Self.routeQuestions(for: request, apps: apps)
        let reply = try await client.ask(state: ["request": .string(request)], questions: questions)
        try Self.requireAnswers(questions, in: reply)

        guard let intentAnswer = reply["intent"], let label = intentAnswer.choice, let intent = Intent(rawValue: label) else {
            throw SuperdiveError.invalidOutput("Jev returned no known intent")
        }
        var route = Route(intent: intent, probability: intentAnswer.probabilities[label] ?? intentAnswer.confidence ?? 0,
                          confidence: intentAnswer.confidence ?? 0)
        route.single = reply["single"]?.noul
        if let complexityAnswer = reply["complexity"], let complexityLabel = complexityAnswer.choice,
           let complexity = TaskComplexity(rawValue: complexityLabel) {
            route.complexity = complexity
            route.complexityProbability = complexityAnswer.probabilities[complexityLabel] ?? complexityAnswer.confidence
        }
        if let forward = reply["app"], let backward = reply["app_reversed"],
           let app = forward.choice, app != Self.noneLabel, backward.choice == app {
            route.app = app
            route.appProbability = min(forward.probabilities[app] ?? forward.confidence ?? 0,
                                       backward.probabilities[app] ?? backward.confidence ?? 0)
        }
        if let direction = reply["direction"]?.choice {
            route.direction = ScrollDirection(rawValue: direction)
        }
        if let keys = reply["keys"], let chord = keys.choice, chord != Self.noneLabel {
            route.keys = chord
            route.keysProbability = keys.probabilities[chord] ?? keys.confidence
        }
        route.usage = reply.usage
        route.latency = reply.latency
        return route
    }

    static let noneLabel = "none"
    static let maxApps = JevQuestion.maxOptions - 1
    /// Maximum apps sent in a live Router request (`app` + `app_reversed`).
    /// Keeps large installed-app catalogs compact so Jev evaluates fewer options with sharper probabilities.
    static let routerMaxApps = 40

    /// Ordered: intent, single, complexity, app, app_reversed (only with apps), direction, keys.
    static func routeQuestions(apps: [String]) -> [JevNamedQuestion] {
        buildRouteQuestions(appOptions: Self.appOptions(apps))
    }

    /// Ordered: intent, single, complexity, app, app_reversed (only with apps), direction, keys.
    /// Shortlists catalogs larger than `routerMaxApps` using `request` so matching apps stay at the front
    /// followed by the leading running/user apps.
    static func routeQuestions(for request: String, apps: [String]) -> [JevNamedQuestion] {
        let shortlisted = Self.shortlistApps(for: request, apps: apps, limit: routerMaxApps)
        return buildRouteQuestions(appOptions: Self.appOptions(shortlisted, limit: routerMaxApps))
    }

    private static func buildRouteQuestions(appOptions: [JevOption]) -> [JevNamedQuestion] {
        var questions = [
            JevNamedQuestion("intent", .choice(instructions: "What does `request` ask the computer to do?",
                                               options: intentOptions)),
            JevNamedQuestion("single", .noul(instructions:
                "Does `request` ask for exactly one action, with nothing else to do after it?")),
            JevNamedQuestion("complexity", .choice(
                instructions: "How complex is `request` for an assistant operating the computer?",
                options: complexityOptions)),
        ]
        if !appOptions.isEmpty {
            let none = JevOption(noneLabel, "The request does not name an app")
            let instructions = "Which app does `request` name?"
            questions.append(JevNamedQuestion("app", .choice(instructions: instructions, options: appOptions + [none])))
            questions.append(JevNamedQuestion("app_reversed", .choice(
                instructions: instructions, options: (appOptions + [none]).reversed())))
        }
        questions.append(JevNamedQuestion("direction", .choice(
            instructions: "Which way does `request` ask to scroll?", options: directionOptions)))
        questions.append(JevNamedQuestion("keys", .choice(
            instructions: "Which key or keyboard shortcut does `request` ask to press?", options: keyOptions)))
        return questions
    }

    /// `trivial` first on purpose: when Jev is unsure, the Brain stays fast (`low`) instead of forcing slower thinking.
    static let complexityOptions: [JevOption] = [
        JevOption("trivial", "One simple action or a direct question with no multi-step planning or writing needed"),
        JevOption("standard", "A few routine steps, writing a short message or note, or navigating inside one app"),
        JevOption("complex", "Many steps, coordinating across apps, drawing, detailed editing, or careful reasoning"),
    ]

    /// `task` first on purpose: when Jev is unsure, the request goes to the Brain.
    static let intentOptions: [JevOption] = [
        JevOption("task", "Needs more than one action, needs new text to be written, or is anything not covered by the other options"),
        JevOption("answer", "Asks a question or asks for information, without asking to change anything"),
        JevOption("open_app", "Asks only to open, launch, start or switch to one app"),
        JevOption("click", "Asks only to click, press or tap one thing on screen"),
        JevOption("type_text", "Asks only to type exact words that are given in the request"),
        JevOption("press_keys", "Asks only to press one key or keyboard shortcut"),
        JevOption("scroll", "Asks only to scroll the current view"),
        JevOption("point", "Asks where something is on screen or how to find it, without asking to click it"),
    ]

    static let directionOptions: [JevOption] = [
        JevOption("up", "Scroll up a little or a page"),
        JevOption("down", "Scroll down a little or a page"),
        JevOption("top", "Scroll all the way to the top or beginning"),
        JevOption("bottom", "Scroll all the way to the bottom or end"),
        JevOption(noneLabel, "The request does not ask to scroll"),
    ]

    /// A closed set of common keys and chords. Every label parses with `KeyChord(parsing:)`.
    static let keyOptions: [JevOption] = [
        JevOption("return", "The Return or Enter key"),
        JevOption("escape", "The Escape key"),
        JevOption("tab", "The Tab key"),
        JevOption("space", "The space bar"),
        JevOption("delete", "The Delete or Backspace key"),
        JevOption("cmd+n", "Command-N, new window or document"),
        JevOption("cmd+t", "Command-T, new tab"),
        JevOption("cmd+w", "Command-W, close window or tab"),
        JevOption("cmd+s", "Command-S, save"),
        JevOption("cmd+c", "Command-C, copy"),
        JevOption("cmd+v", "Command-V, paste"),
        JevOption("cmd+x", "Command-X, cut"),
        JevOption("cmd+z", "Command-Z, undo"),
        JevOption("cmd+shift+z", "Command-Shift-Z, redo"),
        JevOption("cmd+a", "Command-A, select all"),
        JevOption("cmd+f", "Command-F, find"),
        JevOption("cmd+q", "Command-Q, quit the app"),
        JevOption("cmd+r", "Command-R, reload or refresh"),
        JevOption("cmd+comma", "Command-comma, open settings or preferences"),
        JevOption("cmd+l", "Command-L, focus the address bar"),
        JevOption("cmd+shift+t", "Command-Shift-T, reopen the closed tab"),
        JevOption("cmd+tab", "Command-Tab, switch apps"),
        JevOption("up", "The up arrow key"),
        JevOption("down", "The down arrow key"),
        JevOption("left", "The left arrow key"),
        JevOption("right", "The right arrow key"),
        JevOption("pageup", "The Page Up key"),
        JevOption("pagedown", "The Page Down key"),
        JevOption("home", "The Home key"),
        JevOption("end", "The End key"),
        JevOption(noneLabel, "The request does not ask to press a key or shortcut"),
    ]

    /// Trimmed, de-duplicated (case-insensitively) app names, at most `limit` (default 254), in catalog order.
    /// Apps with a trailing parenthetical channel/variant suffix (e.g. `"T3 Code (Nightly)"`) keep their exact
    /// name as the option label and include a spoken base-name hint in the description when the bare name is absent.
    static func appOptions(_ apps: [String], limit: Int = maxApps) -> [JevOption] {
        let names = cleanAppNames(apps, limit: limit)
        let loweredNames = Set(names.map { $0.lowercased() })
        return names.map { name in
            if let alias = spokenAppAlias(for: name), !loweredNames.contains(alias.lowercased()) {
                return JevOption(name, "\(name) (also called \(alias))")
            }
            return JevOption(name, name)
        }
    }

    /// Extracts the spoken base name when an app has a trailing parenthetical suffix, e.g. `"T3 Code (Nightly)"` -> `"T3 Code"`.
    static func spokenAppAlias(for appName: String) -> String? {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") else { return nil }
        let insideStart = trimmed.index(after: open)
        let insideEnd = trimmed.index(before: trimmed.endIndex)
        guard insideStart < insideEnd else { return nil }
        let inside = trimmed[insideStart..<insideEnd].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inside.isEmpty, !inside.contains("("), !inside.contains(")") else { return nil }
        let base = trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base.lowercased() != noneLabel else { return nil }
        return base
    }

    /// Selects up to `limit` apps for a Router call. When the cleaned catalog already fits within `limit`,
    /// every app is kept in its original catalog order. When it exceeds `limit`, apps matching `request`
    /// (by exact/compact phrase, token overlap, initials, character n-grams or edit similarity) are ranked first,
    /// followed by the leading remaining catalog entries (running apps first).
    static func shortlistApps(for request: String, apps: [String], limit: Int = routerMaxApps) -> [String] {
        guard limit > 0 else { return [] }
        let deduped = cleanAppNames(apps, limit: Int.max)
        guard deduped.count > limit else { return deduped }

        let query = RouterAppQuery(request: request)
        guard !query.rawTokens.isEmpty else { return Array(deduped.prefix(limit)) }

        var scored: [(index: Int, score: Double)] = []
        scored.reserveCapacity(16)
        for (index, app) in deduped.enumerated() {
            let score = scoreApp(app, against: query)
            if score > 0 {
                scored.append((index, score))
            }
        }
        guard !scored.isEmpty else { return Array(deduped.prefix(limit)) }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }

        // Preserve a small floor for top-of-catalog (running) apps if a broad request matches many apps.
        let reservedCatalog = min(8, limit / 4)
        let maxMatched = max(1, limit - reservedCatalog)
        let matchedCount = min(scored.count, maxMatched)

        var selected: [String] = []
        selected.reserveCapacity(limit)
        var pickedIndices = Set<Int>(minimumCapacity: limit)
        for entry in scored.prefix(matchedCount) {
            selected.append(deduped[entry.index])
            pickedIndices.insert(entry.index)
        }
        if selected.count < limit {
            for (index, app) in deduped.enumerated() where !pickedIndices.contains(index) {
                selected.append(app)
                if selected.count == limit { break }
            }
        }
        return selected
    }

    private static func cleanAppNames(_ apps: [String], limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var names: [String] = []
        for app in apps {
            let name = app.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = name.lowercased()
            guard !name.isEmpty, lowered != noneLabel, seen.insert(lowered).inserted else { continue }
            names.append(name)
            if names.count == limit { break }
        }
        return names
    }

    private struct RouterAppQuery {
        struct FuzzyPhrase {
            let text: String
            let chars: [Character]
            let spanWeight: Double
        }

        let rawTokens: [String]
        let rawPhrases: Set<String>
        let contentTokens: [String]
        let tokenSet: Set<String>
        let phrases: Set<String>
        let fuzzyPhrases: [FuzzyPhrase]
        let fuzzyTokens: [[Character]]

        init(request: String) {
            let raw = JevReflexes.alphanumericTokens(request)
            self.rawTokens = raw
            self.rawPhrases = Set(JevReflexes.compactPhrases(from: raw).keys)

            let normalizedRaw = raw.map { JevReflexes.spokenDigitWords[$0] ?? $0 }
            let content = raw.filter { !JevReflexes.routerStopWords.contains($0) }
            let normalizedContent = normalizedRaw.filter { !JevReflexes.routerStopWords.contains($0) }
            self.contentTokens = content

            var phraseSpans = JevReflexes.compactPhrases(from: content)
            for (phrase, span) in JevReflexes.compactPhrases(from: normalizedContent) {
                phraseSpans[phrase] = max(phraseSpans[phrase] ?? 0, span)
            }
            self.phrases = Set(phraseSpans.keys)

            var tokens = Set<String>(content)
            tokens.formUnion(normalizedContent)
            Self.insertShortAdjacentJoins(from: content, into: &tokens)
            Self.insertShortAdjacentJoins(from: normalizedContent, into: &tokens)
            self.tokenSet = tokens

            let totalContent = max(1, min(max(content.count, normalizedContent.count), 16))
            self.fuzzyPhrases = phraseSpans.compactMap { phrase, span in
                guard phrase.count >= 4 else { return nil }
                let coverage = min(1.0, Double(span) / Double(totalContent))
                let weight = 0.5 + 0.5 * coverage
                return FuzzyPhrase(text: phrase, chars: Array(phrase), spanWeight: weight)
            }
            self.fuzzyTokens = tokens.filter { $0.count >= 4 }.map(Array.init)
        }

        private static func insertShortAdjacentJoins(from tokens: [String], into set: inout Set<String>) {
            guard tokens.count >= 2 else { return }
            let limit = min(tokens.count - 1, 16)
            for idx in 0..<limit {
                if tokens[idx].count <= 2 || tokens[idx + 1].count <= 2 {
                    set.insert(tokens[idx] + tokens[idx + 1])
                }
            }
        }
    }

    private static let routerStopWords: Set<String> = [
        "a", "an", "and", "app", "application", "ask", "at", "bring", "can", "click", "close",
        "could", "focus", "for", "from", "go", "hey", "hide", "how", "in", "into", "is", "it",
        "just", "launch", "me", "my", "of", "on", "only", "open", "or", "please", "point",
        "press", "quit", "read", "run", "scroll", "send", "show", "start", "superdive",
        "switch", "tap", "tell", "that", "the", "then", "this", "to", "type", "up", "use",
        "what", "where", "window", "with", "would", "write", "you",
        // Estonian
        "aken", "ava", "ja", "keri", "kirjuta", "kliki", "klõpsa", "kuule", "kus", "käivita",
        "mulle", "ning", "palun", "rakendus", "saada", "seda", "see", "siis", "vajuta", "äpp",
    ]

    private static let ambiguousTwoLetterInitials: Set<String> = [
        "am", "an", "as", "at", "be", "by", "do", "go", "he", "hi", "if", "in", "is",
        "it", "me", "my", "no", "of", "ok", "on", "or", "so", "to", "up", "us", "we",
    ]

    private static let spokenDigitWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "null": "0", "üks": "1", "kaks": "2", "kolm": "3", "neli": "4",
        "viis": "5", "kuus": "6", "seitse": "7", "kaheksa": "8", "üheksa": "9", "kümme": "10",
    ]

    private static func scoreApp(_ app: String, against query: RouterAppQuery) -> Double {
        let baseName = spokenAppAlias(for: app) ?? app
        let baseTokens = alphanumericTokens(baseName)
        guard !baseTokens.isEmpty else { return 0 }
        let baseTokenSet = Set(baseTokens)
        let fullTokens = alphanumericTokens(app)
        let baseCompact = baseTokens.joined()
        let fullCompact = fullTokens.joined()

        var score = 0.0

        // 1. Exact base or full compact phrase match (e.g. "open T3 Code", "open T 3 code", "open one password").
        let exactBaseMatch: Bool
        if baseCompact.count == 1 {
            exactBaseMatch = query.contentTokens.contains(baseCompact)
        } else {
            exactBaseMatch = query.phrases.contains(baseCompact)
                || (baseCompact.count >= 3 && !routerStopWords.contains(baseCompact) && query.rawPhrases.contains(baseCompact))
        }
        let exactFullMatch = fullCompact.count >= 2 && (query.phrases.contains(fullCompact)
            || (fullCompact.count >= 3 && !routerStopWords.contains(fullCompact) && query.rawPhrases.contains(fullCompact)))
        if exactBaseMatch { score += 1000 }
        if exactFullMatch { score += exactBaseMatch ? 50 : 1050 }

        guard !query.tokenSet.isEmpty else { return score }

        // 2. Base-name compact prefix match (e.g. "open iTerm" -> "iTerm2", "open Final Cut" -> "Final Cut Pro").
        if baseCompact.count >= 3 {
            var bestPrefix = 0.0
            for phrase in query.phrases where phrase.count >= 3 && phrase != baseCompact {
                if baseCompact.hasPrefix(phrase) || phrase.hasPrefix(baseCompact) {
                    let ratio = Double(min(phrase.count, baseCompact.count)) / Double(max(phrase.count, baseCompact.count))
                    bestPrefix = max(bestPrefix, 400.0 * ratio)
                }
            }
            score += bestPrefix
        }

        // 3. Base & variant token overlap and token prefixes.
        var matchedBaseTokens = 0
        var prefixTokenScore = 0.0
        for appToken in baseTokens {
            if appToken.count >= 2, query.tokenSet.contains(appToken) {
                matchedBaseTokens += 1
            } else if appToken.count >= 4 {
                var best = 0.0
                for reqToken in query.tokenSet where reqToken.count >= 3 && appToken.hasPrefix(reqToken) {
                    best = max(best, 150.0 * Double(reqToken.count) / Double(appToken.count))
                }
                prefixTokenScore += best
            }
        }
        if matchedBaseTokens > 0 {
            let coverage = Double(matchedBaseTokens) / Double(baseTokens.count)
            score += 200.0 * coverage + 120.0 * Double(matchedBaseTokens)
        }
        score += prefixTokenScore

        if fullTokens.count > baseTokens.count {
            for extraToken in fullTokens[baseTokens.count...] where extraToken.count >= 2 && query.tokenSet.contains(extraToken) {
                score += 80
            }
        }

        // 4. Initials / acronym matches (e.g. "vsc" or "vs code" -> "Visual Studio Code").
        if baseTokens.count >= 2 {
            let initials = String(baseTokens.compactMap(\.first))
            if initials.count >= 3, query.tokenSet.contains(initials) {
                score += 350
            } else if initials.count == 2, !ambiguousTwoLetterInitials.contains(initials), query.tokenSet.contains(initials) {
                score += 180
            }
            if baseTokens.count >= 3 {
                for split in 2..<baseTokens.count {
                    let prefixInitials = String(baseTokens[..<split].compactMap(\.first))
                    guard prefixInitials.count >= 2, query.tokenSet.contains(prefixInitials) else { continue }
                    let tailMatches = baseTokens[split...].allSatisfy { $0.count >= 2 && query.tokenSet.contains($0) }
                    if tailMatches {
                        score += 450
                        break
                    }
                    if baseTokens[split...].contains(where: { $0.count >= 2 && query.tokenSet.contains($0) }) {
                        score += 250
                        break
                    }
                }
            }
        }

        // 5. Character n-gram & bounded edit-distance similarity for ASR mishearings (e.g. "tree code" -> "T3 Code").
        if baseCompact.count >= 4, !query.fuzzyPhrases.isEmpty {
            let baseChars = Array(baseCompact)
            var bestPhraseFuzzy = 0.0
            for phrase in query.fuzzyPhrases {
                // Skip single base tokens of multi-word apps so they don't overshadow full-phrase matches.
                if baseTokens.count >= 2 && baseTokenSet.contains(phrase.text) { continue }
                let phraseChars = phrase.chars
                let maxLen = max(phraseChars.count, baseChars.count)
                let minLen = min(phraseChars.count, baseChars.count)
                guard minLen * 2 >= maxLen else { continue }

                var rawFuzzy = 0.0
                let maxDist = Int(Double(maxLen) * 0.38)
                if maxDist > 0, let dist = boundedEditDistance(phraseChars, baseChars, maxDistance: maxDist) {
                    let sim = 1.0 - Double(dist) / Double(maxLen)
                    if sim >= 0.62 {
                        rawFuzzy = max(rawFuzzy, 350.0 * sim)
                    }
                }
                let tri = nGramDice(phraseChars, baseChars, n: 3)
                if tri >= 0.50 {
                    rawFuzzy = max(rawFuzzy, 220.0 * tri)
                }
                let bi = nGramDice(phraseChars, baseChars, n: 2)
                if bi >= 0.65 {
                    rawFuzzy = max(rawFuzzy, 180.0 * bi)
                }
                if rawFuzzy > 0 {
                    let initialBonus = phraseChars.first == baseChars.first ? 40.0 : 0.0
                    bestPhraseFuzzy = max(bestPhraseFuzzy, rawFuzzy * phrase.spanWeight + initialBonus)
                }
            }
            score += bestPhraseFuzzy
        }

        if baseTokens.count >= 2, !query.fuzzyTokens.isEmpty {
            for appToken in baseTokens where appToken.count >= 4 && !query.tokenSet.contains(appToken) {
                let appChars = Array(appToken)
                var bestTokenSim = 0.0
                for reqChars in query.fuzzyTokens {
                    let maxLen = max(reqChars.count, appChars.count)
                    let maxDist = Int(Double(maxLen) * 0.28)
                    if maxDist > 0, let dist = boundedEditDistance(reqChars, appChars, maxDistance: maxDist) {
                        let sim = 1.0 - Double(dist) / Double(maxLen)
                        if sim >= 0.72 {
                            bestTokenSim = max(bestTokenSim, 180.0 * sim)
                        }
                    }
                }
                score += bestTokenSim
            }
        }

        return score
    }

    private static func alphanumericTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func compactPhrases(from tokens: [String], maxSpan: Int = 4) -> [String: Int] {
        let count = min(tokens.count, 16)
        var phrases: [String: Int] = [:]
        for start in 0..<count {
            var joined = ""
            let end = min(count, start + maxSpan)
            for idx in start..<end {
                joined += tokens[idx]
                let span = idx - start + 1
                phrases[joined] = max(phrases[joined] ?? 0, span)
            }
        }
        return phrases
    }

    private static func boundedEditDistance(_ lhs: [Character], _ rhs: [Character], maxDistance: Int) -> Int? {
        guard maxDistance >= 0 else { return nil }
        let m = lhs.count
        let n = rhs.count
        if abs(m - n) > maxDistance { return nil }
        if m == 0 { return n }
        if n == 0 { return m }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            var rowMin = curr[0]
            let a = lhs[i - 1]
            for j in 1...n {
                let cost = a == rhs[j - 1] ? 0 : 1
                let value = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
                curr[j] = value
                if value < rowMin { rowMin = value }
            }
            if rowMin > maxDistance { return nil }
            swap(&prev, &curr)
        }
        return prev[n] <= maxDistance ? prev[n] : nil
    }

    private static func nGramDice(_ lhs: [Character], _ rhs: [Character], n: Int) -> Double {
        guard lhs.count >= n, rhs.count >= n else { return 0 }
        let lhsTotal = lhs.count - n + 1
        var lhsCounts: [String: Int] = [:]
        lhsCounts.reserveCapacity(lhsTotal)
        for i in 0..<lhsTotal {
            lhsCounts[String(lhs[i..<(i + n)]), default: 0] += 1
        }
        let rhsTotal = rhs.count - n + 1
        var overlap = 0
        for i in 0..<rhsTotal {
            let gram = String(rhs[i..<(i + n)])
            if let remaining = lhsCounts[gram], remaining > 0 {
                overlap += 1
                lhsCounts[gram] = remaining - 1
            }
        }
        return Double(2 * overlap) / Double(lhsTotal + rhsTotal)
    }

    // MARK: - Follow-up

    /// Classifies a potential read-only follow-up question in one text-only Jev request (no screenshot, no actions).
    /// Sensitive tasks are never sent to Jev and always return nil so the Brain handles them with a bare recap.
    public func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
        guard !recent.sensitive else { return nil }
        let (state, questions) = Self.followUpRequest(request, recent: recent)
        let reply = try await client.ask(state: state, questions: questions)
        try Self.requireAnswers(questions, in: reply)

        guard let routeAnswer = reply["route"], let label = routeAnswer.choice,
              let route = FollowUpRoute(rawValue: label) else {
            throw SuperdiveError.invalidOutput("Jev returned no known follow-up route")
        }
        var classification = FollowUpClassification(
            route: route,
            probability: routeAnswer.probabilities[label] ?? routeAnswer.confidence ?? 0,
            confidence: routeAnswer.confidence ?? 0,
            acts: reply["acts"]?.noul
        )
        if let forward = reply["fact"], let backward = reply["fact_reversed"],
           let factID = forward.choice, factID != Self.noneLabel, backward.choice == factID {
            classification.factID = factID
            classification.factProbability = min(forward.probabilities[factID] ?? forward.confidence ?? 0,
                                                 backward.probabilities[factID] ?? backward.confidence ?? 0)
        }
        classification.usage = reply.usage
        classification.latency = reply.latency
        return classification
    }

    static func followUpRequest(_ request: String, recent: RecentTaskRecord) -> (JevValue, [JevNamedQuestion]) {
        let facts = Self.followUpFacts(recent.facts)
        var recentFields: [JevField] = [
            JevField("request", .string(recent.request)),
            JevField("outcome", .string(recent.outcome)),
            JevField("seconds_ago", .number(Double(recent.secondsAgo))),
            JevField("app", .string(nonEmpty(recent.app) ?? "unknown")),
        ]
        if let window = nonEmpty(recent.window) {
            recentFields.append(JevField("window", .string(window)))
        }
        if let reply = nonEmpty(recent.reply) {
            recentFields.append(JevField("reply", .string(reply)))
        }
        recentFields.append(JevField("sent", .string(recent.sentLedgerSummary)))
        if !facts.isEmpty {
            recentFields.append(JevField("facts", .array(facts.map { fact in
                [
                    "id": .string(fact.id),
                    "did": .string(fact.did),
                    "what": .string(fact.what),
                    "value": .string(fact.value),
                ]
            })))
        }
        let state: JevValue = [
            "question": .string(request),
            "recent": .object(recentFields),
        ]
        return (state, followUpQuestions(facts: facts))
    }

    /// Ordered: route, acts, and (when facts exist) fact and fact_reversed.
    static func followUpQuestions(facts: [RecordedTaskFact]) -> [JevNamedQuestion] {
        var questions = [
            JevNamedQuestion("route", .choice(
                instructions: "`question` follows the last task in `recent`. Should the Brain handle it, or is `question` strictly a read-only question answered from `recent`?",
                options: followUpRouteOptions)),
            JevNamedQuestion("acts", .noul(
                instructions: "Does `question` ask the computer to do, edit, change, click, type, send or open anything?")),
        ]
        let validFacts = Self.followUpFacts(facts)
        if !validFacts.isEmpty {
            let instructions = "Which fact in `recent` answers `question`?"
            let options = [JevOption(noneLabel, "No fact in `recent` answers `question`")]
                + validFacts.map { JevOption($0.id, $0.optionDescription) }
            questions.append(JevNamedQuestion("fact", .choice(instructions: instructions, options: options)))
            questions.append(JevNamedQuestion("fact_reversed", .choice(instructions: instructions, options: options.reversed())))
        }
        return questions
    }

    /// `brain` first on purpose: Jev leans toward the first option, so any bias or uncertainty falls back to the Brain.
    static let followUpRouteOptions: [JevOption] = [
        JevOption("brain", "Asks to do, edit, change, send, re-send, click, type, undo or write anything, starts a new task, is ambiguous, or cannot be answered from `recent` alone"),
        JevOption("sent_status", "Strictly asks whether the last task sent, posted, published or submitted something, without asking to send or change anything"),
        JevOption("recall_detail", "Strictly asks to recall a recorded detail or outcome from `recent` (subject, recipient, typed text, control picked, app, reply, or whether it finished), without asking to do or change anything"),
    ]

    /// Valid, de-duplicated facts capped at 254 so `fact` fits within Jev's 255-option choice limit with `none`.
    static func followUpFacts(_ facts: [RecordedTaskFact]) -> [RecordedTaskFact] {
        var seen = Set<String>()
        var kept: [RecordedTaskFact] = []
        for fact in facts {
            let id = fact.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.lowercased() != noneLabel, seen.insert(id).inserted else { continue }
            var clean = fact
            clean.id = id
            kept.append(clean)
            if kept.count == maxApps { break }
        }
        return kept
    }

    // MARK: - Helpers

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func requireAnswers(_ questions: [JevNamedQuestion], in reply: JevResponse) throws {
        if let missing = questions.first(where: { reply[$0.name] == nil }) {
            throw SuperdiveError.invalidOutput("Jev did not answer \(missing.name)")
        }
    }
}
