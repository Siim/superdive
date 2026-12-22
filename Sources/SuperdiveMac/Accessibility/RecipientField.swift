import ApplicationServices
import Foundation
import SuperdiveCore

/// Where a step that sends acts, read through Accessibility when its review is asked: the focused window's title, and
/// the value of the recipient field (a text or token field labelled To or Recipients) of the draft that holds the focus.
/// The review card shows that value, which is where the message really goes, not the words the Brain typed.
///
/// Like every other reader here it never reads a secure field: one is skipped without reading its value.
public enum RecipientField {
    /// What the search reads of every element. Never its value: that is read only for a recipient field and its tokens.
    public struct Fields: Sendable, Equatable {
        public var role: String?
        public var subrole: String?
        /// Its title, description and placeholder, and the text of its title element ("To:" beside the field).
        public var labels: [String]

        public init(role: String?, subrole: String? = nil, labels: [String] = []) {
            self.role = role
            self.subrole = subrole
            self.labels = labels
        }

        var isSecure: Bool { AXRules.isSecure(role: role, subrole: subrole) }
    }

    /// The roles a recipient field has.
    static let roles: Set<String> = ["AXTextField", "AXTokenField", "AXComboBox", "AXTextArea"]

    /// The whole labels a recipient field has, in lower case with punctuation dropped.
    static let recipientLabels: Set<String> = ["to", "to recipient", "to recipients", "recipient", "recipients"]

    /// Whether `label` names a recipient field: the whole label is "To", "To:", "To recipients", "Recipients" or
    /// "Recipient", in any case. Not Cc, Bcc, From or Reply-To, nor a label that only mentions one ("Recipient PIN",
    /// "Send to everyone").
    public static func isRecipientLabel(_ label: String) -> Bool {
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
        return recipientLabels.contains(words)
    }

    /// Where a token field's value has an object replacement character: one per token, in order.
    static let tokenMark: Character = "\u{FFFC}"

