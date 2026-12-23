import SwiftUI

/// What was typed in a window and isn't saved yet: a site, a rule or an app waiting for its Add button, a key, a pairing
/// code. The rest of Settings and Setup is saved as it is typed. An update the user asks for closes those windows, so it
/// waits for this (`UpdateHold.unsavedText`).
@MainActor
final class UnsavedText {
    /// One place text is typed in. It lives as long as its view, so a field that is taken away takes its text along, and
    /// one that is only scrolled out of sight keeps it.
    @MainActor
    final class Place {
        fileprivate(set) var typed = false
    }

    private struct Known {
        weak var place: Place?
    }

    private var known: [Known] = []

    var exists: Bool { known.contains { $0.place?.typed == true } }

    func note(_ place: Place, typed: Bool) {
        place.typed = typed
        known.removeAll { $0.place == nil }
        if !known.contains(where: { $0.place === place }) { known.append(Known(place: place)) }
    }
}

extension EnvironmentValues {
    /// The window's own. Nil where nothing closes it for the user.
    @Entry var unsavedText: UnsavedText?
}

extension View {
    /// Tells the window that `texts` go if it closes now.
    func unsaved(_ texts: String...) -> some View {
        modifier(UnsavedTextNote(typed: texts.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
    }
}

private struct UnsavedTextNote: ViewModifier {
    let typed: Bool
    @Environment(\.unsavedText) private var unsaved
    @State private var place = UnsavedText.Place()

    func body(content: Content) -> some View {
        content.onChange(of: typed, initial: true) { unsaved?.note(place, typed: typed) }
    }
}
