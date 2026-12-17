import CoreGraphics
import Foundation

// MARK: - Coordinate & JSON Parsing

/// Parses bounding boxes and structured JSON emitted by local vision-language models
/// (Qwen3-VL, Gemma 4, UI-TARS, Ollama VLMs) into normalized `JevBox` coordinates (`0...1`).
public enum LocalBoxParser: Sendable {
    /// Converts a raw box value into a normalized `JevBox` in `0...1` image fractions.
    ///
    /// Supported coordinate formats:
    /// - `[x1, y1, x2, y2]` in `0...1` unit fractions (all values `<= 1.0`)
    /// - `[x1, y1, x2, y2]` in `0...1000` normalized coordinates (Qwen3-VL / Gemma 4 / UI-TARS default)
    /// - `[x1, y1, x2, y2]` in raw pixels (any value `> 1000.0`, divided by `frameSize`)
    /// - `{"x": ..., "y": ..., "width": ..., "height": ...}` (or `w`/`h`) dictionaries
    /// - `{"x1": ..., "y1": ..., "x2": ..., "y2": ...}` (or `left`/`top`/`right`/`bottom`) dictionaries
    /// - Wrapped `{"box": ...}`, `{"bbox": ...}`, or `{"bbox_2d": ...}` dictionaries
    ///
    /// Clamps results to `0...1` and rejects degenerate or inverted boxes (`width <= 0 || height <= 0`).
    public static func parseBox(_ raw: Any?, frameSize: CGSize) -> JevBox? {
        parseBox(raw, frameSize: frameSize, coordinateSpace: nil)
    }

