import CoreGraphics
import Foundation

/// How sharp a frame the caller needs. Jev reads small text better at higher detail but answers faster at lower.
public enum FrameDetail: Sendable, Equatable {
    /// About 768 px on the long side. For `done` and screen-state questions.
    case glance
    /// About 1024 px on the long side. For Box questions.
    case look
}

/// The frame source. Implemented with ScreenCaptureKit in SuperdiveMac.
public protocol Eyes: Sendable {
    /// The newest observation whose frame was captured strictly after `after` (any frame when nil).
    /// Waits for a new frame when the latest one is too old. `Observation.elements` is left empty.
    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation
    /// Returns once the screen stops changing after `after`, or when `timeout` passes. Never throws for a timeout.
    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws
    /// A sharper crop of `region` (global points) cut from the native-resolution buffer of the newest frame,
    /// encoded with each side between 280 and 1568 px. The crop's `displayFrame` is the region it covers.
    func crop(_ region: CGRect) async throws -> Frame
    /// Whether anything inside `region` (global points; nil means anywhere) changed in frames after `sequence`.
    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool
}

/// Accessibility reads, bounded by short messaging timeouts. Implemented in SuperdiveMac.
public protocol Accessibility: Sendable {
    func frontmostApp() async -> AppInfo?
    /// The first actionable element at or above the element under `point` (global points), or nil.
    func actionableElement(at point: CGPoint) async -> UIElement?
    /// Other on-screen elements in the frontmost window with the same role and label, excluding `element`.
    func lookalikes(of element: UIElement) async -> [UIElement]
    func focusedElement() async -> UIElement?
    /// The focused element's text value. Nil when unavailable or secure.
    func focusedValue() async -> String?
    /// A capped walk of the focused window (at most `limit` elements, about 20 ms) for the Brain's context.
    func summary(limit: Int) async -> [UIElement]
    /// True while some app holds secure event input (a password field). Takeover can't see keys then.
    func isSecureInputActive() -> Bool
    /// On-screen elements whose label fits `target` (menu bar, menu-bar extras and the focused window), nearest
    /// to `near` first. Bounded to about 60 ms. Finds tiny controls Jev's box can't place (e.g. the Apple menu).
    func labelled(_ target: String, near: CGPoint?) async -> [UIElement]
    /// The bundle ID of the app whose window is on top at `point` (global points), from the window server rather than
    /// Accessibility: what a synthetic click there lands on, whichever app is in front and whether or not an element
    /// was found there. Superdive's own windows don't count. Nil when unknown. About 1 ms, no message to any app.
    func windowOwner(at point: CGPoint) async -> String?
    /// The title of the frontmost app's focused window, nil when unknown. With `focusedElement`, where keys and typing
    /// go: two drafts or two conversations often differ only in it.
    func focusedWindowTitle() async -> String?
    /// The on-screen part of the frontmost app's focused window (global points, y down), nil when unknown. A scroll
    /// without a target aims inside it.
    func focusedWindowFrame() async -> CGRect?
    /// Where the pointer is (global points, y down), nil when unknown.
    func pointerLocation() async -> CGPoint?
    /// How many items the focused list, outline, table or icon view has selected (Finder's files), nil when unknown or
    /// when the focus isn't one. A delete there deletes them all.
    func selectedItemCount() async -> Int?
}

extension Accessibility {
    public func labelled(_ target: String, near: CGPoint?) async -> [UIElement] { [] }
    public func windowOwner(at point: CGPoint) async -> String? { nil }
    public func focusedWindowTitle() async -> String? { nil }
    public func focusedWindowFrame() async -> CGRect? { nil }
    public func pointerLocation() async -> CGPoint? { nil }
    public func selectedItemCount() async -> Int? { nil }
}

/// Jev: fast typed decisions.
public protocol Reflexes: Sendable {
    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict
    /// Picks which of `candidates` (labels of lookalike controls) the step means, from the request text alone.
    func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double)
    /// Sorts a request into a fast-path intent. `apps` are installed app names.
    func route(_ request: String, apps: [String]) async throws -> Route
}

public struct BrainRequest: Sendable, Equatable {
    /// What the user asked for.
    public var task: String
    /// The current screen. Harnesses that accept images send `observation.frame.image`.
    public var observation: Observation?
    /// Steps already done and what went wrong, oldest first, as short lines. Always the task's WHOLE history, on every
    /// turn of a session too: a session that keeps context sends only the lines it hasn't sent yet, since it alone
    /// knows what it actually wrote (a turn dropped before its message went out sends nothing, so its lines go with
    /// the next message). A fresh session sends them all.
    public var history: [String]
    /// Why the Pilot is asking again, e.g. "an unexpected dialog appeared". Nil for the first plan.
    public var replanReason: String?
    /// What the computer said recently (system-audio transcript from Scribe), oldest first. Nil when not listening.
    public var heard: String?
    /// Reasoning effort for this call ("low" … "max"); nil uses the harness setting. Re-plans and "think hard" raise it.
    public var effort: String?
    /// The user's custom instructions from Settings ("Use Apple Mail for email"): standing preferences, trusted like the
    /// task. Set on every turn; the first message of a session carries them and follow-ups don't repeat them, since the
    /// session keeps that context. Nil when the user wrote none.
    public var instructions: String?

