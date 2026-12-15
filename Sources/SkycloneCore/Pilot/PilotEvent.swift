import CoreGraphics
import Foundation

public enum PilotState: String, Sendable, Equatable {
    case idle, routing, planning, acting, waiting, confirming, paused, done, failed, stopped
}

public enum Outcome: Sendable, Equatable {
    case done(String?)
    case failed(String)
    case stopped(String)
}

/// Where time went for one decision.
public struct Timing: Sendable, Equatable {
    public var observe: Duration
    public var reflex: Duration
    public var act: Duration

    public init(observe: Duration = .zero, reflex: Duration = .zero, act: Duration = .zero) {
        self.observe = observe
        self.reflex = reflex
        self.act = act
    }
}

/// Everything the UI and the CLI show. Emitted in order on `Pilot.events`.
public enum PilotEvent: Sendable, Equatable {
    case state(PilotState)
    case route(Route)
    case plan(Plan)
    case step(index: Int, Step)
    case stepFinished(index: Int)
    /// The control about to be acted on, in global points.
    case target(CGRect, label: String?)
    /// A point/teach annotation that stays until the screen changes.
    case annotation(CGRect, label: String)
    case reply(String)
    case confirm(Step)
    case timing(Timing)
    case usage(Usage)
    case note(String)
    case outcome(Outcome)
}
