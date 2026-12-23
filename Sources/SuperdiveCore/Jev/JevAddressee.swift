import Foundation

extension JevReflexes {
    /// The probability that `context.utterance` was said to Superdive, not to someone else, on a call, to oneself, or by
    /// a video or podcast. One text-only Noul (no screenshot): about 160 ms, 350 tokens in.
    public func addressed(_ context: AddressContext) async throws -> (probability: Double, latency: Duration) {
        let (state, questions) = Self.addressedRequest(context)
        // A bare "resume" stays with the Jev its limits are set for (`AddressPolicy`).
        let reply = try await (context.resumesTask ? client : listener).ask(state: state, questions: questions)
        guard let probability = reply["addressed"]?.noul else {
            throw SuperdiveError.invalidOutput("Jev did not answer addressed")
        }
        return (probability, reply.latency)
    }

    static func addressedRequest(_ context: AddressContext) -> (JevValue, [JevNamedQuestion]) {
        var fields = [JevField("utterance", .string(context.utterance)),
                      JevField("frontmost_app", .string(context.frontmostApp ?? "unknown"))]
        fields.append(JevField("active_task", context.activeTask.map(JevValue.string) ?? .string("none")))
        if let request = context.lastRequest { fields.append(JevField("last_request", .string(request))) }
        if let seconds = context.secondsSinceLastCommand {
            fields.append(JevField("seconds_since_last_command", .number(Double(seconds))))
        }
        fields.append(JevField("in_call", .bool(context.inCall)))
        guard context.resumesTask else {
            return (.object(fields), [JevNamedQuestion("addressed", .noul(instructions: addressedInstructions))])
        }
        fields.append(JevField("active_task_paused", .bool(true)))
        return (.object(fields), [JevNamedQuestion("addressed", .noul(instructions: addressedInstructions + resumeInstructions))])
    }

    /// Added when the words only tell a paused task to go on.
    static let resumeInstructions = """
         `active_task` is paused, and the assistant waits to be told to go on with it: "resume", "continue", "keep \
        going" or "jätka" tell it that. "Go ahead" or "carry on" may also be said to a person who is about to speak or \
        leave.
        """

    static let addressedInstructions = """
        The user talks to a voice assistant that operates their Mac, over a microphone that also hears the room. \
        Is `utterance` meant for the assistant? \
        Yes when it tells the assistant what to do on the Mac, asks it something, answers it, corrects it or complains \
        about what it did, or continues, refines or repeats `last_request`. \
        Short commands and fragments count ("scroll down", "the other one", "a bit more", "in a new tab", "now the \
        blue one"), and so do rambling ones with fillers. Speech recognition may cut sentences short or mishear a word. \
        No when it only makes sense said to another person (family, a colleague, someone on the phone), is a remark to \
        oneself that asks for nothing, or comes from a video, a podcast or a call. \
        Something to do in the room and not on the Mac is said to a person. \
        `utterance` may be in any language, often Estonian ("ava Safari", "keri alla" and "ei, see teine" are commands).
        """
}
