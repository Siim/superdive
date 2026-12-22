import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// Real events and Accessibility against Calculator. Run with `SUPERDIVE_LIVE=1 swift test --filter SystemLiveTests`.
/// Needs Accessibility, post-event and Input Monitoring permission for the terminal. Moves the pointer and types.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct SystemLiveTests {
    let ax = AXAccessibility()
    var hands: CGEventHands { CGEventHands(accessibility: ax) }

    private func log(_ message: String) {
        print("[live] \(message)")
    }

    private func calculatorElement(_ elements: [UIElement], labels: [String]) -> UIElement? {
        elements.first { $0.role == "AXButton" && labels.contains($0.label ?? "") }
    }

    /// Calculator's display text: AXValue of the static texts in the window (test-only raw AX).
    private func calculatorDisplay() -> String {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").first
        else { return "" }
        func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        var texts: [String] = []
        func visit(_ element: AXUIElement, depth: Int) {
            if attribute(element, "AXRole") as? String == "AXStaticText", let value = attribute(element, "AXValue") {
                texts.append("\(value)")
            }
            guard depth < 10 else { return }
            for child in (attribute(element, "AXChildren") as? [AXUIElement]) ?? [] { visit(child, depth: depth + 1) }
        }
        visit(AXUIElementCreateApplication(app.processIdentifier), depth: 0)
        return texts.joined(separator: " | ").replacingOccurrences(of: "\u{200E}", with: "")
    }

    @Test func calculatorEndToEnd() async throws {
        try await LiveMac.requireCalculatorIsNotOpen()
        let hands = self.hands
        let userPointer = CGEventHands.cursorLocation()
        defer {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").forEach { $0.terminate() }
        }

        // (a) Open Calculator through the fuzzy resolver.
        let openStart = ContinuousClock.now
        try await hands.perform(.openApp("calculator"))
        let openTime = ContinuousClock.now - openStart
        let front = await ax.frontmostApp()
        log("(a) openApp(\"calculator\") → frontmost \(front?.name ?? "nil") [\(front?.bundleID ?? "")] in \(openTime)")
        #expect(front?.bundleID == "com.apple.calculator")
        try await Task.sleep(for: .milliseconds(400))

        // Clear any previous value.
        try await hands.perform(.keys(KeyChord(key: "escape")))
        try await hands.perform(.keys(KeyChord(key: "escape")))

        // (b) Bounded summary walk → "7" → hit test at its centre → AXPress; then click "×".
        // A just-launched app builds its AX tree on first contact, so the first walk is slow: measure it with a
        // generous deadline, then the real 20 ms one.
        let generous = AXAccessibility(walkDeadline: .milliseconds(500))
        for pass in ["cold", "warm"] {
            let start = ContinuousClock.now
            let all = await generous.summary(limit: 120)
            log("    summary, \(pass), 500 ms deadline: \(all.count) elements in \(ContinuousClock.now - start)")
        }
        let walkStart = ContinuousClock.now
        let summary = await ax.summary(limit: 120)
        let walkTime = ContinuousClock.now - walkStart
        log("(b) summary(limit: 120): \(summary.count) elements in \(walkTime)")
        log("    buttons: \(summary.filter { $0.role == "AXButton" }.compactMap(\.label).joined(separator: ", "))")
        let seven = try #require(calculatorElement(summary, labels: ["7"]), "no 7 button in the summary")
        let sevenCentre = CGPoint(x: seven.frame.midX, y: seven.frame.midY)
        let hit = try #require(await ax.actionableElement(at: sevenCentre), "no actionable element at the 7 button")
        log("    actionableElement(at: \(sevenCentre)) → \(hit.role) \"\(hit.label ?? "")\" frame \(hit.frame) actions \(hit.actions)")
        #expect(hit.role == "AXButton")
        #expect(hit.label == "7")
        try await hands.perform(.press(hit))
        try await Task.sleep(for: .milliseconds(200))
        let afterSeven = calculatorDisplay()
        log("    after AXPress 7, display: \(afterSeven)")
        #expect(afterSeven.contains("7"))

        // Then "×", clicked at its centre. Calculator may be in RPN mode (no "=", an Enter key): compute 7 × 6 either way.
        let times = try #require(calculatorElement(summary, labels: ["×", "Multiply", "multiply"]), "no × button")
        let timesCentre = CGPoint(x: times.frame.midX, y: times.frame.midY)
        let timesHit = await ax.actionableElement(at: timesCentre)
        log("    × at \(timesCentre) → \(timesHit?.role ?? "nil") \"\(timesHit?.label ?? "")\"")
        #expect(timesHit?.label == times.label)
        func centre(_ labels: [String]) throws -> CGPoint {
            let element = try #require(calculatorElement(summary, labels: labels), "no \(labels[0]) button")
            return CGPoint(x: element.frame.midX, y: element.frame.midY)
        }
        let rpn = calculatorElement(summary, labels: ["Enter"]) != nil
        if rpn {
            try await hands.perform(.click(at: try centre(["Enter"]), button: .left, count: 1))
            try await hands.perform(.click(at: try centre(["6"]), button: .left, count: 1))
            try await hands.perform(.click(at: timesCentre, button: .left, count: 1))
        } else {
            try await hands.perform(.click(at: timesCentre, button: .left, count: 1))
            try await hands.perform(.click(at: try centre(["6"]), button: .left, count: 1))
            try await hands.perform(.click(at: try centre(["Equals", "="]), button: .left, count: 1))
        }
        try await Task.sleep(for: .milliseconds(250))
        let product = calculatorDisplay()
        log("    \(rpn ? "RPN: 7 Enter 6 ×" : "7 × 6 =") by clicks, display: \(product)")
        #expect(product.contains("42"))

        // (c) Hit-test latency, p50 over 20 calls.
        var samples: [Duration] = []
        for index in 0..<20 {
            let point = index.isMultiple(of: 2) ? sevenCentre : timesCentre
            let start = ContinuousClock.now
            _ = await ax.actionableElement(at: point)
            samples.append(ContinuousClock.now - start)
        }
        samples.sort()
        let ms = samples.map { Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1000 }
        log(String(format: "(c) actionableElement latency over 20: p50 %.2f ms, p90 %.2f ms, min %.2f ms, max %.2f ms",
                   ms[9], ms[17], ms[0], ms[19]))
        #expect(ms[9] < 50)

        // Typing (unicode chunks) through `.type`: digits typed as text land in Calculator.
        try await hands.perform(.keys(KeyChord(key: "escape")))
        try await Task.sleep(for: .milliseconds(150))
        log("    after escape: \(calculatorDisplay())")
        try await hands.perform(.keys(KeyChord(key: "escape")))
        try await Task.sleep(for: .milliseconds(150))
        log("    after escape 2: \(calculatorDisplay())")
        // Calculator reads one character per key event, so type a single character here; multi-character chunks
        // are for text fields, which take the whole string.
        log("    frontmost before typing: \(await ax.frontmostApp()?.name ?? "nil")")
        try await hands.perform(.type("5", into: nil))
        try await Task.sleep(for: .milliseconds(250))
        let typed = calculatorDisplay()
        log("    after type(\"5\"), display: \(typed)")
        #expect(typed.contains("5"))
        try await hands.perform(.keys(KeyChord(key: "escape")))
        try await hands.perform(.keys(KeyChord(key: "escape")))

        // (d) Takeover: a tagged synthetic move is NOT reported; an untagged one is (control).
        let monitor = TakeoverMonitor()
        let reports = Mutex(0)
        monitor.onTakeover = { reports.withLock { $0 += 1 } }
        try monitor.start()
        log("(d) monitor armed: \(monitor.isArmed)")
        #expect(monitor.isArmed)
        // Baseline: anything reported while we post nothing is the user's own input.
        try await Task.sleep(for: .milliseconds(400))
        let baseline = reports.withLock { $0 }
        log("    idle baseline (400 ms, no synthetic input) → takeover reports: \(baseline)")
        let origin = CGEventHands.cursorLocation()
        try await hands.move(to: CGPoint(x: origin.x + 120, y: origin.y + 80))
        try await hands.move(to: origin)
        let animated = CGEventHands(accessibility: ax, speed: .fast)
        try await animated.move(to: CGPoint(x: origin.x + 300, y: origin.y + 150))
        try await animated.move(to: origin)
        try await Task.sleep(for: .milliseconds(300))
        let afterTagged = reports.withLock { $0 } - baseline
        log("    tagged synthetic moves (2 instant + 2×12 fast-animated) → takeover reports: \(afterTagged)")
        #expect(baseline > 0 || afterTagged == 0, "tagged events were reported while the user was idle")
        let untagged = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                               mouseCursorPosition: CGPoint(x: origin.x + 60, y: origin.y + 40), mouseButton: .left)
        untagged?.post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(300))
        let afterUntagged = reports.withLock { $0 } - baseline - afterTagged
        log("    untagged control move → takeover reports: \(afterUntagged)")
        #expect(afterUntagged >= 1)
        monitor.stop()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!monitor.isArmed)

        // (e) Quit Calculator (also in `defer`), and put the pointer back.
        let calculators = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator")
        let quitStart = ContinuousClock.now
        let asked = calculators.map { $0.terminate() }
        log("    terminate() → \(asked)")
        // `isTerminated` only refreshes on a main run loop; ask the kernel instead.
        var gone = false
        for _ in 0..<160 where !gone {
            try await Task.sleep(for: .milliseconds(50))
            gone = calculators.allSatisfy { kill($0.processIdentifier, 0) != 0 }
        }
        log("(e) Calculator quit: \(gone) after \(ContinuousClock.now - quitStart)")
        #expect(gone)
        try await hands.move(to: userPointer)
    }

    @Test func unknownAppIsRefused() async {
        await #expect(throws: SuperdiveError.refused("No app named Zzqx Nonexistent")) {
            try await hands.perform(.openApp("Zzqx Nonexistent"))
        }
    }

    @Test func permissionsAndCatalog() async throws {
        let statuses = Permissions.statuses()
        log("permissions: " + Permission.allCases.map { "\($0.rawValue)=\(statuses[$0]?.rawValue ?? "?")" }.joined(separator: ", "))
        #expect(Set(statuses.keys) == Set(Permission.allCases))
        #expect((statuses[.accessibility] == .granted) == AXIsProcessTrusted())
        #expect((statuses[.screenRecording] == .granted) == CGPreflightScreenCaptureAccess())
        let start = ContinuousClock.now
        let names = await InstalledApps().appNames()
        log("InstalledApps: \(names.count) names in \(ContinuousClock.now - start); first: \(names.prefix(5).joined(separator: ", "))")
        #expect(names.contains("Calculator"))
        #expect(names.count <= 254)
        log("secure input active: \(ax.isSecureInputActive())")
    }
}
