import Foundation
import SuperdiveCore

/// What the review card shows for a risky step: a question, the specific verb on the approve button
/// (never "OK"), the countdown wording, and the real destination and content where the plan says them.
struct ReviewSummary: Equatable, Sendable {
    struct Row: Equatable, Sendable, Identifiable {
        var label: String
        var value: String
        var emphasized: Bool = false
        var id: String { label }
    }

    /// "Send email to Anna Kask?"
    var title: String
    /// "Send email"
    var approve: String
    /// "Cancel" for risky steps, "Not now" for bring-forward cards.
    var cancel: String = "Cancel"
    /// "Sending" (as in "Sending in 8s")
    var countdownVerb: String
    var rows: [Row]
    /// Sensitive data findings detected in the step or earlier typed text for a send/pay step. Never holds raw secrets.
    var sensitiveFindings: [SensitiveDataScanner.Finding] = []

    /// The explicit bring-forward card shown when a background step cannot run behind the user's windows.
    /// Never counts down; an unanswered card declines.
    static func bringForward(step: Step, app: String, reason: String) -> ReviewSummary {
        ReviewSummary(
            title: HUDCopy.bringForwardTitle(app: app, reason: reason),
            approve: "Bring forward",
            cancel: "Not now",
            countdownVerb: "",
            rows: [
                Row(label: "In", value: app),
                Row(label: "Action", value: step.summary),
            ]
        )
    }

    static let previewLimit = 140
    /// The row for a recipient the plan typed, when the screen's recipient field couldn't be read.
    static let typedRecipientLabel = "To (as typed)"
    /// The highlighted row naming any sensitive data categories and safely masked snippets.
    static let sensitiveDataLabel = "Sensitive data"

    /// Builds the card for `step`, reading earlier `type` steps of `plan` (before `index`) for the
    /// recipient, subject and message. `app` is the app the task is working in, when known. `place` is where the step
    /// acts as the screen shows it: the front app and its window's title (the "In" row, always shown when known), and
    /// the recipient field's real value, which names the recipient in place of what the plan typed into it (a typed
    /// "Anna" the app completed to someone else shows as that someone). Without that value, what the plan typed is
    /// only what was typed: its row says so ("To (as typed)"), and the title doesn't name it.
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
        let typedRecipient = typedInto(["to", "recipient", "recipients"])
        let action = Verb.classify(step: step, app: app)
        /// Who the step really goes to, read off the screen. Only a step that sends has one: a To field elsewhere in the
        /// window says nothing about a Delete or a Pay.
        let recipient = action.takesRecipient ? place?.shownRecipient : nil
        let subject = typedInto(["subject"])
        let message = typedInto(["body", "message", "reply", "comment", "post", "text"])
            ?? typed.last(where: { $0.text != typedRecipient && $0.text != subject })?.text

        var rawFindings = step.sensitiveFindings
        if let text = step.text {
            rawFindings.append(contentsOf: SensitiveDataScanner.scan(text).map(\.finding))
        }
        if action.takesRecipient || action.approve == "Pay" || SafetyRules.sendsContent(label: nil, target: step.target) {
            for earlierStep in typed {
                if let text = earlierStep.text {
                    rawFindings.append(contentsOf: SensitiveDataScanner.scan(text).map(\.finding))
                }
            }
        }
        let findings = SensitiveDataScanner.unique(rawFindings)

        let safeRecipient = recipient.map(SensitiveDataScanner.redact(in:))
        let safeTypedRecipient = typedRecipient.map(SensitiveDataScanner.redact(in:))
        let safeSubject = subject.map(SensitiveDataScanner.redact(in:))
        let safeMessage = message.map(SensitiveDataScanner.redact(in:))
        var displayStep = step
        displayStep.text = step.text.map(SensitiveDataScanner.redact(in:))
        displayStep.sensitiveFindings = []

        var rows: [Row] = []
        if !findings.isEmpty {
            rows.append(Row(label: Self.sensitiveDataLabel, value: SensitiveDataScanner.summary(of: findings),
                            emphasized: true))
        }
        if let safeRecipient {
            rows.append(Row(label: "To", value: safeRecipient))
        } else if let safeTypedRecipient {
            // The app may have completed it to someone else: not shown as where it goes.
            rows.append(Row(label: Self.typedRecipientLabel, value: safeTypedRecipient))
        }
        if let safeSubject { rows.append(Row(label: "Subject", value: safeSubject)) }
        if let safeMessage { rows.append(Row(label: "Message", value: "“\(preview(safeMessage))”")) }
        if let total = price(in: [step.target, displayStep.text, safeMessage].compactMap { $0 }) {
            rows.append(Row(label: "Total", value: total))
        }
        // Several items selected where a delete acts: the card says how many go.
        let deletedItems = action.deletes ? place?.selectedItems.flatMap { $0 > 1 ? $0 : nil } : nil
        if let deletedItems { rows.append(Row(label: "Items", value: "\(deletedItems)")) }
        // What the Guard is asked about: the control found and, when another app owns it, that app (`Pilot.asFound`).
        // Typed content doesn't say it, so it is never left out.
        rows.append(Row(label: "Action", value: displayStep.summary))
        if let destination = place?.line(app: app) {
            rows.insert(Row(label: "In", value: destination), at: 0)
        }

        let title: String
        if let safeRecipient, action.takesRecipient {
            title = "\(action.approve) to \(safeRecipient)?"
        } else if let deletedItems {
            title = "\(action.approve) \(deletedItems) items?"
        } else if !findings.isEmpty {
            if step.kind == .type {
                title = "Type sensitive data?"
            } else if !action.isGeneric {
                title = "\(action.approve) with sensitive data?"
            } else {
                title = "\(displayStep.summary)?"
            }
        } else if action.isGeneric {
            title = "\(displayStep.summary)?"
        } else {
            title = "\(action.approve)?"
        }
        return ReviewSummary(title: title, approve: action.approve, countdownVerb: action.progressive, rows: rows,
                             sensitiveFindings: findings)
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

        /// Deletes, trashes, removes or erases.
        var deletes: Bool { approve == "Delete" }

        static let messagingApps = SendApps.messaging
        static let mailApps = SendApps.mail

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
            // Keys by what they press, not how the plan spelled them: "cmd+backspace", "⌘⌫" and "cmd+del" delete too.
            if step.kind == .key, let chord = step.keys.flatMap(KeyChord.init(parsing:)), SafetyRules.deletes(chord) {
                return Verb(approve: "Delete", progressive: "Deleting", takesRecipient: false, isGeneric: false)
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
            case .drag: "Drag"
            case .draw: "Draw"
            case .clearDrawings: "Clear drawings"
            default: "Click"
            }
            return Verb(approve: verb, progressive: "Going ahead", takesRecipient: false, isGeneric: true)
        }
    }
}

/// Where a reviewed step acts, as the screen shows it when the review is asked: the front app, the title of its
/// focused window (a conversation, a draft's subject, a document), and the value of that window's recipient field (To,
/// Recipients), read through Accessibility.
struct ReviewPlace: Equatable, Sendable {
    var app: String?
    var window: String?
    var recipient: String?
    /// How many items the focused list or view has selected (Finder's files): what a delete there deletes.
    var selectedItems: Int?

    static let titleLimit = 60
    static let recipientLimit = 120

    /// The recipient field's value on one line, shortened; nil when it is empty.
    var shownRecipient: String? {
        let flat = (recipient ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return nil }
        guard flat.count > Self.recipientLimit else { return flat }
        return String(flat.prefix(Self.recipientLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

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
