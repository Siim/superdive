import CoreGraphics

/// Which apps have a window over the one in front, as a password manager's panel or a terminal's drop-down window does.
/// The keyboard doesn't say: a panel stays on top when the user clicks back into the app under it.
enum WindowsOnTop {
    /// A window smaller than this either way is a menu-bar item or a badge, with nothing in it to read.
    static let smallest: CGFloat = 60

    /// `windows` as the window server lists them, front to back.
    static func pids(in windows: [WindowRecord], front: Int32, own: Int32) -> [Int32] {
        // With no window of its own (a menu-bar app, Finder's desktop), only what floats is on top of it: the windows of
        // the other apps are where they were.
        let first = windows.firstIndex { $0.pid == front && $0.layer == 0 && $0.alpha > 0 }
        let above = first.map { Array(windows[..<$0]) } ?? windows.filter { $0.layer > 0 }
        var found: [Int32] = []
        for window in above where window.pid != front && window.pid != own && window.alpha > 0
            && window.bounds.width >= smallest && window.bounds.height >= smallest && !found.contains(window.pid) {
            found.append(window.pid)
        }
        return found
    }
}
