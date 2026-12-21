import Foundation

/// Non-speech sounds recognized on-device by Apple's SoundAnalysis classifier (`SNClassifierIdentifier.version1`).
public enum SoundKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case fingerSnap = "finger_snapping"
    case clap = "clapping"
    case whistle = "whistling"
    case knock = "knock"
    case doubleTap = "double_tap"

    /// Human-readable name for Settings and replies.
    public var label: String {
        switch self {
        case .fingerSnap: "Finger snap"
        case .clap: "Clap"
        case .whistle: "Whistle"
        case .knock: "Knock"
        case .doubleTap: "Double tap"
        }
    }

    /// Short action verb used in standing-rule grammar confirmations.
    public var verbPhrase: String {
        switch self {
        case .fingerSnap: "snap"
        case .clap: "clap"
        case .whistle: "whistle"
        case .knock: "knock"
        case .doubleTap: "double tap"
        }
    }

    /// Apple `SoundAnalysis` `.version1` classification identifier that feeds this sound kind.
    /// `.doubleTap` is synthesized from two rapid `"tap"` classifications via `DoubleTapDetector`.
    public var soundAnalysisIdentifier: String {
        switch self {
        case .fingerSnap: "finger_snapping"
        case .clap: "clapping"
        case .whistle: "whistling"
        case .knock: "knock"
        case .doubleTap: "tap"
        }
    }

    /// Maps a single-shot Apple `SoundAnalysis` `.version1` identifier to its `SoundKind`.
    /// Returns `nil` for `"tap"` (which requires two rapid taps via `DoubleTapDetector`) and unknown labels.
    public init?(soundAnalysisIdentifier: String) {
        switch soundAnalysisIdentifier {
        case "finger_snapping": self = .fingerSnap
        case "clapping": self = .clap
        case "whistling": self = .whistle
        case "knock": self = .knock
        default: return nil
        }
    }

    /// Apple `SoundAnalysis` identifiers indicating speech or keyboard typing in the same analysis window.
    public static let competingNoiseIdentifiers: Set<String> = [
        "speech",
        "chatter",
        "typing",
        "typing_computer_keyboard",
        "typewriter",
    ]

    /// Every `SoundAnalysis` identifier inspected by the on-device classifier (triggers + competing noise).
    public static let monitoredSoundAnalysisIdentifiers: [String] = [
        "finger_snapping",
        "clapping",
        "whistling",
        "knock",
        "tap",
        "speech",
        "chatter",
        "typing",
        "typing_computer_keyboard",
        "typewriter",
    ]
}

/// A standing rule mapping a recognized sound to a Superdive command (e.g. "when I snap, send the draft").
/// Triggered commands always flow through the normal `Pilot` + `ActionGuard` + `SafetyRules` pipeline.
public struct StandingRule: Identifiable, Sendable, Equatable, Hashable, Codable {
    /// High default confidence threshold to avoid false triggers during typing or talking.
    public static let defaultMinConfidence: Double = 0.85

    public var id: UUID
    public var sound: SoundKind
    public var command: String
    /// Optional frontmost app name or bundle ID filter (`nil` matches any app).
    public var appFilter: String?
    public var isEnabled: Bool
    /// Minimum classifier confidence in `0...1` required for this rule to fire.
    public var minConfidence: Double

    public init(
        id: UUID = UUID(),
        sound: SoundKind,
        command: String,
        appFilter: String? = nil,
        isEnabled: Bool = true,
        minConfidence: Double = StandingRule.defaultMinConfidence
    ) {
        self.id = id
        self.sound = sound
        self.command = command
        self.appFilter = Self.normalizedFilter(appFilter)
        self.isEnabled = isEnabled
        self.minConfidence = Self.clampedConfidence(minConfidence)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sound = try container.decode(SoundKind.self, forKey: .sound)
        command = try container.decode(String.self, forKey: .command)
        appFilter = Self.normalizedFilter(try container.decodeIfPresent(String.self, forKey: .appFilter))
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let decodedConfidence = try container.decodeIfPresent(Double.self, forKey: .minConfidence)
            ?? Self.defaultMinConfidence
        minConfidence = Self.clampedConfidence(decodedConfidence)
    }

