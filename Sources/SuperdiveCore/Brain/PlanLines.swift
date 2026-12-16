import Foundation

/// The streamed plan format: one compact Step JSON object per line, then `{"end":true,"reply":…,"more":…}`.
enum PlanLine: Equatable {
    case step(Step)
    case end(reply: String?, more: Bool)
    /// A whole `{"reply":…,"steps":[…],"more":…}` object on one line (the one-shot format), accepted as a fallback.
    case plan(Plan)
    /// Blank lines, code fences and prose. Prose can't become an action, and the turn still needs its end line.
    case skip

    /// Parses and validates one line. `index` is the step's position in the turn, for messages and the step cap.
    /// `kind` names the harness in messages. `imageSize` is the pixel size of the screenshot the turn sent, nil when it
    /// sent none: `at` and `path` become fractions of it. Every failure is `SuperdiveError.invalidOutput`.
    static func parse(_ raw: String, index: Int, maxSteps: Int, kind: HarnessKind = .claudeCode,
                      imageSize: CGSize? = nil) throws -> PlanLine {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("{") else { return .skip }
        guard var object = HarnessJSON.object(line) else {
            throw SuperdiveError.invalidOutput("\(kind.label) wrote a line that isn't a step.")
        }
        if object["end"] as? Bool == true {
            let reply = (object["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard object["more"] == nil || object["more"] is NSNull || object["more"] as? Bool != nil,
                  object["reply"] == nil || object["reply"] is NSNull || object["reply"] is String else {
                throw SuperdiveError.invalidOutput("\(kind.label) wrote an end line Superdive can't read.")
            }
            return .end(reply: reply?.isEmpty == false ? reply : nil, more: object["more"] as? Bool ?? false)
        }
        if object["kind"] == nil, object["steps"] is [Any] {
            return .plan(try PlanDecoding.plan(from: object, kind: kind, maxSteps: maxSteps, imageSize: imageSize))
        }
        guard index < maxSteps else { throw SuperdiveError.invalidOutput(PlanDecoding.describe(.tooManySteps(index + 1))) }
        // Common slips: "key" for "keys", "points" for "path".
        if object["keys"] == nil, let key = object["key"] { object["keys"] = key }
        object["key"] = nil
        if object["path"] == nil, let points = object["points"] { object["path"] = points }
        object["points"] = nil
        var step: Step
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            step = try JSONDecoder().decode(Step.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("step \(index + 1) of the plan isn't a step Superdive can read")
        }
        do { step = try step.inFractions(of: imageSize) } catch let error as PlanError {
            throw SuperdiveError.invalidOutput(PlanDecoding.describe(error.atStep(index)))
        }
        return .step(try StepValidation.validated(step, index: index))
    }
}

/// The same rules as `Plan.validated`, one step at a time, plus the `unless` branches.
enum StepValidation {
    static let maxContingencies = 2
    static let maxContingencySteps = 3

    static func validated(_ step: Step, index: Int) throws -> Step {
        var result: Step
        do { result = try Plan(steps: [step]).validated(maxSteps: 1).steps[0] } catch let error as PlanError {
            throw SuperdiveError.invalidOutput(PlanDecoding.describe(error.atStep(index)))
        }
        result.unless = try contingencies(step.unless, step: index)
        return result
    }

    /// Checks every step's branches after `Plan.validated`, which leaves them alone.
    static func validated(_ plan: Plan) throws -> Plan {
        var plan = plan
        for index in plan.steps.indices {
            plan.steps[index].unless = try contingencies(plan.steps[index].unless, step: index)
        }
        return plan
    }

    static func contingencies(_ branches: [Contingency], step index: Int) throws -> [Contingency] {
        func bad(_ why: String) -> SuperdiveError { .invalidOutput("step \(index + 1) of the plan has \(why)") }
        guard branches.count <= maxContingencies else { throw bad("more than \(maxContingencies) unless branches") }
        return try branches.map { branch in
            let when = branch.when.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !when.isEmpty else { throw bad("an unless branch with no condition") }
            guard (1...maxContingencySteps).contains(branch.steps.count) else {
                throw bad("an unless branch with \(branch.steps.count) steps")
            }
            guard branch.steps.allSatisfy(\.unless.isEmpty) else { throw bad("nested unless branches") }
            let steps: [Step]
            do { steps = try Plan(steps: branch.steps).validated(maxSteps: maxContingencySteps).steps } catch {
                throw bad("an unless branch with an incomplete step")
            }
            return Contingency(when: when, steps: steps)
        }
    }
}

extension PlanError {
    /// The same error for a step at `index` instead of 0.
    func atStep(_ index: Int) -> PlanError {
        switch self {
        case .tooManySteps: self
        case .missingField(_, let field): .missingField(step: index, field: field)
        case .badKeys(_, let keys): .badKeys(step: index, keys: keys)
        case .badCoordinates(_, let field): .badCoordinates(step: index, field: field)
        case .noScreenshot: .noScreenshot(step: index)
        case .badStyle(_, let style): .badStyle(step: index, style: style)
        case .tooManyTargets(_, let count): .tooManyTargets(step: index, count: count)
        }
    }
}

/// Joins text deltas into lines. A delta may end anywhere: mid-line, mid-character (a surrogate pair split across
/// two deltas reaches here as two sentinels, see `HarnessJSON.objectAllowingLoneSurrogates`), or between a CR and LF.
struct PlanLineAssembler {
    private var pending = ""

    /// Appends a delta and returns the lines it completed, without their line breaks.
    mutating func append(_ text: String) -> [String] {
        pending += text
        var lines: [String] = []
        while let newline = pending.firstIndex(where: Self.isLineBreak) {
            lines.append(Self.repairingSurrogates(String(pending[..<newline])))
            pending.removeSubrange(...newline)
        }
        return lines
    }

    /// LF and CR only: U+2028, U+2029 and U+0085 may sit unescaped inside a JSON string.
    static func isLineBreak(_ character: Character) -> Bool {
        character == "\n" || character == "\r" || character == "\r\n"
    }

    /// Ends the current line (a text block or the message ended). Nil when nothing is pending.
    mutating func flush() -> String? {
        defer { pending = "" }
        return pending.isEmpty ? nil : Self.repairingSurrogates(pending)
    }

    /// Replaces each surrogate sentinel pair with its character, and a lone sentinel with U+FFFD.
    static func repairingSurrogates(_ text: String) -> String {
        guard text.unicodeScalars.contains(HarnessJSON.surrogateSentinel) else { return text }
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        func surrogate(at index: Int) -> UInt32? {
            guard index + 4 < scalars.count, scalars[index] == HarnessJSON.surrogateSentinel else { return nil }
            let hex = String(String.UnicodeScalarView(scalars[(index + 1)...(index + 4)]))
            guard let value = UInt32(hex, radix: 16), (0xD800...0xDFFF).contains(value) else { return nil }
            return value
        }
        var index = 0
        while index < scalars.count {
            guard let high = surrogate(at: index) else {
                output.append(scalars[index])
                index += 1
                continue
            }
            if high < 0xDC00, let low = surrogate(at: index + 5), low >= 0xDC00,
               let scalar = Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)) {
                output.append(scalar)
                index += 10
            } else {
                output.append("\u{FFFD}")
                index += 5
            }
        }
        return String(output)
    }
}

