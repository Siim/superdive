import CoreGraphics

// Pure geometry for the HUD and the overlay. No AppKit, so the test target compiles this file as well
// (Tests/SuperdiveMacTests/AppUIShared*.swift are symlinks to the files in this folder).

/// Global CoreGraphics space has its origin at the top-left of the primary display and y going down.
/// AppKit screen space has its origin at the bottom-left of the primary display and y going up.
/// Both are anchored to the primary display, so one flip about its height converts every screen.
enum ScreenGeometry {
    /// `primaryHeight` is the height of the primary display (`NSScreen.screens[0].frame.height`).
    static func appKitRect(fromGlobal rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func globalRect(fromAppKit rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func globalPoint(fromAppKit point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// `rect` (global) in the coordinates of a top-left-origin view that covers `screen` (global), as SwiftUI draws.
    static func local(_ rect: CGRect, inScreen screen: CGRect) -> CGRect {
        rect.offsetBy(dx: -screen.minX, dy: -screen.minY)
    }

    /// `point` (global) in the coordinates of a top-left-origin view that covers `screen` (global), as SwiftUI draws.
    static func local(_ point: CGPoint, inScreen screen: CGRect) -> CGPoint {
        CGPoint(x: point.x - screen.minX, y: point.y - screen.minY)
    }

    /// Indexes of the screens (global frames) that `rect` overlaps.
    static func screens(touching rect: CGRect, in screens: [CGRect]) -> [Int] {
        screens.indices.filter { screens[$0].intersects(rect) }
    }

    /// The screen that holds the centre of `rect`, else the one it overlaps most.
    static func screen(holding rect: CGRect, in screens: [CGRect]) -> Int? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let index = screens.firstIndex(where: { $0.contains(center) }) { return index }
        let overlaps = screens.indices.map { index -> (Int, CGFloat) in
            let overlap = screens[index].intersection(rect)
            return (index, overlap.isNull ? 0 : overlap.width * overlap.height)
        }
        guard let best = overlaps.max(by: { $0.1 < $1.1 }), best.1 > 0 else { return nil }
        return best.0
    }
}

/// Where along the top of the screen the session panel sits. Dragged, it snaps to the nearest one, which is remembered
/// across sessions and relaunches (AppPreferences).
enum PanelAnchor: String, Codable, CaseIterable, Sendable {
    case topLeft, topCenter, topRight

    /// The anchor for a panel let go with its centre at `midX` on a screen whose visible frame is `visible`: the left,
    /// middle or right third of the screen.
    static func nearest(toMidX midX: CGFloat, in visible: CGRect) -> PanelAnchor {
        let third = visible.width / 3
        if midX < visible.minX + third { return .topLeft }
        if midX > visible.maxX - third { return .topRight }
        return .topCenter
    }
}

/// A free-dragged session panel position normalized to a screen's `visibleFrame`, so dragging anywhere on screen stays
/// put across content resizes, display changes, and relaunches.
struct PanelPosition: Codable, Equatable, Sendable {
    /// Horizontal centre relative to `visibleFrame` (`0...1`).
    var xFraction: CGFloat
    /// Pinned vertical edge relative to `visibleFrame` (`0...1`): `maxY` when `.top`, `minY` when `.bottom`.
    var yFraction: CGFloat
    /// `.top` pins `maxY` so cards grow downward (upper half); `.bottom` pins `minY` so cards grow upward (lower half).
    var edge: HUDPlacement.Edge

    /// Minimum inset from `visibleFrame` edges when restoring or softly clamping a pinned frame.
    static let screenInset: CGFloat = 8

    static func from(frame: CGRect, in visible: CGRect) -> PanelPosition {
        guard visible.width > 0, visible.height > 0 else {
            return PanelPosition(xFraction: 0.5, yFraction: 1, edge: .top)
        }
        let xFraction = clampUnit((frame.midX - visible.minX) / visible.width)
        let edge: HUDPlacement.Edge = frame.midY >= visible.midY ? .top : .bottom
        let pinnedY = edge == .top ? frame.maxY : frame.minY
        let yFraction = clampUnit((pinnedY - visible.minY) / visible.height)
        return PanelPosition(xFraction: xFraction, yFraction: yFraction, edge: edge)
    }

    func frame(size: CGSize, in visible: CGRect) -> CGRect {
        let fx = Self.clampUnit(xFraction)
        let fy = Self.clampUnit(yFraction)
        let centerX = visible.minX + fx * visible.width
        let pinnedY = visible.minY + fy * visible.height
        let y = edge == .top ? pinnedY - size.height : pinnedY
        let raw = CGRect(x: centerX - size.width / 2, y: y, width: size.width, height: size.height)
        let safe = visible.width > Self.screenInset * 2 && visible.height > Self.screenInset * 2
            ? visible.insetBy(dx: Self.screenInset, dy: Self.screenInset)
            : visible
        return HUDPlacement.clamp(raw, into: safe)
    }

    private static func clampUnit(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0), 1)
    }
}