    /// Trimmed command text.
    public var trimmedCommand: String {
        command.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the rule carries a non-empty command.
    public var hasCommand: Bool { !trimmedCommand.isEmpty }

    /// Whether `appFilter` allows the rule to fire for the given frontmost app name and/or bundle ID.
    /// `nil` or empty `appFilter` matches any app. When set, matches exact app name (case-insensitive, optional `.app`
    /// stripped) or bundle ID (exact or helper sub-bundle prefix `filter + "."`).
    public func matchesApp(frontmostApp: String?, frontmostBundleID: String? = nil) -> Bool {
        guard let filter = Self.normalizedFilter(appFilter) else { return true }
        let candidates = [frontmostApp, frontmostBundleID]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return false }

        let filterLower = filter.lowercased()
        if filterLower.contains(".") {
            // Bundle ID filter (e.g. "com.apple.mail"): exact match or sub-bundle helper prefix.
            return candidates.contains { candidate in
                let lower = candidate.lowercased()
                return lower == filterLower || lower.hasPrefix(filterLower + ".")
            }
        }

        let cleanFilter = Self.cleanAppName(filterLower)
        return candidates.contains { candidate in
            let lower = candidate.lowercased()
            if Self.cleanAppName(lower) == cleanFilter { return true }
            // Also match when a bundle ID (e.g. "com.apple.mail") was passed against an app name filter ("Mail").
            if lower.contains("."), let last = lower.split(separator: ".").last, String(last) == cleanFilter {
                return true
            }
            return false
        }
    }

