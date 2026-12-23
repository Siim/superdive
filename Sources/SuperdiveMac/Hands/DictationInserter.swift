import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// The focused text field of the app in front, for `Dictation`: types into it, and replaces what was typed there while it
/// still stands right before the caret.
public struct DictatingField: DictationTyping {
    /// How text gets in and out. Tests give their own, so they touch neither the real clipboard nor the keyboard.
    struct Keys: Sendable {
        /// Pastes, and returns whether an app took it.
        var paste: @Sendable (_ text: String) async -> Bool
        /// Presses Delete, which takes the selection away.
        var delete: @Sendable () async -> Void
        /// Puts text on the clipboard for the user, after what was put there before and is still there.
        var copy: @Sendable (_ text: String) async -> Void

        static let real = Keys(paste: { text in
            await DictationInserter.paste(text, on: .general, press: DictationInserter.postCommandV)
        }, delete: { DictationInserter.postDelete() }, copy: { await DictationInserter.copy($0) })
    }

    private let accessibility: any Accessibility
    private let keys: Keys

    public init(accessibility: any Accessibility = AXAccessibility.shared) {
        self.init(accessibility: accessibility, keys: .real)
    }

    init(accessibility: any Accessibility, keys: Keys) {
        self.accessibility = accessibility
        self.keys = keys
    }

    public func isSecure() async -> Bool {
        if accessibility.isSecureInputActive() { return true }
        return await accessibility.dictationTarget()?.isSecure == true
    }

    public func spot() async -> DictationSpot? { await accessibility.dictationSpot() }

    public func keep(_ text: String) async { await keys.copy(text) }

    public func type(_ text: String, continues: Bool) async -> DictationInsertion {
        let insertion = await DictationInserter.insert(text, accessibility: accessibility, continues: continues) { await keys.paste($0) }
        if case .notTaken(let text) = insertion { await keys.copy(text) }
        return insertion
    }

    public func breakLine(_ text: String) async -> DictationInsertion {
        let target = await accessibility.dictationTarget()
        if await isTerminal(target) { return .noLineBreaks }
        guard target?.isSecure != true, !accessibility.isSecureInputActive() else { return .blockedSecureInput }
        let app = await accessibility.frontmostApp()
        let appName = app?.isHiddenApp == true ? nil : app?.name
        // Pasted, not a Return key: that sends the message in a chat.
        guard await keys.paste(text) else { return .notTaken(text: "") }
        return .inserted(DictatedPiece(text: text, place: target?.place), appName: appName)
    }

    public func standing(of piece: DictatedPiece) async -> DictationStanding {
        // Before a model is asked for text that couldn't go in.
        if await isTerminal(accessibility.dictationTarget()) { return .unreadable }
        return await accessibility.dictatedStanding(of: piece)
    }

    public func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement {
        await replace(piece, with: text, settle: .milliseconds(600))
    }

    func replace(_ piece: DictatedPiece, with text: String, settle: Duration) async -> DictationReplacement {
        // A terminal shows what the shell holds, and lets it be selected, but Delete and Paste act on the shell's own line:
        // one letter would go, or the new text come after the old.
        if await isTerminal(accessibility.dictationTarget()) { return .refused(.unreadable) }
        let selected = await accessibility.selectDictated(piece)
        guard selected == .stands else { return .refused(selected) }
        // Asked last, right before the key, as for typing.
        guard !accessibility.isSecureInputActive() else {
            await accessibility.deselectDictated(piece)
            return .refused(.secure)
        }
        if text.isEmpty {
            await keys.delete()
        } else if !(await keys.paste(text)) {
            await accessibility.deselectDictated(piece)
            return .refused(.unreadable)
        }
        // Read back, so the next edit starts from what really stands there.
        let new = DictatedPiece(text: text, place: piece.place)
        let start = ContinuousClock.now
        repeat {
            if await accessibility.dictatedStanding(of: new) == .stands { return .replaced(new) }
            try? await Task.sleep(for: .milliseconds(20))
        } while start.duration(to: .now) < settle
        if text.isEmpty {
            await accessibility.deselectDictated(piece)
            return .refused(.unreadable)
        }
        // The app took it, but shows it its own way (an editor that made bullets of the dashes).
        return .replaced(DictatedPiece(text: text, place: nil))
    }

    // MARK: Terminals

    static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "org.tabby",
    ]

    /// Where a pasted line break can run the line, as Return does, and text can't be changed by selecting it. `target` knows
    /// it of a hidden app too, which the others don't name.
    private func isTerminal(_ target: DictationTarget?) async -> Bool {
        if target?.isTerminal == true { return true }
        let app = await accessibility.frontmostApp()
        if let bundleID = app?.bundleID, Self.terminals.contains(bundleID) { return true }
        return SafetyRules.isEditorTerminal(await accessibility.focusedElement(), owner: app?.bundleID)
    }
}

