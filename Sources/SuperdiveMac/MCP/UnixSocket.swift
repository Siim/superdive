import Darwin
import Foundation
import SuperdiveCore
import Synchronization

/// Unix sockets, as whole lines in and out (`AgentWire`). Only this Mac's current user ever gets through: the file is
/// 0600, and the kernel is asked who is at the other end of every connection.
enum UnixSocket {
    enum Failure: Error, CustomStringConvertible {
        case pathTooLong
        case inUse
        case system(String, Int32)

        var description: String {
            switch self {
            case .pathTooLong: "The path to Superdive's folder is too long for a socket."
            case .inUse: "Another copy of Superdive is already open to coding agents."
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(size)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) }
        }
    }

    private static func make() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.system("socket", errno) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return descriptor
    }

    /// Nil when nobody listens at `path`, or whoever does isn't this user.
    static func connect(path: String) -> AgentWire? {
        guard let descriptor = try? make() else { return nil }
        guard (try? withAddress(path) { Darwin.connect(descriptor, $0, $1) }) == 0, isOwnUser(descriptor) else {
            Darwin.close(descriptor)
            return nil
        }
        return wire(descriptor)
    }

    /// Listens at `path`, replacing the file a copy that crashed left behind.
    static func listen(path: String) throws -> Int32 {
        if let other = connect(path: path) {
            other.close()
            throw Failure.inUse
        }
        let descriptor = try make()
        unlink(path)
        // Made 0600 from the start, not only after a moment in which others could connect.
        let mask = umask(0o177)
        let bound = Result { try withAddress(path) { Darwin.bind(descriptor, $0, $1) } }
        let code = errno
        umask(mask)
        do {
            guard try bound.get() == 0 else { throw Failure.system("bind", code) }
            guard chmod(path, 0o600) == 0 else { throw Failure.system("chmod", errno) }
            // Every open session of a coding agent may connect at the same moment: the queue is as long as macOS lets it be.
            guard Darwin.listen(descriptor, SOMAXCONN) == 0 else { throw Failure.system("listen", errno) }
        } catch {
            Darwin.close(descriptor)
            throw error
        }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        return descriptor
    }

    static func isOwnUser(_ descriptor: Int32) -> Bool {
        var user = uid_t.max, group = gid_t.max
        return getpeereid(descriptor, &user, &group) == 0 && user == geteuid()
    }

    /// A connected socket as lines. Reading has its own thread, as it blocks; writing gives up on an end that has
    /// stopped reading.
    static func wire(_ descriptor: Int32, patience seconds: Int = 5) -> AgentWire {
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var patience = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        let shared = SharedFlag()
        let lines = LineReader.lines(from: descriptor, limit: AgentWire.maxLine) {
            // Closed only here, once nobody reads: its number may be another file's a moment later.
            shared.close { Darwin.close(descriptor) }
        }
        return AgentWire(lines: lines, send: { line in
            shared.whileOpen {
                if LineWriter.write(line, to: descriptor) { return true }
                // Half a line may be out, so nothing after it could be read: that is the end of this connection.
                shutdown(descriptor, SHUT_RDWR)
                return false
            }
        }, close: {
            // Wakes the reader, which then closes.
            _ = shared.whileOpen { shutdown(descriptor, SHUT_RDWR) == 0 }
        })
    }

    /// Whether a descriptor is still ours to use, held while it is used.
    private final class SharedFlag: Sendable {
        private let open = Mutex(true)
        func whileOpen(_ body: () -> Bool) -> Bool { open.withLock { $0 ? body() : false } }
        func close(_ body: () -> Void) {
            open.withLock { isOpen in
                guard isOpen else { return }
                isOpen = false
                body()
            }
        }
    }
}

/// Reads whole lines from a descriptor on a thread of its own.
enum LineReader {
    static func lines(from descriptor: Int32, limit: Int, onEnd: @escaping @Sendable () -> Void = {}) -> AsyncStream<LineBuffer.Line> {
        let (stream, feed) = AsyncStream.makeStream(of: LineBuffer.Line.self)
        let thread = Thread {
            var buffer = LineBuffer(limit: limit)
            var bytes = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(descriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                for line in buffer.add(Data(bytes[..<count])) { feed.yield(line) }
            }
            feed.finish()
            onEnd()
        }
        thread.name = "Superdive agent link"
        thread.qualityOfService = .userInitiated
        thread.start()
        return stream
    }
}

enum LineWriter {
    /// Writes the line and its newline whole. False when the other end is gone.
    static func write(_ line: Data, to descriptor: Int32) -> Bool {
        var data = line
        data.append(0x0A)
        return data.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return true }
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.write(descriptor, start + sent, buffer.count - sent)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }
}
