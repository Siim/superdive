import Darwin
import Foundation
import SuperdiveCore
import Synchronization

/// The place of the one copy of Superdive that runs schedules and watches and has the global shortcuts. Two can be open at
/// once (a new download while the old one runs): both would start the same schedule, and a shortcut goes to every app that
/// has it.
///
/// A lock on a file, which macOS lets go of when the process ends, however it ends. So the next one has it at once: after an
/// update too, which waits until the old copy is gone.
public final class SoleCopy: Sendable {
    private let fileURL: URL
    private let descriptor = Mutex<Int32?>(nil)

    /// `~/Library/Application Support/Superdive/open.lock`.
    public static var defaultFileURL: URL {
        MemoryStore.defaultURL.deletingLastPathComponent().appendingPathComponent("open.lock", isDirectory: false)
    }

    public init(fileURL: URL = SoleCopy.defaultFileURL) { self.fileURL = fileURL }

    deinit { descriptor.withLock { if let open = $0 { close(open) } } }

    /// Takes the place, unless another copy has it. Where the lock can't be had at all (a disk without locks, no rights to the
    /// folder), this copy goes on as the only one, as there is no knowing.
    public func take() -> Bool { lock(waiting: false) }

    /// Calls `body` once the other copy has ended and this one has its place. Waits on a thread of its own, which costs
    /// nothing until then.
    public func whenFree(_ body: @escaping @Sendable () -> Void) {
        let thread = Thread { [self] in if lock(waiting: true) { body() } }
        thread.name = "Superdive waits for another copy"
        thread.start()
    }

    private func lock(waiting: Bool) -> Bool {
        if descriptor.withLock({ $0 != nil }) { return true }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Not passed on to the programs Superdive starts: one that outlives it would keep the place.
        let file = open(fileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { return true }
        // `flock` is also a struct.
        let take: (Int32, Int32) -> Int32 = flock
        while take(file, waiting ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { break }
            close(file)
            return false
        }
        descriptor.withLock { $0 = file }
        return true
    }
}
