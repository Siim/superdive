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
        `utterance` was heard by an always-on microphone at a Mac where the user talks naturally to a desktop voice \
        assistant that can both operate the Mac and answer questions about the screen or anything else. \
        Is it said to the assistant? Answer yes for: any command or request to act on the Mac (open, click, type, \
        scroll, search, draw, send, fix, control); any question or request for information, explanation, summary, \
        status, or help (with or without a question mark, e.g. asking what something means, why something happened, \
        what is on screen, asking about a topic, or checking if the assistant hears or sees something); or any \
        correction, follow-up, or continuation of `active_task` or a recent command (small `seconds_since_last_command`). \
        Answer no only when it is clearly speech not directed at the assistant: talking to another person in the room \
        or on a call (especially when `in_call` is true), casual personal remarks to oneself with no question or ask, \
        or audio from a video, podcast, music, or TV. \
        `utterance` may be in any language (such as English, Estonian, or mixed-language commands and questions); \
        judge it by intent regardless of language.
        """
}