    /// The tasks that ended in the last minutes, oldest first (`Pilot.recentTasks`): what "it", "that" or "again" in the
    /// task may refer to. Context only, never what to do; a session's first message carries them.
    public var recent: [TaskRecap]

    public init(task: String, observation: Observation? = nil, history: [String] = [], replanReason: String? = nil,
                heard: String? = nil, effort: String? = nil, instructions: String? = nil, recent: [TaskRecap] = []) {
        self.task = task
        self.observation = observation
        self.history = history
        self.replanReason = replanReason
        self.heard = heard
        self.effort = effort
        self.instructions = instructions
        self.recent = recent
    }
}

/// How a request reached Superdive. Typed, push-to-talk and CLI requests came directly from the user, so their words
/// go in the Brain's trusted user-history block in later tasks. An open-mic (or wake-phrase) sentence may have caught
/// background audio, so its words stay in the fenced untrusted block.
public enum RequestOrigin: String, Sendable, Equatable {
    case typed
    case pushToTalk
    case openMic
    case cli

    /// True when the user directly initiated and supplied the request words (typed, push-to-talk, or CLI).
    public var isTrusted: Bool {
        switch self {
        case .typed, .pushToTalk, .cli: true
        case .openMic: false
        }
    }

    /// Provenance of a task combined with a correction or continuation: if either part came from the open mic, the
    /// combined text may hold overheard audio and stays untrusted.
    public func combined(with other: RequestOrigin) -> RequestOrigin {
        isTrusted && other.isTrusted ? self : .openMic
    }
}

/// A task that ended, as the next tasks' Brain hears of it: what was asked, how it ended, where, and the steps that
/// worked. A task that touched a sensitive app (a password manager, a terminal) keeps only what was asked and how it
/// ended; a stopped or user-declined task leaves only a wordless tombstone (`isTombstone`) that ends any follow-up
/// chain.
public struct TaskRecap: Sendable, Equatable {
    /// What the user asked. Empty for a tombstone (a stopped or declined task keeps no words).
    public var request: String
    /// "done", "failed: <why>", "stopped by the user" or "declined by the user".
    public var outcome: String
    /// The reply shown when it ended, if one was.
    public var reply: String?
    /// The app in front and its window's title as it ended.
    public var app: String?
    public var window: String?
    /// The steps that worked, oldest first (their summaries, as the history has them).
    public var steps: [String]
    /// How long before this request it ended.
    public var secondsAgo: Int
    /// Where the request words came from: decides whether `request` goes in the trusted user-history block or stays in
    /// the fenced untrusted block. Defaults to `.openMic` (fail-closed) so unknown provenance is never trusted.
    public var origin: RequestOrigin
    /// True for a stopped or user-declined task: carries no words, reply, app, window or steps, and ends any earlier
    /// follow-up chain.
    public var isTombstone: Bool

    public init(request: String, outcome: String, reply: String? = nil, app: String? = nil, window: String? = nil,
                steps: [String] = [], secondsAgo: Int = 0, origin: RequestOrigin = .openMic, isTombstone: Bool = false) {
        self.request = isTombstone ? "" : request
        self.outcome = outcome
        self.reply = isTombstone ? nil : reply
        self.app = isTombstone ? nil : app
        self.window = isTombstone ? nil : window
        self.steps = isTombstone ? [] : steps
        self.secondsAgo = secondsAgo
        self.origin = isTombstone ? .openMic : origin
        self.isTombstone = isTombstone
    }

    /// A bare wordless tombstone for a stopped or user-declined task.
    public static func tombstone(outcome: String = "stopped by the user", secondsAgo: Int = 0) -> TaskRecap {
        TaskRecap(request: "", outcome: outcome, secondsAgo: secondsAgo, origin: .openMic, isTombstone: true)
    }
}

/// The frontier model behind a harness (Claude Code, Codex, Antigravity).
public protocol Brain: Sendable {
    func plan(_ request: BrainRequest) async throws -> Plan
    /// A session for one task. Harnesses that stream (Claude Code) return steps as they are written and keep
    /// context across turns; the default wraps `plan` in one burst per turn.
    func open() async -> any BrainSession
}

extension Brain {
    public func open() async -> any BrainSession { OneShotSession(brain: self) }
}

/// Synthetic input.
public protocol Hands: Sendable {
    func perform(_ action: Action) async throws
}

public enum ConfirmMode: Sendable, Equatable {
    /// The user must press the action button. Escape or Cancel declines.
    case explicit
    /// Goes ahead when the countdown ends unless the user cancels or takes over.
    case countdown(Duration)
}

/// Review gate for risky steps. Returns true to go ahead.
public protocol ActionGuard: Sendable {
    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool
    /// A background step needs `app` in front (`reason` completes "This step needs <app> in front: …"). Only an
    /// explicit yes brings it forward: no countdown, and no answer means no. Defaults to false.
    func allowForeground(_ step: Step, app: String, reason: String) async -> Bool
}

extension ActionGuard {
    /// Never moves a background task to the front unless the gate asks the user and they say yes.
    public func allowForeground(_ step: Step, app: String, reason: String) async -> Bool { false }
}

/// Installed app names, running apps first.
public protocol AppCatalog: Sendable {
    func appNames() async -> [String]
}

/// Recent computer audio, for the Brain.
public protocol Overhearing: Sendable {
    func recentTranscript() async -> String?
}