    /// Converts a raw box value into a normalized `JevBox` in `0...1` image fractions,
    /// optionally using a known model `coordinateSpace` hint.
    public static func parseBox(
        _ raw: Any?,
        frameSize: CGSize,
        coordinateSpace: LocalCoordinateSpace?
    ) -> JevBox? {
        guard let raw, !(raw is NSNull) else { return nil }

        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                return nil
            }
            return parseBox(parsed, frameSize: frameSize, coordinateSpace: coordinateSpace)
        }

        if let coords = extractFourNumbers(raw) {
            return normalize(
                x1: coords.0, y1: coords.1, x2: coords.2, y2: coords.3,
                frameSize: frameSize, coordinateSpace: coordinateSpace
            )
        }

        if let dict = extractDictionary(raw) {
            // {x1, y1, x2, y2} / {xmin, ymin, xmax, ymax} / {left, top, right, bottom}
            if let x1 = firstNumber(in: dict, keys: ["x1", "xmin", "left"]),
               let y1 = firstNumber(in: dict, keys: ["y1", "ymin", "top"]),
               let x2 = firstNumber(in: dict, keys: ["x2", "xmax", "right"]),
               let y2 = firstNumber(in: dict, keys: ["y2", "ymax", "bottom"]) {
                return normalize(
                    x1: x1, y1: y1, x2: x2, y2: y2,
                    frameSize: frameSize, coordinateSpace: coordinateSpace
                )
            }

            // {x, y, width, height} / {x, y, w, h}
            if let x = firstNumber(in: dict, keys: ["x", "left"]),
               let y = firstNumber(in: dict, keys: ["y", "top"]),
               let width = firstNumber(in: dict, keys: ["width", "w"]),
               let height = firstNumber(in: dict, keys: ["height", "h"]) {
                guard width > 0, height > 0 else { return nil }
                return normalize(
                    x1: x, y1: y, x2: x + width, y2: y + height,
                    frameSize: frameSize, coordinateSpace: coordinateSpace
                )
            }

            // Nested box wrapper: {"box": ...}, {"bbox": ...}, {"bbox_2d": ...}
            for wrapperKey in ["box", "bbox", "bbox_2d", "bounds", "rect"] {
                if let nested = dict[wrapperKey], !(nested is NSNull) {
                    return parseBox(nested, frameSize: frameSize, coordinateSpace: coordinateSpace)
                }
            }
        }

        return nil
    }

    /// Extracts the outermost JSON object from raw model output, stripping optional `<think>` blocks,
    /// markdown ```json fences, and leading/trailing prose.
    public static func extractJSONObject(from text: String) -> [String: Any]? {
        let stripped = stripThinkingBlock(from: text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        // 1. Prefer markdown fenced JSON block when present.
        if let fenced = extractFencedContent(from: stripped),
           let parsed = parseJSONObject(fenced) {
            return parsed
        }

        // 2. Direct parse of the whole string.
        if let parsed = parseJSONObject(stripped) {
            return parsed
        }

        // 3. Scan for balanced outermost `{ ... }` objects, skipping braces inside JSON strings.
        for candidate in balancedObjectSubstrings(in: stripped) {
            if let parsed = parseJSONObject(candidate) {
                return parsed
            }
        }

        // 4. Final fallback: first `{` through last `}`.
        if let start = stripped.firstIndex(of: "{"),
           let end = stripped.lastIndex(of: "}"),
           start < end {
            let slice = String(stripped[start...end])
            if let parsed = parseJSONObject(slice) {
                return parsed
            }
        }

        return nil
    }

    // MARK: - Normalization & Helpers

    private static func normalize(
        x1: Double, y1: Double, x2: Double, y2: Double,
        frameSize: CGSize,
        coordinateSpace: LocalCoordinateSpace? = nil
    ) -> JevBox? {
        guard x1.isFinite, y1.isFinite, x2.isFinite, y2.isFinite else { return nil }
        guard x2 > x1, y2 > y1 else { return nil }

        let maxCoord = max(x1, y1, x2, y2)
        let rawLeft: Double
        let rawTop: Double
        let rawRight: Double
        let rawBottom: Double

        if maxCoord <= 1.0 {
            rawLeft = x1
            rawTop = y1
            rawRight = x2
            rawBottom = y2
        } else if coordinateSpace == .pixels || maxCoord > 1000.0 {
            guard frameSize.width > 0, frameSize.height > 0 else { return nil }
            let w = Double(frameSize.width)
            let h = Double(frameSize.height)
            rawLeft = x1 / w
            rawTop = y1 / h
            rawRight = x2 / w
            rawBottom = y2 / h
        } else if coordinateSpace == .longSide1000 {
            guard frameSize.width > 0, frameSize.height > 0 else { return nil }
            let w = Double(frameSize.width)
            let h = Double(frameSize.height)
            let longSide = max(w, h)
            let xScale = 1000.0 * (w / longSide)
            let yScale = 1000.0 * (h / longSide)
            rawLeft = x1 / xScale
            rawTop = y1 / yScale
            rawRight = x2 / xScale
            rawBottom = y2 / yScale
        } else {
            rawLeft = x1 / 1000.0
            rawTop = y1 / 1000.0
            rawRight = x2 / 1000.0
            rawBottom = y2 / 1000.0
        }

        let left = min(max(rawLeft, 0.0), 1.0)
        let top = min(max(rawTop, 0.0), 1.0)
        let right = min(max(rawRight, 0.0), 1.0)
        let bottom = min(max(rawBottom, 0.0), 1.0)
        guard right > left, bottom > top else { return nil }

        return JevBox(top: top, bottom: bottom, left: left, right: right)
    }

    private static func extractFourNumbers(_ raw: Any) -> (Double, Double, Double, Double)? {
        if let doubles = raw as? [Double], doubles.count == 4 {
            return (doubles[0], doubles[1], doubles[2], doubles[3])
        }
        if let ints = raw as? [Int], ints.count == 4 {
            return (Double(ints[0]), Double(ints[1]), Double(ints[2]), Double(ints[3]))
        }
        if let array = raw as? [Any], array.count == 4 {
            guard let a = numericValue(array[0]),
                  let b = numericValue(array[1]),
                  let c = numericValue(array[2]),
                  let d = numericValue(array[3]) else {
                return nil
            }
            return (a, b, c, d)
        }
        return nil
    }

    private static func extractDictionary(_ raw: Any) -> [String: Any]? {
        if let dict = raw as? [String: Any] {
            return dict
        }
        if let dict = raw as? [String: Double] {
            return dict.mapValues { $0 as Any }
        }
        if let dict = raw as? [String: Int] {
            return dict.mapValues { $0 as Any }
        }
        return nil
    }

    private static func firstNumber(in dict: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let value = dict[key], let number = numericValue(value) {
                return number
            }
        }
        return nil
    }

    static func isJSONBoolean(_ raw: Any) -> Bool {
        if type(of: raw) == Bool.self { return true }
        if let number = raw as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        return false
    }

    static func numericValue(_ raw: Any) -> Double? {
        guard !isJSONBoolean(raw) else { return nil }
        if let value = raw as? Double { return value.isFinite ? value : nil }
        if let value = raw as? Int { return Double(value) }
        if let value = raw as? Float {
            let d = Double(value)
            return d.isFinite ? d : nil
        }
        if let value = raw as? CGFloat {
            let d = Double(value)
            return d.isFinite ? d : nil
        }
        if let number = raw as? NSNumber {
            let d = number.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func stripThinkingBlock(from text: String) -> String {
        guard let closeRange = text.range(of: "</think>", options: [.backwards, .caseInsensitive]) else {
            return text
        }
        let after = text[closeRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return after.contains("{") ? String(after) : text
    }

    private static func extractFencedContent(from text: String) -> String? {
        guard let fenceStart = text.range(of: "```") else { return nil }
        let afterFence = text[fenceStart.upperBound...]
        guard let lineEnd = afterFence.firstIndex(of: "\n") else { return nil }
        let bodyStart = afterFence.index(after: lineEnd)
        guard let fenceEnd = afterFence[bodyStart...].range(of: "```") else { return nil }
        return String(afterFence[bodyStart..<fenceEnd.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func balancedObjectSubstrings(in text: String) -> [String] {
        var results: [String] = []
        var depth = 0
        var inString = false
        var escaped = false
        var startIndex: String.Index?

        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    if depth == 0 {
                        startIndex = index
                    }
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                        if depth == 0, let start = startIndex {
                            results.append(String(text[start...index]))
                            startIndex = nil
                        }
                    }
                }
            }
            index = text.index(after: index)
        }
        return results
    }
}

// MARK: - LocalVisionReflexes

/// `Reflexes` backed by a local vision-language engine (Apple Silicon MLX or Ollama).
///
/// Routes grounding queries (`target`, `nextTarget`, `targets`) to `settings.activeGroundingModelID`
/// and fast non-grounding checks (`doneWhen`, `screen`, `risk`, `pick`, `route`, `followUp`) to
/// `settings.activeReflexModelID`, enabling Dual-Model Turbo execution.
public struct LocalVisionReflexes: Reflexes {
    public let engine: any LocalVisionEngine
    public let settingsProvider: @Sendable () -> LocalVisionSettings

    public init(
        engine: any LocalVisionEngine,
        settingsProvider: @escaping @Sendable () -> LocalVisionSettings
    ) {
        self.engine = engine
        self.settingsProvider = settingsProvider
    }

    public init(engine: any LocalVisionEngine, settings: LocalVisionSettings) {
        self.init(engine: engine, settingsProvider: { settings })
    }

    // MARK: - Verdict

    public func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        let doneWhen = Self.nonEmpty(ask.doneWhen)
        let target = Self.nonEmpty(ask.target)
        let nextTarget = Self.nonEmpty(ask.nextTarget)
        let nextRisk = Self.nonEmpty(ask.nextRisk)
        let nextDoneWhen = Self.nonEmpty(ask.nextDoneWhen)
        let risk = Self.nonEmpty(ask.risk)
        let askTargets = ask.targets ?? []
        let hasBatchTargets = askTargets.contains { Self.nonEmpty($0) != nil }

        let hasQuestions = doneWhen != nil || target != nil || nextTarget != nil || hasBatchTargets || ask.screen || risk != nil
        guard hasQuestions else {
            return Verdict(frameSequence: observation.frame.sequence)
        }

        let settings = settingsProvider()
        let needsGrounding = target != nil || nextTarget != nil || hasBatchTargets
        let modelID = needsGrounding ? settings.activeGroundingModelID : settings.activeReflexModelID

        let (systemPrompt, userPrompt) = Self.buildVerdictPrompts(
            ask: ask,
            observation: observation,
            doneWhen: doneWhen,
            target: target,
            nextTarget: nextTarget,
            nextRisk: nextRisk,
            nextDoneWhen: nextDoneWhen,
            askTargets: hasBatchTargets ? askTargets : [],
            risk: risk
        )

        let maxTokens = hasBatchTargets ? min(1024, max(256, askTargets.count * 48 + 96)) : 256
        let output = try await engine.complete(
            modelID: modelID,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: observation.frame,
            maxTokens: maxTokens,
            temperature: 0.0
        )

        return Self.parseVerdict(
            output: output,
            ask: ask,
            observation: observation,
            coordinateSpace: Self.resolvedCoordinateSpace(for: settings, modelID: modelID),
            doneWhen: doneWhen,
            target: target,
            nextTarget: nextTarget,
            nextRisk: nextRisk,
            nextDoneWhen: nextDoneWhen,
            askTargets: hasBatchTargets ? askTargets : [],
            risk: risk
        )
    }

    static func resolvedCoordinateSpace(for settings: LocalVisionSettings, modelID: String) -> LocalCoordinateSpace? {
        if let presetSpace = LocalVisionModelPreset.find(id: modelID)?.coordinateSpace {
            return presetSpace
        }
        if settings.backend == .groq {
            let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.hasPrefix("qwen/") || lower.contains("qwen3.8") || lower.contains("qwen3.6") {
                return .longSide1000
            }
        }
        return nil
    }

    private static func buildVerdictPrompts(
        ask: ReflexAsk,
        observation: Observation,
        doneWhen: String?,
        target: String?,
        nextTarget: String?,
        nextRisk: String?,
        nextDoneWhen: String?,
        askTargets: [String],
        risk: String?
    ) -> (system: String, user: String) {
        let system = """
            You are a precise macOS UI vision reflex engine. \
            Analyze the screenshot literally and respond with ONLY one minified single-line JSON object matching the requested schema. \
            All probabilities and confidences are floats in 0.0...1.0. \
            All bounding boxes are [x1, y1, x2, y2] in 0..1000 coordinates (left, top, right, bottom; origin at top-left), or null if not visible. \
            Never output prose, explanations, indentation, newlines, or markdown fences.
            """

        var lines: [String] = []
        let appName = nonEmpty(observation.app?.name) ?? "unknown"
        if let window = nonEmpty(observation.window) {
            lines.append("App: \(appName) | Window: \(window)")
        } else {
            lines.append("App: \(appName)")
        }
        lines.append("Return a JSON object containing ONLY these fields:")

        if let doneWhen {
            lines.append("- \"done\": float 0.0..1.0 — probability this is literally true on screen: \(doneWhen)")
        }

        if let target {
            lines.append("- \"target\": [x1, y1, x2, y2] in 0..1000 (or null) — tight box around: \(target)")
            lines.append("- \"target_visible\": float 0.0..1.0 — probability \"\(target)\" is visible on screen")
            lines.append("- \"target_confidence\": float 0.0..1.0 — confidence in the \"target\" box")
            if ask.count {
                lines.append("- \"target_count\": \"none\" | \"one\" | \"several\" — how many controls match \"\(target)\"")
            }
        }

        if let nextTarget {
            lines.append("- \"next_target\": [x1, y1, x2, y2] in 0..1000 (or null) — tight box around next target: \(nextTarget)")
            lines.append("- \"next_target_visible\": float 0.0..1.0 — probability \"\(nextTarget)\" is visible on screen")
            lines.append("- \"next_target_confidence\": float 0.0..1.0 — confidence in the \"next_target\" box")
            if ask.nextCount {
                lines.append("- \"next_target_count\": \"none\" | \"one\" | \"several\" — how many controls match \"\(nextTarget)\"")
            }
            if let nextRisk {
                lines.append("- \"next_risk\": float 0.0..1.0 — probability this sends a message/email, deletes/overwrites data, spends money, or posts publicly: \(nextRisk)")
            }
            if let nextDoneWhen {
                lines.append("- \"next_done\": float 0.0..1.0 — probability this next-step condition is already true: \(nextDoneWhen)")
            }
        }

        if !askTargets.isEmpty {
            var schemaParts = [
                "\"box\": [x1,y1,x2,y2]|null",
                "\"visible\": 0.0..1.0",
                "\"confidence\": 0.0..1.0",
            ]
            if ask.count {
                schemaParts.append("\"count\": \"none\"|\"one\"|\"several\"")
            }
            let hasAnyTargetRisk = (ask.targetRisks ?? []).contains { nonEmpty($0) != nil }
            if hasAnyTargetRisk {
                schemaParts.append("\"risk\": 0.0..1.0")
            }
            lines.append("- \"targets\": array of \(askTargets.count) objects {\(schemaParts.joined(separator: ", "))} matching these indices:")
            for (index, item) in askTargets.enumerated() {
                let desc = nonEmpty(item) ?? "(empty)"
                let itemRisk = targetRisk(at: index, in: ask)
                if let itemRisk {
                    lines.append("  [\(index)] target: \(desc) | risk_action: \(itemRisk)")
                } else {
                    lines.append("  [\(index)] target: \(desc)")
                }
            }
        }

        if ask.screen {
            lines.append("- \"screen\": \"ready\" | \"loading\" | \"dialog\" | \"error\" — current app screen state")
            lines.append("- \"screen_confidence\": float 0.0..1.0 — confidence in \"screen\"")
        }

        if let risk {
            lines.append("- \"risk\": float 0.0..1.0 — probability this sends a message/email, deletes/overwrites data, spends money, or posts publicly: \(risk)")
        }

        return (system, lines.joined(separator: "\n"))
    }

    private static func parseVerdict(
        output: LocalVisionOutput,
        ask: ReflexAsk,
        observation: Observation,
        coordinateSpace: LocalCoordinateSpace?,
        doneWhen: String?,
        target: String?,
        nextTarget: String?,
        nextRisk: String?,
        nextDoneWhen: String?,
        askTargets: [String],
        risk: String?
    ) -> Verdict {
        let usage = Usage(input: output.promptTokens, output: output.completionTokens)
        let frameSize = observation.frame.pixelSize

        guard let json = LocalBoxParser.extractJSONObject(from: output.text) else {
            return failClosedVerdict(
                ask: ask,
                observation: observation,
                doneWhen: doneWhen,
                target: target,
                nextTarget: nextTarget,
                nextRisk: nextRisk,
                nextDoneWhen: nextDoneWhen,
                askTargets: askTargets,
                risk: risk,
                usage: usage,
                latency: output.latency
            )
        }

        var verdict = Verdict(
            frameSequence: observation.frame.sequence,
            usage: usage,
            latency: output.latency
        )

        if doneWhen != nil {
            verdict.done = parseProbability(json["done"]) ?? 0.0
        }

        if target != nil {
            let parsed = parseSingleTarget(
                boxRaw: json["target"],
                visibleRaw: json["target_visible"],
                confidenceRaw: json["target_confidence"],
                countRaw: ask.count ? json["target_count"] : nil,
                riskRaw: nil,
                riskRequested: false,
                frameSize: frameSize,
                coordinateSpace: coordinateSpace
            )
            verdict.target = parsed.box
            verdict.targetConfidence = parsed.confidence
            verdict.targetVisible = parsed.visible
            if ask.count {
                verdict.targetCount = parsed.count
            }
        }

        if nextTarget != nil {
            let parsedNext = parseSingleTarget(
                boxRaw: json["next_target"],
                visibleRaw: json["next_target_visible"],
                confidenceRaw: json["next_target_confidence"],
                countRaw: ask.nextCount ? json["next_target_count"] : nil,
                riskRaw: nextRisk != nil ? json["next_risk"] : nil,
                riskRequested: nextRisk != nil,
                frameSize: frameSize,
                coordinateSpace: coordinateSpace
            )
            verdict.nextTarget = parsedNext
            if nextDoneWhen != nil {
                verdict.nextDone = parseProbability(json["next_done"]) ?? 0.0
            }
        }

        if !askTargets.isEmpty {
            let array = json["targets"] as? [Any]
            var results: [TargetVerdict] = []
            results.reserveCapacity(askTargets.count)
            for (index, rawDesc) in askTargets.enumerated() {
                guard nonEmpty(rawDesc) != nil else {
                    results.append(TargetVerdict())
                    continue
                }
                let riskRequested = targetRisk(at: index, in: ask) != nil
                if let array, index < array.count {
                    results.append(parseBatchTargetEntry(
                        array[index],
                        wantCount: ask.count,
                        riskRequested: riskRequested,
                        frameSize: frameSize,
                        coordinateSpace: coordinateSpace
                    ))
                } else {
                    results.append(parseSingleTarget(
                        boxRaw: json["target_\(index)"],
                        visibleRaw: json["target_\(index)_visible"],
                        confidenceRaw: json["target_\(index)_confidence"],
                        countRaw: ask.count ? json["target_\(index)_count"] : nil,
                        riskRaw: riskRequested ? json["target_\(index)_risk"] : nil,
                        riskRequested: riskRequested,
                        frameSize: frameSize,
                        coordinateSpace: coordinateSpace
                    ))
                }
            }
            verdict.targets = results
        }

        if ask.screen {
            applyScreenState(from: json, to: &verdict)
        }

        if risk != nil {
            // Fail-closed: missing or unparseable risk defaults to 1.0 so Guard intercepts.
            verdict.risk = parseProbability(json["risk"]) ?? 1.0
        }

        return verdict
    }

    private static func failClosedVerdict(
        ask: ReflexAsk,
        observation: Observation,
        doneWhen: String?,
        target: String?,
        nextTarget: String?,
        nextRisk: String?,
        nextDoneWhen: String?,
        askTargets: [String],
        risk: String?,
        usage: Usage,
        latency: Duration
    ) -> Verdict {
        var verdict = Verdict(
            frameSequence: observation.frame.sequence,
            done: doneWhen != nil ? 0.0 : nil,
            target: nil,
            targetConfidence: 0.0,
            targetVisible: 0.0,
            screen: .loading,
            screenConfidence: 0.0,
            screenProbabilities: [.loading: 0.0, .dialog: 0.0, .error: 0.0, .ready: 0.0],
            risk: risk != nil ? 1.0 : nil,
            targetCount: (target != nil && ask.count) ? TargetCount.none : nil,
            usage: usage,
            latency: latency
        )

        if nextTarget != nil {
            verdict.nextTarget = TargetVerdict(
                box: nil,
                confidence: 0.0,
                visible: 0.0,
                count: ask.nextCount ? TargetCount.none : nil,
                risk: nextRisk != nil ? 1.0 : nil
            )
            if nextDoneWhen != nil {
                verdict.nextDone = 0.0
            }
        }

        if !askTargets.isEmpty {
            verdict.targets = askTargets.enumerated().map { index, rawDesc in
                guard nonEmpty(rawDesc) != nil else { return TargetVerdict() }
                let riskRequested = targetRisk(at: index, in: ask) != nil
                return TargetVerdict(
                    box: nil,
                    confidence: 0.0,
                    visible: 0.0,
                    count: ask.count ? TargetCount.none : nil,
                    risk: riskRequested ? 1.0 : nil
                )
            }
        }

        return verdict
    }

    private static func parseSingleTarget(
        boxRaw: Any?,
        visibleRaw: Any?,
        confidenceRaw: Any?,
        countRaw: Any?,
        riskRaw: Any?,
        riskRequested: Bool,
        frameSize: CGSize,
        coordinateSpace: LocalCoordinateSpace?
    ) -> TargetVerdict {
        let nested = boxRaw as? [String: Any]
        let box = LocalBoxParser.parseBox(boxRaw, frameSize: frameSize, coordinateSpace: coordinateSpace)

        let visible = parseProbability(visibleRaw)
            ?? nested.flatMap { parseProbability($0["visible"]) ?? parseProbability($0["target_visible"]) }
            ?? 0.0

        let rawConfidence = parseProbability(confidenceRaw)
            ?? nested.flatMap { parseProbability($0["confidence"]) ?? parseProbability($0["target_confidence"]) }
        let confidence: Double = (box == nil) ? 0.0 : (rawConfidence ?? visible)

        let count = parseTargetCount(countRaw)
            ?? nested.flatMap { parseTargetCount($0["count"]) ?? parseTargetCount($0["target_count"]) }

        let risk: Double?
        if riskRequested {
            risk = parseProbability(riskRaw)
                ?? nested.flatMap { parseProbability($0["risk"]) }
                ?? 1.0
        } else {
            risk = nil
        }

        return TargetVerdict(
            box: box,
            confidence: confidence,
            visible: visible,
            count: count,
            risk: risk
        )
    }

    private static func parseBatchTargetEntry(
        _ raw: Any,
        wantCount: Bool,
        riskRequested: Bool,
        frameSize: CGSize,
        coordinateSpace: LocalCoordinateSpace?
    ) -> TargetVerdict {
        if let dict = raw as? [String: Any] {
            let boxSource: Any = firstNonNull(in: dict, keys: ["box", "bbox", "bbox_2d", "target"]) ?? dict
            let box = LocalBoxParser.parseBox(boxSource, frameSize: frameSize, coordinateSpace: coordinateSpace)
            let visible = parseProbability(dict["visible"])
                ?? parseProbability(dict["target_visible"])
                ?? (box != nil ? 1.0 : 0.0)
            let rawConfidence = parseProbability(dict["confidence"]) ?? parseProbability(dict["target_confidence"])
            let confidence = (box == nil) ? 0.0 : (rawConfidence ?? visible)
            let count = wantCount ? (parseTargetCount(dict["count"]) ?? parseTargetCount(dict["target_count"])) : nil
            let risk: Double? = riskRequested ? (parseProbability(dict["risk"]) ?? 1.0) : nil
            return TargetVerdict(box: box, confidence: confidence, visible: visible, count: count, risk: risk)
        }

        // Bare box array element: [x1, y1, x2, y2]
        let box = LocalBoxParser.parseBox(raw, frameSize: frameSize, coordinateSpace: coordinateSpace)
        return TargetVerdict(
            box: box,
            confidence: box != nil ? 1.0 : 0.0,
            visible: box != nil ? 1.0 : 0.0,
            count: nil,
            risk: riskRequested ? 1.0 : nil
        )
    }

    private static func applyScreenState(from json: [String: Any], to verdict: inout Verdict) {
        if let probsDict = json["screen_probabilities"] as? [String: Any] {
            for (key, value) in probsDict {
                if let state = ScreenState(rawValue: key.lowercased()),
                   let probability = parseProbability(value) {
                    verdict.screenProbabilities[state] = probability
                }
            }
        }

        if let rawScreen = parseString(json["screen"])?.lowercased(),
           let state = ScreenState(rawValue: rawScreen) {
            verdict.screen = state
            let confidence = parseProbability(json["screen_confidence"])
                ?? verdict.screenProbabilities[state]
            verdict.screenConfidence = confidence
            if verdict.screenProbabilities.isEmpty, let confidence {
                let remainder = max(0.0, 1.0 - confidence) / Double(ScreenState.allCases.count - 1)
                for candidate in ScreenState.allCases {
                    verdict.screenProbabilities[candidate] = (candidate == state) ? confidence : remainder
                }
            }
        } else {
            // Fail-closed: missing or invalid screen state defaults to .loading with 0 confidence.
            verdict.screen = .loading
            verdict.screenConfidence = 0.0
            verdict.screenProbabilities = [.loading: 0.0, .dialog: 0.0, .error: 0.0, .ready: 0.0]
        }
    }

    private static func targetRisk(at index: Int, in ask: ReflexAsk) -> String? {
        guard let risks = ask.targetRisks, index < risks.count else { return nil }
        return nonEmpty(risks[index])
    }

    // MARK: - Pick

    public func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        let picked = try await pickWithUsage(candidates, for: target)
        return (picked.index, picked.probability)
    }

    func pickWithUsage(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double, usage: Usage) {
        guard !candidates.isEmpty else {
            throw SuperdiveError.invalidOutput("no candidates to pick from")
        }
        if candidates.count == 1 {
            return (0, 1.0, Usage())
        }

        let settings = settingsProvider()
        let numbered = candidates.enumerated().map { index, label in
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(index): \(trimmed.isEmpty ? "(no label)" : trimmed)"
        }.joined(separator: "\n")

        let systemPrompt = """
            You disambiguate UI controls from text labels only. \
            Return ONLY a JSON object: {"index": <int>, "probability": <0.0..1.0>}.
            """
        let userPrompt = """
            Target: \(target)
            Candidates:
            \(numbered)
            Which candidate index best matches the target?
            """

        let output = try await engine.complete(
            modelID: settings.activeReflexModelID,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: nil,
            maxTokens: 48,
            temperature: 0.0
        )

        let usage = Usage(input: output.promptTokens, output: output.completionTokens)
        guard let json = LocalBoxParser.extractJSONObject(from: output.text),
              let rawIndex = Self.parseCandidateIndex(Self.firstNonNull(in: json, keys: ["index", "candidate"])) else {
            return (0, 0.0, usage)
        }

        let clampedIndex = min(max(rawIndex, 0), candidates.count - 1)
        guard candidates.indices.contains(rawIndex) else {
            return (clampedIndex, 0.0, usage)
        }

        let probability = Self.parseProbability(json["probability"])
            ?? Self.parseProbability(json["confidence"])
            ?? 0.0
        return (clampedIndex, probability, usage)
    }

    // MARK: - Route

    public func route(_ request: String, apps: [String]) async throws -> Route {
        let settings = settingsProvider()
        let shortlisted = JevReflexes.shortlistApps(for: request, apps: apps, limit: JevReflexes.routerMaxApps)

        let systemPrompt = """
            You classify macOS voice/text user requests into a fast-path intent or multi-step task. \
            Return ONLY one JSON object with keys: \
            "intent" ("open_app"|"scroll"|"press_keys"|"multi_step"|"answer"|"click"|"type_text"|"point"), \
            "probability" (0.0..1.0), "single" (0.0..1.0), \
            "complexity" ("simple"|"standard"|"complex"), \
            "app" (exact installed app name or null), \
            "direction" ("up"|"down"|"top"|"bottom"|null), \
            "keys" (key chord like "cmd+n" or "return", or null). \
            When uncertain, choose "multi_step".
            """

        var userLines = ["Request: \(request)"]
        if !shortlisted.isEmpty {
            userLines.append("Installed apps: \(shortlisted.joined(separator: ", "))")
        }

        let output = try await engine.complete(
            modelID: settings.activeReflexModelID,
            systemPrompt: systemPrompt,
            userPrompt: userLines.joined(separator: "\n"),
            image: nil,
            maxTokens: 96,
            temperature: 0.0
        )

        let usage = Usage(input: output.promptTokens, output: output.completionTokens)
        let fallback = Route(
            intent: .task,
            probability: 0.0,
            confidence: 0.0,
            single: 0.0,
            usage: usage,
            latency: output.latency
        )

        guard let json = LocalBoxParser.extractJSONObject(from: output.text),
              let rawIntent = Self.parseString(json["intent"]),
              let intent = Self.parseIntent(rawIntent) else {
            return fallback
        }

        let probability = Self.parseProbability(json["probability"])
            ?? Self.parseProbability(json["confidence"])
            ?? 0.0
        let confidence = Self.parseProbability(json["confidence"]) ?? probability
        let single = Self.parseProbability(json["single"])
        let complexity = Self.parseString(json["complexity"]).flatMap(Self.parseComplexity)
        let complexityProbability = Self.parseProbability(json["complexity_probability"])
            ?? (complexity != nil ? confidence : nil)

        var route = Route(
            intent: intent,
            probability: probability,
            confidence: confidence,
            single: single,
            complexity: complexity,
            complexityProbability: complexityProbability,
            usage: usage,
            latency: output.latency
        )

        if let rawApp = Self.parseNullableString(json["app"]),
           let matchedApp = Self.matchApp(rawApp, in: apps) {
            route.app = matchedApp
            route.appProbability = Self.parseProbability(json["app_probability"]) ?? probability
        }

        if let rawDirection = Self.parseNullableString(json["direction"])?.lowercased(),
           let direction = ScrollDirection(rawValue: rawDirection) {
            route.direction = direction
        }

        if let rawKeys = Self.parseNullableString(json["keys"]),
           let chord = KeyChord(parsing: rawKeys) {
            route.keys = chord.description
            route.keysProbability = Self.parseProbability(json["keys_probability"]) ?? probability
        }

        return route
    }

    // MARK: - Follow-up

    public func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
        guard !recent.sensitive else { return nil }

        let settings = settingsProvider()
        let validFacts = JevReflexes.followUpFacts(recent.facts)

        let systemPrompt = """
            You classify whether a user's follow-up question after a recent task can be answered strictly read-only \
            from the recorded task summary, or must go to the Brain. \
            Return ONLY one JSON object with keys: \
            "route" ("brain"|"sent_status"|"recall_detail"), \
            "probability" (0.0..1.0), \
            "acts" (0.0..1.0 — probability the question asks to do, edit, send or change anything), \
            "fact_id" (matching fact id or null), \
            "fact_probability" (0.0..1.0 or null). \
            When uncertain, choose "brain".
            """

        var lines = [
            "Question: \(request)",
            "Recent request: \(recent.request)",
            "Outcome: \(recent.outcome) (\(recent.secondsAgo)s ago)",
            "App: \(Self.nonEmpty(recent.app) ?? "unknown")",
            "Sent ledger: \(recent.sentLedgerSummary)",
        ]
        if let window = Self.nonEmpty(recent.window) {
            lines.append("Window: \(window)")
        }
        if let reply = Self.nonEmpty(recent.reply) {
            lines.append("Reply: \(reply)")
        }
        if !validFacts.isEmpty {
            lines.append("Facts:")
            for fact in validFacts {
                lines.append("  \(fact.id): \(fact.optionDescription)")
            }
        }

        let output = try await engine.complete(
            modelID: settings.activeReflexModelID,
            systemPrompt: systemPrompt,
            userPrompt: lines.joined(separator: "\n"),
            image: nil,
            maxTokens: 96,
            temperature: 0.0
        )

        guard let json = LocalBoxParser.extractJSONObject(from: output.text),
              let rawRoute = Self.parseString(json["route"])?.lowercased(),
              let route = FollowUpRoute(rawValue: rawRoute),
              let probability = Self.parseProbability(json["probability"]) ?? Self.parseProbability(json["confidence"]) else {
            return nil
        }

        let confidence = Self.parseProbability(json["confidence"]) ?? probability
        let acts = Self.parseProbability(json["acts"])

        var factID: String?
        var factProbability: Double?
        if let rawFact = Self.parseNullableString(Self.firstNonNull(in: json, keys: ["fact_id", "fact"])),
           validFacts.contains(where: { $0.id == rawFact }) {
            factID = rawFact
            factProbability = Self.parseProbability(json["fact_probability"]) ?? probability
        }

        return FollowUpClassification(
            route: route,
            probability: probability,
            confidence: confidence,
            acts: acts,
            factID: factID,
            factProbability: factProbability,
            usage: Usage(input: output.promptTokens, output: output.completionTokens),
            latency: output.latency
        )
    }

    // MARK: - Value Parsers

    private static func firstNonNull(in dict: [String: Any], keys: [String]) -> Any? {
        for key in keys {
            if let value = dict[key], !(value is NSNull) {
                return value
            }
        }
        return nil
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func parseString(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        return nonEmpty(text)
    }

    private static func parseNullableString(_ raw: Any?) -> String? {
        guard let text = parseString(raw) else { return nil }
        let lowered = text.lowercased()
        guard lowered != "none", lowered != "null", lowered != "nil" else { return nil }
        return text
    }

    private static func parseProbability(_ raw: Any?) -> Double? {
        guard let raw, !(raw is NSNull) else { return nil }
        if LocalBoxParser.isJSONBoolean(raw) {
            if let flag = raw as? Bool { return flag ? 1.0 : 0.0 }
            if let num = raw as? NSNumber { return num.boolValue ? 1.0 : 0.0 }
            return nil
        }
        if let value = LocalBoxParser.numericValue(raw) {
            return min(max(value, 0.0), 1.0)
        }
        if let text = raw as? String,
           let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           value.isFinite {
            return min(max(value, 0.0), 1.0)
        }
        return nil
    }

    private static func parseTargetCount(_ raw: Any?) -> TargetCount? {
        guard let text = parseString(raw)?.lowercased() else { return nil }
        return TargetCount(rawValue: text)
    }

    private static func parseCandidateIndex(_ raw: Any?) -> Int? {
        guard let raw, !(raw is NSNull) else { return nil }
        if LocalBoxParser.isJSONBoolean(raw) { return nil }
        if let value = raw as? Int { return value }
        if let value = LocalBoxParser.numericValue(raw) {
            let rounded = value.rounded()
            return abs(value - rounded) < 1e-6 ? Int(rounded) : nil
        }
        if let text = parseString(raw)?.lowercased() {
            if let direct = Int(text) { return direct }
            if text.hasPrefix("c"), let index = Int(text.dropFirst()) { return index }
        }
        return nil
    }

    private static func parseIntent(_ raw: String) -> Intent? {
        switch raw.lowercased() {
        case "open_app", "openapp": .openApp
        case "click": .click
        case "type_text", "typetext", "type": .typeText
        case "press_keys", "presskeys", "key", "keys": .pressKeys
        case "scroll": .scroll
        case "point": .point
        case "multi_step", "multistep", "task": .task
        case "answer": .answer
        default: nil
        }
    }

    private static func parseComplexity(_ raw: String) -> TaskComplexity? {
        switch raw.lowercased() {
        case "simple", "trivial", "low": .trivial
        case "standard", "medium": .standard
        case "complex", "high": .complex
        default: nil
        }
    }

    private static func matchApp(_ raw: String, in apps: [String]) -> String? {
        guard !apps.isEmpty else { return raw }
        let lowered = raw.lowercased()
        if let exact = apps.first(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowered }) {
            return exact.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let aliased = apps.first(where: { JevReflexes.spokenAppAlias(for: $0)?.lowercased() == lowered }) {
            return aliased.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}

extension LocalVisionReflexes: PickUsageReflexes {}

extension LocalVisionReflexes: ConditionReflexes {
    func conditions(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage) {
        guard !conditions.isEmpty else { return ([], Usage()) }

        let settings = settingsProvider()
        let numbered = conditions.enumerated().map { "\($0.offset): \($0.element)" }.joined(separator: "\n")
        let systemPrompt = """
            You check visual conditions on a macOS screenshot. \
            Return ONLY one JSON object: {"probabilities": [<float 0.0..1.0>, ...]} with one entry per condition in order.
            """
        let userPrompt = """
            App: \(observation.app?.name ?? "unknown")
            For each condition, give the probability (0.0..1.0) it is literally true on screen:
            \(numbered)
            """

        let output = try await engine.complete(
            modelID: settings.activeReflexModelID,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: observation.frame,
            maxTokens: min(256, max(64, conditions.count * 24 + 32)),
            temperature: 0.0
        )

        let usage = Usage(input: output.promptTokens, output: output.completionTokens)
        guard let json = LocalBoxParser.extractJSONObject(from: output.text),
              let rawList = json["probabilities"] as? [Any] else {
            return (Array(repeating: 0.0, count: conditions.count), usage)
        }

        let probabilities = conditions.indices.map { index -> Double in
            guard index < rawList.count else { return 0.0 }
            let raw = rawList[index]
            if LocalBoxParser.isJSONBoolean(raw) {
                if let flag = raw as? Bool { return flag ? 1.0 : 0.0 }
                if let num = raw as? NSNumber { return num.boolValue ? 1.0 : 0.0 }
                return 0.0
            }
            if let value = LocalBoxParser.numericValue(raw) {
                return min(max(value, 0.0), 1.0)
            }
            return 0.0
        }
        return (probabilities, usage)
    }
}

// MARK: - ResilientReflexes

/// Routes `Reflexes` calls dynamically across Local MLX, Ollama, Groq, and Jev based on live `LocalVisionSettings`.
///
/// When `.localMLX` is selected but weights are not downloaded yet, cleanly falls back to `jev`
/// if a Jev API key is configured; otherwise throws an actionable `SuperdiveError.refused`.
public struct ResilientReflexes: Reflexes {
    public static let localMLXNotDownloadedMessage =
        "Local vision model isn't downloaded yet. Open Settings → Vision & Reflexes to download it (or switch to Jev / Ollama)."
    public static let groqMissingKeyMessage =
        "Groq API key isn't set yet. Add it in Settings → Vision & Reflexes (or switch to Built-in Local MLX / Ollama / Jev)."

    public let settingsProvider: @Sendable () -> LocalVisionSettings
    public let localMLX: (any Reflexes)?
    public let localMLXReady: @Sendable () async -> Bool
    public let ollama: (any Reflexes)?
    public let groq: (any Reflexes)?
    public let hasGroqKey: @Sendable () -> Bool
    public let jev: any Reflexes
    public let hasJevKey: @Sendable () -> Bool

    public init(
        settingsProvider: @escaping @Sendable () -> LocalVisionSettings,
        localMLX: (any Reflexes)? = nil,
        localMLXReady: @escaping @Sendable () async -> Bool = { false },
        ollama: (any Reflexes)? = nil,
        groq: (any Reflexes)? = nil,
        hasGroqKey: @escaping @Sendable () -> Bool = { false },
        jev: any Reflexes,
        hasJevKey: @escaping @Sendable () -> Bool = { false }
    ) {
        self.settingsProvider = settingsProvider
        self.localMLX = localMLX
        self.localMLXReady = localMLXReady
        self.ollama = ollama
        self.groq = groq
        self.hasGroqKey = hasGroqKey
        self.jev = jev
        self.hasJevKey = hasJevKey
    }

    public func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        try await resolveBackend().verdict(ask, in: observation)
    }

    public func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        try await resolveBackend().pick(candidates, for: target)
    }

    public func route(_ request: String, apps: [String]) async throws -> Route {
        try await resolveBackend().route(request, apps: apps)
    }

    public func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
        try await resolveBackend().followUp(request, recent: recent)
    }

    private func resolveBackend() async throws -> any Reflexes {
        switch settingsProvider().backend {
        case .localMLX:
            if let localMLX, await localMLXReady() {
                return localMLX
            }
            if hasJevKey() {
                return jev
            }
            throw SuperdiveError.refused(Self.localMLXNotDownloadedMessage)

        case .ollama:
            if let ollama {
                return ollama
            }
            if hasJevKey() {
                return jev
            }
            throw SuperdiveError.refused(
                "Ollama vision backend isn't configured. Open Settings → Vision & Reflexes to configure Ollama (or switch to Local MLX / Jev)."
            )

        case .groq:
            if let groq, hasGroqKey() {
                return groq
            }
            if hasJevKey() {
                return jev
            }
            throw SuperdiveError.refused(Self.groqMissingKeyMessage)

        case .jev:
            return jev
        }
    }
}

extension ResilientReflexes: ConditionReflexes {
    func conditions(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage) {
        try await resolveBackend().check(conditions, in: observation)
    }
}

extension ResilientReflexes: PickUsageReflexes {
    func pickWithUsage(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double, usage: Usage) {
        try await resolveBackend().pickMeasured(candidates, for: target)
    }
}
