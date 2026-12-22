import Foundation
import SuperdiveCore

/// Carries out `CalendarCommand`s.
actor CalendarControl {
    static let shared = CalendarControl()

    func perform(_ command: CalendarCommand) async throws -> MacOutcome {
        throw SuperdiveError.refused("\(command.summary) isn't supported yet.")
    }
}