/// Where the HUD sits: 24 pt below the top of the visible frame at its anchor (top centre unless dragged to a top
/// corner), or 24 pt above the bottom when it would cover the target. All rects here are AppKit screen rects.
enum HUDPlacement {
    enum Edge: String, Codable, Equatable, Sendable { case bottom, top }

    static let margin: CGFloat = 24
    /// The edge the panel opens at, snaps to and goes back to once a task that moved it aside is over.
    static let home: Edge = .top

    /// The HUD frame for `size` on a screen whose visible frame is `visible`, at `anchor`'s side of the screen (the
    /// top corners sit `margin` in from the side).
    /// `centerX` places its centre there instead; nil uses the anchor.
    static func frame(size: CGSize, visible: CGRect, edge: Edge, anchor: PanelAnchor = .topCenter,
                      centerX: CGFloat? = nil) -> CGRect {
        let y = edge == .bottom ? visible.minY + margin : visible.maxY - margin - size.height
        let x: CGFloat
        if let centerX {
            x = centerX - size.width / 2
        } else {
            switch anchor {
            case .topLeft: x = visible.minX + margin
            case .topCenter: x = visible.midX - size.width / 2
            case .topRight: x = visible.maxX - margin - size.width
            }
        }
        return clamp(CGRect(x: x, y: y, width: size.width, height: size.height), into: visible)
    }

    /// The frame after the content changes size. It grows away from its edge (upward at the bottom,
    /// downward at the top) and never sideways: the centre stays put.
    static func resized(_ frame: CGRect, to size: CGSize, edge: Edge, visible: CGRect) -> CGRect {
        let y = edge == .bottom ? frame.minY : frame.maxY - size.height
        let resized = CGRect(x: frame.midX - size.width / 2, y: y, width: size.width, height: size.height)
        return clamp(resized, into: visible)
    }

    /// True when the HUD hides the target (with a little room so the outline stays clear).
    static func covers(hud: CGRect, target: CGRect, padding: CGFloat = 8) -> Bool {
        hud.insetBy(dx: -padding, dy: -padding).intersects(target)
    }

    static func opposite(_ edge: Edge) -> Edge { edge == .bottom ? .top : .bottom }

    static func clamp(_ rect: CGRect, into bounds: CGRect) -> CGRect {
        var result = rect
        if result.width <= bounds.width {
            result.origin.x = min(max(result.minX, bounds.minX), bounds.maxX - result.width)
        }
        if result.height <= bounds.height {
            result.origin.y = min(max(result.minY, bounds.minY), bounds.maxY - result.height)
        }
        return result
    }
}

/// Layout of a point/teach annotation inside one display, in top-left-origin coordinates (y down).
enum AnnotationLayout {
    static let minimumRing: CGFloat = 44
    static let ringPadding: CGFloat = 10

    /// The ring around a target: the target padded by 10 pt, never smaller than 44 pt on a side.
    /// With `display`, a ring at the edge of the screen (the Apple menu) is nudged inside it, 3 pt in.
    static func ring(around target: CGRect, display: CGRect? = nil) -> CGRect {
        let padded = target.insetBy(dx: -ringPadding, dy: -ringPadding)
        let width = max(padded.width, minimumRing)
        let height = max(padded.height, minimumRing)
        let ring = CGRect(x: target.midX - width / 2, y: target.midY - height / 2, width: width, height: height)
        guard let display else { return ring }
        return HUDPlacement.clamp(ring, into: display.insetBy(dx: 3, dy: 3))
    }

    /// Where the label goes: below the ring, else above, right or left, whichever fits inside `display`
    /// (with `margin`); when none fits it is clamped inside the display below the ring.
    static func label(size: CGSize, ring: CGRect, display: CGRect, gap: CGFloat = 8, margin: CGFloat = 8) -> CGRect {
        let safe = display.insetBy(dx: margin, dy: margin)
        let candidates = [
            CGRect(x: ring.midX - size.width / 2, y: ring.maxY + gap, width: size.width, height: size.height),
            CGRect(x: ring.midX - size.width / 2, y: ring.minY - gap - size.height, width: size.width, height: size.height),
            CGRect(x: ring.maxX + gap, y: ring.midY - size.height / 2, width: size.width, height: size.height),
            CGRect(x: ring.minX - gap - size.width, y: ring.midY - size.height / 2, width: size.width, height: size.height),
        ]
        // Prefer a spot that only needs a horizontal nudge to fit, keeping the label next to the ring.
        for candidate in candidates.prefix(2) {
            let nudged = HUDPlacement.clamp(candidate, into: safe)
            if nudged.minY == candidate.minY, safe.contains(nudged), !nudged.intersects(ring) { return nudged }
        }
        for candidate in candidates.suffix(2) where safe.contains(candidate) { return candidate }
        return HUDPlacement.clamp(candidates[0], into: safe)
    }
}
