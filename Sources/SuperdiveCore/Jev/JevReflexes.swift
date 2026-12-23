import Foundation

/// `Reflexes` over Jev: one request per verdict, pick, route or follow-up.
public struct JevReflexes: Reflexes {
    public let client: JevClient
    /// Judges whether a sentence was said to Superdive (`addressed`), which another Jev may be better at.
    let listener: JevClient

    public init(client: JevClient, listener: JevClient? = nil) {
        self.client = client
        self.listener = listener ?? client
    }

    // MARK: - Verdict

    public func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        let batch = Self.batchTargetSlots(ask)
        let nextTarget = Self.nonEmpty(ask.nextTarget)
        let questions = Self.verdictQuestions(ask, nextTarget: nextTarget, batchSlots: batch.unique)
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
        if nextTarget != nil {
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
                let prefix = "target_\(slot)"
                if case .box(let box, let confidence)? = reply[prefix] {
                    entry.box = box
                    entry.confidence = confidence
                }
                entry.visible = reply["\(prefix)_visible"]?.noul
                if let count = reply["\(prefix)_count"]?.choice { entry.count = TargetCount(rawValue: count) }
                entry.risk = reply["\(prefix)_risk"]?.noul
                return entry
            }
            verdict.targets = batch.mapping.map { $0.map { decoded[$0] } ?? TargetVerdict() }
        }
        if let screen = reply["screen"] {
            verdict.screen = screen.choice.flatMap(ScreenState.init(rawValue:))
            verdict.screenConfidence = screen.confidence
            if !screen.probabilities.isEmpty {
                verdict.screenProbabilities.reserveCapacity(screen.probabilities.count)
                for (label, probability) in screen.probabilities {
                    if let state = ScreenState(rawValue: label) { verdict.screenProbabilities[state] = probability }
                }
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
        var seen = [BatchSlotKey: Int](minimumCapacity: targets.count)
        var unique: [(target: String, risk: String?)] = []
        unique.reserveCapacity(targets.count)
        var mapping: [Int?] = []
        mapping.reserveCapacity(targets.count)
        let risks = ask.targetRisks
        for (index, raw) in targets.enumerated() {
            guard let target = nonEmpty(raw) else {
                mapping.append(nil)
                continue
            }
            let rawRisk: String? = if let risks, index < risks.count { risks[index] } else { nil }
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

    private static let riskInstructionPrefix =
        "Would doing this send a message or email, delete or overwrite data, spend money, or post something publicly: "
    private static let screenQuestion = JevNamedQuestion(
        "screen",
        .choice(instructions: "Which of these best describes the app in `screen` right now?", options: screenOptions)
    )

    /// Ordered: done, target*, next_target*, target_0..N*, screen, risk. Only for fields the ask sets.
    static func verdictQuestions(_ ask: ReflexAsk) -> [JevNamedQuestion] {
        verdictQuestions(ask, nextTarget: nonEmpty(ask.nextTarget), batchSlots: batchTargetSlots(ask).unique)
    }

    private static func verdictQuestions(
        _ ask: ReflexAsk,
        nextTarget: String?,
        batchSlots: [(target: String, risk: String?)]
    ) -> [JevNamedQuestion] {
        var questions: [JevNamedQuestion] = []
        let estimatedCount = 2 + (ask.target != nil ? 3 : 0) + (nextTarget != nil ? 5 : 0) + batchSlots.count * 4
        questions.reserveCapacity(estimatedCount)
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
        if let nextTarget {
            questions.append(JevNamedQuestion("next_target", .box(instructions: "\(nextTarget) in `screen`")))
            questions.append(JevNamedQuestion("next_target_visible", .noul(instructions: "Is \(nextTarget) visible in `screen`?")))
            if ask.nextCount {
                questions.append(JevNamedQuestion("next_target_count", .choice(
                    instructions: "How many things in `screen` match this description: \(nextTarget)?",
                    options: countOptions)))
            }
            if let nextRisk = nonEmpty(ask.nextRisk) {
                questions.append(JevNamedQuestion("next_risk", .noul(instructions: "\(riskInstructionPrefix)\(nextRisk)?")))
            }
            if let nextDone = nonEmpty(ask.nextDoneWhen) {
                questions.append(JevNamedQuestion("next_done", .noul(instructions: "Is this true in `screen`: \(nextDone)")))
            }
        }
        for (slot, entry) in batchSlots.enumerated() {
            let prefix = "target_\(slot)"
            questions.append(JevNamedQuestion(prefix, .box(instructions: "\(entry.target) in `screen`")))
            questions.append(JevNamedQuestion("\(prefix)_visible", .noul(instructions: "Is \(entry.target) visible in `screen`?")))
            if ask.count {
                questions.append(JevNamedQuestion("\(prefix)_count", .choice(
                    instructions: "How many things in `screen` match this description: \(entry.target)?",
                    options: countOptions)))
            }
            if let risk = entry.risk {
                questions.append(JevNamedQuestion("\(prefix)_risk", .noul(instructions: "\(riskInstructionPrefix)\(risk)?")))
            }
        }
        if ask.screen {
            questions.append(screenQuestion)
        }
        if let risk = nonEmpty(ask.risk) {
            questions.append(JevNamedQuestion("risk", .noul(instructions: "\(riskInstructionPrefix)\(risk)?")))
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

    private static let pickInstructions = "Which candidate is the one described in `target`?"
    private static let noLabelPlaceholder = "(no label)"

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
        var candidateFields: [JevField] = []
        candidateFields.reserveCapacity(candidates.count)
        var options: [JevOption] = []
        options.reserveCapacity(candidates.count)
        for (index, raw) in candidates.enumerated() {
            let trimmed = trimWhitespace(raw)
            let label = trimmed.isEmpty ? noLabelPlaceholder : trimmed
            let key = "c\(index)"
            candidateFields.append(JevField(key, .string(label)))
            options.append(JevOption(key, label))
        }
        let state: JevValue = [
            "target": .string(target),
            "candidates": .object(candidateFields),
        ]
        return (state, [JevNamedQuestion("candidate", .choice(instructions: pickInstructions, options: options))])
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
    static let routerMaxApps = 16

    private static let intentQuestion = JevNamedQuestion(
        "intent",
        .choice(instructions: "What does `request` ask the computer to do?", options: intentOptions)
    )
    private static let singleQuestion = JevNamedQuestion(
        "single",
        .noul(instructions: "Does `request` ask for exactly one action, with nothing else to do after it?")
    )
    private static let complexityQuestion = JevNamedQuestion(
        "complexity",
        .choice(instructions: "How complex is `request` for an assistant operating the computer?", options: complexityOptions)
    )
    private static let directionQuestion = JevNamedQuestion(
        "direction",
        .choice(instructions: "Which way does `request` ask to scroll?", options: directionOptions)
    )
    private static let keysQuestion = JevNamedQuestion(
        "keys",
        .choice(instructions: "Which key or keyboard shortcut does `request` ask to press?", options: keyOptions)
    )
    private static let routeQuestionsWithoutApps: [JevNamedQuestion] = [
        intentQuestion,
        singleQuestion,
        complexityQuestion,
        directionQuestion,
        keysQuestion,
    ]
    private static let noAppOption = JevOption(noneLabel, "The request does not name an app")
    private static let appQuestionInstructions = "Which app does `request` name?"

    /// Ordered: intent, single, complexity, app, app_reversed (only with apps), direction, keys.
    static func routeQuestions(apps: [String]) -> [JevNamedQuestion] {
        buildRouteQuestions(appOptions: Self.appOptions(apps))
    }

    /// Ordered: intent, single, complexity, app, app_reversed (only with apps), direction, keys.
    /// Shortlists catalogs larger than `routerMaxApps` using `request` so matching apps stay at the front
    /// followed by the leading running/user apps.
    static func routeQuestions(for request: String, apps: [String]) -> [JevNamedQuestion] {
        let shortlisted = Self.shortlistApps(for: request, apps: apps, limit: routerMaxApps)
        return buildRouteQuestions(appOptions: Self.buildAppOptions(fromCleanNames: shortlisted, loweredNames: nil))
    }

    private static func buildRouteQuestions(appOptions: [JevOption]) -> [JevNamedQuestion] {
        guard !appOptions.isEmpty else { return routeQuestionsWithoutApps }

        var forward: [JevOption] = []
        forward.reserveCapacity(appOptions.count + 1)
        forward.append(contentsOf: appOptions)
        forward.append(noAppOption)

        var backward: [JevOption] = []
        backward.reserveCapacity(forward.count)
        for option in forward.reversed() {
            backward.append(option)
        }

        return [
            intentQuestion,
            singleQuestion,
            complexityQuestion,
            JevNamedQuestion("app", .choice(instructions: appQuestionInstructions, options: forward)),
            JevNamedQuestion("app_reversed", .choice(instructions: appQuestionInstructions, options: backward)),
            directionQuestion,
            keysQuestion,
        ]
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
        let (names, loweredNames) = cleanAppNamesWithLowered(apps, limit: limit)
        return buildAppOptions(fromCleanNames: names, loweredNames: loweredNames)
    }

    private static func buildAppOptions(fromCleanNames names: [String], loweredNames: Set<String>?) -> [JevOption] {
        guard !names.isEmpty else { return [] }
        var options: [JevOption] = []
        options.reserveCapacity(names.count)
        var resolvedLowered = loweredNames
        for name in names {
            if name.utf8.last == 0x29, let alias = spokenAppAlias(forTrimmed: name) {
                let loweredSet: Set<String>
                if let existing = resolvedLowered {
                    loweredSet = existing
                } else {
                    var built = Set<String>(minimumCapacity: names.count)
                    for item in names { built.insert(lowercaseFast(item)) }
                    resolvedLowered = built
                    loweredSet = built
                }
                if !loweredSet.contains(lowercaseFast(alias)) {
                    options.append(JevOption(name, "\(name) (also called \(alias))"))
                    continue
                }
            }
            options.append(JevOption(name, name))
        }
        return options
    }

    /// Extracts the spoken base name when an app has a trailing parenthetical suffix, e.g. `"T3 Code (Nightly)"` -> `"T3 Code"`.
    static func spokenAppAlias(for appName: String) -> String? {
        spokenAppAlias(forTrimmed: trimWhitespace(appName))
    }

    private static func spokenAppAlias(forTrimmed trimmed: String) -> String? {
        guard trimmed.utf8.last == 0x29, let open = trimmed.lastIndex(of: "(") else { return nil }
        let insideStart = trimmed.index(after: open)
        let insideEnd = trimmed.index(before: trimmed.endIndex)
        guard insideStart < insideEnd else { return nil }
        let insideRaw = trimmed[insideStart..<insideEnd]
        guard !insideRaw.utf8.contains(0x28), !insideRaw.utf8.contains(0x29), hasNonWhitespace(insideRaw) else {
            return nil
        }
        let base = trimWhitespaceToString(trimmed[..<open])
        guard !base.isEmpty, !isNoneLabel(base) else { return nil }
        return base
    }

    /// Selects up to `limit` apps for a Router call. When the cleaned catalog already fits within `limit`,
    /// every app is kept in its original catalog order. When it exceeds `limit`, apps matching `request`
    /// (by exact/compact phrase, token overlap, initials, character n-grams or edit similarity) are ranked first,
    /// followed by the leading remaining catalog entries (running apps first).
    static func shortlistApps(for request: String, apps: [String], limit: Int = routerMaxApps) -> [String] {
        guard limit > 0 else { return [] }
        let deduped = cleanAppNamesWithLowered(apps, limit: Int.max).names
        guard deduped.count > limit else { return deduped }

        let query = RouterAppQuery(request: request)
        guard !query.isEmpty else { return Array(deduped.prefix(limit)) }

        var scored: [(index: Int, score: Double)] = []
        scored.reserveCapacity(16)
        var scratch = ScoreScratch()
        for (index, app) in deduped.enumerated() {
            let score = scoreApp(app, against: query, scratch: &scratch)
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
        if matchedCount <= 8 {
            for i in 0..<matchedCount {
                selected.append(deduped[scored[i].index])
            }
            if selected.count < limit {
                for (index, app) in deduped.enumerated() {
                    var alreadyPicked = false
                    for i in 0..<matchedCount where scored[i].index == index {
                        alreadyPicked = true
                        break
                    }
                    if !alreadyPicked {
                        selected.append(app)
                        if selected.count == limit { break }
                    }
                }
            }
        } else {
            var pickedIndices = Set<Int>(minimumCapacity: matchedCount)
            for i in 0..<matchedCount {
                let idx = scored[i].index
                selected.append(deduped[idx])
                pickedIndices.insert(idx)
            }
            if selected.count < limit {
                for (index, app) in deduped.enumerated() where !pickedIndices.contains(index) {
                    selected.append(app)
                    if selected.count == limit { break }
                }
            }
        }
        return selected
    }

    private static func cleanAppNamesWithLowered(_ apps: [String], limit: Int) -> (names: [String], lowered: Set<String>) {
        guard limit > 0, !apps.isEmpty else { return ([], []) }
        let capacity = min(apps.count, limit)
        var seen = Set<String>(minimumCapacity: capacity)
        var names: [String] = []
        names.reserveCapacity(capacity)
        for app in apps {
            let name = trimWhitespace(app)
            guard !name.isEmpty else { continue }
            let lowered = lowercaseFast(name)
            guard lowered != noneLabel, seen.insert(lowered).inserted else { continue }
            names.append(name)
            if names.count == limit { break }
        }
        return (names, seen)
    }

    private struct ScoreScratch {
        var dpPrev: [Int] = []
        var dpCurr: [Int] = []
        var baseScalars: [UInt32] = []
        var baseChars: [Character] = []
        var baseTrigrams: [UInt64] = []
        var baseBigrams: [UInt64] = []
        var appScalars: [UInt32] = []
        var appChars: [Character] = []
    }

    private struct RouterAppQuery {
        struct PrefixEntry {
            let text: String
            let count: Int
            let firstByte: UInt8
        }

        struct FuzzyPhrase {
            let text: String
            let charCount: Int
            let spanWeight: Double
            let isSingleScalar: Bool
            let scalars: [UInt32]
            let sortedTrigrams: [UInt64]
            let sortedBigrams: [UInt64]

            init(text: String, charCount: Int, spanWeight: Double) {
                self.text = text
                self.charCount = charCount
                self.spanWeight = spanWeight
                var scalars: [UInt32] = []
                var unusedChars: [Character] = []
                let single = JevReflexes.fillScalarsOrChars(
                    text, charCount: charCount, scalars: &scalars, chars: &unusedChars
                )
                self.isSingleScalar = single
                self.scalars = scalars
                if single {
                    var tri: [UInt64] = []
                    var bi: [UInt64] = []
                    JevReflexes.fillSortedTrigrams(from: scalars, into: &tri)
                    JevReflexes.fillSortedBigrams(from: scalars, into: &bi)
                    self.sortedTrigrams = tri
                    self.sortedBigrams = bi
                } else {
                    self.sortedTrigrams = []
                    self.sortedBigrams = []
                }
            }
        }

        struct FuzzyToken {
            let text: String
            let charCount: Int
            let isSingleScalar: Bool
            let scalars: [UInt32]

            init(text: String, charCount: Int) {
                self.text = text
                self.charCount = charCount
                var scalars: [UInt32] = []
                var unusedChars: [Character] = []
                self.isSingleScalar = JevReflexes.fillScalarsOrChars(
                    text, charCount: charCount, scalars: &scalars, chars: &unusedChars
                )
                self.scalars = scalars
            }
        }

        let isEmpty: Bool
        let rawPhrases: Set<String>
        let singleCharContentTokens: Set<String>
        let tokenSet: Set<String>
        let tokenLengthMask: UInt64
        let hasLongToken: Bool
        let phrases: Set<String>
        let prefixPhrases: [PrefixEntry]
        let prefixTokens: [PrefixEntry]
        let fuzzyPhrases: [FuzzyPhrase]
        let minFuzzyPhraseLen: Int
        let maxFuzzyPhraseLen: Int
        let fuzzyTokens: [FuzzyToken]
        let minFuzzyTokenLen: Int
        let maxFuzzyTokenLen: Int

        init(request: String) {
            let raw = JevReflexes.alphanumericTokens(request)
            if raw.isEmpty {
                self.isEmpty = true
                self.rawPhrases = []
                self.singleCharContentTokens = []
                self.tokenSet = []
                self.tokenLengthMask = 0
                self.hasLongToken = false
                self.phrases = []
                self.prefixPhrases = []
                self.prefixTokens = []
                self.fuzzyPhrases = []
                self.minFuzzyPhraseLen = 0
                self.maxFuzzyPhraseLen = 0
                self.fuzzyTokens = []
                self.minFuzzyTokenLen = 0
                self.maxFuzzyTokenLen = 0
                return
            }
            self.isEmpty = false
            self.rawPhrases = JevReflexes.rawMatchPhraseSet(from: raw)

            var content: [String] = []
            content.reserveCapacity(raw.count)
            var hadSpokenDigit = false
            for token in raw {
                if !hadSpokenDigit, JevReflexes.spokenDigitWords[token] != nil {
                    hadSpokenDigit = true
                }
                if !JevReflexes.routerStopWords.contains(token) {
                    content.append(token)
                }
            }

            var singleChars = Set<String>()
            for token in content where JevReflexes.alnumCharCount(token) == 1 {
                singleChars.insert(token)
            }
            self.singleCharContentTokens = singleChars

            var phraseSpans = JevReflexes.compactPhrases(from: content)
            var tokens = Set<String>(minimumCapacity: content.count * 2)
            for token in content { tokens.insert(token) }
            Self.insertShortAdjacentJoins(from: content, into: &tokens)

            var normalizedCount = content.count
            if hadSpokenDigit {
                var normalizedContent: [String] = []
                normalizedContent.reserveCapacity(raw.count)
                for token in raw {
                    let normalized = JevReflexes.spokenDigitWords[token] ?? token
                    if !JevReflexes.routerStopWords.contains(normalized) {
                        normalizedContent.append(normalized)
                    }
                }
                normalizedCount = normalizedContent.count
                for (phrase, span) in JevReflexes.compactPhrases(from: normalizedContent) {
                    phraseSpans[phrase] = max(phraseSpans[phrase] ?? 0, span)
                }
                for token in normalizedContent { tokens.insert(token) }
                Self.insertShortAdjacentJoins(from: normalizedContent, into: &tokens)
            }

            var phraseSet = Set<String>(minimumCapacity: phraseSpans.count)
            var builtPrefixPhrases: [PrefixEntry] = []
            builtPrefixPhrases.reserveCapacity(phraseSpans.count)
            var builtFuzzyPhrases: [FuzzyPhrase] = []
            builtFuzzyPhrases.reserveCapacity(phraseSpans.count)
            var minPhraseLen = Int.max
            var maxPhraseLen = 0
            let totalContent = max(1, min(max(content.count, normalizedCount), 16))
            for (phrase, span) in phraseSpans {
                phraseSet.insert(phrase)
                let len = JevReflexes.alnumCharCount(phrase)
                if len >= 3 {
                    builtPrefixPhrases.append(PrefixEntry(text: phrase, count: len, firstByte: phrase.utf8.first ?? 0))
                }
                if len >= 4 {
                    let coverage = min(1.0, Double(span) / Double(totalContent))
                    let weight = 0.5 + 0.5 * coverage
                    builtFuzzyPhrases.append(FuzzyPhrase(text: phrase, charCount: len, spanWeight: weight))
                    if len < minPhraseLen { minPhraseLen = len }
                    if len > maxPhraseLen { maxPhraseLen = len }
                }
            }
            self.phrases = phraseSet
            self.prefixPhrases = builtPrefixPhrases
            self.fuzzyPhrases = builtFuzzyPhrases
            self.minFuzzyPhraseLen = builtFuzzyPhrases.isEmpty ? 0 : minPhraseLen
            self.maxFuzzyPhraseLen = maxPhraseLen

            self.tokenSet = tokens
            var mask: UInt64 = 0
            var hasLong = false
            var builtPrefixTokens: [PrefixEntry] = []
            builtPrefixTokens.reserveCapacity(tokens.count)
            var builtFuzzyTokens: [FuzzyToken] = []
            builtFuzzyTokens.reserveCapacity(tokens.count)
            var minTokenLen = Int.max
            var maxTokenLen = 0
            for token in tokens {
                let len = JevReflexes.alnumCharCount(token)
                if len < 64 {
                    mask |= (UInt64(1) &<< len)
                } else {
                    hasLong = true
                }
                if len >= 3 {
                    builtPrefixTokens.append(PrefixEntry(text: token, count: len, firstByte: token.utf8.first ?? 0))
                }
                if len >= 4 {
                    builtFuzzyTokens.append(FuzzyToken(text: token, charCount: len))
                    if len < minTokenLen { minTokenLen = len }
                    if len > maxTokenLen { maxTokenLen = len }
                }
            }
            self.tokenLengthMask = mask
            self.hasLongToken = hasLong
            self.prefixTokens = builtPrefixTokens
            self.fuzzyTokens = builtFuzzyTokens
            self.minFuzzyTokenLen = builtFuzzyTokens.isEmpty ? 0 : minTokenLen
            self.maxFuzzyTokenLen = maxTokenLen
        }

        @inline(__always)
        func hasToken(ofLength length: Int) -> Bool {
            length < 64 ? (tokenLengthMask & (UInt64(1) &<< length)) != 0 : hasLongToken
        }

        private static func insertShortAdjacentJoins(from tokens: [String], into set: inout Set<String>) {
            guard tokens.count >= 2 else { return }
            let limit = min(tokens.count - 1, 16)
            for idx in 0..<limit {
                if JevReflexes.alnumCharCount(tokens[idx]) <= 2 || JevReflexes.alnumCharCount(tokens[idx + 1]) <= 2 {
                    set.insert(tokens[idx] + tokens[idx + 1])
                }
            }
        }
    }

    private static let alphanumericSet = CharacterSet.alphanumerics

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

    private static func scoreApp(_ app: String, against query: RouterAppQuery, scratch: inout ScoreScratch) -> Double {
        let alias = spokenAppAlias(forTrimmed: app)
        let baseName = alias ?? app
        let baseTokens = alphanumericTokens(baseName)
        guard !baseTokens.isEmpty else { return 0 }
        let baseCompact = baseTokens.count == 1 ? baseTokens[0] : baseTokens.joined()
        let baseCount = alnumCharCount(baseCompact)
        let fullTokens: [String]
        let fullCompact: String
        let fullCount: Int
        if alias != nil {
            fullTokens = alphanumericTokens(app)
            fullCompact = fullTokens.count == 1 ? fullTokens[0] : fullTokens.joined()
            fullCount = alnumCharCount(fullCompact)
        } else {
            fullTokens = baseTokens
            fullCompact = baseCompact
            fullCount = baseCount
        }

        var score = 0.0

        // 1. Exact base or full compact phrase match (e.g. "open T3 Code", "open T 3 code", "open one password").
        let exactBaseMatch: Bool
        if baseCount == 1 {
            exactBaseMatch = !query.singleCharContentTokens.isEmpty && query.singleCharContentTokens.contains(baseCompact)
        } else {
            exactBaseMatch = query.phrases.contains(baseCompact)
                || (baseCount >= 3 && query.rawPhrases.contains(baseCompact))
        }
        let exactFullMatch: Bool
        if alias == nil {
            exactFullMatch = baseCount >= 2 && exactBaseMatch
        } else {
            exactFullMatch = fullCount >= 2 && (query.phrases.contains(fullCompact)
                || (fullCount >= 3 && query.rawPhrases.contains(fullCompact)))
        }
        if exactBaseMatch { score += 1000 }
        if exactFullMatch { score += exactBaseMatch ? 50 : 1050 }

        guard !query.tokenSet.isEmpty else { return score }

        // 2. Base-name compact prefix match (e.g. "open iTerm" -> "iTerm2", "open Final Cut" -> "Final Cut Pro").
        if baseCount >= 3, !query.prefixPhrases.isEmpty {
            let baseFirstByte = baseCompact.utf8.first ?? 0
            var bestPrefix = 0.0
            for phrase in query.prefixPhrases {
                if baseFirstByte < 0x80 && phrase.firstByte < 0x80 && baseFirstByte != phrase.firstByte {
                    continue
                }
                if phrase.count < baseCount {
                    if baseCompact.hasPrefix(phrase.text) {
                        bestPrefix = max(bestPrefix, 400.0 * Double(phrase.count) / Double(baseCount))
                    }
                } else if phrase.count > baseCount {
                    if phrase.text.hasPrefix(baseCompact) {
                        bestPrefix = max(bestPrefix, 400.0 * Double(baseCount) / Double(phrase.count))
                    }
                }
            }
            score += bestPrefix
        }

        // 3. Base & variant token overlap and token prefixes.
        var matchedBaseTokens = 0
        var prefixTokenScore = 0.0
        for appToken in baseTokens {
            let tokenLen = alnumCharCount(appToken)
            if tokenLen >= 2, query.tokenSet.contains(appToken) {
                matchedBaseTokens += 1
            } else if tokenLen >= 4, !query.prefixTokens.isEmpty {
                let appFirstByte = appToken.utf8.first ?? 0
                var best = 0.0
                for reqToken in query.prefixTokens {
                    if reqToken.count >= tokenLen { continue }
                    if appFirstByte < 0x80 && reqToken.firstByte < 0x80 && appFirstByte != reqToken.firstByte {
                        continue
                    }
                    if appToken.hasPrefix(reqToken.text) {
                        best = max(best, 150.0 * Double(reqToken.count) / Double(tokenLen))
                    }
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
            for extraToken in fullTokens[baseTokens.count...] where alnumCharCount(extraToken) >= 2 && query.tokenSet.contains(extraToken) {
                score += 80
            }
        }

        // 4. Initials / acronym matches (e.g. "vsc" or "vs code" -> "Visual Studio Code").
        if baseTokens.count >= 2 {
            var mayMatchInitials = query.hasToken(ofLength: baseTokens.count)
            if !mayMatchInitials && baseTokens.count >= 3 {
                for split in 2..<baseTokens.count where query.hasToken(ofLength: split) {
                    mayMatchInitials = true
                    break
                }
            }
            if mayMatchInitials {
                var initials = ""
                initials.reserveCapacity(baseTokens.count)
                for token in baseTokens {
                    if let first = token.first { initials.append(first) }
                }
                if query.hasToken(ofLength: baseTokens.count) {
                    if baseTokens.count >= 3, query.tokenSet.contains(initials) {
                        score += 350
                    } else if baseTokens.count == 2, !ambiguousTwoLetterInitials.contains(initials), query.tokenSet.contains(initials) {
                        score += 180
                    }
                }
                if baseTokens.count >= 3 {
                    for split in 2..<baseTokens.count where query.hasToken(ofLength: split) {
                        let prefixInitials = String(initials.prefix(split))
                        guard query.tokenSet.contains(prefixInitials) else { continue }
                        var allMatched = true
                        var anyMatched = false
                        for tailToken in baseTokens[split...] {
                            if alnumCharCount(tailToken) >= 2 && query.tokenSet.contains(tailToken) {
                                anyMatched = true
                            } else {
                                allMatched = false
                            }
                        }
                        if allMatched {
                            score += 450
                            break
                        }
                        if anyMatched {
                            score += 250
                            break
                        }
                    }
                }
            }
        }

        // 5. Character n-gram & bounded edit-distance similarity for ASR mishearings (e.g. "tree code" -> "T3 Code").
        if baseCount >= 4, !query.fuzzyPhrases.isEmpty,
           baseCount <= query.maxFuzzyPhraseLen * 2,
           baseCount * 2 >= query.minFuzzyPhraseLen {
            var basePrepared = false
            var baseIsSingleScalar = false
            var baseTrigramsReady = false
            var baseBigramsReady = false
            var baseFirstScalar: UInt32 = 0
            var bestPhraseFuzzy = 0.0

            for phrase in query.fuzzyPhrases {
                // Skip single base tokens of multi-word apps so they don't overshadow full-phrase matches.
                if baseTokens.count >= 2 && baseTokens.contains(phrase.text) { continue }
                let phraseCount = phrase.charCount
                let maxLen = max(phraseCount, baseCount)
                let minLen = min(phraseCount, baseCount)
                guard minLen * 2 >= maxLen else { continue }

                if !basePrepared {
                    basePrepared = true
                    baseIsSingleScalar = fillScalarsOrChars(
                        baseCompact, charCount: baseCount,
                        scalars: &scratch.baseScalars, chars: &scratch.baseChars
                    )
                    baseFirstScalar = baseIsSingleScalar ? (scratch.baseScalars.first ?? 0) : 0
                }

                var rawFuzzy = 0.0
                let maxDist = Int(Double(maxLen) * 0.38)
                if baseIsSingleScalar && phrase.isSingleScalar {
                    if maxDist > 0, let dist = boundedEditDistance(
                        phrase.scalars, scratch.baseScalars, maxDistance: maxDist,
                        prev: &scratch.dpPrev, curr: &scratch.dpCurr
                    ) {
                        let sim = 1.0 - Double(dist) / Double(maxLen)
                        if sim >= 0.62 {
                            rawFuzzy = max(rawFuzzy, 350.0 * sim)
                        }
                    }
                    if rawFuzzy < 220.0 {
                        let lhsTotal = phrase.sortedTrigrams.count
                        let rhsTotal = baseCount - 2
                        if lhsTotal > 0, rhsTotal > 0 {
                            let maxTri = Double(2 * min(lhsTotal, rhsTotal)) / Double(lhsTotal + rhsTotal)
                            if maxTri >= 0.50, 220.0 * maxTri > rawFuzzy {
                                if !baseTrigramsReady {
                                    baseTrigramsReady = true
                                    fillSortedTrigrams(from: scratch.baseScalars, into: &scratch.baseTrigrams)
                                }
                                let tri = sortedNGramDice(phrase.sortedTrigrams, scratch.baseTrigrams)
                                if tri >= 0.50 {
                                    rawFuzzy = max(rawFuzzy, 220.0 * tri)
                                }
                            }
                        }
                    }
                    if rawFuzzy < 180.0 {
                        let lhsTotal = phrase.sortedBigrams.count
                        let rhsTotal = baseCount - 1
                        if lhsTotal > 0, rhsTotal > 0 {
                            let maxBi = Double(2 * min(lhsTotal, rhsTotal)) / Double(lhsTotal + rhsTotal)
                            if maxBi >= 0.65, 180.0 * maxBi > rawFuzzy {
                                if !baseBigramsReady {
                                    baseBigramsReady = true
                                    fillSortedBigrams(from: scratch.baseScalars, into: &scratch.baseBigrams)
                                }
                                let bi = sortedNGramDice(phrase.sortedBigrams, scratch.baseBigrams)
                                if bi >= 0.65 {
                                    rawFuzzy = max(rawFuzzy, 180.0 * bi)
                                }
                            }
                        }
                    }
                    if rawFuzzy > 0 {
                        let initialBonus = phrase.scalars.first == baseFirstScalar ? 40.0 : 0.0
                        bestPhraseFuzzy = max(bestPhraseFuzzy, rawFuzzy * phrase.spanWeight + initialBonus)
                    }
                } else {
                    if baseIsSingleScalar {
                        scratch.baseChars.removeAll(keepingCapacity: true)
                        scratch.baseChars.append(contentsOf: baseCompact)
                    }
                    let phraseChars = Array(phrase.text)
                    if maxDist > 0, let dist = boundedEditDistance(
                        phraseChars, scratch.baseChars, maxDistance: maxDist,
                        prev: &scratch.dpPrev, curr: &scratch.dpCurr
                    ) {
                        let sim = 1.0 - Double(dist) / Double(maxLen)
                        if sim >= 0.62 {
                            rawFuzzy = max(rawFuzzy, 350.0 * sim)
                        }
                    }
                    if rawFuzzy < 220.0 {
                        let tri = nGramDice(phraseChars, scratch.baseChars, n: 3)
                        if tri >= 0.50 {
                            rawFuzzy = max(rawFuzzy, 220.0 * tri)
                        }
                    }
                    if rawFuzzy < 180.0 {
                        let bi = nGramDice(phraseChars, scratch.baseChars, n: 2)
                        if bi >= 0.65 {
                            rawFuzzy = max(rawFuzzy, 180.0 * bi)
                        }
                    }
                    if rawFuzzy > 0 {
                        let initialBonus = phraseChars.first == scratch.baseChars.first ? 40.0 : 0.0
                        bestPhraseFuzzy = max(bestPhraseFuzzy, rawFuzzy * phrase.spanWeight + initialBonus)
                    }
                }
            }
            score += bestPhraseFuzzy
        }

        if baseTokens.count >= 2, !query.fuzzyTokens.isEmpty {
            for appToken in baseTokens {
                let appCount = alnumCharCount(appToken)
                guard appCount >= 4, !query.tokenSet.contains(appToken) else { continue }
                if appCount > query.maxFuzzyTokenLen && (appCount - query.maxFuzzyTokenLen) > Int(Double(appCount) * 0.28) {
                    continue
                }
                if appCount < query.minFuzzyTokenLen && (query.minFuzzyTokenLen - appCount) > Int(Double(query.minFuzzyTokenLen) * 0.28) {
                    continue
                }
                var appPrepared = false
                var appIsSingleScalar = false
                var bestTokenSim = 0.0
                for reqToken in query.fuzzyTokens {
                    let maxLen = max(reqToken.charCount, appCount)
                    let maxDist = Int(Double(maxLen) * 0.28)
                    guard maxDist > 0, abs(reqToken.charCount - appCount) <= maxDist else { continue }
                    if bestTokenSim > 0 {
                        let maxPossibleSim = 1.0 - Double(abs(reqToken.charCount - appCount)) / Double(maxLen)
                        if 180.0 * maxPossibleSim <= bestTokenSim { continue }
                    }
                    if !appPrepared {
                        appPrepared = true
                        appIsSingleScalar = fillScalarsOrChars(
                            appToken, charCount: appCount,
                            scalars: &scratch.appScalars, chars: &scratch.appChars
                        )
                    }
                    let dist: Int?
                    if appIsSingleScalar && reqToken.isSingleScalar {
                        dist = boundedEditDistance(
                            reqToken.scalars, scratch.appScalars, maxDistance: maxDist,
                            prev: &scratch.dpPrev, curr: &scratch.dpCurr
                        )
                    } else {
                        if appIsSingleScalar {
                            scratch.appChars.removeAll(keepingCapacity: true)
                            scratch.appChars.append(contentsOf: appToken)
                        }
                        dist = boundedEditDistance(
                            Array(reqToken.text), scratch.appChars, maxDistance: maxDist,
                            prev: &scratch.dpPrev, curr: &scratch.dpCurr
                        )
                    }
                    if let dist {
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
        if let fastResult = text.utf8.withContiguousStorageIfAvailable({ bytes -> [String]? in
            let count = bytes.count
            guard let base = bytes.baseAddress, count > 0 else { return [] }
            var tokens: [String] = []
            var start = -1
            for i in 0..<count {
                let b = base[i]
                if b >= 0x80 {
                    return nil
                }
                let isAlnum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                if isAlnum {
                    if start < 0 { start = i }
                } else if start >= 0 {
                    tokens.append(lowercaseASCII(base: base + start, count: i - start))
                    start = -1
                }
            }
            if start >= 0 {
                tokens.append(lowercaseASCII(base: base + start, count: count - start))
            }
            return tokens
        }), let tokens = fastResult {
            return tokens
        }
        return unicodeAlphanumericTokens(text)
    }

    private static func unicodeAlphanumericTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars {
            let value = scalar.value
            let isAlnum: Bool
            if value < 0x80 {
                isAlnum = (value >= 0x30 && value <= 0x39) || (value >= 0x61 && value <= 0x7A) || (value >= 0x41 && value <= 0x5A)
            } else {
                isAlnum = alphanumericSet.contains(scalar)
            }
            if isAlnum {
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
        guard count > 0 else { return [:] }
        var phrases = [String: Int](minimumCapacity: count * maxSpan)
        for start in 0..<count {
            var joined = tokens[start]
            phrases[joined] = max(phrases[joined] ?? 0, 1)
            let end = min(count, start + maxSpan)
            if start + 1 < end {
                for idx in (start + 1)..<end {
                    joined += tokens[idx]
                    let span = idx - start + 1
                    phrases[joined] = max(phrases[joined] ?? 0, span)
                }
            }
        }
        return phrases
    }

    private static func rawMatchPhraseSet(from tokens: [String], maxSpan: Int = 4) -> Set<String> {
        let count = min(tokens.count, 16)
        guard count > 0 else { return [] }
        var phrases = Set<String>(minimumCapacity: count * maxSpan)
        for start in 0..<count {
            var joined = tokens[start]
            if joined.utf8.count >= 3, alnumCharCount(joined) >= 3, !routerStopWords.contains(joined) {
                phrases.insert(joined)
            }
            let end = min(count, start + maxSpan)
            if start + 1 < end {
                for idx in (start + 1)..<end {
                    joined += tokens[idx]
                    if joined.utf8.count >= 3, alnumCharCount(joined) >= 3, !routerStopWords.contains(joined) {
                        phrases.insert(joined)
                    }
                }
            }
        }
        return phrases
    }

    private static func fillScalarsOrChars(
        _ text: String,
        charCount: Int,
        scalars: inout [UInt32],
        chars: inout [Character]
    ) -> Bool {
        if text.utf8.count == charCount {
            scalars.removeAll(keepingCapacity: true)
            scalars.reserveCapacity(charCount)
            for byte in text.utf8 {
                scalars.append(UInt32(byte))
            }
            return true
        }
        if text.unicodeScalars.count == charCount {
            scalars.removeAll(keepingCapacity: true)
            scalars.reserveCapacity(charCount)
            for scalar in text.unicodeScalars {
                scalars.append(scalar.value)
            }
            return true
        }
        chars.removeAll(keepingCapacity: true)
        chars.append(contentsOf: text)
        return false
    }

    private static func fillSortedTrigrams(from scalars: [UInt32], into out: inout [UInt64]) {
        out.removeAll(keepingCapacity: true)
        let count = scalars.count - 2
        guard count > 0 else { return }
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append((UInt64(scalars[i]) << 42) | (UInt64(scalars[i + 1]) << 21) | UInt64(scalars[i + 2]))
        }
        out.sort()
    }

    private static func fillSortedBigrams(from scalars: [UInt32], into out: inout [UInt64]) {
        out.removeAll(keepingCapacity: true)
        let count = scalars.count - 1
        guard count > 0 else { return }
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append((UInt64(scalars[i]) << 21) | UInt64(scalars[i + 1]))
        }
        out.sort()
    }

    private static func sortedNGramDice(_ lhs: [UInt64], _ rhs: [UInt64]) -> Double {
        let lhsTotal = lhs.count
        let rhsTotal = rhs.count
        guard lhsTotal > 0, rhsTotal > 0 else { return 0 }
        var i = 0
        var j = 0
        var overlap = 0
        while i < lhsTotal && j < rhsTotal {
            let a = lhs[i]
            let b = rhs[j]
            if a == b {
                overlap += 1
                i += 1
                j += 1
            } else if a < b {
                i += 1
            } else {
                j += 1
            }
        }
        return Double(2 * overlap) / Double(lhsTotal + rhsTotal)
    }

    private static func boundedEditDistance<T: Equatable>(
        _ lhs: [T],
        _ rhs: [T],
        maxDistance: Int,
        prev: inout [Int],
        curr: inout [Int]
    ) -> Int? {
        guard maxDistance >= 0 else { return nil }
        let m = lhs.count
        let n = rhs.count
        if abs(m - n) > maxDistance { return nil }
        if m == 0 { return n }
        if n == 0 { return m }
        if maxDistance == 0 { return lhs == rhs ? 0 : nil }

        let needed = n + 1
        if prev.count < needed {
            prev = Array(repeating: 0, count: needed)
            curr = Array(repeating: 0, count: needed)
        }
        let inf = maxDistance + 1
        let initEnd = min(n, maxDistance)
        for j in 0...initEnd {
            prev[j] = j
        }
        for i in 1...m {
            let jStart = max(1, i - maxDistance)
            let jEnd = min(n, i + maxDistance)
            var rowMin: Int
            if jStart == 1 {
                curr[0] = i
                rowMin = i
            } else {
                curr[jStart - 1] = inf
                rowMin = inf
            }
            if i + maxDistance <= n {
                prev[i + maxDistance] = inf
            }
            let a = lhs[i - 1]
            for j in jStart...jEnd {
                let cost = a == rhs[j - 1] ? 0 : 1
                let value = min(min(prev[j] + 1, curr[j - 1] + 1), prev[j - 1] + cost)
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

    private static let followUpRouteQuestion = JevNamedQuestion(
        "route",
        .choice(
            instructions: "`question` follows the last task in `recent`. Should the Brain handle it, or is `question` strictly a read-only question answered from `recent`?",
            options: followUpRouteOptions
        )
    )
    private static let followUpActsQuestion = JevNamedQuestion(
        "acts",
        .noul(instructions: "Does `question` ask the computer to do, edit, change, click, type, send or open anything?")
    )
    private static let followUpBaseQuestions: [JevNamedQuestion] = [followUpRouteQuestion, followUpActsQuestion]
    private static let noFactOption = JevOption(noneLabel, "No fact in `recent` answers `question`")
    private static let factQuestionInstructions = "Which fact in `recent` answers `question`?"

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
        var recentFields: [JevField] = []
        recentFields.reserveCapacity(8)
        recentFields.append(JevField("request", .string(recent.request)))
        recentFields.append(JevField("outcome", .string(recent.outcome)))
        recentFields.append(JevField("seconds_ago", .number(Double(recent.secondsAgo))))
        recentFields.append(JevField("app", .string(nonEmpty(recent.app) ?? "unknown")))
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
        return (state, followUpQuestions(validFacts: facts))
    }

    /// Ordered: route, acts, and (when facts exist) fact and fact_reversed.
    static func followUpQuestions(facts: [RecordedTaskFact]) -> [JevNamedQuestion] {
        followUpQuestions(validFacts: Self.followUpFacts(facts))
    }

    private static func followUpQuestions(validFacts: [RecordedTaskFact]) -> [JevNamedQuestion] {
        guard !validFacts.isEmpty else { return followUpBaseQuestions }
        var forward: [JevOption] = []
        forward.reserveCapacity(validFacts.count + 1)
        forward.append(noFactOption)
        for fact in validFacts {
            forward.append(JevOption(fact.id, fact.optionDescription))
        }
        var backward: [JevOption] = []
        backward.reserveCapacity(forward.count)
        for option in forward.reversed() {
            backward.append(option)
        }
        return [
            followUpRouteQuestion,
            followUpActsQuestion,
            JevNamedQuestion("fact", .choice(instructions: factQuestionInstructions, options: forward)),
            JevNamedQuestion("fact_reversed", .choice(instructions: factQuestionInstructions, options: backward)),
        ]
    }

    /// `brain` first on purpose: Jev leans toward the first option, so any bias or uncertainty falls back to the Brain.
    static let followUpRouteOptions: [JevOption] = [
        JevOption("brain", "Asks to do, edit, change, send, re-send, click, type, undo or write anything, starts a new task, is ambiguous, or cannot be answered from `recent` alone"),
        JevOption("sent_status", "Strictly asks whether the last task sent, posted, published or submitted something, without asking to send or change anything"),
        JevOption("recall_detail", "Strictly asks to recall a recorded detail or outcome from `recent` (subject, recipient, typed text, control picked, app, reply, or whether it finished), without asking to do or change anything"),
    ]

    /// Valid, de-duplicated facts capped at 254 so `fact` fits within Jev's 255-option choice limit with `none`.
    static func followUpFacts(_ facts: [RecordedTaskFact]) -> [RecordedTaskFact] {
        guard !facts.isEmpty else { return [] }
        let capacity = min(facts.count, maxApps)
        var seen = Set<String>(minimumCapacity: capacity)
        var kept: [RecordedTaskFact] = []
        kept.reserveCapacity(capacity)
        for fact in facts {
            let id = trimWhitespace(fact.id)
            guard !id.isEmpty, !isNoneLabel(id), seen.insert(id).inserted else { continue }
            var clean = fact
            clean.id = id
            kept.append(clean)
            if kept.count == maxApps { break }
        }
        return kept
    }

    // MARK: - Helpers

    @inline(__always)
    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = trimWhitespace(text)
        return trimmed.isEmpty ? nil : trimmed
    }

    @inline(__always)
    private static func trimWhitespace(_ text: String) -> String {
        let utf8 = text.utf8
        guard let first = utf8.first, let last = utf8.last else { return text }
        if first > 0x20 && first < 0x7F && last > 0x20 && last < 0x7F {
            return text
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @inline(__always)
    private static func trimWhitespaceToString(_ sub: Substring) -> String {
        let utf8 = sub.utf8
        guard let first = utf8.first, let last = utf8.last else { return "" }
        if first > 0x20 && first < 0x7F && last > 0x20 && last < 0x7F {
            return String(sub)
        }
        var start = sub.startIndex
        var end = sub.endIndex
        while start < end {
            let b = sub.utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                start = sub.utf8.index(after: start)
            } else if b > 0x20 && b < 0x7F {
                break
            } else {
                return sub.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        while end > start {
            let prev = sub.utf8.index(before: end)
            let b = sub.utf8[prev]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                end = prev
            } else if b > 0x20 && b < 0x7F {
                break
            } else {
                return sub.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return String(sub[start..<end])
    }

    @inline(__always)
    private static func hasNonWhitespace(_ sub: Substring) -> Bool {
        for b in sub.utf8 {
            if b > 0x20 && b < 0x7F { return true }
            if b >= 0x80 || (b != 0x20 && b != 0x09 && b != 0x0A && b != 0x0D) {
                return !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        return false
    }

    @inline(__always)
    private static func lowercaseASCII(base: UnsafePointer<UInt8>, count: Int) -> String {
        String(unsafeUninitializedCapacity: count) { buffer in
            let dst = buffer.baseAddress!
            for i in 0..<count {
                let b = base[i]
                dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            }
            return count
        }
    }

    @inline(__always)
    private static func lowercaseFast(_ text: String) -> String {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ bytes -> String? in
            let count = bytes.count
            guard let base = bytes.baseAddress, count > 0 else { return "" }
            var hasUpper = false
            for i in 0..<count {
                let b = base[i]
                if b >= 0x80 { return nil }
                if b >= 0x41 && b <= 0x5A { hasUpper = true }
            }
            if !hasUpper { return text }
            return lowercaseASCII(base: base, count: count)
        }), let lowered = fast {
            return lowered
        }
        return text.lowercased()
    }

    @inline(__always)
    private static func isNoneLabel(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard utf8.count == 4 else { return false }
        var i = utf8.startIndex
        let b0 = utf8[i] | 0x20; i = utf8.index(after: i)
        let b1 = utf8[i] | 0x20; i = utf8.index(after: i)
        let b2 = utf8[i] | 0x20; i = utf8.index(after: i)
        let b3 = utf8[i] | 0x20
        return b0 == 0x6E && b1 == 0x6F && b2 == 0x6E && b3 == 0x65
    }

    /// Character count for NFC-normalized alphanumeric tokens/phrases (never contain CRLF).
    @inline(__always)
    private static func alnumCharCount(_ text: String) -> Int {
        if let asciiCount = text.utf8.withContiguousStorageIfAvailable({ bytes -> Int? in
            for b in bytes where b >= 0x80 { return nil }
            return bytes.count
        }), let count = asciiCount {
            return count
        }
        return text.count
    }

    private static func requireAnswers(_ questions: [JevNamedQuestion], in reply: JevResponse) throws {
        if let missing = questions.first(where: { reply[$0.name] == nil }) {
            throw SuperdiveError.invalidOutput("Jev did not answer \(missing.name)")
        }
    }
}