    /// Everyone the field names, on one line: its tokens (each address a token field shows) and the text typed beside
    /// them that hasn't become a token yet, in the order the field shows them. A token field's value holds a
    /// `tokenMark` where each token sits; each takes the next token's name. Nil when it names no one, or when the marks
    /// and the tokens read don't match up: naming only some of the recipients would be worse than naming none.
    static func recipients(value: String?, tokens: [String]) -> String? {
        func clean(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ",; "))
        }
        let value = value ?? ""
        let names = tokens.map(clean)
        let marks = value.filter { $0 == tokenMark }.count
        guard marks > 0 else {
            let typed = clean(value)
            let tokenNames = names.filter { !$0.isEmpty }
            // A value of plain text (a text field), or tokens with nothing typed. Tokens and typed text whose value
            // doesn't mark where the tokens sit: the tokens, then the text, unless it already names them all.
            if tokenNames.isEmpty { return typed.isEmpty ? nil : typed }
            if typed.isEmpty { return tokenNames.joined(separator: ", ") }
            let folded = typed.lowercased()
            if tokenNames.allSatisfy({ folded.contains($0.lowercased()) }) { return typed }
            return (tokenNames + [typed]).joined(separator: ", ")
        }
        guard marks == names.count, !names.contains(where: \.isEmpty) else { return nil }
        var everyone: [String] = []
        var next = names.makeIterator()
        for (index, typed) in value.split(separator: tokenMark, omittingEmptySubsequences: false).enumerated() {
            if index > 0, let token = next.next() { everyone.append(token) }
            let text = clean(String(typed))
            if !text.isEmpty { everyone.append(text) }
        }
        return everyone.joined(separator: ", ")
    }

    /// Roles whose children are their own text (lines, runs, a search field's buttons), never a recipient field: the
    /// search doesn't go into them.
    static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXStaticText"]

    /// How many ancestors of the focus the search climbs before it gives the focus up and searches all of the root.
    static let maxDepth = 64

    /// The value of the recipient field of the draft that holds `focused`, under `root`.
    ///
    /// The search starts at the focus and widens one ancestor at a time (`parent`) up to `root`, each time searching
    /// only what it hasn't yet, breadth first: the recipient field nearest the focus is its own draft's, so another
    /// draft in the same window (two compose pop-ups in a browser) never answers for it, however the two are laid out.
    /// Text isn't searched into (`textRoles`), nor is a focused web area (a draft's body, a long quoted thread). With no
    /// focus under `root`, all of `root` is searched.
    ///
    /// It looks at no more than `limit` elements in all and stops at `deadline`. `fields` is read for every element;
    /// `value` only for a recipient field and its tokens. Secure fields are skipped unread. Nil when there is none, it
    /// is empty, two recipient fields as near the focus say different things (two drafts in one window, the focus in
    /// neither: the card can't tell which one the step sends), or the search was cut short before it could tell: a
    /// field it didn't reach might name someone else.
    public static func find<Element: Equatable>(from root: Element, focused: Element? = nil, limit: Int = 400,
                                                deadline: ContinuousClock.Instant? = nil,
                                                parent: (Element) -> Element? = { _ in nil },
                                                children: (Element) -> [Element], fields: (Element) -> Fields,
                                                value: (Element) -> String?) -> String? {
        // The focus and its ancestors, innermost first, up to `root`; just `root` when the focus isn't under it.
        var chain: [Element] = []
        var next = focused
        while let element = next, chain.count < maxDepth {
            chain.append(element)
            if element == root { break }
            next = parent(element)
        }
        if chain.last != root { chain = [root] }
        var visited = 0
        /// The subtree the last round searched, left out of the next one.
        var searched: Element?
        for start in chain {
            var queue = [start]
            var index = 0
            var found: String?
            while index < queue.count {
                if visited >= limit { return nil }
                if let deadline, ContinuousClock.now >= deadline { return nil }
                let element = queue[index]
                index += 1
                visited += 1
                let read = fields(element)
                if read.isSecure { continue }
                guard let role = read.role, roles.contains(role), read.labels.contains(where: isRecipientLabel) else {
                    let isText = read.role.map(textRoles.contains) ?? false
                    let isBody = element == focused && read.role == "AXWebArea"
                    if !isText, !isBody { queue += children(element).filter { $0 != searched } }
                    continue
                }
                // A recipient field: its children are its tokens.
                let tokens = children(element).compactMap { token -> String? in
                    let tokenFields = fields(token)
                    guard !tokenFields.isSecure else { return nil }
                    if let read = value(token), !read.allSatisfy(\.isWhitespace) { return read }
                    return tokenFields.labels.first
                }
                guard let names = recipients(value: value(element), tokens: tokens) else { continue }
                if let found, found != names { return nil }
                found = names
            }
            if let found { return found }
            searched = start
        }
        return nil
    }

    /// Dedicated GCD queue so blocking AX IPC never runs on the Swift cooperative thread pool.
    private static let queue = DispatchQueue(label: "com.superdive.accessibility.recipient", qos: .userInitiated)

    /// Async counterpart to `read(pid:timeout:budget:)` running on a dedicated GCD queue off the cooperative pool.
    public static func readAsync(pid: pid_t, timeout: Float = 0.25,
                                 budget: Duration = .milliseconds(300)) async -> (window: String?, recipient: String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: read(pid: pid, timeout: timeout, budget: budget))
            }
        }
    }

    /// The front window of the app with `pid`: its title, and the value of the recipient field of the draft that holds
    /// the app's focus, read live with a short Accessibility timeout per call and `budget` for the whole search. Runs off
    /// the main thread. Nothing for a hidden app.
    public static func read(pid: pid_t, timeout: Float = 0.25, budget: Duration = .milliseconds(300),
                            hidden: HiddenApps = .shared) -> (window: String?, recipient: String?) {
        guard pid > 0, pid != AX.ownPID, !hidden.hides(pid: pid) else { return (nil, nil) }
        return autoreleasepool {
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, timeout)
            let appValues = AX.values(application, AX.cfFocusedWindowAndElementAttributes)
            guard let window = AX.element(appValues[0]) else { return (nil, nil) }
            AXUIElementSetMessagingTimeout(window, timeout)
            let title = AX.string(AX.attribute(window, AX.title))
            let focused = AX.element(appValues[1])
            let titleElement = "AXTitleUIElement"
            let attributes = [AX.role, AX.subrole, AX.title, AX.description, AX.placeholder, titleElement]
            let recipient = find(from: window, focused: focused, deadline: .now + budget, parent: { element in
                AXUIElementSetMessagingTimeout(element, timeout)
                return AX.element(AX.attribute(element, AX.cfParent))
            }, children: { element in
                AXUIElementSetMessagingTimeout(element, timeout)
                return AX.children(element, limit: 100)
            }, fields: { element in
                AXUIElementSetMessagingTimeout(element, timeout)
                let values = AX.values(element, attributes)
                var labels = [values[2], values[3], values[4]].compactMap(AX.string)
                if let label = AX.element(values[5]) {
                    AXUIElementSetMessagingTimeout(label, timeout)
                    labels += AX.values(label, AX.cfValueTitleAttributes).compactMap(AX.string)
                }
                return Fields(role: AX.string(values[0]), subrole: AX.string(values[1]), labels: labels)
            }, value: { element in
                AXUIElementSetMessagingTimeout(element, timeout)
                return AX.string(AX.attribute(element, AX.cfValue))
            })
            return (title, recipient)
        }
    }
}
