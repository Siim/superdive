import AppKit
import SwiftUI

/// Click, then press the new shortcut. Escape cancels. Global shortcuts are paused while recording, and only
/// one recorder records at a time.
struct ShortcutRecorder: View {
    let title: String
    @Binding var shortcut: Shortcut
    /// Why `candidate` can't be used, or nil when it can.
    let problem: (Shortcut) -> String?
    let onRecording: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recording = false
    @State private var monitor: Any?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Button {
                recording ? stop() : start()
            } label: {
                HStack(spacing: 5) {
                    if recording {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    Text(recording ? "Press the shortcut…" : shortcut.display)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(recording ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(minWidth: 112)
                .glassEffect(
                    .regular
                        .tint(recording ? Color.accentColor.opacity(0.24) : nil)
                        .interactive(),
                    in: .capsule
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            recording
                                ? Color.accentColor.opacity(contrast == .increased ? 1.0 : 0.85)
                                : Color.primary.opacity(contrast == .increased ? 0.35 : 0.08),
                            lineWidth: recording ? 1.5 : (contrast == .increased ? 1 : 0.5)
                        )
                )
                .shadow(
                    color: recording ? Color.accentColor.opacity(0.32) : .clear,
                    radius: recording ? 6 : 0
                )
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: recording)
            .accessibilityLabel(recording ? "Recording \(title) shortcut. Press the new keys." : "\(title) shortcut, \(shortcut.spoken)")
            .accessibilityHint("Click, then press a new shortcut. Escape cancels.")
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: .superdiveEndShortcutRecording)) { _ in stop() }
        // Once another app is in front (System Settings, or the app a task brings back), no key reaches the recorder,
        // so it stops and the global shortcuts come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
    }

    private func start() {
        ShortcutRecording.end()
        message = nil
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
            message = "Use at least one of ⌃, ⌥ or ⌘."
            return
        }
        if candidate != shortcut, let reason = self.problem(candidate) {
            message = reason
            return
        }
        shortcut = candidate
        message = nil
        stop()
    }
}
