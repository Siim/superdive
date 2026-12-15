import CoreGraphics
import Foundation

/// How visibly the pointer travels to a target. A user setting.
public enum CursorSpeed: String, Sendable, CaseIterable, Codable, Equatable {
    /// Jumps straight to the target. The default: tasks finish as fast as possible.
    case instant
    /// A quick ease-out glide, at most 100 ms.
    case fast
    /// An easy-to-follow glide of about 600 ms.
    case slow

    /// Travel time for a move of `distance` points.
    public func duration(forDistance distance: CGFloat) -> Duration {
        guard distance > 1 else { return .zero }
        switch self {
        case .instant: return .zero
        case .fast:
            // 40 ms for a short hop up to 100 ms across a big screen.
            let ms = min(100, 40 + Double(distance) / 25)
            return .milliseconds(Int(ms.rounded()))
        case .slow:
            let ms = min(700, 450 + Double(distance) / 10)
            return .milliseconds(Int(ms.rounded()))
        }
    }
}

public enum CursorPath {
    /// Frames per second of an animated move.
    public static let rate: Double = 120

    /// Cubic ease-out: fast start, gentle landing. Maps 0...1 onto 0...1, clamped.
    public static func easeOut(_ t: Double) -> Double {
        let clamped = min(1, max(0, t))
        let inverse = 1 - clamped
        return 1 - inverse * inverse * inverse
    }

    /// The intermediate points of a move from `start` to `end` over `duration`, one per 1/`rate` s.
    /// The last point is always exactly `end`; an instant move is just `[end]`.
    public static func points(from start: CGPoint, to end: CGPoint, duration: Duration, rate: Double = rate) -> [CGPoint] {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let steps = Int((seconds * rate).rounded(.up))
        guard steps > 1 else { return [end] }
        return (1...steps).map { step in
            if step == steps { return end }
            let progress = easeOut(Double(step) / Double(steps))
            return CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
        }
    }
}
