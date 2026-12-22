import Foundation
import SuperdiveCore

/// Carries out `WebCommand`s.
struct WebOpener {
    func perform(_ command: WebCommand) async throws -> MacOutcome {
        throw SuperdiveError.refused("\(command.summary) isn't supported yet.")
    }
}
