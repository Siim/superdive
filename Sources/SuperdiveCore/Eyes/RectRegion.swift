import CoreGraphics
import Foundation

/// A region as disjoint rectangles, for the visible part of a covered window (global points, y down). Pure: the window
/// list is read in SuperdiveMac (`VisibleArea`).
public enum RectRegion {
    /// `rect` minus `hole`: up to four disjoint rectangles (the bands above and below the overlap, then left and right
    /// of it). `[rect]` when they don't overlap; empty when `hole` covers it.
    public static func subtract(_ hole: CGRect, from rect: CGRect) -> [CGRect] {
        let base = rect.standardized
        guard !base.isEmpty, !base.isNull else { return [] }
        let overlap = base.intersection(hole.standardized)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return [base] }
        let pieces = [
            CGRect(x: base.minX, y: base.minY, width: base.width, height: overlap.minY - base.minY),
            CGRect(x: base.minX, y: overlap.maxY, width: base.width, height: base.maxY - overlap.maxY),
            CGRect(x: base.minX, y: overlap.minY, width: overlap.minX - base.minX, height: overlap.height),
            CGRect(x: overlap.maxX, y: overlap.minY, width: base.maxX - overlap.maxX, height: overlap.height),
        ]
        return pieces.filter { $0.width > 0 && $0.height > 0 }
    }

    /// `rects` (disjoint) minus every hole. The pieces stay disjoint.
    public static func subtract(_ holes: [CGRect], from rects: [CGRect]) -> [CGRect] {
        var region = rects.map(\.standardized).filter { $0.width > 0 && $0.height > 0 }
        for hole in holes where hole.width > 0 && hole.height > 0 {
            region = region.flatMap { subtract(hole, from: $0) }
            if region.isEmpty { break }
        }
        return region
    }

    /// The part of `window` the user can see: inside some screen and under none of `occluders` (the windows above it).
    /// Screens don't overlap one another. Empty when the window is fully covered or off every screen.
    public static func visible(window: CGRect, occluders: [CGRect], screens: [CGRect]) -> [CGRect] {
        let onScreens = screens.compactMap { screen -> CGRect? in
            let part = window.standardized.intersection(screen.standardized)
            return part.isNull || part.width <= 0 || part.height <= 0 ? nil : part
        }
        return subtract(occluders, from: onScreens)
    }

    /// Total area of disjoint rectangles.
    public static func area(_ rects: [CGRect]) -> CGFloat {
        rects.reduce(0) { $0 + max(0, $1.width) * max(0, $1.height) }
    }

    /// Whether any of `rects` contains `point`.
    public static func contains(_ rects: [CGRect], _ point: CGPoint) -> Bool {
        rects.contains { $0.contains(point) }
    }

    /// The smallest rectangle holding every piece; nil when there are none.
    public static func bounds(_ rects: [CGRect]) -> CGRect? {
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }
}
