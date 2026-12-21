import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// The menu-bar extras owner cache. Pure: no Accessibility calls.
@Suite struct ExtrasOwnersTests {
    private func owner(_ pid: pid_t, _ name: String? = nil, system: Bool = false) -> AXAccessibility.RunningOwner {
        AXAccessibility.RunningOwner(pid: pid, name: name, isSystemHost: system)
    }

    @Test func readableListsOwnersSystemHostsFirst() {
        var cache = ExtrasOwners()
        let now = ContinuousClock.now
        cache.record(owner(30, "Slack"), hasExtras: true, at: now)
        cache.record(owner(20, "Notes"), hasExtras: false, at: now)
        cache.record(owner(40, "MenuBarAgent", system: true), hasExtras: true, at: now)
        cache.record(owner(10, "Docker"), hasExtras: true, at: now)
        #expect(cache.readable().map(\.pid) == [40, 10, 30])
    }

    @Test func uncheckedAsksNewAppsAndRechecksOnlyNonOwners() {
        var cache = ExtrasOwners()
        let start = ContinuousClock.now
        cache.record(owner(1), hasExtras: true, at: start)
        cache.record(owner(2), hasExtras: false, at: start)
        #expect(cache.unchecked(among: [1, 2, 3], now: start + .seconds(1)) == [3])
        #expect(cache.unchecked(among: [1, 2, 3], now: start + cache.recheck) == [2, 3])
    }

    @Test func pruneForgetsExitedApps() {
        var cache = ExtrasOwners()
        let now = ContinuousClock.now
        cache.record(owner(1), hasExtras: true, at: now)
        cache.record(owner(2), hasExtras: true, at: now)
        cache.prune(running: [2])
        #expect(cache.readable().map(\.pid) == [2])
        #expect(cache.unchecked(among: [1], now: now) == [1], "a reused pid is asked again")
    }

    @Test func discoveryIsThrottled() {
        var cache = ExtrasOwners()
        let now = ContinuousClock.now
        #expect(cache.discoveryDue(now: now))
        cache.lastDiscovery = now
        #expect(!cache.discoveryDue(now: now + .seconds(1)))
        #expect(cache.discoveryDue(now: now + cache.discoveryInterval))
    }

    @Test func systemHostsIncludeMenuBarAgent() {
        // On macOS 26 and later Wi‑Fi, Battery and Control Center live in MenuBarAgent's extras bar.
        #expect(AXAccessibility.systemExtrasHosts.contains("com.apple.MenuBarAgent"))
        #expect(AXAccessibility.systemExtrasHosts.contains("com.apple.systemuiserver"))
        #expect(AXAccessibility.systemExtrasHosts.contains("com.apple.controlcenter"))
    }

    @Test func elementAttributesIncludeHelpAndVisibleChildrenRolesCoverListContainers() {
        #expect(AX.elementAttributes.contains(AX.help))
        #expect(AX.labelledAttributes.last == AX.identifier)
        for role in ["AXTable", "AXOutline", "AXList", "AXScrollArea", "AXBrowser"] {
            #expect(AX.visibleChildrenRoles.contains(role), "\(role)")
        }
    }
}

/// Real Accessibility reads of the menu bar. Run with `SUPERDIVE_LIVE=1 swift test --filter LabelledLiveTests`.
/// Needs Accessibility permission for the terminal. Reads only: never presses or clicks.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct LabelledLiveTests {
    let ax = AXAccessibility()

    private func log(_ message: String) {
        print("[live] \(message)")
    }

    private func timed(_ target: String, near: CGPoint? = nil) async -> ([UIElement], Duration) {
        let start = ContinuousClock.now
        let found = await ax.labelled(target, near: near)
        let elapsed = ContinuousClock.now - start
        log("labelled(\"\(target)\", near: \(near.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "nil")) in "
            + "\(elapsed.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
        for element in found {
            let f = element.frame
            log("  \(element.role) \"\(element.label ?? "")\" frame (\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))×\(Int(f.height)))"
                + " actions \(element.actions)")
        }
        return (found, elapsed)
    }

    @Test func appleMenu() async throws {
        #expect(AXIsProcessTrusted(), "the terminal needs Accessibility permission")
        var times: [Duration] = []
        var first: UIElement?
        for _ in 0..<4 {
            let (found, elapsed) = await timed("the Apple logo in the menu bar")
            times.append(elapsed)
            first = found.first
        }
        let apple = try #require(first)
        #expect(apple.role == "AXMenuBarItem")
        #expect(apple.label == "Apple")
        #expect(apple.frame.minX < 80 && apple.frame.minY < 10, "top-left: \(apple.frame)")
        #expect(apple.actions.contains("AXPress"))
        log("Apple menu latencies: \(times.map { $0.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))) })")
        // Warm lookups stay within the budget (the first may pay for cold AX connections).
        #expect(times.dropFirst().allSatisfy { $0 < .milliseconds(120) })
    }

    @Test func wifiStatusItem() async throws {
        var times: [Duration] = []
        var found: [UIElement] = []
        for _ in 0..<3 {
            let (result, elapsed) = await timed("the Wi-Fi icon in the menu bar")
            times.append(elapsed)
            found = result
        }
        log("Wi-Fi latencies: \(times.map { $0.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))) })")
        guard let wifi = found.first else {
            log("no Wi-Fi item: it isn't in the menu bar on this Mac")
            return
        }
        #expect(wifi.role == "AXMenuBarItem")
        #expect(wifi.frame.minY < 10)
        #expect(LabelMatch.keys(wifi.label ?? "").contains("wifi"))
    }

    @Test func otherStatusItemsAfterDiscovery() async throws {
        let start = ContinuousClock.now
        await ax.prepareMenuBarExtras()
        log("prepareMenuBarExtras in \((ContinuousClock.now - start).formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
        for target in ["the control centre icon in the menu bar", "the battery icon in the menu bar",
                       "the clock in the menu bar", "the ChatGPT icon in the menu bar", "the File menu"] {
            _ = await timed(target)
            _ = await timed(target)
        }
        _ = await timed("Control Center", near: CGPoint(x: 1620, y: 16))
    }
}
