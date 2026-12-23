import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveMac

/// Whose windows lie over the front app's: what a coding agent's look at the screen would show besides that app.
@Suite struct WindowsOnTopTests {
    private let front: Int32 = 10, passwords: Int32 = 20, terminal: Int32 = 30, own: Int32 = 99

    private func window(_ pid: Int32, layer: Int = 0, width: CGFloat = 400, height: CGFloat = 300, alpha: Double = 1) -> WindowRecord {
        WindowRecord(id: UInt32(pid), pid: pid, layer: layer, bounds: CGRect(x: 0, y: 0, width: width, height: height), alpha: alpha)
    }

    private func onTop(_ windows: [WindowRecord]) -> [Int32] { WindowsOnTop.pids(in: windows, front: front, own: own) }

    @Test func aPanelOverTheFrontAppIsFound() {
        #expect(onTop([window(passwords, layer: 3), window(front), window(terminal)]) == [passwords])
        #expect(onTop([window(terminal), window(front)]) == [terminal], "a floating window need not have a level of its own")
        #expect(onTop([window(passwords, layer: 3), window(passwords, layer: 8), window(front)]) == [passwords], "each app once")
    }

    @Test func whatHidesNothingAndWhatIsBehindDoNotCount() {
        #expect(onTop([window(front), window(passwords), window(terminal)]).isEmpty, "behind it")
        #expect(onTop([window(own, layer: 25), window(front)]).isEmpty, "Superdive's own HUD is in no picture")
        #expect(onTop([window(passwords, layer: 25, width: 30, height: 22), window(front)]).isEmpty, "a menu-bar item")
        #expect(onTop([window(passwords, layer: 25, width: 900, height: 22), window(front)]).isEmpty)
        #expect(onTop([window(passwords, layer: 3, alpha: 0), window(front)]).isEmpty, "not to be seen")
    }

    @Test func aFrontAppWithoutAWindowLeavesTheOthersWhereTheyAre() {
        // Finder's desktop in front, a terminal's window on it and a password manager's panel over both.
        #expect(onTop([window(passwords, layer: 3), window(terminal)]) == [passwords])
        #expect(onTop([window(front, layer: 25, width: 30, height: 22), window(terminal)]).isEmpty)
    }
}

/// The app a name opens, by what the user's lists name it by. Every Mac has these.
@Suite struct AppToOpenTests {
    @Test(arguments: [("Calculator", "com.apple.calculator"), ("messages", "com.apple.MobileSMS"), ("Terminal.app", "com.apple.Terminal")])
    func aNameIsReadAsTheAppItOpens(name: String, bundleID: String) async {
        #expect(await InstalledApps.shared.app(toOpen: name)?.bundleID == bundleID)
    }

    @Test func aNameOfNothingIsNoApp() async {
        #expect(await InstalledApps.shared.app(toOpen: "No Such App 4711") == nil)
    }
}
