import Foundation

/// What keeps something due from starting now.
public enum LaterHold: String, Sendable, Equatable, Codable {
    /// The screen is locked, or the display is asleep: nothing can act, and nobody sees the countdown.
    case locked
    case typing
    case talking
    case task
}

/// Decides when something due starts: one at a time, after a countdown on the HUD that waits while the user types, talks or
/// runs a task, and never more than an hour late.
public struct LaterQueue: Sendable, Equatable {
    public static let countdown: TimeInterval = 10
    /// After a wait the countdown goes on where it was, but never with less than this: the user has to see it.
    static let countdownAfterWait: TimeInterval = 5
    /// How late something may still start.
    public static let grace: TimeInterval = 3600

    public struct Item: Sendable, Equatable {
        public var id: Schedule.ID
        public var due: Date

        public init(id: Schedule.ID, due: Date) {
            self.id = id
            self.due = due
        }
    }

    public enum Step: Sendable, Equatable {
        case nothing
        case start(Item)
        /// An hour went by; `hold` is what was in the way last (nil: the Mac slept, or Superdive wasn't open).
        case skip(Item, hold: LaterHold?)
    }

    /// The item on the HUD, the seconds left, and what it waits for.
    public private(set) var showing: (item: Item, left: TimeInterval, hold: LaterHold?)?
    private var held: [Schedule.ID: LaterHold] = [:]
    private var lastTick: Date?

    public init() {}

    public static func == (a: LaterQueue, b: LaterQueue) -> Bool {
        a.held == b.held && a.lastTick == b.lastTick && a.showing?.item == b.showing?.item
            && a.showing?.left == b.showing?.left && a.showing?.hold == b.showing?.hold
    }

    /// `due`: earliest first. `hold`: what is in the way now. Called a few times a second while something is due.
    public mutating func tick(now: Date, due: [Item], hold: LaterHold?) -> Step {
        // The Mac slept or the clock moved between two ticks: that time wasn't shown to anyone.
        let passed = lastTick.map { min(max(0, now.timeIntervalSince($0)), 1) } ?? 0
        lastTick = now
        for id in held.keys where !due.contains(where: { $0.id == id }) { held[id] = nil }
        if let item = due.first(where: { now.timeIntervalSince($0.due) > Self.grace && !isCountingDown($0) }) {
            if showing?.item == item { showing = nil }
            return .skip(item, hold: held.removeValue(forKey: item.id))
        }
        guard let head = due.first else {
            showing = nil
            return .nothing
        }
        if let hold {
            for item in due { held[item.id] = hold }
            if hold == .locked {
                showing = nil
            } else {
                let left = showing.flatMap { $0.item == head ? $0.left : nil } ?? Self.countdown
                showing = (head, left, hold)
            }
            return .nothing
        }
        guard let current = showing, current.item == head else {
            showing = (head, Self.countdown, nil)
            return .nothing
        }
        let left = current.hold == nil ? current.left - passed : max(current.left, Self.countdownAfterWait)
        guard left > 0 else {
            showing = nil
            held[head.id] = nil
            return .start(head)
        }
        showing = (head, left, nil)
        return .nothing
    }

    /// The user answered for the item on the HUD (Start now, Skip).
    public mutating func take() -> Item? {
        defer { showing = nil }
        return showing?.item
    }

    private func isCountingDown(_ item: Item) -> Bool { showing.map { $0.item == item && $0.hold == nil } ?? false }
}
