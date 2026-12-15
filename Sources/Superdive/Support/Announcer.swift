import AppKit

/// Speaks status changes to VoiceOver.
@MainActor
enum Announcer {
    private static var last: (text: String, at: ContinuousClock.Instant)?

    static func announce(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = ContinuousClock.now
        // The same words twice within a second are one announcement.
        if let last, last.text == trimmed, now - last.at < .seconds(1) { return }
        last = (trimmed, now)
        NSAccessibility.post(
            element: NSApplication.shared as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: trimmed,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }
}

/// Watches an @Observable read and calls `apply` again whenever what it read changes.
@MainActor
func observeChanges(_ apply: @escaping @MainActor () -> Void) {
    withObservationTracking {
        apply()
    } onChange: {
        Task { @MainActor in observeChanges(apply) }
    }
}
