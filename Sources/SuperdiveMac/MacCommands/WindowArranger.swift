import Foundation
import SuperdiveCore

/// Carries out `WindowCommand`s.
actor WindowArranger {
    static let shared = WindowArranger()

    func perform(_ command: WindowCommand) async throws -> MacOutcome {
        throw SuperdiveError.refused("\(command.summary) isn't supported yet.")
    }
}
