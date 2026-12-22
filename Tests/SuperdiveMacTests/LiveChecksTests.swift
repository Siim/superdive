import Foundation
import Testing

/// How the live checks end when they can't run here: skipped, never passed or failed (`skipLive`, `LiveMac`).
@Suite struct LiveChecksTests {
    private func sources() throws -> [(String, String)] {
        let folder = DocsTests.root.appending(path: "Tests/SuperdiveMacTests")
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            .filter { $0.hasSuffix(".swift") && !$0.hasPrefix("AppUIShared") && $0 != "LiveChecksTests.swift" }
            .map { ($0, try String(contentsOf: folder.appending(path: $0), encoding: .utf8)) }
    }

    /// A locked screen or a missing permission is this Mac's, not the code's.
    @Test func aCheckThatCannotRunHereIsSkippedNotFailed() throws {
        for (file, text) in try sources() {
            for guess in ["#expect(blocker == nil", "#expect(AXIsProcessTrusted()", "#require(AXIsProcessTrusted()",
                          "#require(CheckEnvironment.screenBlocker()", "Issue.record(\"Screen Recording permission", "odel else { return }"] {
                #expect(!text.contains(guess), "\(file): \(guess)")
            }
        }
    }

    /// Pressing its keys in the user's Calculator loses what they had there.
    @Test func whatPressesCalculatorsKeysLeavesTheUsersAlone() throws {
        var pressing = 0
        for (file, text) in try sources() where text.contains("\"Multiply\"") {
            pressing += 1
            #expect(text.contains("try await LiveMac.requireCalculatorIsNotOpen()"), "\(file)")
        }
        #expect(pressing >= 4)
    }
}
