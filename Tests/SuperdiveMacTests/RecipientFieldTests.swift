import Foundation
import Testing
@testable import SuperdiveMac

/// An element tree as Accessibility shows it, for the recipient search. Each node is itself (as an `AXUIElement` is),
/// and knows its parent.
private final class Node: Equatable {
    let fields: RecipientField.Fields
    let value: String?
    let children: [Node]
    weak var parent: Node?

    init(_ role: String, _ labels: [String] = [], subrole: String? = nil, value: String? = nil, _ children: [Node] = []) {
        fields = RecipientField.Fields(role: role, subrole: subrole, labels: labels)
        self.value = value
        self.children = children
        for child in children { child.parent = self }
    }

    static func == (lhs: Node, rhs: Node) -> Bool { lhs === rhs }

    /// Every node under this one, breadth first.
    var count: Int { 1 + children.reduce(0) { $0 + $1.count } }
}

/// The recipient found under `window` for the focus at `focused`, and every value the search read, and how many nodes
/// it looked at.
private func search(_ window: Node, focused: Node? = nil,
                    limit: Int = 400) -> (recipient: String?, valuesRead: [String], looked: Int) {
    var read: [String] = []
    var looked = 0
    let found = RecipientField.find(from: window, focused: focused, limit: limit, parent: \.parent, children: \.children,
                                    fields: { node in
        looked += 1
        return node.fields
    }, value: { node in
        if let value = node.value { read.append(value) }
        return node.value
    })
    return (found, read, looked)
}

private func recipient(in window: Node, focused: Node? = nil, limit: Int = 400) -> String? {
    search(window, focused: focused, limit: limit).recipient
}

/// A compose pop-up of a web mail client: its To field after `controls` other controls, and its body.
private func popUp(to: String, controls: Int = 5, body: Node = Node("AXTextArea", ["Message Body"])) -> Node {
    Node("AXGroup", ["New Message"], (0..<controls).map { Node("AXButton", ["Format \($0)"]) } + [
        Node("AXTextField", ["To recipients"], value: to),
        Node("AXTextField", ["Subject"], value: "Lunch"),
        body,
    ])
}

@Suite struct RecipientFieldTests {
    @Test func readsTheToFieldOfAMailDraft() {
        let draft = Node("AXWindow", ["New Message"], [
            Node("AXToolbar", [], [Node("AXButton", ["Send"])]),
            Node("AXGroup", [], [
                Node("AXStaticText", ["To:"], value: "To:"),
                Node("AXTextField", ["To:"], value: "Anna Tamm <anna.tamm@old.example>"),
                Node("AXTextField", ["Cc:"], value: "boss@example.com"),
                Node("AXTextField", ["Subject:"], value: "Running late"),
            ]),
        ])
        let found = search(draft)
        #expect(found.recipient == "Anna Tamm <anna.tamm@old.example>")
        #expect(found.valuesRead == ["Anna Tamm <anna.tamm@old.example>"], "only the recipient field's value is read")
    }

    @Test func aTokenFieldGivesItsTokens() {
        let draft = Node("AXWindow", [], [
            Node("AXTokenField", ["To recipients"], value: "\u{FFFC}\u{FFFC}", [
                Node("AXButton", ["Anna Tamm"]),
                Node("AXButton", ["Mart Kask"]),
            ]),
        ])
        #expect(recipient(in: draft) == "Anna Tamm, Mart Kask")
    }

    @Test func tokensAndTextTypedBesideThemAreAllNamed() {
        // Reply all, with "Anna" typed but not yet a token when Send is reviewed: the message goes to all three.
        let draft = Node("AXWindow", [], [
            Node("AXTextField", ["To:"], value: "\u{FFFC}\u{FFFC}Anna", [
                Node("AXButton", ["Bob Kask"]),
                Node("AXButton", ["Mart Kask"]),
            ]),
        ])
        #expect(recipient(in: draft) == "Bob Kask, Mart Kask, Anna")
        #expect(RecipientField.recipients(value: "\u{FFFC}Anna", tokens: ["Bob Kask"]) == "Bob Kask, Anna")
        #expect(RecipientField.recipients(value: "\u{FFFC} Anna", tokens: ["Bob Kask"]) == "Bob Kask, Anna")
        #expect(RecipientField.recipients(value: "Anna, \u{FFFC}", tokens: ["Bob Kask"]) == "Anna, Bob Kask")
        // A token's name is tidied like the text.
        #expect(RecipientField.recipients(value: "\u{FFFC}", tokens: [" Bob  Kask "]) == "Bob Kask")
    }

