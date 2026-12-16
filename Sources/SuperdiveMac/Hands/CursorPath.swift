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
    @inline(__always)
    public static func easeOut(_ t: Double) -> Double {
        let clamped = min(1, max(0, t))
        let inverse = 1 - clamped
        return 1 - inverse * inverse * inverse
    }

    /// The intermediate points of a move from `start` to `end` over `duration`, one per 1/`rate` s.
    /// The last point is always exactly `end`; an instant move is just `[end]`.
    public static func points(from start: CGPoint, to end: CGPoint, duration: Duration, rate: Double = rate) -> [CGPoint] {
        guard duration > .zero, rate > 0 else { return [end] }
        let components = duration.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        let steps = Int((seconds * rate).rounded(.up))
        guard steps > 1 else { return [end] }
        var result: [CGPoint] = []
        result.reserveCapacity(steps)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let invSteps = 1.0 / Double(steps)
        for step in 1..<steps {
            let inverse = 1.0 - Double(step) * invSteps
            let progress = CGFloat(1.0 - inverse * inverse * inverse)
            result.append(CGPoint(x: start.x + dx * progress, y: start.y + dy * progress))
        }
        result.append(end)
        return result
    }

    /// The samples of a drag through `points`, one per 1/`rate` s whatever the speed setting: straight lines with no
    /// easing, starting after `points[0]` (where the button goes down), through every vertex and ending exactly at the
    /// last point. Gaps are at most `spacing`, widened on a long path so there are at most `maxSamples` (a stroke under
    /// about 1.5 s); a short path is split into at least `minSamples`. Apps such as Sketch need several dragged events
    /// per stroke: an instant move would be a single jump.
    public static func stroke(through points: [CGPoint], spacing: CGFloat = 6, minSamples: Int = 6,
                              maxSamples: Int = 180) -> [CGPoint] {
        guard let last = points.last else { return [] }
        let segmentCount = points.count - 1
        guard segmentCount > 0 else { return Array(repeating: last, count: max(1, minSamples)) }

        // Fast path for the common single-segment straight drag: zero temporary storage, one exact allocation.
        if segmentCount == 1 {
            let start = points[0]
            let dx = last.x - start.x
            let dy = last.y - start.y
            let length = (dx * dx + dy * dy).squareRoot()
            guard length > 0 else { return Array(repeating: last, count: max(1, minSamples)) }
            var gap = max(spacing, length / CGFloat(max(1, maxSamples - 1)))
            var samples = Int((length / gap).rounded(.up))
            if samples < minSamples {
                gap = length / CGFloat(minSamples)
                samples = Int((length / gap).rounded(.up))
            }
            guard samples > 0 else { return [] }
            var result: [CGPoint] = []
            result.reserveCapacity(samples)
            let stepX = dx / CGFloat(samples)
            let stepY = dy / CGFloat(samples)
            for sample in 1..<samples {
                let s = CGFloat(sample)
                result.append(CGPoint(x: start.x + stepX * s, y: start.y + stepY * s))
            }
            result.append(last)
            return result
        }

        // Multi-segment polyline: stack-allocated segment lengths, exact pre-reserved waypoint buffer, no intermediate arrays.
        return withUnsafeTemporaryAllocation(of: CGFloat.self, capacity: segmentCount) { lengths -> [CGPoint] in
            var length: CGFloat = 0
            for i in 0..<segmentCount {
                let a = points[i]
                let b = points[i + 1]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let segLen = (dx * dx + dy * dy).squareRoot()
                lengths.initializeElement(at: i, to: segLen)
                length += segLen
            }
            guard length > 0 else { return Array(repeating: last, count: max(1, minSamples)) }
            // Each segment rounds its count up, by at most one sample: room for that keeps the total under `maxSamples`.
            var gap = max(spacing, length / CGFloat(max(1, maxSamples - segmentCount)))
            var totalSamples = 0
            for i in 0..<segmentCount {
                let segLen = lengths[i]
                if segLen > 0 {
                    totalSamples += Int((segLen / gap).rounded(.up))
                }
            }
            if totalSamples < minSamples {
                gap = length / CGFloat(minSamples)
                totalSamples = 0
                for i in 0..<segmentCount {
                    let segLen = lengths[i]
                    if segLen > 0 {
                        totalSamples += Int((segLen / gap).rounded(.up))
                    }
                }
            }
            var result: [CGPoint] = []
            result.reserveCapacity(totalSamples)
            for i in 0..<segmentCount {
                let segLen = lengths[i]
                guard segLen > 0 else { continue }
                let samples = Int((segLen / gap).rounded(.up))
                guard samples > 0 else { continue }
                let start = points[i]
                let end = points[i + 1]
                let stepX = (end.x - start.x) / CGFloat(samples)
                let stepY = (end.y - start.y) / CGFloat(samples)
                for sample in 1..<samples {
                    let s = CGFloat(sample)
                    result.append(CGPoint(x: start.x + stepX * s, y: start.y + stepY * s))
                }
                result.append(end)
            }
            return result
        }
    }
}
