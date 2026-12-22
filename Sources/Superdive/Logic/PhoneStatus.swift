import Foundation
import struct SuperdiveCore.HiddenApp
import struct SuperdiveCore.RemoteMacStatus

/// What the paired phone may be told. It gets the Mac's status over the local network, every few seconds and long after a
/// task is over, so nothing of a hidden app goes into it: not its name, whoever wrote it ("Signal is in the way", which the
/// HUD says to the user at the Mac, or the answer to "which apps are hidden from Superdive"), and not the answer of a task
/// that was let see one.
extension RemoteMacStatus {
    private static let unnamedApp = "a hidden app"
    static let answerStays = "The answer is on your Mac: it comes from an app you hide from Superdive."

    /// This status without anything of the apps in `hidden` (the user's whole list, whatever a task may see for now). The
    /// request keeps its words: those are the user's own. `showedHiddenApp`: the user let its task see one, by a click at
    /// the Mac, so that is where they are.
    func leavingOut(_ hidden: [HiddenApp], showedHiddenApp: Bool) -> RemoteMacStatus {
        let names = hidden.map { Self.bare($0.name) }.filter { !$0.isEmpty }
        guard !names.isEmpty else { return self }
        func app(_ name: String?) -> String? {
            name.flatMap { name in names.contains { $0.caseInsensitiveCompare(Self.bare(name)) == .orderedSame } ? nil : name }
        }
        func words(_ text: String?) -> String? { text.map { Self.unnaming(names, in: $0) } }
        var status = self
        status.frontmostApp = app(frontmostApp)
        status.lastReply = showedHiddenApp ? lastReply.map { _ in Self.answerStays } : words(lastReply)
        status.lastError = showedHiddenApp ? lastError.map { _ in Self.answerStays } : words(lastError)
        if var review = pendingReview {
            review.summary = Self.unnaming(names, in: review.summary)
            review.app = app(review.app)
            review.warning = words(review.warning)
            status.pendingReview = review
        }
        return status
    }

    /// Some apps start their name with an invisible mark (WhatsApp does), which sentences leave out.
    private static func bare(_ name: String) -> String { name.trimmingCharacters(in: .alphanumerics.inverted) }

    /// `text` with each name in it replaced: written as the app writes it ("3 new messages" isn't Messages), at the start
    /// of a word, with the ending it has there ("Signaliga"). A word too many is better than a name.
    private static func unnaming(_ names: [String], in text: String) -> String {
        names.reduce(text) { text, name in
            var result = "", rest = text[...]
            while let found = rest.range(of: name) {
                result += rest[..<found.lowerBound]
                let isInsideAWord = result.last.map { $0.isLetter || $0.isNumber } ?? false
                if isInsideAWord {
                    result += rest[found]
                    rest = rest[found.upperBound...]
                } else {
                    result += result.isEmpty ? "A hidden app" : unnamedApp
                    rest = rest[found.upperBound...].drop { $0.isLetter }
                }
            }
            return result + rest
        }
    }
}