    @Test func tokensThatDontMatchTheirMarksNameNoOne() {
        // Two tokens in the field, one read: naming only Bob would hide Mart.
        #expect(RecipientField.recipients(value: "\u{FFFC}\u{FFFC}Anna", tokens: ["Bob Kask"]) == nil)
        #expect(RecipientField.recipients(value: "\u{FFFC}Anna", tokens: []) == nil)
        #expect(RecipientField.recipients(value: "\u{FFFC}", tokens: [""]) == nil)
        let secret = Node("AXWindow", [], [
            Node("AXTokenField", ["To"], value: "\u{FFFC}\u{FFFC}", [
                Node("AXButton", ["Bob Kask"]),
                Node("AXTextField", subrole: "AXSecureTextField", value: "secret"),
            ]),
        ])
        #expect(recipient(in: secret) == nil)
    }

    @Test func tokensBesideTypedTextWithoutMarksAreKept() {
        // A field whose value doesn't mark its tokens: the tokens, then what was typed.
        #expect(RecipientField.recipients(value: "Anna", tokens: ["Bob Kask"]) == "Bob Kask, Anna")
        // One whose value already spells out every token.
        #expect(RecipientField.recipients(value: "Bob Kask, Anna", tokens: ["Bob Kask"]) == "Bob Kask, Anna")
        #expect(RecipientField.recipients(value: nil, tokens: ["Bob Kask", "Anna"]) == "Bob Kask, Anna")
    }

    @Test func otherAddressFieldsAndEmptyOnesSayNothing() {
        let draft = Node("AXWindow", [], [
            Node("AXTextField", ["Cc:"], value: "boss@example.com"),
            Node("AXTextField", ["Reply-To:"], value: "me@example.com"),
            Node("AXTextField", ["To:"], value: "  "),
            Node("AXButton", ["To"]),
        ])
        #expect(recipient(in: draft) == nil)
    }

    @Test func aSecureFieldIsNeverRead() {
        // A payment form: a secure "Recipient" field before the real one.
        let form = Node("AXWindow", [], [
            Node("AXTextField", ["Recipient"], subrole: "AXSecureTextField", value: "1234"),
            Node("AXGroup", [], [Node("AXTextField", ["Recipient"], value: "Anna Tamm")]),
        ])
        let found = search(form)
        #expect(found.recipient == "Anna Tamm")
        #expect(!found.valuesRead.contains("1234"), "a secure field's value is never read")
        let tokens = Node("AXWindow", [], [
            Node("AXTokenField", ["To"], [Node("AXTextField", subrole: "AXSecureTextField", value: "secret")]),
        ])
        #expect(recipient(in: tokens) == nil)
    }

    @Test func twoDraftsThatDisagreeNameNoOne() {
        // Two compose pop-ups in one browser window: the card can't tell which one the step sends.
        let window = Node("AXWindow", [], [
            Node("AXGroup", [], [Node("AXTextField", ["To recipients"], value: "anna@a.example")]),
            Node("AXGroup", [], [Node("AXTextField", ["To recipients"], value: "bob@b.example")]),
        ])
        #expect(recipient(in: window) == nil)
        // The same recipient twice (a field and its echo) still counts.
        let echo = Node("AXWindow", [], [
            Node("AXTextField", ["To"], value: "anna@a.example"),
            Node("AXGroup", [], [Node("AXComboBox", ["Recipients"], value: "anna@a.example")]),
        ])
        #expect(recipient(in: echo) == "anna@a.example")
    }

