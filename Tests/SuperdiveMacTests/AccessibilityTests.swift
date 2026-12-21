import CoreGraphics
import Testing
@testable import SuperdiveMac

@Suite struct AXRulesTests {
    @Test func nativeRoles() {
        #expect(AXRules.verdict(role: "AXButton", subrole: nil, actions: [], inWebArea: false) == .actionable)
        #expect(AXRules.verdict(role: "AXCell", subrole: nil, actions: [], inWebArea: false) == .actionable)
        #expect(AXRules.verdict(role: "AXGroup", subrole: nil, actions: [], inWebArea: false) == .no)
        #expect(AXRules.verdict(role: "AXGroup", subrole: nil, actions: ["AXPress"], inWebArea: false) == .actionable)
        #expect(AXRules.verdict(role: "AXStaticText", subrole: nil, actions: [], inWebArea: false) == .no)
        #expect(AXRules.verdict(role: "AXWindow", subrole: nil, actions: ["AXRaise", "AXPress"], inWebArea: false) == .no)
    }

    @Test func webContent() {
        // Clickable divs are groups with AXPress.
        #expect(AXRules.verdict(role: "AXGroup", subrole: nil, actions: ["AXPress"], inWebArea: true) == .actionable)
        #expect(AXRules.verdict(role: "AXGroup", subrole: "AXLink", actions: [], inWebArea: true) == .actionable)
        #expect(AXRules.verdict(role: "AXGroup", subrole: nil, actions: ["AXShowMenu"], inWebArea: true) == .no)
        // Text inside a link reports AXPress too; the link above it is the real target.
        #expect(AXRules.verdict(role: "AXStaticText", subrole: nil, actions: ["AXPress"], inWebArea: true) == .fallback)
        #expect(AXRules.verdict(role: "AXWebArea", subrole: nil, actions: ["AXPress"], inWebArea: true) == .no)
    }

    @Test func secureFields() {
        #expect(AXRules.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(AXRules.isSecure(role: "AXSecureTextField", subrole: nil))
        #expect(!AXRules.isSecure(role: "AXTextField", subrole: "AXSearchField"))
        #expect(!AXRules.isSecure(role: nil, subrole: nil))
    }

    @Test func labelOrder() {
        #expect(AXRules.label(title: "  ", description: "Close", placeholder: "x") == "Close")
        #expect(AXRules.label(title: "Send", description: "Close", placeholder: nil) == "Send")
        #expect(AXRules.label(title: nil, description: nil, placeholder: "Search") == "Search")
        #expect(AXRules.label(title: nil, description: nil, placeholder: nil, help: "Archive message") == "Archive message")
        #expect(AXRules.label(title: nil, description: "Archive", placeholder: nil, help: "Archive message") == "Archive")
        #expect(AXRules.label(title: nil, description: "", placeholder: nil) == nil)
        let long = String(repeating: "a", count: 300)
        #expect(AXRules.label(title: long, description: nil, placeholder: nil)?.count == 201)
    }

