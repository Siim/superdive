import Foundation

/// Reflexes that can check several literal conditions about one observation in a single request.
/// `JevReflexes` asks them as Nouls in one Jev call; other Reflexes fall back to one `doneWhen` verdict per condition.
protocol ConditionReflexes: Reflexes {
    /// The probability each of `conditions` is true in `observation`, in order, plus the usage of the request.
    func conditions(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage)
}

extension JevReflexes: ConditionReflexes {
    func conditions(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage) {
        guard !conditions.isEmpty else { return ([], Usage()) }
        let questions = Self.conditionQuestions(conditions)
        let reply = try await client.ask(state: Self.verdictState(observation), image: observation.frame, questions: questions)
        var probabilities: [Double] = []
        probabilities.reserveCapacity(questions.count)
        for question in questions {
            guard let value = reply[question.name]?.noul else {
                throw SuperdiveError.invalidOutput("Jev returned no \(question.name)")
            }
            probabilities.append(value)
        }
        return (probabilities, reply.usage)
    }

    /// One Noul per condition, named `when0`, `when1`, …
    static func conditionQuestions(_ conditions: [String]) -> [JevNamedQuestion] {
        guard !conditions.isEmpty else { return [] }
        var questions: [JevNamedQuestion] = []
        questions.reserveCapacity(conditions.count)
        for index in conditions.indices {
            questions.append(JevNamedQuestion(
                Self.conditionName(index),
                .noul(instructions: "Is this true in `screen`: \(conditions[index])")
            ))
        }
        return questions
    }

    @inline(__always)
    private static func conditionName(_ index: Int) -> String {
        switch index {
        case 0: "when0"
        case 1: "when1"
        case 2: "when2"
        case 3: "when3"
        default: "when\(index)"
        }
    }
}

/// Reflexes that report Jev token usage on `pick` calls (lookalike disambiguation).
protocol PickUsageReflexes: Reflexes {
    func pickWithUsage(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double, usage: Usage)
}

extension JevReflexes: PickUsageReflexes {}

extension Reflexes {
    /// Checks `conditions` in one request when the Reflexes support it, else as `doneWhen` verdicts
    /// (direct single call when `conditions.count == 1`, parallel task group when `conditions.count > 1`).
    func check(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage) {
        guard !conditions.isEmpty else { return ([], Usage()) }
        if let batched = self as? any ConditionReflexes {
            return try await batched.conditions(conditions, in: observation)
        }
        if conditions.count == 1 {
            let result = try await verdict(ReflexAsk(doneWhen: conditions[0], screen: false), in: observation)
            return ([result.done ?? 0], result.usage)
        }
        return try await withThrowingTaskGroup(of: (Int, Double, Usage).self) { group in
            for index in conditions.indices {
                let condition = conditions[index]
                group.addTask {
                    let result = try await self.verdict(ReflexAsk(doneWhen: condition, screen: false), in: observation)
                    return (index, result.done ?? 0, result.usage)
                }
            }
            var probabilities = Array(repeating: 0.0, count: conditions.count)
            var inputTokens = 0
            var outputTokens = 0
            for try await (index, probability, verdictUsage) in group {
                probabilities[index] = probability
                inputTokens += verdictUsage.input
                outputTokens += verdictUsage.output
            }
            return (probabilities, Usage(input: inputTokens, output: outputTokens))
        }
    }

    /// Disambiguates lookalike `candidates`, returning Jev token usage when the Reflexes report it.
    func pickMeasured(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double, usage: Usage) {
        if let measured = self as? any PickUsageReflexes {
            return try await measured.pickWithUsage(candidates, for: target)
        }
        let picked = try await pick(candidates, for: target)
        return (picked.index, picked.probability, Usage())
    }
}