    @Test func theDraftThatHoldsTheFocusIsTheOneNamed() {
        // Two compose pop-ups in one browser window, Anna's first: the Send step is in Bob's, where the focus is.
        let bobsBody = Node("AXTextArea", ["Message Body"])
        let window = Node("AXWindow", ["Inbox - Gmail"], [
            Node("AXWebArea", ["Gmail"], [Node("AXGroup", [], [popUp(to: "Anna <anna@a.example>"),
                                                                popUp(to: "Bob <bob@b.example>", body: bobsBody)])]),
        ])
        let found = search(window, focused: bobsBody)
        #expect(found.recipient == "Bob <bob@b.example>")
        #expect(!found.valuesRead.contains("Anna <anna@a.example>"), "the other draft is never read")
        // With the focus in neither, the two still name no one.
        #expect(recipient(in: window) == nil)
        // The focus in the To field itself, or on one of its tokens.
        let token = Node("AXButton", ["Mart Kask"])
        let field = Node("AXTokenField", ["To"], value: "\u{FFFC}", [token])
        let mail = Node("AXWindow", [], [Node("AXGroup", [], [field]), Node("AXTextField", ["To"], value: "someone else")])
        #expect(recipient(in: mail, focused: field) == "Mart Kask")
        #expect(recipient(in: mail, focused: token) == "Mart Kask")
    }

    @Test func aSearchCutShortNamesNoOne() {
        // The same two pop-ups, the focus in neither: a search that stops after Anna's To field can't know Bob's says
        // otherwise.
        let window = Node("AXWindow", [], [popUp(to: "Anna <anna@a.example>"), popUp(to: "Bob <bob@b.example>")])
        #expect(recipient(in: window, limit: 10) == nil)
        let one = Node("AXWindow", [], [popUp(to: "Anna <anna@a.example>"), Node("AXGroup", [], [Node("AXButton", ["Help"])])])
        #expect(recipient(in: one) == "Anna <anna@a.example>")
        #expect(recipient(in: one, limit: 9) == nil, "stopped with more left to look at")
    }

    @Test func aLongBodyDoesNotUseUpTheSearch() {
        // A reply in Mail quoting a long thread: the focus is in the body, whose content isn't searched, so the header's
        // To field is reached well inside the budget.
        let thread = (0..<2000).map { Node("AXGroup", [], [Node("AXStaticText", value: "quoted line \($0)")]) }
        let body = Node("AXWebArea", ["Message body"], thread)
        let window = Node("AXWindow", ["Re: Lunch"], [
            Node("AXScrollArea", [], [
                Node("AXGroup", [], [Node("AXTextField", ["To:"], value: "Anna Tamm"), Node("AXTextField", ["Subject:"])]),
                body,
            ]),
        ])
        #expect(window.count > 4000)
        let found = search(window, focused: body)
        #expect(found.recipient == "Anna Tamm")
        #expect(found.looked < 20)
        // Text fields' own children (a search field's buttons, text runs) aren't searched either.
        let searchField = Node("AXTextField", ["Search"], [Node("AXTextField", ["To"], value: "not a draft")])
        #expect(recipient(in: Node("AXWindow", [], [searchField])) == nil)
    }

    @Test func aFocusOutsideTheWindowSearchesAllOfIt() {
        let elsewhere = Node("AXTextField", ["Search"])
        let window = Node("AXWindow", [], [Node("AXGroup", [], [Node("AXTextField", ["To"], value: "Anna")])])
        #expect(recipient(in: window, focused: elsewhere) == "Anna")
    }

    @Test func recipientLabels() {
        for label in ["To", "To:", "to recipients", "Recipients", "Recipient", "Recipients:"] {
            #expect(RecipientField.isRecipientLabel(label), "\(label)")
        }
        for label in ["Reply-To:", "Bcc", "Cc recipients", "From:", "Total", "Tomorrow", "Send to everyone", "",
                      "Recipient PIN", "Recipient's bank", "To Anna", "Add recipients"] {
            #expect(!RecipientField.isRecipientLabel(label), "\(label)")
        }
    }

    @Test func theSearchIsBounded() {
        var deep = Node("AXTextField", ["To:"], value: "Anna")
        for _ in 0..<50 { deep = Node("AXGroup", [], [deep]) }
        #expect(recipient(in: deep, limit: 400) == "Anna")
        #expect(recipient(in: deep, limit: 20) == nil)
        let late = RecipientField.find(from: deep, deadline: .now - .seconds(1), children: \.children, fields: \.fields,
                                       value: \.value)
        #expect(late == nil)
    }
}
