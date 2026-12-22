import Foundation
import SuperdiveCore

/// Carries out `MacCommand`s through macOS (`MacControl`), one adapter a family.
public struct MacController: MacControl {
    /// The app a task works in while this command runs beside it (`MacCommand.besideTask`): its windows are left alone and
    /// it stays in front. Nil when no other task runs.
    private let busyApp: Int32?

    public init(besideTaskIn app: Int32? = nil) { busyApp = app }

    public func perform(_ command: MacCommand) async throws -> MacOutcome {
        switch command {
        case .web(let command): try await WebOpener().perform(command)
        case .sound(let command): try await SoundControl().perform(command)
        case .windows(let command): try await WindowArranger.shared.perform(command, busy: busyApp)
        case .calendar(let command): try await CalendarControl.shared.perform(command)
        }
    }

    public func opener(of command: MacCommand) async -> AppInfo? {
        guard case .web(let command) = command else { return nil }
        return WebOpener().opener(of: command)
    }
}
