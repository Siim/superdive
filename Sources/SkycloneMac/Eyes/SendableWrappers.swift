import CoreVideo
import Foundation
import VideoToolbox

/// Tiny `@unchecked Sendable` wrapper around an immutable IOSurface-backed `CVPixelBuffer`.
/// Safe to share across threads because ScreenCaptureKit delivers a fresh pixel buffer per frame
/// and all readers only lock the buffer with `.readOnly` without mutating pixels or attachments.
internal struct SendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// Tiny `@unchecked Sendable` wrapper around a `VTCompressionSession` instance.
/// Safe because all access is serialized exclusively inside `HardwareJPEGEncoder`'s `Mutex`,
/// and the session is invalidated before release.
internal final class ManagedCompressionSession: @unchecked Sendable {
    let session: VTCompressionSession

    init(_ session: VTCompressionSession) {
        self.session = session
    }

    func invalidate() {
        VTCompressionSessionInvalidate(session)
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }
}

/// Tiny `@unchecked Sendable` wrapper around an `NSObjectProtocol` notification observer token.
/// Safe because tokens are only stored during `start()` and passed to `removeObserver(_:)` on `stop()` / `deinit`.
internal struct SendableObserverToken: @unchecked Sendable {
    let token: NSObjectProtocol
}
