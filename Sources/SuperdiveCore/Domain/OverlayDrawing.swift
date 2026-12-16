import CoreGraphics
import Foundation

/// A shape the Brain can draw on Superdive's overlay without clicking.
public enum DrawingShape: String, Codable, Sendable, CaseIterable {
    case circle
    case box
    case arrow
    case path
    case text
}

/// The resolved geometry of an overlay drawing, in global CoreGraphics points (origin top-left of primary display, y down).
public enum DrawingGeometry: Sendable, Equatable {
    /// A circle or box anchored to a rect (from a grounded control or `at`).
    case rect(CGRect)
    /// An arrow from `from` rect/point to `to` rect/point.
    case arrow(from: CGRect, to: CGRect)
    /// A polyline / freehand path of 2+ points in global CG points.
    case path([CGPoint])
    /// Floating text / callout anchored at `anchor` rect.
    case text(anchor: CGRect)
}

/// One resolved overlay drawing emitted by the Pilot for the UI to display.
public struct OverlayDrawing: Sendable, Equatable {
    public var shape: DrawingShape
    public var geometry: DrawingGeometry
    public var label: String?
    /// 1-based step number for numbered teach circles (`1`, `2`, `3`, ...).
    public var stepNumber: Int?
    /// Optional duration after which the drawing fades out on its own. Nil persists until dismissed, cleared, or session ends.
    public var timeout: Duration?

    public init(shape: DrawingShape, geometry: DrawingGeometry, label: String? = nil,
                stepNumber: Int? = nil, timeout: Duration? = nil) {
        self.shape = shape
        self.geometry = geometry
        self.label = label
        self.stepNumber = stepNumber
        self.timeout = timeout
    }

    /// Bounding rectangle of the drawing's primary geometry in global CG points.
    public var bounds: CGRect {
        switch geometry {
        case .rect(let rect):
            return rect
        case .arrow(let from, let to):
            return from.union(to)
        case .path(let points):
            guard let first = points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for point in points.dropFirst() {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
        case .text(let anchor):
            return anchor
        }
    }
}
