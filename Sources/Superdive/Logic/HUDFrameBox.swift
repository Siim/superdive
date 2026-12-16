import CoreGraphics
import Synchronization

/// The HUD's frame in global CoreGraphics points (origin top-left of the primary display, y down) and whether it
/// currently holds keyboard focus, readable from any thread. The Takeover event tap reads both so clicks on the HUD
/// (Stop, Resume) never count as the user taking over and Escape twice stops a background task when the HUD is focused.
final class HUDFrameBox: Sendable {
    private struct State {
        var frame: CGRect?
        var isFocused = false
    }

    private let storage = Mutex(State())

    var frame: CGRect? { storage.withLock { $0.frame } }
    var isFocused: Bool { storage.withLock { $0.isFocused } }

    func contains(_ point: CGPoint) -> Bool {
        storage.withLock { $0.frame?.contains(point) ?? false }
    }

    func set(_ frame: CGRect?) {
        storage.withLock { $0.frame = frame }
    }

    func setFocused(_ focused: Bool) {
        storage.withLock { $0.isFocused = focused }
    }
}
