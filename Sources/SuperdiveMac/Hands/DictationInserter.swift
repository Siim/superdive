import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore

/// Inserts dictated text directly into the currently focused macOS text field via clipboard-preserving `⌘V`.
///
/// Refuses to insert when secure event input is active or the focused Accessibility element is a
/// password/secure field, and tags its synthetic `⌘V` `CGEvent`s with `SuperdiveEventTag` so
/// `TakeoverMonitor` does not treat dictation pastes as user interruption.
public enum DictationInserter: Sendable {
    public enum Outcome: Sendable, Equatable {
        case inserted(characterCount: Int, appName: String?)
        case blockedSecureInput
        case empty
    }

    private static let openingCharacters: Set<Character> = ["(", "[", "{", "\"", "'", "\u{201C}"]
    private static let attachedLeadingPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}"]
    private static let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V

    /// Inserts `rawText` into the currently focused field while preserving the user's prior pasteboard contents.
    ///
    /// Pass `prependSpaceWhenUnknown: true` for continuation segments within the same multi-sentence dictation
    /// session so Electron apps whose `AXValue` cannot be read still get a space between consecutive sentences.
    public static func insert(
        _ rawText: String,
        accessibility: any Accessibility = AXAccessibility.shared,
        prependSpaceWhenUnknown: Bool = false
    ) async -> Outcome {
        await insert(
            rawText,
            accessibility: accessibility,
            prependSpaceWhenUnknown: prependSpaceWhenUnknown
        ) { text in
            await pasteTextPreservingClipboard(text)
        }
    }

    /// Testable core accepting a custom paste closure so unit tests can verify security checks,
    /// frontmost app resolution, and smart spacing without touching the live system pasteboard or HID tap.
    static func insert(
        _ rawText: String,
        accessibility: any Accessibility,
        prependSpaceWhenUnknown: Bool = false,
        paste: @Sendable (String) async -> Void
    ) async -> Outcome {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        if accessibility.isSecureInputActive() {
            return .blockedSecureInput
        }
        if (await accessibility.focusedElement())?.isSecure == true {
            return .blockedSecureInput
        }

        let appName = (await accessibility.frontmostApp())?.name
        let existingValue = await accessibility.focusedValue()
        let textToInsert = textWithSmartLeadingSpace(
            trimmed,
            existingFieldValue: existingValue,
            prependSpaceWhenUnknown: prependSpaceWhenUnknown
        )
        guard !textToInsert.isEmpty else { return .empty }

        await paste(textToInsert)
        return .inserted(characterCount: textToInsert.count, appName: appName)
    }

    /// Prepends a single space when inserting after non-empty field text whose last character is
    /// not already whitespace, a newline, or an opening bracket/quote (`(`, `[`, `{`, `"`, `'`, `“`).
    /// When `existingFieldValue` is `nil` (for example in Electron composers whose AX value is unreadable)
    /// and `prependSpaceWhenUnknown` is `true`, prepends a space unless the text begins with closing punctuation.
    public static func textWithSmartLeadingSpace(
        _ text: String,
        existingFieldValue: String?,
        prependSpaceWhenUnknown: Bool = false
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let first = trimmed.first, attachedLeadingPunctuation.contains(first) {
            return trimmed
        }
        guard let existing = existingFieldValue else {
            return prependSpaceWhenUnknown ? " " + trimmed : trimmed
        }
        guard let last = existing.last else {
            return trimmed
        }
        if last.isWhitespace || last.isNewline || openingCharacters.contains(last) {
            return trimmed
        }
        return " " + trimmed
    }

    // MARK: - Pasteboard & Synthetic ⌘V

    private struct SavedPasteboardItem {
        let representations: [(NSPasteboard.PasteboardType, Data)]
    }

    @MainActor
    private static func pasteTextPreservingClipboard(_ text: String) async {
        let pasteboard = NSPasteboard.general
        let saved = snapshotPasteboard(pasteboard)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let writtenChangeCount = pasteboard.changeCount

        postCommandV()

        try? await Task.sleep(for: .milliseconds(140))

        if pasteboard.changeCount == writtenChangeCount {
            restorePasteboard(saved, to: pasteboard)
        }
    }

    @MainActor
    private static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [SavedPasteboardItem] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.compactMap { item in
            let representations: [(NSPasteboard.PasteboardType, Data)] = item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
            return representations.isEmpty ? nil : SavedPasteboardItem(representations: representations)
        }
    }

    @MainActor
    private static func restorePasteboard(_ saved: [SavedPasteboardItem], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !saved.isEmpty else { return }
        let items: [NSPasteboardItem] = saved.map { savedItem in
            let item = NSPasteboardItem()
            for (type, data) in savedItem.representations {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = SuperdiveEventTag
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        keyUp.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
