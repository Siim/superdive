import Foundation
import SuperdiveCore

/// Carries out `SoundCommand`s.
struct SoundControl {
    func perform(_ command: SoundCommand) async throws -> MacOutcome {
        throw SuperdiveError.refused("\(command.summary) isn't supported yet.")
    }
}