extension HarnessJSON {
    /// A noncharacter (reserved for internal use) that stands in for a lone surrogate escape, followed by its hex.
    static let surrogateSentinel = Unicode.Scalar(0xFDD0 as UInt32)!

    /// Like `object`, but a JSON string holding half a surrogate pair (`"\ud83d"`, the rest in the next delta)
    /// still parses: each lone `\uD800`–`\uDFFF` escape becomes the sentinel plus its four hex digits.
    static func objectAllowingLoneSurrogates(_ line: String) -> [String: Any]? {
        if let object = object(line) { return object }
        guard line.contains("\\u") else { return nil }
        let bytes = Array(line.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + 16)
        func hex4(_ start: Int) -> UInt32? {
            guard start + 3 < bytes.count else { return nil }
            return UInt32(String(decoding: bytes[start...(start + 3)], as: UTF8.self), radix: 16)
        }
        var index = 0
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count else {
                output.append(bytes[index])
                index += 1
                continue
            }
            guard bytes[index + 1] == UInt8(ascii: "u"), let value = hex4(index + 2) else {
                output += bytes[index...(index + 1)] // any other escape, including an escaped backslash
                index += 2
                continue
            }
            if (0xD800...0xDBFF).contains(value), index + 11 < bytes.count, bytes[index + 6] == UInt8(ascii: "\\"),
               bytes[index + 7] == UInt8(ascii: "u"), let low = hex4(index + 8), (0xDC00...0xDFFF).contains(low) {
                output += bytes[index...(index + 11)]
                index += 12
            } else if (0xD800...0xDFFF).contains(value) {
                output += Array("\\uFDD0".utf8) + Array(String(format: "%04X", value).utf8)
                index += 6
            } else {
                output += bytes[index...(index + 5)]
                index += 6
            }
        }
        return object(String(decoding: output, as: UTF8.self))
    }
}
