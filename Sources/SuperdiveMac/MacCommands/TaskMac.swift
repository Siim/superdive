import SuperdiveCore

/// A task's `mac` commands. `afterwards` runs once each is over, also one that failed: whatever it brought to the front has
/// the keyboard then, and the user may have begun to type in the HUD meanwhile (`TaskHands` does the same after `open_app`).
public struct TaskMac: MacControl {
    private let mac: any MacControl
    private let afterwards: @Sendable () async -> Void

    public init(_ mac: any MacControl, afterwards: @escaping @Sendable () async -> Void) {
        self.mac = mac
        self.afterwards = afterwards
    }

    public func opener(of command: MacCommand) async -> AppInfo? { await mac.opener(of: command) }

    public func perform(_ command: MacCommand) async throws -> MacOutcome {
        do {
            let outcome = try await mac.perform(command)
            await afterwards()
            return outcome
        } catch {
            await afterwards()
            throw error
        }
    }
}
