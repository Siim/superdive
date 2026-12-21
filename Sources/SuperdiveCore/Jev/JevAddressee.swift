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
        `utterance` was heard on an always-on mic at a Mac with a desktop voice assistant that operates the Mac \
        and answers questions. Is it directed at the assistant? \
        Yes: commands or requests to act on the Mac (open, click, type, scroll, search, draw, send, fix); \
        questions or requests for info, explanation, summary, status, or help (with or without a question mark, \
        about the screen or any topic); or follow-ups/corrections to `active_task` or a recent command (small `seconds_since_last_command`). \
        No: speech to another person or on a call (especially if `in_call` is true), self-talk with no ask, or media/video/podcast audio. \
        `utterance` may be in any language (e.g. English, Estonian, or mixed); judge it by intent regardless of language.
        """
}
