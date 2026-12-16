import CoreGraphics
import Synchronization

/// The HUD's frame in global CoreGraphics points (origin top-left of the primary display, y down),
/// readable from any thread. The Takeover event tap reads it so clicks on the HUD (Stop, Resume) never
/// count as the user taking over. Nil while the HUD is hidden.
final class HUDFrameBox: Sendable {
    private let storage = Mutex<CGRect?>(nil)

    var frame: CGRect? { storage.withLock { $0 } }

    func contains(_ point: CGPoint) -> Bool {
        storage.withLock { $0?.contains(point) ?? false }
    }

    func set(_ frame: CGRect?) {
        storage.withLock { $0 = frame }
    }
}
