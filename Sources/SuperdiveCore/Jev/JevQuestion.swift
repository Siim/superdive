import Foundation

/// One option of a Choice question. Jev reads `label` as the answer key and `description` as its meaning.
public struct JevOption: Sendable, Equatable {
    public var label: String
    public var description: String

    public init(_ label: String, _ description: String) {
        self.label = label
        self.description = description
    }
}

/// A typed Jev question. Instructions refer to state keys in backticks, e.g. "the Send button in `screen`".
public enum JevQuestion: Sendable, Equatable {
    /// Probability (0...1) that the statement holds.
    case noul(instructions: String)
    /// One of up to 255 options. Order matters: Jev leans toward the first option.
    case choice(instructions: String, options: [JevOption])
    /// A level on an ordered scale; `levels[i]` describes level `i`.
    case score(instructions: String, levels: [String])
    /// Where something is in an image. Always returns a box, so pair it with a visibility Noul.
    case box(instructions: String)

    public static let maxOptions = 255

    var instructions: String {
        switch self {
        case .noul(let text), .choice(let text, _), .score(let text, _), .box(let text): text
        }
    }

    var isBox: Bool {
        if case .box = self { return true }
        return false
    }

    var json: JevValue {
        switch self {
        case .noul(let instructions):
            ["type": "noul", "instructions": .string(instructions)]
        case .choice(let instructions, let options):
            ["type": "choice", "instructions": .string(instructions),
             "criteria": .object(options.map { JevField($0.label, .string($0.description)) })]
        case .score(let instructions, let levels):
            ["type": "score", "instructions": .string(instructions), "criteria": .array(levels.map(JevValue.string))]
        case .box(let instructions):
            ["type": "box", "instructions": .string(instructions)]
        }
    }
}

/// A question with the name its answer comes back under.
public struct JevNamedQuestion: Sendable, Equatable {
    public var name: String
    public var question: JevQuestion

    public init(_ name: String, _ question: JevQuestion) {
        self.name = name
        self.question = question
    }
}

/// One typed answer.
public enum JevAnswer: Sendable, Equatable {
    case noul(Double)
    case choice(String, confidence: Double?, probabilities: [String: Double])
    case score(Double, confidence: Double?, legend: [String: String], probabilities: [String: Double])
    case box(JevBox, confidence: Double?)

    public var noul: Double? {
        if case .noul(let value) = self { return value }
        return nil
    }

    public var choice: String? {
        if case .choice(let value, _, _) = self { return value }
        return nil
    }

    public var score: Double? {
        if case .score(let value, _, _, _) = self { return value }
        return nil
    }

    public var box: JevBox? {
        if case .box(let value, _) = self { return value }
        return nil
    }

    public var confidence: Double? {
        switch self {
        case .noul: nil
        case .choice(_, let confidence, _), .score(_, let confidence, _, _), .box(_, let confidence): confidence
        }
    }

    public var probabilities: [String: Double] {
        switch self {
        case .choice(_, _, let probabilities), .score(_, _, _, let probabilities): probabilities
        case .noul, .box: [:]
        }
    }
}

/// A decoded Jev reply plus client-side timing.
public struct JevResponse: Sendable, Equatable {
    /// The resolved model, e.g. "jev-1.14.0".
    public var model: String?
    public var answers: [String: JevAnswer]
    public var usage: Usage
    /// Wall time of the whole `ask`, including a retry.
    public var latency: Duration
    /// 1, or 2 when the request was retried after 429/529.
    public var attempts: Int

    public init(model: String?, answers: [String: JevAnswer], usage: Usage, latency: Duration = .zero, attempts: Int = 1) {
        self.model = model
        self.answers = answers
        self.usage = usage
        self.latency = latency
        self.attempts = attempts
    }

    public subscript(name: String) -> JevAnswer? { answers[name] }

    /// Decodes the reply body. Throws `SuperdiveError.invalidOutput` for unknown or malformed answers.
    public static func decode(_ data: Data) throws -> JevResponse {
        let wire: WireResponse
        do {
            wire = try JSONDecoder().decode(WireResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Jev reply is not valid JSON")
        }
        var answers: [String: JevAnswer] = [:]
        for (name, answer) in wire.answers {
            answers[name] = try answer.typed(name: name)
        }
        let usage = Usage(input: wire.usage?.input_tokens ?? 0, output: wire.usage?.output_tokens ?? 0)
        return JevResponse(model: wire.model, answers: answers, usage: usage)
    }
}

private struct WireResponse: Decodable {
    var model: String?
    var answers: [String: WireAnswer]
    var usage: WireUsage?
}

private struct WireUsage: Decodable {
    var input_tokens: Int?
    var output_tokens: Int?
}

private struct WireAnswer: Decodable {
    var type: String
    var noul: Double?
    var choice: String?
    var score: Double?
    var box: JevBox?
    var confidence: Double?
    var probabilities: [String: Double]?
    var legend: [String: String]?

    func typed(name: String) throws -> JevAnswer {
        func missing(_ field: String) -> SuperdiveError {
            .invalidOutput("Jev answer \(name) has no \(field)")
        }
        switch type {
        case "noul":
            guard let noul else { throw missing("noul") }
            return .noul(noul)
        case "choice":
            guard let choice else { throw missing("choice") }
            return .choice(choice, confidence: confidence, probabilities: probabilities ?? [:])
        case "score":
            guard let score else { throw missing("score") }
            return .score(score, confidence: confidence, legend: legend ?? [:], probabilities: probabilities ?? [:])
        case "box":
            guard let box else { throw missing("box") }
            return .box(box, confidence: confidence)
        default:
            throw SuperdiveError.invalidOutput("Jev answer \(name) has unknown type \(type)")
        }
    }
}
