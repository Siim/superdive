import AppKit
import SwiftUI

/// The HUD's text field. Return submits, Shift-Return adds a newline, Escape clears the draft and Escape twice stops.
/// AppKit-backed because SwiftUI's TextField can't tell Return from Shift-Return reliably on macOS.
struct CommandField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var accessibilityLabel: String
    /// Changing this moves keyboard focus into the field.
    var focusToken: Int
    var onSubmit: () -> Void
    var onCancel: () -> Void
    /// Any non-Escape editing or command key in the field breaks a pending first Escape.
    var onActivity: (() -> Void)? = nil
    /// Command-D: switch to voice, keeping the text.
    var onToggleVoice: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> GrowingTextField {
        let field = GrowingTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .white
        field.usesSingleLineMode = false
        field.lineBreakMode = .byWordWrapping
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.maximumNumberOfLines = 5
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        apply(field)
        return field
    }

    func updateNSView(_ field: GrowingTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
            // Dictated in, or given back by voice: what is typed next goes after it.
            GrowingTextField.placeCaretAtEnd(of: field)
            field.invalidateIntrinsicContentSize()
        }
        apply(field)
        if context.coordinator.focusToken != focusToken {
            context.coordinator.focusToken = focusToken
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                GrowingTextField.takeOver(field, in: window)
            }
        }
    }

    private func apply(_ field: GrowingTextField) {
        field.onCommandD = onToggleVoice
        let placeholderOpacity: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.85 : 0.52
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: NSColor.white.withAlphaComponent(placeholderOpacity),
            .font: NSFont.systemFont(ofSize: 13),
        ])
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilityHelp(onToggleVoice == nil
            ? "Return sends. Shift-Return adds a line. Escape clears. Escape twice stops."
            : "Return sends. Shift-Return adds a line. Command-D switches to voice. Escape clears. Escape twice stops.")
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: CommandField
        var focusToken = -1

        init(parent: CommandField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
            parent.onActivity?()
            field.invalidateIntrinsicContentSize()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onActivity?()
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    parent.text = textView.string
                    control.invalidateIntrinsicContentSize()
                } else {
                    parent.text = textView.string
                    parent.onSubmit()
                }
                return true
            case #selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onActivity?()
                textView.insertNewlineIgnoringFieldEditor(nil)
                parent.text = textView.string
                control.invalidateIntrinsicContentSize()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                // Holding Escape autorepeats cancelOperation; only distinct presses count, matching TakeoverFilter.
                if NSApp.currentEvent?.isARepeat == true { return true }
                if parent.text != textView.string { parent.text = textView.string }
                parent.onCancel()
                if textView.string != parent.text {
                    textView.string = parent.text
                    control.invalidateIntrinsicContentSize()
                }
                return true
            default:
                parent.onActivity?()
                return false
            }
        }
    }
}

/// A wrapping text field whose height follows its lines, also while it is being edited.
final class GrowingTextField: NSTextField {
    private var lastWidth: CGFloat = 0
    /// What was typed in the field that was last taken away while it had the keyboard, and the caret in it.
    private static var leftBehind: (text: String, caret: NSRange)?
    /// Command-D while the field has focus. Only here, never a global key, so Finder's Duplicate keeps working.
    var onCommandD: (() -> Void)?

    /// Focusing a field selects all its text, so the first key typed would replace words carried in from voice (G16):
    /// the caret goes after them instead.
    static func placeCaretAtEnd(of field: NSTextField) {
        guard let editor = field.currentEditor() else { return }
        editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
    }

    /// `field` takes the keyboard. In place of the one the user was typing in (the strip's and the card's change places as a
    /// task ends or starts under them), the caret stays where it was in the text.
    static func takeOver(_ field: NSTextField, in window: NSWindow) {
        if let typing = (window.firstResponder as? NSTextView)?.delegate as AnyObject? as? GrowingTextField { typing.leaveCaret() }
        let caret = leftBehind.flatMap { $0.text == field.stringValue ? $0.caret : nil }
        leftBehind = nil
        window.makeFirstResponder(field)
        if let caret { field.currentEditor()?.selectedRange = caret } else { placeCaretAtEnd(of: field) }
    }

    private func leaveCaret() {
        guard let editor = currentEditor() else { return }
        Self.leftBehind = (stringValue, editor.selectedRange)
    }

    override func viewWillMove(toSuperview view: NSView?) {
        if view == nil { leaveCaret() }
        super.viewWillMove(toSuperview: view)
    }

    override func textDidEndEditing(_ notification: Notification) {
        if let editor = notification.object as? NSText { Self.leftBehind = (editor.string, editor.selectedRange) }
        super.textDidEndEditing(notification)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        if let onCommandD, VoiceKeys.isCommandD(keyCode: event.keyCode, command: flags.contains(.command),
                                                shift: flags.contains(.shift), option: flags.contains(.option),
                                                control: flags.contains(.control)) {
            onCommandD()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override var intrinsicContentSize: NSSize {
        let lineHeight = ceil((font ?? .systemFont(ofSize: 13)).boundingRectForFont.height)
        if let editor = currentEditor() as? NSTextView, let layout = editor.layoutManager, let container = editor.textContainer {
            layout.ensureLayout(for: container)
            let height = ceil(layout.usedRect(for: container).height) + 2
            return NSSize(width: NSView.noIntrinsicMetric, height: max(lineHeight, height))
        }
        guard let cell, bounds.width > 0 else { return NSSize(width: NSView.noIntrinsicMetric, height: lineHeight) }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: bounds.width, height: .greatestFiniteMagnitude))
        return NSSize(width: NSView.noIntrinsicMetric, height: max(lineHeight, ceil(size.height)))
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastWidth) > 0.5 {
            lastWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}
