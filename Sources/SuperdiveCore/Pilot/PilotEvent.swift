import CoreGraphics
import Foundation

public enum PilotState: String, Codable, Sendable, Equatable, CaseIterable {
    case idle, routing, planning, acting, waiting, confirming, paused, done, failed, stopped
}

public enum Outcome: Sendable, Equatable {
    case done(String?)
    case failed(String)
    case stopped(String)
}

/// Where time went for one decision: a Jev verdict and what came of it, an action, a Router call or a Brain turn. The
/// Pilot reports one (`.timing`) for every decision it makes, so the debug strip moves with each.
public struct Timing: Sendable, Equatable {
    /// What the decision was for.
    public enum Kind: String, Sendable, Equatable, CaseIterable {
        /// Finding a step's target and acting on it, by kind of step.
        case click, point, teach, type, key, scroll, drag, draw
        case openApp = "open app"
        /// A check after an action that its `doneWhen` came true.
        case verify
        /// A `wait` step's poll, or a teach step's wait for the user.
        case wait
        /// Checking a step's contingencies (`unless`).
        case unless
        /// Looking at the screen again after a pause, before an action with no target to find again.
        case look
        /// The Router.
        case route
        /// Quick Jev follow-up classification.
        case followUp = "followup"
        /// A Brain turn.
        case brain
    }

    public var kind: Kind
    /// Capturing and encoding the frame.
    public var observe: Duration
    /// Jev's answer (the Router's, for `.route`).
    public var reflex: Duration
    /// Grounding between Jev's answer and the action: hit-tests, label lookups, a sharper second look, a pick among
    /// lookalikes.
    public var ground: Duration
    /// Posting the action.
    public var act: Duration
    /// A Brain turn: from asking to its first step, once that arrived.
    public var firstStep: Duration?
    /// A Brain turn: from asking to its end, once that arrived.
    public var turn: Duration?
    /// A Brain turn: true when this turn ran on a carried warm session from a prior `.done` task, false when it ran on
    /// a fresh (cold/recap) session. Nil for non-Brain decisions or synthetic timings without session metadata.
    public var carriedSession: Bool?
    /// The Jev tokens the run has used so far, this decision's included. Nil when not reported (a Brain turn).
    public var usage: Usage?

    public init(_ kind: Kind = .click, observe: Duration = .zero, reflex: Duration = .zero, ground: Duration = .zero,
                act: Duration = .zero, firstStep: Duration? = nil, turn: Duration? = nil,
                carriedSession: Bool? = nil, usage: Usage? = nil) {
        self.kind = kind
        self.observe = observe
        self.reflex = reflex
        self.ground = ground
        self.act = act
        self.firstStep = firstStep
        self.turn = turn
        self.carriedSession = carriedSession
        self.usage = usage
    }
}

/// Hands may throw this instead of acting: the user was busy at the screen (during their turn in a teach step, which
/// doesn't pause the task) after the Pilot last looked at it, so the action would have been decided blind to what they
/// did; or a bump of the mouse moved the pointer on its way (`handMoved`). Nothing happened. The Pilot doesn't pause:
/// what the step was decided on is stale, as after a pause, so the step looks at the screen again before it acts.
public struct ActionHeld: Error, Sendable, Equatable {
    /// The user's hand nudged the mouse; it rests again by now.
    public var handMoved: Bool

    public init(handMoved: Bool = false) {
        self.handMoved = handMoved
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
    /// A persistent overlay drawing (shape, arrow, path, text callout, or numbered teach circle).
    case drawing(OverlayDrawing)
    /// Removes all persistent overlay drawings.
    case clearDrawings
    case reply(String)
    case confirm(Step)
    /// A review card shown while the Brain turn was still streaming was withdrawn because the rest of the turn
    /// changed, dropped or failed that step.
    case confirmWithdrawn
    case timing(Timing)
    case usage(Usage)
    /// Per-turn token usage reported by the Brain harness (additive across turns in a task).
    case brainUsage(BrainUsage)
    /// A sanitized rate-limit / quota update from the Brain harness (e.g. Codex `account/rateLimits/updated`).
    case rateLimit(RateLimitStatus)
    case note(String)
    /// Gentle notice for a long-running task (for example, after 5 minutes of active running time). Never pauses or
    /// interrupts the task.
    case reminder(String)
    case outcome(Outcome)
    /// Where the task runs from now on (background mode). The HUD, overlay, takeover and capture follow it.
    case venue(Venue)
    /// Where the drawn agent cursor goes before a background action, in global points.
    case agentCursor(CGPoint, AgentGesture)
    /// A crop of the background target around the control, for the review card: the user may not see the window.
    case preview(Frame)
    /// Superdive's own on-screen text style changed (via Grammar fast path or Brain `restyle` step).
    case textStyle(OnScreenTextStyle)
}
