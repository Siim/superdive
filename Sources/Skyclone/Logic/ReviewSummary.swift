import Foundation
import SkycloneCore

/// What the review card shows for a risky step: a question, the specific verb on the approve button
/// (never "OK"), the countdown wording, and the real destination and content where the plan says them.
struct ReviewSummary: Equatable, Sendable {
    struct Row: Equatable, Sendable, Identifiable {
        var label: String
        var value: String
        var id: String { label }
    }

    /// "Send email to Anna Kask?"
    var title: String
    /// "Send email"
    var approve: String
    /// "Sending" (as in "Sending in 8s")
    var countdownVerb: String
    var rows: [Row]

    static let previewLimit = 140

    /// Builds the card for `step`, reading earlier `type` steps of `plan` (before `index`) for the
    /// recipient, subject and message. `app` is the app the task is working in, when known. `place` is where the step
    /// acts as the screen shows it (the front app and its window's title); it names the destination ("In") when the
    /// plan typed no recipient.
    static func make(step: Step, plan: Plan?, index: Int?, app: String?, place: ReviewPlace? = nil) -> ReviewSummary {
        let earlier: [Step] = {
            guard let plan else { return [] }
            let end = min(index ?? plan.steps.count, plan.steps.count)
            return Array(plan.steps.prefix(end))
        }()
        let typed = earlier.filter { $0.kind == .type && !($0.text ?? "").isEmpty }
        let app = place?.app ?? app ?? earlier.last(where: { $0.kind == .openApp })?.app

        func typedInto(_ words: [String]) -> String? {
            typed.last { step in
                let target = (step.target ?? "").lowercased()
                return words.contains { matchesWord($0, in: target) }
            }?.text
        }
        let recipient = typedInto(["to", "recipient", "recipients"])
        let subject = typedInto(["subject"])
        let message = typedInto(["body", "message", "reply", "comment", "post", "text"])
            ?? typed.last(where: { $0.text != recipient && $0.text != subject })?.text

        let action = Verb.classify(step: step, app: app)
        var rows: [Row] = []
        if let recipient { rows.append(Row(label: "To", value: recipient)) }
        if let subject { rows.append(Row(label: "Subject", value: subject)) }
        if let message { rows.append(Row(label: "Message", value: "“\(preview(message))”")) }
        if let total = price(in: [step.target, step.text, message].compactMap { $0 }) {
            rows.append(Row(label: "Total", value: total))
        }
        if rows.isEmpty { rows.append(Row(label: "Action", value: step.summary)) }
        if recipient == nil, let destination = place?.line(app: app) {
            rows.insert(Row(label: "In", value: destination), at: 0)
        }

        let title: String
        if let recipient, action.takesRecipient {
            title = "\(action.approve) to \(recipient)?"
        } else if action.isGeneric {
            title = "\(step.summary)?"
        } else {
            title = "\(action.approve)?"
        }
        return ReviewSummary(title: title, approve: action.approve, countdownVerb: action.progressive, rows: rows)
    }

    static func preview(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard flat.count > previewLimit else { return flat }
        return String(flat.prefix(previewLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The first amount of money in `texts`, e.g. "€24.90" or "$120".
    static func price(in texts: [String]) -> String? {
        let pattern = #"([$€£¥]\s?\d[\d,]*(?:\.\d{1,2})?|\d[\d,]*(?:\.\d{1,2})?\s?(?:EUR|USD|GBP|€))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for text in texts {
            let range = NSRange(text.startIndex..., in: text)
            if let match = regex.firstMatch(in: text, range: range), let found = Range(match.range, in: text) {
                return String(text[found])
            }
        }
        return nil
    }

    private static func matchesWord(_ word: String, in text: String) -> Bool {
        text.split(whereSeparator: { !$0.isLetter }).contains { $0 == word }
    }

    struct Verb: Equatable {
        var approve: String
        var progressive: String
        var takesRecipient: Bool
        var isGeneric: Bool

        static let messagingApps = ["messages", "slack", "whatsapp", "telegram", "discord", "signal", "teams"]
        static let mailApps = ["mail", "outlook", "spark", "mimestream", "superhuman", "gmail"]

        static func classify(step: Step, app: String?) -> Verb {
            // Only the control's description and the keys say what the action does. Typed text doesn't
            // ("send me the report" in a message body is not a Send button).
            let words = [step.target, step.keys].compactMap { $0 }.joined(separator: " ").lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            let phrase = " " + words.joined(separator: " ") + " "
            // Whole words and phrases only, so "unsubscribe" is not "subscribe" and "postcode" is not "post".
            func has(_ candidates: String...) -> Bool { candidates.contains { phrase.contains(" \($0) ") } }
            let appName = (app ?? "").lowercased()
            let noun: String? = mailApps.contains(where: appName.contains) ? "email"
                : messagingApps.contains(where: appName.contains) ? "message" : nil

            if step.kind == .key, let keys = step.keys?.lowercased(), keys.hasSuffix("return") || keys.hasSuffix("enter") {
                // Return sends in mail and chat apps; elsewhere say what it is.
                guard let noun else {
                    return Verb(approve: "Press \(step.keys ?? "Return")", progressive: "Going ahead", takesRecipient: false,
                                isGeneric: true)
                }
                return Verb(approve: "Send \(noun)", progressive: "Sending", takesRecipient: true, isGeneric: false)
            }
            if has("send") {
                return Verb(approve: noun.map { "Send \($0)" } ?? "Send", progressive: "Sending", takesRecipient: true, isGeneric: false)
            }
            if has("delete", "trash", "remove", "erase") {
                return Verb(approve: "Delete", progressive: "Deleting", takesRecipient: false, isGeneric: false)
            }
            if has("buy", "pay", "purchase", "place order", "checkout", "check out", "subscribe", "order now") {
                return Verb(approve: "Pay", progressive: "Paying", takesRecipient: false, isGeneric: false)
            }
            if has("post", "publish", "tweet", "share") {
                return Verb(approve: "Post", progressive: "Posting", takesRecipient: true, isGeneric: false)
            }
            if has("submit") {
                return Verb(approve: "Submit", progressive: "Submitting", takesRecipient: true, isGeneric: false)
            }
            let verb: String = switch step.kind {
            case .openApp: "Open \(step.app ?? "app")"
            case .type: "Type it"
            case .key: "Press \(step.keys ?? "keys")"
            case .doubleClick: "Double-click"
            case .rightClick: "Right-click"
            case .scroll: "Scroll"
            default: "Click"
            }
            return Verb(approve: verb, progressive: "Going ahead", takesRecipient: false, isGeneric: true)
        }
    }
}

/// Where a reviewed step acts, as the screen shows it when the review is asked: the front app and the title of its
/// focused window (a conversation, a draft's subject, a document).
struct ReviewPlace: Equatable, Sendable {
    var app: String?
    var window: String?

    static let titleLimit = 60

    /// The card's "In" line: the window's title and the app, without saying the app twice. Nil when nothing is known.
    func line(app fallback: String?) -> String? {
        let app = (self.app ?? fallback)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = window?.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) ?? ""
        let short = title.count > Self.titleLimit
            ? String(title.prefix(Self.titleLimit - 1)).trimmingCharacters(in: .whitespaces) + "…" : title
        guard let app, !app.isEmpty else { return short.isEmpty ? nil : short }
        if short.isEmpty || title.localizedCaseInsensitiveCompare(app) == .orderedSame { return app }
        if title.localizedCaseInsensitiveContains(app) { return short }
        return "\(short) · \(app)"
    }
}
