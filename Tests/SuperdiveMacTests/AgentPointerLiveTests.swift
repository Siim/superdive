import AppKit
import CoreGraphics
import Foundation
import Testing
import enum SuperdiveMac.MainRunLoop

/// Live check of Superdive's own foreground pointer on this Mac, without moving or clicking: it takes over the pointer
/// where it is, as a first synthetic move would, and hands it back. Keep hands off the mouse while it runs (about a
/// second): moving it hands the pointer back early, as it should. The capture goes to /tmp/agent-pointer-live.png.
/// Run with: `SUPERDIVE_LIVE=1 swift test --filter AgentPointerLiveTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct AgentPointerLiveTests {
    private typealias IsVisible = @convention(c) () -> Bool

    /// Whether the Mac's pointer shows (`CGCursorIsVisible`, resolved at run time: it is deprecated in the SDK).
    private static func pointerVisible() -> Bool? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible") else { return nil }
        return unsafeBitCast(symbol, to: IsVisible.self)()
    }

    /// Lets the main queue drain (the controller hops there, as in the app) and spins the run loop (its display link)
    /// until `predicate` holds or `timeout` passes. In the app, AppKit's run loop does both.
    @MainActor
    private static func pump(until predicate: @MainActor () -> Bool = { false }, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(3))
            MainRunLoop.pump(0.002)
        }
        return predicate()
    }

    /// Superdive's on-screen windows at `point` (global, y down): number and layer.
    private static func ownWindows(at point: CGPoint) -> [(id: CGWindowID, layer: Int)] {
        let pid = ProcessInfo.processInfo.processIdentifier
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == pid,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  let boundsInfo = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo), bounds.contains(point) else { return nil }
            return (id, layer)
        }
    }

    private static func capture(window: CGWindowID, to path: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window)", path]
        try? process.run()
        process.waitUntilExit()
    }

    @MainActor @Test func takesThePointerWhereItIsDrawsTheFacetAndHandsItBack() async throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        try #require(session["CGSSessionScreenIsLocked"] as? Bool != true, "the screen is locked")
        _ = NSApplication.shared
        // macOS hides the pointer while the user types, until the mouse moves: wait for it to show.
        let visible = await Self.pump(until: { Self.pointerVisible() == true }, timeout: .seconds(3))
        try #require(visible, "the Mac's pointer must show before the check (hidden while typing?)")

        let controller = AgentPointerController()
        controller.style = .glass
        let start = try #require(CGEvent(source: nil)?.location)
        let asked = ContinuousClock.now
        controller.feed.note(.move(start))
        let engaged = await Self.pump(until: { controller.isEngaged }, timeout: .milliseconds(500))
        #expect(engaged, "takes over")
        let engagedAfter = asked.duration(to: .now)
        defer { controller.release() }

        #expect(Self.pointerVisible() == false, "the Mac's pointer is hidden while Superdive's is drawn")
        _ = await Self.pump(timeout: .milliseconds(150))
        let level = Int(NSWindow.Level.screenSaver.rawValue) + 2
        let panel = Self.ownWindows(at: start).first { $0.layer == level }
        #expect(panel != nil, "Superdive's pointer panel is on screen over the pointer, above the overlay")
        if let panel { Self.capture(window: panel.id, to: "/tmp/agent-pointer-live.png") }

        controller.feed.note(.down(start))
        _ = await Self.pump(timeout: .milliseconds(30))
        controller.feed.note(.up(start))
        _ = await Self.pump(timeout: .milliseconds(50))
        #expect(controller.isEngaged, "still Superdive's: nobody moved the mouse")

        controller.release()
        #expect(Self.pointerVisible() == true, "the Mac's pointer is back at once")
        let gone = await Self.pump(until: { Self.ownWindows(at: start).allSatisfy { $0.layer != level } },
                             timeout: .milliseconds(600))
        #expect(gone, "and Superdive's fades out and goes")
        print("agent pointer live: took over in \(engagedAfter) (test harness hops included), capture in /tmp/agent-pointer-live.png")
    }
}
