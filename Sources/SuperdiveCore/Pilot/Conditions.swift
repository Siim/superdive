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
        let probabilities = try questions.map { question in
            guard let value = reply[question.name]?.noul else {
                throw SuperdiveError.invalidOutput("Jev returned no \(question.name)")
            }
            return value
        }
        return (probabilities, reply.usage)
    }

    /// One Noul per condition, named `when0`, `when1`, …
    static func conditionQuestions(_ conditions: [String]) -> [JevNamedQuestion] {
        conditions.enumerated().map { index, condition in
            JevNamedQuestion("when\(index)", .noul(instructions: "Is this true in `screen`: \(condition)"))
        }
    }
}

/// Reflexes that report Jev token usage on `pick` calls (lookalike disambiguation).
protocol PickUsageReflexes: Reflexes {
    func pickWithUsage(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double, usage: Usage)
}

extension JevReflexes: PickUsageReflexes {}

extension Reflexes {
    /// Checks `conditions` in one request when the Reflexes support it, else as concurrent `doneWhen` verdicts.
    func check(_ conditions: [String], in observation: Observation) async throws -> (probabilities: [Double], usage: Usage) {
        if let batched = self as? any ConditionReflexes {
            return try await batched.conditions(conditions, in: observation)
        }
        return try await withThrowingTaskGroup(of: (Int, Verdict).self) { group in
            for (index, condition) in conditions.enumerated() {
                group.addTask { (index, try await self.verdict(ReflexAsk(doneWhen: condition, screen: false), in: observation)) }
            }
            var probabilities = Array(repeating: 0.0, count: conditions.count)
            var usage = Usage()
            for try await (index, verdict) in group {
                probabilities[index] = verdict.done ?? 0
                usage = usage + verdict.usage
            }
            return (probabilities, usage)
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
