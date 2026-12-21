import CoreGraphics
import Foundation

/// Pure decisions about Accessibility elements, kept apart from the AX calls so they can be tested.
public enum AXRules {
    /// Roles that are controls by themselves, whether or not they advertise AXPress.
    public static let actionableRoles: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXMenuButton",
        "AXPopUpButton", "AXTextField", "AXTextArea", "AXComboBox", "AXCell", "AXTab", "AXSlider",
        "AXDisclosureTriangle", "AXIncrementor", "AXColorWell", "AXDockItem", "AXSearchField",
    ]

    /// Roles that end an upward walk: nothing above them is the control under the point.
    public static let boundaryRoles: Set<String> = ["AXWindow", "AXApplication", "AXSheet", "AXDrawer", "AXSystemWide"]

    /// Roles whose children a summary never needs: the control itself is the answer.
    public static let leafRoles: Set<String> = [
        "AXButton", "AXStaticText", "AXTextField", "AXTextArea", "AXSecureTextField", "AXCheckBox", "AXRadioButton",
        "AXSlider", "AXImage", "AXIncrementor", "AXMenuButton", "AXPopUpButton", "AXComboBox", "AXDisclosureTriangle",
        "AXLink", "AXColorWell", "AXSearchField", "AXValueIndicator", "AXMenuItem",
    ]

    /// Layout roles that never take a click themselves, so a walk can skip reading their actions.
    public static let structuralRoles: Set<String> = [
        "AXWindow", "AXSheet", "AXDrawer", "AXSplitGroup", "AXScrollArea", "AXToolbar", "AXTabGroup", "AXLayoutArea",
        "AXList", "AXTable", "AXOutline", "AXBrowser", "AXWebArea", "AXSplitter", "AXScrollBar", "AXApplication",
        "AXColumn", "AXMenuBar", "AXMenu",
    ]

    /// Whether `verdict` could depend on the element's actions, i.e. whether a walk must read them.
    public static func needsActions(role: String, inWebArea: Bool) -> Bool {
        if actionableRoles.contains(role) { return true }
        if structuralRoles.contains(role) { return false }
        if role == "AXStaticText" || role == "AXHeading" { return inWebArea }
        return true
    }

    /// Leaf roles inside web content that browsers mark pressable because an ancestor is (Chrome's
    /// "click ancestor"). The real target is further up, so these are only a fallback.
    public static let webLeafRoles: Set<String> = ["AXStaticText", "AXImage", "AXInlineTextBox"]

    public enum Verdict: Equatable, Sendable {
        case actionable
        /// Pressable, but likely a piece of a bigger control. Used only when nothing better is above it.
        case fallback
        case no
    }

    /// Whether an element is something a click means. In native apps: a whitelisted role or AXPress.
    /// Inside an AXWebArea the whitelist is not enough to rule things out, because clickable `<div>`s show up as
    /// AXGroup: a group with AXPress or a link-like subrole counts too.
    public static func verdict(role: String, subrole: String?, actions: [String], inWebArea: Bool) -> Verdict {
        if role == "AXWebArea" || boundaryRoles.contains(role) { return .no }
        if actionableRoles.contains(role) { return .actionable }
        let pressable = actions.contains("AXPress")
        guard inWebArea else { return pressable ? .actionable : .no }
        if isLinkLike(subrole) { return .actionable }
        guard pressable else { return .no }
        return webLeafRoles.contains(role) ? .fallback : .actionable
    }

    public static func isLinkLike(_ subrole: String?) -> Bool {
        guard let subrole else { return false }
        return subrole.localizedCaseInsensitiveContains("link")
    }

    public static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Title, description, placeholder or help tooltip, whichever is first non-empty, trimmed and capped.
    public static func label(title: String?, description: String?, placeholder: String?, help: String? = nil,
                             maxLength: Int = 200) -> String? {
        for candidate in [title, description, placeholder, help] {
            guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            return text.count > maxLength ? String(text.prefix(maxLength)) + "…" : text
        }
        return nil
    }

    /// Non-empty `AXSelectedText` capped to `maxLength` characters (with `…` when truncated); nil when empty or blank.
    public static func selectedText(_ raw: String?, maxLength: Int = 500) -> String? {
        guard let raw, maxLength > 0, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return raw.count > maxLength ? String(raw.prefix(maxLength - 1)) + "…" : raw
    }

    /// Whether a directly hit element under the pointer that isn't an actionable control is still meaningful context
    /// for the Brain (text, images, headings, or labelled containers — never blank layout wrappers or boundaries).
    public static func isMeaningfulUnderPointer(role: String, label: String?) -> Bool {
        if boundaryRoles.contains(role) || role == "AXWebArea" { return false }
        if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return !structuralRoles.contains(role) && role != "AXGroup" && role != "AXUnknown"
    }

    /// Whether a walk should go into a node with this frame. Elements without a frame are kept (their children may
    /// have one); elements with a frame must overlap the visible area.
    public static func isVisible(_ frame: CGRect?, in visible: CGRect) -> Bool {
        guard let frame, !frame.isNull, frame.width > 0, frame.height > 0 else { return true }
        return frame.intersects(visible)
    }
}

/// Values keyed by `(snapshot, id)`, keeping the newest `capacity` snapshots. A hit test is a snapshot of one
/// element; a summary or lookalike walk is one snapshot of many.
struct ElementRegistry<Value> {
    let capacity: Int
    private var snapshots: [UInt64: [Int: Value]] = [:]
    private var order: [UInt64] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var snapshotCount: Int { snapshots.count }

    mutating func insert(_ value: Value, snapshot: UInt64, id: Int) {
        if snapshots[snapshot] == nil {
            order.append(snapshot)
            while order.count > capacity { snapshots[order.removeFirst()] = nil }
        }
        snapshots[snapshot, default: [:]][id] = value
    }

    func value(snapshot: UInt64, id: Int) -> Value? {
        snapshots[snapshot]?[id]
    }
}
