import AppKit
import ApplicationServices
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// What a live check needs of this Mac. Without it the check is skipped, with the reason (`skipLive`): it neither passes
/// nor fails for something the code can't help.
enum LiveMac {
    static let calculator = "com.apple.calculator"

    /// The screen is on and unlocked, and this process has Accessibility and `permissions`.
    static func require(_ permissions: Permission...) throws {
        if let blocker = CheckEnvironment.screenBlocker() { try skipLive(blocker) }
        guard AXIsProcessTrusted() else { try skipLive("Accessibility isn't granted to this process") }
        for permission in permissions where Permissions.status(permission) != .granted {
            try skipLive("\(permission.title) isn't granted to this process")
        }
    }

    /// For a check that presses Calculator's keys: what the user has on its display can't be put back (a sum half typed, the
    /// RPN stack), so a Calculator that is already open is the user's.
    static func requireCalculatorIsNotOpen() async throws {
        // The check before this one may have only just closed its own.
        let gone = await Starved.eventually(within: .seconds(3)) {
            NSRunningApplication.runningApplications(withBundleIdentifier: calculator).isEmpty
        }
        if !gone { try skipLive("Calculator is open, and this check would clear what is in it") }
    }
}
