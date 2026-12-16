import CoreGraphics
import Foundation
import SuperdiveCore

/// Legacy cursor-travel setting kept for backward compatibility with saved preferences and CLI flags.
/// New code should use `ActionSpeed` and `ActionPacing`.
public enum CursorSpeed: String, Sendable, CaseIterable, Codable, Equatable {
    /// Jumps straight to the target. Maps to `ActionSpeed.fast`.
    case instant
    /// A quick ease-out glide, at most 100 ms. Maps to `ActionSpeed.balanced`.
    case fast
    /// An easy-to-follow glide of about 600 ms. Maps to `ActionSpeed.deliberate`.
    case slow

    public init(actionSpeed: ActionSpeed) {
        switch actionSpeed {
        case .deliberate: self = .slow
        case .balanced: self = .fast
        case .fast: self = .instant
        }
    }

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

extension ActionSpeed {
    /// Migrates a legacy `CursorSpeed` to the corresponding `ActionSpeed`.
    public init(cursorSpeed: CursorSpeed) {
        switch cursorSpeed {
        case .slow: self = .deliberate
        case .fast: self = .balanced
        case .instant: self = .fast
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

    /// The samples of a drag through `points`, one per 1/`rate` s whatever the speed setting: straight lines with no
    /// easing, starting after `points[0]` (where the button goes down), through every vertex and ending exactly at the
    /// last point. Gaps are at most `spacing`, widened on a long path so there are at most `maxSamples` (a stroke under
    /// about 1.5 s); a short path is split into at least `minSamples`. Apps such as Sketch need several dragged events
    /// per stroke: an instant move would be a single jump.
    public static func stroke(through points: [CGPoint], spacing: CGFloat = 6, minSamples: Int = 6,
                              maxSamples: Int = 180) -> [CGPoint] {
        guard let last = points.last else { return [] }
        let segments = zip(points, points.dropFirst()).map { ($0, $1, hypot($1.x - $0.x, $1.y - $0.y)) }
        let length = segments.reduce(0) { $0 + $1.2 }
        guard length > 0 else { return Array(repeating: last, count: max(1, minSamples)) }
        // Each segment rounds its count up, by at most one sample: room for that keeps the total under `maxSamples`.
        var gap = max(spacing, length / CGFloat(max(1, maxSamples - segments.count)))
        func count(_ segment: CGFloat) -> Int { segment > 0 ? Int((segment / gap).rounded(.up)) : 0 }
        if segments.reduce(0, { $0 + count($1.2) }) < minSamples { gap = length / CGFloat(minSamples) }
        return segments.flatMap { start, end, segment -> [CGPoint] in
            let samples = count(segment)
            guard samples > 0 else { return [] }
            return (1...samples).map { sample in
                if sample == samples { return end }
                let progress = CGFloat(sample) / CGFloat(samples)
                return CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
            }
        }
    }
}
