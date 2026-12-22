import AppKit
import Darwin
import Foundation
import SuperdiveCore
import Synchronization

/// Which app a process belongs to, for asking `HiddenApps` about a window, an element or a sound: those name a process,
/// the user's list an app.
enum ProcessOwner {
    /// Pids get reused, though rarely this soon.
    private static let lifetime: Duration = .seconds(60)
    private static let known = Mutex<[pid_t: (bundleIDs: [String], at: ContinuousClock.Instant)]>([:])

    /// The process's own bundle ID and that of the app it is shipped in (Signal's renderer: Signal's too). Empty for a
    /// process that is in no app.
    ///
    /// A process just launched may not be known to `NSRunningApplication` yet: its executable's path says it then, and
    /// only answers with an app in them are kept, so an app being launched is never taken for none for long.
    static func bundleIDs(of pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }
        let now = ContinuousClock.now
        if let entry = known.withLock({ $0[pid] }), now - entry.at < lifetime { return entry.bundleIDs }
        let running = NSRunningApplication(processIdentifier: pid)
        let url = running?.bundleURL ?? executableURL(of: pid)
        let found = bundleIDs(own: running?.bundleIdentifier, at: url)
        if !found.isEmpty {
            known.withLock { known in
                if known.count >= 256 { known.removeAll() }
                known[pid] = (found, now)
            }
        }
        return found
    }

    static func bundleIDs(own: String?, at url: URL?) -> [String] {
        let app = url.flatMap(AXAccessibility.outermostApp(containing:)).flatMap { Bundle(url: $0)?.bundleIdentifier }
        var found = [own, app].compactMap { $0 }
        if found.count == 2, found[0] == found[1] { found.removeLast() }
        return found
    }

    private static func executableURL(of pid: pid_t) -> URL? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)).map(UInt8.init(bitPattern:)), as: UTF8.self))
    }
}

extension HiddenApps {
    /// The hidden app that process `pid` belongs to. With nothing hidden, no process is looked up.
    func app(owning pid: pid_t) -> HiddenApp? {
        guard isActive else { return nil }
        return app(among: ownersOf?(pid) ?? ProcessOwner.bundleIDs(of: pid))
    }

    func hides(pid: pid_t) -> Bool { app(owning: pid) != nil }

    /// The name of `running` for anything that leaves this Mac: nil for a hidden app.
    public func shownName(of running: NSRunningApplication?) -> String? {
        guard let running, !hides(pid: running.processIdentifier) else { return nil }
        return running.localizedName
    }

    /// The hidden app `running` is.
    func app(for running: AppInfo) -> HiddenApp? {
        app(among: [running.bundleID, running.ownerBundleID]) ?? app(owning: running.pid)
    }
}
