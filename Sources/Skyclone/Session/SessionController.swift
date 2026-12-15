import SkycloneCore

/// The one seam between the app's UI and the engine (Pilot, Ears, Eyes, Hands).
///
/// The UI only reads these properties and calls these methods; it never sees the adapters.
/// Conformers should be `@Observable`, so the HUD follows the mic level, transcript and sensor flags
/// without polling. `DemoSessionController` scripts a session; the real controller bridges the Pilot.
@MainActor
protocol SessionController: AnyObject {
    /// Pilot events, in order, for every task this session runs. The app is the only consumer.
    var events: AsyncStream<PilotEvent> { get }

    /// The request being worked on (typed, or the committed transcript). Nil before the first one.
    var request: String? { get }
    /// How the pending `.confirm` must be answered. Read when `.confirm` arrives.
    var confirmMode: ConfirmMode { get }

    /// Microphone level, 0...1, while `micLive`.
    var micLevel: Double { get }
    /// The live, uncommitted transcript. Shown only; never acted on.
    var partialTranscript: String { get }
    /// Privacy indicators (U8): each is true only while that sensor is actually running.
    var micLive: Bool { get }
    var screenObserved: Bool { get }
    var computerAudioOn: Bool { get }

    /// Starts a task from typed text or committed speech. While a task runs (or is paused for a
    /// correction) it is a correction: the original request stays as context.
    func submit(_ request: String)
    /// Opens the mic. Committed speech is submitted by the controller itself.
    func startListening()
    /// Closes the mic. Whatever was committed is submitted; partial text is dropped.
    func stopListening()
    /// Freezes the running task while the user corrects it. Never resumes by itself.
    func pause()
    /// Stops the task (or listening) now.
    func stop()
    /// Looks at the screen again, then continues a paused task.
    func resume()
    /// Answers the pending `.confirm`. False cancels the risky step.
    func answerConfirm(_ approved: Bool)
}

extension SessionController {
    /// True while there is anything to show for the privacy indicators.
    var isSensing: Bool { micLive || screenObserved || computerAudioOn }
}
