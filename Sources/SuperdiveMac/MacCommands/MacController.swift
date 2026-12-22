import Foundation
import SuperdiveCore

/// Carries out `MacCommand`s through macOS (`MacControl`), one adapter a family.
public struct MacController: MacControl {
    public init() {}

    public func perform(_ command: MacCommand) async throws -> MacOutcome {
        switch command {
        case .web(let command): try await WebOpener().perform(command)
        case .sound(let command): try await SoundControl().perform(command)
        case .windows(let command): try await WindowArranger.shared.perform(command)
        case .calendar(let command): try await CalendarControl.shared.perform(command)
        }
    }
}
