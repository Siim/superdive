import Foundation
import Observation
import enum SkycloneCore.PilotEvent
import enum SkycloneCore.ConfirmMode
import enum SkycloneCore.Outcome
import enum SkycloneCore.PilotState

/// Stands in until the real controller is wired to the Pilot: every request fails with a plain reason,
/// so the menu, shortcuts, Setup and Settings can be used and checked on their own.
@MainActor
@Observable
final class UnavailableSessionController: SessionController {
    @ObservationIgnored let events: AsyncStream<PilotEvent>
    @ObservationIgnored private let continuation: AsyncStream<PilotEvent>.Continuation

    private(set) var request: String?
    let confirmMode: ConfirmMode = .explicit
    let micLevel: Double = 0
    let partialTranscript = ""
    let micLive = false
    let screenObserved = false
    let computerAudioOn = false

    static let reason = "Superdive's engine isn't connected in this build. Run with --demo to try the interface."

    init() {
        (events, continuation) = AsyncStream.makeStream(of: PilotEvent.self)
    }

    func submit(_ request: String) {
        self.request = request
        continuation.yield(.state(.failed))
        continuation.yield(.outcome(.failed(Self.reason)))
        continuation.yield(.state(.idle))
    }

    func startListening() { submit("") }
    func stopListening() {}
    func pause() {}
    func stop() {}
    func resume() {}
    func answerConfirm(_ approved: Bool) {}
}
