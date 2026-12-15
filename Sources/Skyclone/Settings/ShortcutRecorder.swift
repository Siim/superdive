import AppKit
import SwiftUI

/// Click, then press the new shortcut. Escape cancels. Global shortcuts are paused while recording.
struct ShortcutRecorder: View {
    let title: String
    @Binding var shortcut: Shortcut
    let isAvailable: (Shortcut) -> Bool
    let onRecording: (Bool) -> Void

    @State private var recording = false
    @State private var monitor: Any?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Button {
                recording ? stop() : start()
            } label: {
                Text(recording ? "Press the shortcut…" : shortcut.display)
                    .font(.system(.body, design: recording ? .default : .rounded).weight(.medium))
                    .frame(minWidth: 110)
            }
            .accessibilityLabel(recording ? "Recording \(title) shortcut. Press the new keys." : "\(title) shortcut, \(shortcut.spoken)")
            .accessibilityHint("Click, then press a new shortcut. Escape cancels.")
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        problem = nil
        recording = true
        onRecording(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { handle(event) }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { onRecording(false) }
        recording = false
    }

    private func handle(_ event: NSEvent) {
        if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            stop()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= Shortcut.Modifier.command }
        if flags.contains(.shift) { modifiers |= Shortcut.Modifier.shift }
        if flags.contains(.option) { modifiers |= Shortcut.Modifier.option }
        if flags.contains(.control) { modifiers |= Shortcut.Modifier.control }
        let candidate = Shortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers,
                                 key: Shortcut.keyName(keyCode: UInt32(event.keyCode), characters: event.charactersIgnoringModifiers))
        guard candidate.isUsable else {
            problem = "Use at least one of ⌃, ⌥ or ⌘."
            return
        }
        guard candidate == shortcut || isAvailable(candidate) else {
            problem = "\(candidate.display) is taken by another app."
            return
        }
        shortcut = candidate
        problem = nil
        stop()
    }
}
