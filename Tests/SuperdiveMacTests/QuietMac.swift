import Foundation
@testable import SuperdiveMac

extension MacSignals {
    /// Signals of the test's own: nothing the person at this Mac does, and nothing another test posts, reaches it.
    static var quiet: MacSignals {
        MacSignals(workspace: NotificationCenter(), distributed: NotificationCenter(), hearsInput: false)
    }
}