    public static func normalizedFilter(_ filter: String?) -> String? {
        guard let trimmed = filter?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public static func clampedConfidence(_ value: Double) -> Double {
        guard value.isFinite else { return defaultMinConfidence }
        return min(1, max(0, value))
    }

    private static func cleanAppName(_ value: String) -> String {
        var cleaned = value
        if cleaned.hasSuffix(".app") { cleaned.removeLast(4) }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One classified sound observation produced by an on-device classifier (or a deterministic test double).
public struct SoundDetection: Sendable, Equatable {
    public var sound: SoundKind
    public var confidence: Double
    /// Monotonic audio-stream timestamp for cooldown and double-tap timing.
    public var timestamp: Duration
    /// True when the classifier observed concurrent speech or keyboard typing in the same analysis window.
    public var hasCompetingNoise: Bool

    public init(sound: SoundKind, confidence: Double, timestamp: Duration, hasCompetingNoise: Bool = false) {
        self.sound = sound
        self.confidence = confidence
        self.timestamp = timestamp
        self.hasCompetingNoise = hasCompetingNoise
    }
}

/// Detects two rapid `"tap"` classifications as a single `.doubleTap`, rejecting single taps, overlapping-window
/// duplicates (`< minInterval`), and slow pairs (`> maxInterval`).
public struct DoubleTapDetector: Sendable, Equatable {
    public static let defaultMinInterval: Duration = .milliseconds(120)
    public static let defaultMaxInterval: Duration = .milliseconds(850)
    public static let defaultMinTapConfidence: Double = 0.70

    public var minInterval: Duration
    public var maxInterval: Duration
    public var minTapConfidence: Double

    private struct PendingTap: Sendable, Equatable {
        var timestamp: Duration
        var confidence: Double
    }

    private var pending: PendingTap?

    public init(
        minInterval: Duration = defaultMinInterval,
        maxInterval: Duration = defaultMaxInterval,
        minTapConfidence: Double = defaultMinTapConfidence
    ) {
        self.minInterval = minInterval
        self.maxInterval = maxInterval
        self.minTapConfidence = minTapConfidence
    }

    public mutating func observeTap(confidence: Double, at timestamp: Duration) -> SoundDetection? {
        guard confidence.isFinite, confidence >= minTapConfidence else { return nil }
        guard let first = pending else {
            pending = PendingTap(timestamp: timestamp, confidence: confidence)
            return nil
        }
        if timestamp < first.timestamp {
            pending = PendingTap(timestamp: timestamp, confidence: confidence)
            return nil
        }
        let elapsed = timestamp - first.timestamp
        if elapsed < minInterval {
            // Same physical tap seen across overlapping analysis windows: keep the higher confidence.
            pending = PendingTap(timestamp: first.timestamp, confidence: max(first.confidence, confidence))
            return nil
        }
        if elapsed <= maxInterval {
            pending = nil
            // Both taps must meet high confidence.
            return SoundDetection(sound: .doubleTap, confidence: min(first.confidence, confidence), timestamp: timestamp)
        }
        // Too much time passed: treat this tap as the first tap of a new pair.
        pending = PendingTap(timestamp: timestamp, confidence: confidence)
        return nil
    }

    public mutating func reset() {
        pending = nil
    }
}

/// Pure translation from raw `SoundAnalysis` per-label confidences into `SoundDetection` events,
/// flagging concurrent speech or keyboard typing in the same analysis window.
public enum SoundClassificationExtractor {
    /// Any speech or typing label at or above this confidence marks the window as competing noise.
    public static let competingNoiseThreshold: Double = 0.50
    /// Minimum confidence for emitting a candidate detection to `SoundTriggerEngine` (which enforces each rule's own
    /// higher `minConfidence`, default 0.85).
    public static let emissionConfidenceFloor: Double = 0.50

    public static func extract(
        from scores: [String: Double],
        timestamp: Duration,
        doubleTap: inout DoubleTapDetector
    ) -> [SoundDetection] {
        let noiseConfidence = SoundKind.competingNoiseIdentifiers
            .compactMap { scores[$0] }
            .filter(\.isFinite)
            .max() ?? 0
        let hasCompetingNoise = noiseConfidence >= competingNoiseThreshold
        if hasCompetingNoise {
            doubleTap.reset()
        }

        var detections: [SoundDetection] = []
        for kind in SoundKind.allCases where kind != .doubleTap {
            if let confidence = scores[kind.soundAnalysisIdentifier],
               confidence.isFinite,
               confidence >= emissionConfidenceFloor {
                detections.append(SoundDetection(
                    sound: kind,
                    confidence: confidence,
                    timestamp: timestamp,
                    hasCompetingNoise: hasCompetingNoise
                ))
            }
        }

        if !hasCompetingNoise, let tapConfidence = scores[SoundKind.doubleTap.soundAnalysisIdentifier] {
            if let doubleTapDetection = doubleTap.observeTap(confidence: tapConfidence, at: timestamp) {
                detections.append(doubleTapDetection)
            }
        }

        return detections.sorted { $0.confidence > $1.confidence }
    }
}

/// A standing rule match that passed every false-trigger guard.
/// Callers MUST submit `command` into the normal `Pilot` pipeline so `ActionGuard` and `SafetyRules` always apply.
public struct SoundTriggerMatch: Sendable, Equatable {
    public var rule: StandingRule
    public var command: String
    public var sound: SoundKind
    public var confidence: Double
    public var timestamp: Duration

    public init(rule: StandingRule, command: String, sound: SoundKind, confidence: Double, timestamp: Duration) {
        self.rule = rule
        self.command = command
        self.sound = sound
        self.confidence = confidence
        self.timestamp = timestamp
    }
}

/// Pure, deterministic standing-rule matcher with strict false-trigger guards:
/// - Global opt-in toggle (`isEnabled`, off by default)
/// - Enabled rules with non-empty commands only
/// - Per-rule minimum confidence threshold (default 0.85)
/// - Active speech suppression (`isSpeechActive`)
/// - Unprotected speaker-playback echo suppression (`speakersMayEcho`)
/// - Same-window speech/typing competing noise suppression (`hasCompetingNoise`)
/// - Optional frontmost app / bundle ID filter (`appFilter`), with app-specific rules taking precedence over global ones
/// - Per-rule cooldown (default 3.0 s), preventing overlapping analysis windows from double-firing or falling through
public struct SoundTriggerEngine: Sendable {
    public static let defaultCooldown: Duration = .seconds(3)
    /// Shorter cooldown for repeatable non-risky navigation commands (scroll, zoom, next/previous tab or page).
    /// Still longer than the 750 ms analysis window so overlapping hops from one physical gesture never double-fire.
    public static let repeatableNavigationCooldown: Duration = .milliseconds(900)

    private static let repeatableNavigationPhrases: Set<String> = [
        "next tab", "previous tab", "next page", "previous page",
        "go back", "go forward", "navigate back", "navigate forward",
        "zoom in", "zoom out", "page up", "page down",
        "suumi sisse", "suumi välja",
    ]

    /// True when `command` is a repeatable, non-risky navigation command safe for a snappier cooldown.
    public static func isRepeatableNavigationCommand(_ command: String) -> Bool {
        let normalized = Grammar.normalize(command)
        guard !normalized.isEmpty, !Grammar.isCompound(normalized), !RiskWords.isRisky(command) else {
            return false
        }
        return Grammar.scrollDirection(normalized) != nil || repeatableNavigationPhrases.contains(normalized)
    }

    /// Returns the effective per-rule cooldown: `min(defaultCooldown, repeatableNavigationCooldown)` for repeatable
    /// non-risky navigation commands, and `defaultCooldown` for all other rules.
    public static func effectiveCooldown(for command: String, defaultCooldown: Duration = defaultCooldown) -> Duration {
        isRepeatableNavigationCommand(command) ? min(defaultCooldown, repeatableNavigationCooldown) : defaultCooldown
    }

    public var isEnabled: Bool
    public var rules: [StandingRule]
    public var cooldown: Duration
    private var lastFired: [UUID: Duration] = [:]

    public init(rules: [StandingRule] = [], isEnabled: Bool = false, cooldown: Duration = defaultCooldown) {
        self.rules = rules
        self.isEnabled = isEnabled
        self.cooldown = cooldown
    }

    public init(settings: SoundTriggerSettings, cooldown: Duration = defaultCooldown) {
        self.init(rules: settings.standingRules, isEnabled: settings.soundTriggersEnabled, cooldown: cooldown)
    }

    /// True only when sound triggers are opted in and at least one enabled rule has a non-empty command.
    /// The classifier stays completely idle when this is `false` (zero CPU overhead).
    public var isActive: Bool {
        isEnabled && rules.contains { $0.isEnabled && $0.hasCommand }
    }

    /// Updates rules and enabled state while preserving active cooldowns for surviving rules.
    public mutating func update(rules: [StandingRule], isEnabled: Bool) {
        self.rules = rules
        self.isEnabled = isEnabled
        let validIDs = Set(rules.map(\.id))
        lastFired = lastFired.filter { validIDs.contains($0.key) }
    }

    /// Clears recorded per-rule cooldown timestamps.
    public mutating func resetCooldowns() {
        lastFired.removeAll()
    }

    /// Evaluates one classified sound against the configured standing rules.
    public mutating func evaluate(
        sound: SoundKind,
        confidence: Double,
        timestamp: Duration,
        isSpeechActive: Bool,
        frontmostApp: String?,
        frontmostBundleID: String? = nil,
        speakersMayEcho: Bool = false,
        hasCompetingNoise: Bool = false
    ) -> SoundTriggerMatch? {
        guard isEnabled else { return nil }
        guard !isSpeechActive, !speakersMayEcho, !hasCompetingNoise else { return nil }
        guard confidence.isFinite, confidence >= 0 else { return nil }

        let candidates = rules.filter { rule in
            rule.isEnabled
                && rule.hasCommand
                && rule.sound == sound
                && confidence >= rule.minConfidence
                && rule.matchesApp(frontmostApp: frontmostApp, frontmostBundleID: frontmostBundleID)
        }
        guard !candidates.isEmpty else { return nil }

        // App-specific rules take precedence over global rules; user list order breaks ties.
        let winner = candidates.first(where: { $0.appFilter != nil }) ?? candidates[0]

        let ruleCooldown = Self.effectiveCooldown(for: winner.trimmedCommand, defaultCooldown: cooldown)
        if let previous = lastFired[winner.id] {
            if timestamp < previous || timestamp - previous < ruleCooldown {
                return nil
            }
        }

        lastFired[winner.id] = timestamp
        return SoundTriggerMatch(
            rule: winner,
            command: winner.trimmedCommand,
            sound: sound,
            confidence: confidence,
            timestamp: timestamp
        )
    }

    /// Convenience overload evaluating a `SoundDetection`.
    public mutating func evaluate(
        _ detection: SoundDetection,
        isSpeechActive: Bool,
        frontmostApp: String?,
        frontmostBundleID: String? = nil,
        speakersMayEcho: Bool = false
    ) -> SoundTriggerMatch? {
        evaluate(
            sound: detection.sound,
            confidence: detection.confidence,
            timestamp: detection.timestamp,
            isSpeechActive: isSpeechActive,
            frontmostApp: frontmostApp,
            frontmostBundleID: frontmostBundleID,
            speakersMayEcho: speakersMayEcho,
            hasCompetingNoise: detection.hasCompetingNoise
        )
    }
}

/// Deterministic commands for managing standing sound rules by voice or text.
public enum StandingRuleCommand: Sendable, Equatable {
    case add(sound: SoundKind, command: String, appFilter: String?)
    case list
    case remove(sound: SoundKind, appFilter: String?)
    case removeAll

    /// Builds a `StandingRule` when this command is `.add`.
    public func makeRule(id: UUID = UUID(), minConfidence: Double = StandingRule.defaultMinConfidence) -> StandingRule? {
        guard case .add(let sound, let command, let appFilter) = self else { return nil }
        return StandingRule(id: id, sound: sound, command: command, appFilter: appFilter,
                            isEnabled: true, minConfidence: minConfidence)
    }
}

/// Deterministic parser and state applier for standing sound-rule commands such as:
/// - "when I snap, send the draft"
/// - "in Mail, when I snap, send the draft"
/// - "when I snap in Mail, send the draft"
/// - "list sound rules" / "what are my standing rules?"
/// - "remove snap rule" / "remove snap rule in Mail" / "clear all sound rules"
public enum StandingRuleGrammar {
    /// Parses a standing-rule management command, or returns `nil` for ordinary tasks.
    public static func parse(_ request: String) -> StandingRuleCommand? {
        let stripped = stripLeadingFillersAndTrailingPunctuation(request)
        guard !stripped.isEmpty else { return nil }
        let lower = stripped.lowercased()

        if isListCommand(lower) { return .list }
        if isRemoveAllCommand(lower) { return .removeAll }
        if let remove = parseRemove(stripped, lower: lower) { return remove }
        if let add = parseAdd(stripped, lower: lower) { return add }
        return nil
    }

    /// Applies `command` to `rules` and returns a concise human-readable confirmation or listing.
    @discardableResult
    public static func apply(
        _ command: StandingRuleCommand,
        to rules: inout [StandingRule],
        soundTriggersEnabled: Bool
    ) -> String {
        switch command {
        case .add(let sound, let action, let appFilter):
            let normalizedFilter = StandingRule.normalizedFilter(appFilter)
            if let existingIndex = rules.firstIndex(where: {
                $0.sound == sound && $0.appFilter?.lowercased() == normalizedFilter?.lowercased()
            }) {
                rules[existingIndex].command = action
                rules[existingIndex].appFilter = normalizedFilter
                rules[existingIndex].isEnabled = true
            } else {
                rules.append(StandingRule(sound: sound, command: action, appFilter: normalizedFilter))
            }
            let scope = normalizedFilter.map { " in \($0)" } ?? ""
            let suffix = soundTriggersEnabled ? "" : " Turn on Sound triggers in Settings to enable it."
            return "Saved rule: when you \(sound.verbPhrase)\(scope), run “\(action)”." + suffix

        case .list:
            guard !rules.isEmpty else {
                return "No standing sound rules yet. Say something like “when I snap, send the draft”."
            }
            let lines = rules.map { rule -> String in
                let scope = rule.appFilter.map { " (\($0))" } ?? ""
                let status = rule.isEnabled ? "" : " [off]"
                return "• \(rule.sound.label)\(scope): “\(rule.trimmedCommand)”\(status)"
            }
            let header = soundTriggersEnabled ? "Sound trigger rules:" : "Sound trigger rules (currently off in Settings):"
            return ([header] + lines).joined(separator: "\n")

        case .remove(let sound, let appFilter):
            let normalizedFilter = StandingRule.normalizedFilter(appFilter)
            let before = rules.count
            rules.removeAll { rule in
                guard rule.sound == sound else { return false }
                if let normalizedFilter {
                    return rule.appFilter?.lowercased() == normalizedFilter.lowercased()
                }
                return true
            }
            let removed = before - rules.count
            let scope = normalizedFilter.map { " in \($0)" } ?? ""
            guard removed > 0 else {
                return "No \(sound.label.lowercased()) rule\(scope) found."
            }
            let noun = removed == 1 ? "rule" : "rules"
            return "Removed \(removed) \(sound.label.lowercased()) \(noun)\(scope)."

        case .removeAll:
            let count = rules.count
            guard count > 0 else { return "No sound trigger rules to remove." }
            rules.removeAll()
            let noun = count == 1 ? "rule" : "rules"
            return "Removed all \(count) sound trigger \(noun)."
        }
    }

    // MARK: - Parsing helpers

    private static let leadingFillers = [
        "hey superdive, ", "hey superdive ", "superdive, ", "superdive ",
        "please ", "can you ", "could you ", "would you ", "ok ", "okay ",
    ]

    private static let triggerPrefixes = [
        "whenever i ", "every time i ", "each time i ", "when i ", "if i ",
    ]

    /// Sound verb phrases ordered longest-first so "snap my fingers" matches before "snap".
    private static let addSoundPhrases: [(phrase: String, sound: SoundKind)] = [
        ("snap my fingers", .fingerSnap),
        ("snap fingers", .fingerSnap),
        ("finger snap", .fingerSnap),
        ("double-tap the table", .doubleTap),
        ("double tap the table", .doubleTap),
        ("double-tap the desk", .doubleTap),
        ("double tap the desk", .doubleTap),
        ("double-tap", .doubleTap),
        ("double tap", .doubleTap),
        ("tap twice", .doubleTap),
        ("clap my hands", .clap),
        ("clap hands", .clap),
        ("knock on the table", .knock),
        ("knock on the desk", .knock),
        ("whistle", .whistle),
        ("knock", .knock),
        ("clap", .clap),
        ("snap", .fingerSnap),
    ]

    /// Sound noun phrases used in remove commands, ordered longest-first.
    private static let removeSoundPhrases: [(phrase: String, sound: SoundKind)] = [
        ("finger snapping", .fingerSnap),
        ("finger snap", .fingerSnap),
        ("double-tap", .doubleTap),
        ("double tap", .doubleTap),
        ("snapping", .fingerSnap),
        ("clapping", .clap),
        ("whistling", .whistle),
        ("knocking", .knock),
        ("whistle", .whistle),
        ("knock", .knock),
        ("clap", .clap),
        ("snap", .fingerSnap),
    ]

    private static func stripLeadingFillersAndTrailingPunctuation(_ input: String) -> String {
        var slice = Substring(input.trimmingCharacters(in: .whitespacesAndNewlines))
        while let last = slice.last, ".!?".contains(last) {
            slice = slice.dropLast()
        }
        var changed = true
        while changed {
            changed = false
            let lower = slice.lowercased()
            for filler in leadingFillers where lower.hasPrefix(filler) {
                slice = slice.dropFirst(filler.count)
                changed = true
                break
            }
        }
        return String(slice).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isListCommand(_ lower: String) -> Bool {
        let prefixes = ["list ", "show ", "what are ", "tell me ", "view "]
        guard let rest = stripPrefix(lower, from: prefixes) else { return false }
        let target = stripOptionalWords(rest, words: ["all", "my", "the", "current", "active"])
        return ["sound rules", "standing rules", "sound triggers", "sound trigger rules", "trigger rules"].contains(target)
    }

    private static func isRemoveAllCommand(_ lower: String) -> Bool {
        let prefixes = ["remove ", "delete ", "clear ", "forget "]
        guard let rest = stripPrefix(lower, from: prefixes) else { return false }
        guard rest.hasPrefix("all ") else { return false }
        let target = stripOptionalWords(String(rest.dropFirst(4)), words: ["my", "the", "standing"])
        return ["sound rules", "standing rules", "sound triggers", "sound trigger rules", "trigger rules", "rules"]
            .contains(target) && (rest.contains("sound") || rest.contains("standing") || rest.contains("trigger"))
    }

    private static func parseRemove(_ original: String, lower: String) -> StandingRuleCommand? {
        let verbs = ["remove ", "delete ", "clear ", "forget "]
        guard let afterVerb = dropPrefixPreservingCase(original, lower: lower, prefixes: verbs) else { return nil }
        let afterArticle = dropPrefixPreservingCase(afterVerb, lower: afterVerb.lowercased(),
                                                    prefixes: ["all ", "the ", "my ", "a ", "an "]) ?? afterVerb
        let afterArticleLower = afterArticle.lowercased()
        guard let match = matchSoundPhrase(in: afterArticleLower, table: removeSoundPhrases) else { return nil }

        let remainder = String(afterArticle.dropFirst(match.phrase.count)).trimmingCharacters(in: .whitespaces)
        let remainderLower = remainder.lowercased()
        let ruleKeywords = ["sound trigger rule", "sound trigger rules", "standing rule", "standing rules",
                            "trigger rule", "trigger rules", "sound rule", "sound rules",
                            "rule", "rules", "trigger", "triggers"]
        guard let afterKeyword = dropPrefixPreservingCase(remainder, lower: remainderLower, prefixes: ruleKeywords) else {
            return nil
        }
        let trailing = afterKeyword.trimmingCharacters(in: .whitespaces)
        if trailing.isEmpty {
            return .remove(sound: match.sound, appFilter: nil)
        }
        guard let app = dropPrefixPreservingCase(trailing, lower: trailing.lowercased(),
                                                 prefixes: ["in ", "for ", "on "]) else {
            return nil
        }
        let cleanedApp = cleanAppFilter(app)
        guard !cleanedApp.isEmpty else { return nil }
        return .remove(sound: match.sound, appFilter: cleanedApp)
    }

    private static func parseAdd(_ original: String, lower: String) -> StandingRuleCommand? {
        var working = original
        var workingLower = lower
        var appFilter: String?

        // Optional leading app filter: "in Mail, when I snap, send the draft"
        if let leading = extractLeadingAppFilter(working, lower: workingLower) {
            appFilter = leading.app
            working = leading.rest
            workingLower = working.lowercased()
        }

        guard let afterTrigger = dropPrefixPreservingCase(working, lower: workingLower, prefixes: triggerPrefixes) else {
            return nil
        }
        let afterTriggerLower = afterTrigger.lowercased()
        guard let match = matchSoundPhrase(in: afterTriggerLower, table: addSoundPhrases) else {
            return nil
        }

        var remainder = String(afterTrigger.dropFirst(match.phrase.count))
        // Optional inline app filter before the separator: "when I snap in Mail, send the draft"
        if appFilter == nil, let inline = extractInlineAppFilter(remainder) {
            appFilter = inline.app
            remainder = inline.rest
        }

        let (hadSeparator, separated) = stripCommandSeparator(remainder)
        var command = unquote(separated)
        while let last = command.last, ".!?".contains(last) { command.removeLast() }
        command = command.trimmingCharacters(in: .whitespacesAndNewlines)

        guard command.count >= 2, command.lowercased() != "then" else { return nil }
        if !hadSeparator {
            // Without an explicit separator (",", ":", "then"), reject continuations of the sound clause
            // such as "when I snap a photo", "when I knock on the door", or "when I snap in Mail".
            let continuationStarts = ["a ", "an ", "the ", "my ", "your ", "in ", "on ", "at ", "to ", "of ", "with ", "for "]
            let commandLower = command.lowercased()
            if continuationStarts.contains(where: { commandLower.hasPrefix($0) }) { return nil }
        }
        return .add(sound: match.sound, command: command, appFilter: appFilter)
    }

    /// Matches "in <App>, when I …" or "when in <App>, when I …".
    private static func extractLeadingAppFilter(_ text: String, lower: String) -> (app: String, rest: String)? {
        let prefixes = ["when in ", "while in ", "in "]
        guard let afterIn = dropPrefixPreservingCase(text, lower: lower, prefixes: prefixes) else { return nil }
        for trigger in triggerPrefixes {
            for joiner in [", ", " "] {
                if let range = afterIn.range(of: joiner + trigger, options: .caseInsensitive) {
                    let rawApp = String(afterIn[..<range.lowerBound])
                    let app = cleanAppFilter(rawApp)
                    let triggerStart = afterIn.index(range.lowerBound, offsetBy: joiner.count)
                    let rest = String(afterIn[triggerStart...]).trimmingCharacters(in: .whitespaces)
                    if !app.isEmpty, rest.lowercased().hasPrefix(trigger) {
                        return (app, rest)
                    }
                }
            }
        }
        return nil
    }

    /// Matches " in <App>, <command>" or " in <App> then <command>" right after the sound phrase.
    private static func extractInlineAppFilter(_ remainder: String) -> (app: String, rest: String)? {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        guard let afterIn = dropPrefixPreservingCase(trimmed, lower: lower, prefixes: ["in ", "while in "]) else {
            return nil
        }
        let separators = [", ", "; ", ": ", " then "]
        for separator in separators {
            if let range = afterIn.range(of: separator, options: .caseInsensitive) {
                let app = cleanAppFilter(String(afterIn[..<range.lowerBound]))
                let rest = String(afterIn[range.lowerBound...])
                if !app.isEmpty {
                    return (app, rest)
                }
            }
        }
        return nil
    }

    private static func stripCommandSeparator(_ remainder: String) -> (hadSeparator: Bool, text: String) {
        var value = remainder.trimmingCharacters(in: .whitespaces)
        var hadSeparator = false
        let punctuation: Set<Character> = [",", ":", ";", "-", "—", "–"]
        while let first = value.first, punctuation.contains(first) {
            hadSeparator = true
            value = String(value.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if value.lowercased().hasPrefix("then ") {
            hadSeparator = true
            value = String(value.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        }
        return (hadSeparator, value)
    }

    private static func cleanAppFilter(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:;")))
        let lower = value.lowercased()
        if lower.hasPrefix("the ") { value = String(value.dropFirst(4)) }
        if value.lowercased().hasSuffix(" app") { value = String(value.dropLast(4)) }
        return value.trimmingCharacters(in: .whitespaces)
    }

    private static func matchSoundPhrase(
        in lower: String,
        table: [(phrase: String, sound: SoundKind)]
    ) -> (phrase: String, sound: SoundKind)? {
        for entry in table where lower.hasPrefix(entry.phrase) {
            let nextIndex = lower.index(lower.startIndex, offsetBy: entry.phrase.count)
            if nextIndex == lower.endIndex || !lower[nextIndex].isLetter {
                return entry
            }
        }
        return nil
    }

    private static func dropPrefixPreservingCase(_ original: String, lower: String, prefixes: [String]) -> String? {
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let nextIndex = lower.index(lower.startIndex, offsetBy: prefix.count)
            // Ensure whole-word match for keywords without trailing space.
            if !prefix.hasSuffix(" "), nextIndex < lower.endIndex, lower[nextIndex].isLetter {
                continue
            }
            return String(original.dropFirst(prefix.count))
        }
        return nil
    }

    private static func stripPrefix(_ text: String, from prefixes: [String]) -> String? {
        for prefix in prefixes where text.hasPrefix(prefix) {
            return String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func stripOptionalWords(_ text: String, words: [String]) -> String {
        var rest = text
        var changed = true
        while changed {
            changed = false
            for word in words where rest.hasPrefix(word + " ") {
                rest = String(rest.dropFirst(word.count + 1)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
        }
        return rest
    }

    private static func unquote(_ text: String) -> String {
        let pairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")]
        guard text.count >= 2, let first = text.first, let last = text.last else { return text }
        for (open, close) in pairs where first == open && last == close {
            let inner = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? text : inner
        }
        return text
    }
}
