import Foundation

/// Whether a task may act once the app it acts in was asked back to the front (`LiveSessionController.bringBack`).
enum AppReturn {
    /// With a `target` (the app the task acts in, or the app a held review was about), only that app in front will do:
    /// any other app in front (the one the user went to while in control) would get the keys and clicks the Pilot was
    /// about to send. A target that quit can't come back. Without a target, anything but Superdive itself (`own`): its
    /// windows are left out of capture, so the Pilot couldn't see them, yet its keys and clicks would land there.
    static func inFront(target: pid_t?, targetQuit: Bool = false, front: pid_t?, own: pid_t) -> Bool {
        if let target { return !targetQuit && front == target }
        return front != own
    }
}
