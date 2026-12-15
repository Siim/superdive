import Foundation

/// Thresholds and limits for the Pilot. Every value is a user setting.
public struct PilotSettings: Sendable, Equatable, Codable {
    /// Act only when `targetVisible` is at least this.
    public var visibleThreshold: Double = 0.7
    /// Act only when the box confidence is at least this.
    public var boxConfidence: Double = 0.6
    /// A step is done when `done` is at least this.
    public var doneThreshold: Double = 0.8
    /// Below this a step is clearly not done, so an action may be repeated.
    public var notDoneThreshold: Double = 0.3
    /// Steps whose risk probability is at least this go through the Guard.
    public var riskThreshold: Double = 0.3
    /// The Router's pick is used without the Brain only when its probability is at least this.
    public var routeThreshold: Double = 0.75
    public var maxSteps: Int = 25
    public var timeLimit: Duration = .seconds(180)
    /// Fresh-frame retries when the target is not found, before re-planning.
    public var maxRetries: Int = 3
    public var maxReplans: Int = 2
    /// How long to wait for the screen to stop changing after an action.
    public var settleTimeout: Duration = .milliseconds(600)
    /// How long to keep checking `doneWhen` after an action before giving up on it.
    public var verifyTimeout: Duration = .milliseconds(2500)
    /// How long a `wait` step may wait.
    public var waitTimeout: Duration = .seconds(15)
    public var confirmCountdown: Duration = .seconds(3)

    public init() {}
}
