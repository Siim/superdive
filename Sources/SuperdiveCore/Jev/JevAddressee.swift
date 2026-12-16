import Foundation

extension JevReflexes {
    /// The probability that `context.utterance` was said to Superdive, not to someone else, on a call, to oneself, or by
    /// a video or podcast. One text-only Noul (no screenshot): about 160 ms, 350 tokens in.
    public func addressed(_ context: AddressContext) async throws -> (probability: Double, latency: Duration) {
        let (state, questions) = Self.addressedRequest(context)
        let reply = try await client.ask(state: state, questions: questions)
        guard let probability = reply["addressed"]?.noul else {
            throw SuperdiveError.invalidOutput("Jev did not answer addressed")
        }
        return (probability, reply.latency)
    }

    static func addressedRequest(_ context: AddressContext) -> (JevValue, [JevNamedQuestion]) {
        var fields = [JevField("utterance", .string(context.utterance)),
                      JevField("frontmost_app", .string(context.frontmostApp ?? "unknown"))]
        fields.append(JevField("active_task", context.activeTask.map(JevValue.string) ?? .string("none")))
        if let seconds = context.secondsSinceLastCommand {
            fields.append(JevField("seconds_since_last_command", .number(Double(seconds))))
        }
        fields.append(JevField("in_call", .bool(context.inCall)))
        return (.object(fields), [JevNamedQuestion("addressed", .noul(instructions: addressedInstructions))])
    }

    static let addressedInstructions = """
        `utterance` was heard by an always-on microphone at a Mac with a voice assistant that operates the computer. \
        Is it said to the assistant: a direct command to open, click, type, scroll, navigate, draw, search, or control \
        the Mac, a question for it, or a correction or follow-up to `active_task` or a very recent command \
        (small `seconds_since_last_command`)? \
        Answer no for words said to another person in the room or on a call, thinking aloud, or speech from a video, \
        podcast, music or TV. \
        `utterance` may be in any language (such as English, Estonian, or mixed-language commands); judge it by intent \
        regardless of language.
        """
}