    @Test func visibility() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        #expect(AXRules.isVisible(CGRect(x: 10, y: 10, width: 50, height: 20), in: screen))
        #expect(!AXRules.isVisible(CGRect(x: 10, y: 900, width: 50, height: 20), in: screen))
        #expect(AXRules.isVisible(CGRect(x: -20, y: 10, width: 50, height: 20), in: screen))
        #expect(AXRules.isVisible(nil, in: screen))
        #expect(AXRules.isVisible(CGRect(x: 5000, y: 5000, width: 0, height: 0), in: screen), "zero-size groups keep children")
    }

    @Test func registryKeepsTheNewestSnapshots() {
        var registry = ElementRegistry<String>(capacity: 3)
        // One walk snapshot with many elements stays whole.
        for id in 0..<200 { registry.insert("w\(id)", snapshot: 1, id: id) }
        #expect(registry.value(snapshot: 1, id: 0) == "w0")
        #expect(registry.value(snapshot: 1, id: 199) == "w199")
        for snapshot in 2...4 as ClosedRange<UInt64> { registry.insert("hit\(snapshot)", snapshot: snapshot, id: 0) }
        #expect(registry.snapshotCount == 3)
        #expect(registry.value(snapshot: 1, id: 0) == nil, "the oldest snapshot is evicted")
        #expect(registry.value(snapshot: 4, id: 0) == "hit4")
        #expect(registry.value(snapshot: 4, id: 1) == nil)
        #expect(registry.value(snapshot: 9, id: 0) == nil)
    }

    @Test func walkShortcuts() {
        #expect(AXRules.needsActions(role: "AXButton", inWebArea: false))
        #expect(AXRules.needsActions(role: "AXGroup", inWebArea: false))
        #expect(!AXRules.needsActions(role: "AXSplitGroup", inWebArea: true))
        #expect(!AXRules.needsActions(role: "AXStaticText", inWebArea: false))
        #expect(AXRules.needsActions(role: "AXStaticText", inWebArea: true))
        #expect(AXRules.leafRoles.isSubset(of: AXRules.actionableRoles.union(["AXStaticText", "AXImage", "AXSecureTextField", "AXValueIndicator"])))
    }

    @Test func selectedTextCapsLengthAndDropsBlankText() {
        #expect(AXRules.selectedText(nil) == nil)
        #expect(AXRules.selectedText("") == nil)
        #expect(AXRules.selectedText("   \n\t ") == nil)
        #expect(AXRules.selectedText("hello world") == "hello world")
        #expect(AXRules.selectedText("line 1\nline 2") == "line 1\nline 2")
        let exact = String(repeating: "a", count: 500)
        #expect(AXRules.selectedText(exact) == exact)
        let over = String(repeating: "b", count: 600)
        let truncated = AXRules.selectedText(over)
        #expect(truncated?.count == 500)
        #expect(truncated?.hasSuffix("…") == true)
    }

    @Test func meaningfulUnderPointerSkipsBoundariesAndBlankContainers() {
        #expect(AXRules.isMeaningfulUnderPointer(role: "AXStaticText", label: "Error"))
        #expect(AXRules.isMeaningfulUnderPointer(role: "AXImage", label: nil))
        #expect(AXRules.isMeaningfulUnderPointer(role: "AXGroup", label: "Dark Mode"))
        #expect(!AXRules.isMeaningfulUnderPointer(role: "AXGroup", label: nil))
        #expect(!AXRules.isMeaningfulUnderPointer(role: "AXGroup", label: "  "))
        #expect(!AXRules.isMeaningfulUnderPointer(role: "AXScrollArea", label: nil))
        #expect(!AXRules.isMeaningfulUnderPointer(role: "AXUnknown", label: nil))
        #expect(!AXRules.isMeaningfulUnderPointer(role: "AXWindow", label: "Settings"))
        #expect(!AXRules.isMeaningfulUnderPointer(role: "AXWebArea", label: "Page"))
    }

    @Test func timeoutCircuitBreakerBacksOffHungPIDAndExpires() {
        var breaker = AXAccessibility.TimeoutCircuitBreaker(backoff: .milliseconds(1500), threshold: 2)
        let t0 = ContinuousClock.now
        #expect(!breaker.isOpen(for: 1234, now: t0))

        breaker.trip(pid: 1234, now: t0)
        #expect(breaker.isOpen(for: 1234, now: t0 + .milliseconds(500)))
        #expect(!breaker.isOpen(for: 5678, now: t0 + .milliseconds(500)))
        #expect(!breaker.isOpen(for: 1234, now: t0 + .milliseconds(1500)))

        breaker.trip(pid: 5678, now: t0)
        breaker.clear(pid: 5678)
        #expect(!breaker.isOpen(for: 5678, now: t0 + .milliseconds(100)))
    }
}