/// Inserts dictated text into the focused text field of the app in front with a `⌘V` that leaves the clipboard as it was.
///
/// Never inserts into a password field or while secure event input is on. The synthetic `⌘V` carries `SuperdiveEventTag`,
/// so `TakeoverMonitor` doesn't take it for the user.
public enum DictationInserter: Sendable {
    private static let openingCharacters: Set<Character> = ["(", "[", "{", "\"", "'", "\u{201C}"]
    private static let attachedLeadingPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}"]
    private static let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
    private static let deleteKeyCode: CGKeyCode = 51 // kVK_Delete

    /// Inserts `rawText` where the caret is. `continues`: it follows a sentence inserted in the same dictation. `paste`
    /// returns whether an app took the text.
    static func insert(
        _ rawText: String,
        accessibility: any Accessibility,
        continues: Bool = false,
        paste: @Sendable (String) async -> Bool
    ) async -> DictationInsertion {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        let target = await accessibility.dictationTarget()
        // Asked last, right before the paste: secure event input also covers fields Accessibility can't read.
        guard target?.isSecure != true, !accessibility.isSecureInputActive() else { return .blockedSecureInput }

        let app = await accessibility.frontmostApp()
        let appName = app?.isHiddenApp == true ? nil : app?.name
        let text = spaced(trimmed, after: target?.caret ?? .unknown, continues: continues)
        guard await paste(text) else { return .notTaken(text: trimmed) }
        return .inserted(DictatedPiece(text: text, place: target?.place), appName: appName)
    }

    /// `text` with a space in front when it would otherwise stick to the word or sentence before the caret.
    static func spaced(_ text: String, after caret: DictationTarget.Caret, continues: Bool) -> String {
        if let first = text.first, attachedLeadingPunctuation.contains(first) { return text }
        switch caret {
        case .after(let character):
            return character.isWhitespace || openingCharacters.contains(character) ? text : " " + text
        case .start, .unknown:
            // Some web editors always report the caret at the start: after a sentence of this dictation, it isn't.
            return continues ? " " + text : text
        }
    }

    // MARK: - Pasteboard & Synthetic ⌘V

    /// Hands the text over only when an app asks for it, which tells that one took it, and when.
    private final class PromisedText: NSObject, NSPasteboardItemDataProvider, Sendable {
        private let text: String
        private let read = Mutex(false)

        init(_ text: String) { self.text = text }

        var wasRead: Bool { read.withLock { $0 } }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                        provideDataForType type: NSPasteboard.PasteboardType) {
            item.setString(text, forType: type)
            read.withLock { $0 = true }
        }
    }

    /// Clipboard managers leave out items with these types (nspasteboard.org): dictation passes through the clipboard,
    /// the user didn't copy it.
    private static let passingThrough = ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        .map { NSPasteboard.PasteboardType($0) }

    private struct SavedPasteboardItem {
        let representations: [(NSPasteboard.PasteboardType, Data)]
    }

    /// Puts `text` on `pasteboard`, presses `⌘V` and gives the clipboard back once an app has read it. A fixed wait
    /// pasted the user's old clipboard into apps slower than it. Returns false when none has read it within `limit`; the
    /// clipboard comes back then too.
    @MainActor
    static func paste(_ text: String, on pasteboard: NSPasteboard, limit: Duration = .seconds(1),
                      press: () -> Void) async -> Bool {
        let saved = snapshotPasteboard(pasteboard), kept = stillKept(on: pasteboard)
        let promise = PromisedText(text)
        let item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.string])
        for type in passingThrough { item.setData(Data(), forType: type) }
        // Not to the user's other devices (Universal Clipboard).
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.writeObjects([item])
        let written = pasteboard.changeCount

        let start = ContinuousClock.now
        press()
        while !promise.wasRead, pasteboard.changeCount == written, start.duration(to: .now) < limit {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let taken = promise.wasRead
        // Some apps read it more than once.
        if taken { try? await Task.sleep(for: max(.milliseconds(60), .milliseconds(140) - start.duration(to: .now))) }
        // Something else was copied meanwhile: that stays.
        guard pasteboard.changeCount == written else { return taken }
        if let kept { put(kept, after: nil, on: pasteboard) } else { restorePasteboard(saved, to: pasteboard) }
        return taken
    }

    /// Each clipboard's change count as words were last put there for the user to paste: as long as it is the same, they are
    /// still there. Not the words: dictated text is forgotten here in time.
    @MainActor private static var keptAt: [NSPasteboard.Name: Int] = [:]

    /// Puts `text` on the clipboard for the user to paste. Words put there before are still to be pasted if nothing was
    /// copied since: it goes after them.
    @MainActor
    public static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        put(text, after: stillKept(on: pasteboard), on: pasteboard)
    }

    @MainActor
    private static func stillKept(on pasteboard: NSPasteboard) -> String? {
        keptAt[pasteboard.name] == pasteboard.changeCount ? pasteboard.string(forType: .string) : nil
    }

    @MainActor
    private static func put(_ text: String, after earlier: String?, on pasteboard: NSPasteboard) {
        let all = earlier.map { $0 + spaced(text, after: $0.last.map { .after($0) } ?? .start, continues: false) } ?? text
        // Not to the user's other devices (Universal Clipboard).
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(all, forType: .string)
        keptAt[pasteboard.name] = pasteboard.changeCount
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

    static func postCommandV() { post(vKeyCode, flags: .maskCommand) }

    static func postDelete() { post(deleteKeyCode, flags: []) }

    private static func post(_ key: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = SuperdiveEventTag
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
        for event in [keyDown, keyUp] {
            // Exactly these, whatever is held: ⌥ is down while the user holds ⌥D, and ⌥Delete takes a whole word.
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
            event.post(tap: .cghidEventTap)
        }
    }
}
