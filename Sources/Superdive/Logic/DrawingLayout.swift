import CoreGraphics
import Foundation
import enum SuperdiveCore.DrawingGeometry
import enum SuperdiveCore.DrawingShape
import struct SuperdiveCore.OverlayDrawing

/// Pure geometry and hover hit-testing for persistent overlay drawings.
/// No AppKit or SwiftUI, so `SuperdiveMacTests` compiles this file directly via symlink.
enum DrawingLayout {
    static let dismissButtonSize: CGFloat = 20
    static let badgeSize: CGFloat = 24
    static let minimumCircleSide: CGFloat = 44
    static let minimumBoxSize = CGSize(width: 36, height: 28)
    static let shapePadding: CGFloat = 8
    static let hitTolerance: CGFloat = 14

    /// The drawing currently hovered at `point` (global CG points), along with the global CG frame of its
    /// upper-left dismiss `X` button.
    struct HoveredTarget: Equatable, Sendable {
        var id: Int
        var dismissRect: CGRect
    }

    /// Enclosing oval/circle frame around `anchor`, padded and clamped into `display` when provided.
    static func circleFrame(around anchor: CGRect, display: CGRect? = nil) -> CGRect {
        let padded = anchor.insetBy(dx: -shapePadding, dy: -shapePadding)
        let width = max(padded.width, minimumCircleSide)
        let height = max(padded.height, minimumCircleSide)
        let rect = CGRect(x: anchor.midX - width / 2, y: anchor.midY - height / 2, width: width, height: height)
        guard let display else { return rect }
        return HUDPlacement.clamp(rect, into: display.insetBy(dx: 4, dy: 4))
    }

    /// Enclosing rounded box frame around `anchor`, padded and clamped into `display` when provided.
    static func boxFrame(around anchor: CGRect, display: CGRect? = nil) -> CGRect {
        let padded = anchor.insetBy(dx: -shapePadding, dy: -shapePadding)
        let width = max(padded.width, minimumBoxSize.width)
        let height = max(padded.height, minimumBoxSize.height)
        let rect = CGRect(x: anchor.midX - width / 2, y: anchor.midY - height / 2, width: width, height: height)
        guard let display else { return rect }
        return HUDPlacement.clamp(rect, into: display.insetBy(dx: 4, dy: 4))
    }

    /// Arrow start and end points connecting `from` to `to`. When a rect represents a control (width/height > 2),
    /// clips the shaft cleanly to the rect's outer edge so the arrowhead points at the control rather than burying into it.
    static func arrowEndpoints(from: CGRect, to: CGRect) -> (start: CGPoint, end: CGPoint) {
        let fromCenter = CGPoint(x: from.midX, y: from.midY)
        let toCenter = CGPoint(x: to.midX, y: to.midY)
        let dx = toCenter.x - fromCenter.x
        let dy = toCenter.y - fromCenter.y
        let distance = hypot(dx, dy)
        guard distance >= 4 else { return (fromCenter, toCenter) }

        let ux = dx / distance
        let uy = dy / distance

        let start = clipRay(origin: fromCenter, dirX: ux, dirY: uy, box: from.width > 2 && from.height > 2 ? from.insetBy(dx: -4, dy: -4) : nil)
        let end = clipRay(origin: toCenter, dirX: -ux, dirY: -uy, box: to.width > 2 && to.height > 2 ? to.insetBy(dx: -6, dy: -6) : nil)

        // If the clipped points crossed (overlapping rects), fall back to centres.
        let clippedDot = (end.x - start.x) * ux + (end.y - start.y) * uy
        if clippedDot < 8 { return (fromCenter, toCenter) }
        return (start, end)
    }

    /// The two wing tips of an arrowhead at `end` pointing along `end - start`.
    static func arrowHead(from start: CGPoint, to end: CGPoint, length: CGFloat = 14,
                          halfAngle: CGFloat = .pi / 6) -> (left: CGPoint, right: CGPoint) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let left = CGPoint(x: end.x - length * cos(angle - halfAngle), y: end.y - length * sin(angle - halfAngle))
        let right = CGPoint(x: end.x - length * cos(angle + halfAngle), y: end.y - length * sin(angle + halfAngle))
        return (left, right)
    }

    /// Where a floating text callout card sits: centered on a small point anchor, or beside a control rect, clamped inside `display`.
    static func textCalloutRect(anchor: CGRect, size: CGSize, display: CGRect? = nil) -> CGRect {
        let rect: CGRect
        if anchor.width <= 32 && anchor.height <= 32 {
            rect = CGRect(x: anchor.midX - size.width / 2, y: anchor.midY - size.height / 2,
                          width: size.width, height: size.height)
        } else if let display {
            return AnnotationLayout.label(size: size, ring: anchor, display: display)
        } else {
            rect = CGRect(x: anchor.midX - size.width / 2, y: anchor.maxY + 8, width: size.width, height: size.height)
        }
        guard let display else { return rect }
        return HUDPlacement.clamp(rect, into: display.insetBy(dx: 8, dy: 8))
    }

    /// Where an arrow's label pill sits: offset perpendicular to the midpoint so it doesn't obscure the shaft.
    static func arrowLabelRect(start: CGPoint, end: CGPoint, size: CGSize, display: CGRect) -> CGRect {
        let midX = (start.x + end.x) / 2
        let midY = (start.y + end.y) / 2
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = max(hypot(dx, dy), 1)
        // Normal pointing upward (negative y) when possible.
        var nx = -dy / length
        var ny = dx / length
        if ny > 0 { nx = -nx; ny = -ny }
        let offset = max(size.height / 2 + 12, 24)
        let candidate = CGRect(x: midX + nx * offset - size.width / 2,
                               y: midY + ny * offset - size.height / 2,
                               width: size.width, height: size.height)
        return HUDPlacement.clamp(candidate, into: display.insetBy(dx: 8, dy: 8))
    }

    /// Fallback size estimate for a floating text callout before SwiftUI reports its measured size.
    static func estimatedTextSize(for label: String?) -> CGSize {
        guard let label, !label.isEmpty else { return CGSize(width: 160, height: 34) }
        let width = min(342, max(96, CGFloat(label.count) * 7.6 + 24))
        let lines = max(1, Int(ceil(Double(label.count) / 40.0)))
        let height = CGFloat(min(lines, 6)) * 18 + 16
        return CGSize(width: width, height: height)
    }

    /// Primary visual bounding box of `drawing` (in the same coordinate space as `drawing` and `display`).
    static func visualBounds(of drawing: OverlayDrawing, display: CGRect? = nil,
                             textSize: CGSize? = nil) -> CGRect {
        switch drawing.geometry {
        case .rect(let rect):
            return drawing.shape == .box ? boxFrame(around: rect, display: display)
                                         : circleFrame(around: rect, display: display)
        case .arrow(let from, let to):
            let (start, end) = arrowEndpoints(from: from, to: to)
            var box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                             width: max(abs(end.x - start.x), 1), height: max(abs(end.y - start.y), 1))
                .insetBy(dx: -12, dy: -12)
            if from.width > 2 && from.height > 2 { box = box.union(from.insetBy(dx: -4, dy: -4)) }
            if to.width > 2 && to.height > 2 { box = box.union(to.insetBy(dx: -4, dy: -4)) }
            return display.map { HUDPlacement.clamp(box, into: $0) } ?? box
        case .path:
            let raw = drawing.bounds.insetBy(dx: -8, dy: -8)
            return display.map { HUDPlacement.clamp(raw, into: $0) } ?? raw
        case .text(let anchor):
            let resolvedSize = textSize ?? estimatedTextSize(for: drawing.label)
            return textCalloutRect(anchor: anchor, size: resolvedSize, display: display)
        }
    }

    /// The upper-left corner rect of a drawing's hover `X` dismiss button, clamped inside `display` when provided.
    static func dismissButtonRect(for drawing: OverlayDrawing, display: CGRect? = nil,
                                  textSize: CGSize? = nil) -> CGRect {
        let bounds = visualBounds(of: drawing, display: display, textSize: textSize)
        let candidate = CGRect(x: bounds.minX - 6, y: bounds.minY - 6,
                               width: dismissButtonSize, height: dismissButtonSize)
        guard let display else { return candidate }
        return HUDPlacement.clamp(candidate, into: display.insetBy(dx: 4, dy: 4))
    }

    /// Center point of a drawing's numbered teach badge (`1`, `2`, `3`, …) at the upper-right corner, clear of the upper-left `X`.
    static func badgeCenter(for drawing: OverlayDrawing, display: CGRect? = nil,
                            textSize: CGSize? = nil) -> CGPoint {
        let bounds = visualBounds(of: drawing, display: display, textSize: textSize)
        var x = bounds.maxX - 2
        var y = bounds.minY + 2
        if let display {
            let inset = badgeSize / 2 + 4
            x = min(max(x, display.minX + inset), display.maxX - inset)
            y = min(max(y, display.minY + inset), display.maxY - inset)
        }
        return CGPoint(x: x, y: y)
    }

    /// Euclidean distance from `p` to line segment `a`–`b`.
    static func distanceFromPoint(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let vx = b.x - a.x
        let vy = b.y - a.y
        let lenSq = vx * vx + vy * vy
        guard lenSq > 1e-6 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * vx + (p.y - a.y) * vy) / lenSq, 0), 1)
        let projX = a.x + t * vx
        let projY = a.y + t * vy
        return hypot(p.x - projX, p.y - projY)
    }

    /// Whether `point` hovers `drawing`. Thin strokes (arrows, paths) use segment distance so empty screen space never
    /// triggers them; once hovered, moving toward the upper-left `X` button keeps hover sticky so it never flickers off.
    static func hits(_ drawing: OverlayDrawing, at point: CGPoint, isCurrentlyHovered: Bool,
                     display: CGRect? = nil, textSize: CGSize? = nil) -> Bool {
        let dismiss = dismissButtonRect(for: drawing, display: display, textSize: textSize)
        if isCurrentlyHovered, dismiss.insetBy(dx: -6, dy: -6).contains(point) { return true }
        let bounds = visualBounds(of: drawing, display: display, textSize: textSize)

        switch drawing.geometry {
        case .rect, .text:
            return bounds.insetBy(dx: -hitTolerance, dy: -hitTolerance).contains(point)
        case .arrow(let from, let to):
            if isCurrentlyHovered, bounds.union(dismiss).insetBy(dx: -12, dy: -12).contains(point) { return true }
            let (start, end) = arrowEndpoints(from: from, to: to)
            if distanceFromPoint(point, toSegment: start, end) <= hitTolerance { return true }
            if from.width > 2, from.insetBy(dx: -8, dy: -8).contains(point) { return true }
            if to.width > 2, to.insetBy(dx: -8, dy: -8).contains(point) { return true }
            if drawing.label != nil, let display {
                let labelRect = arrowLabelRect(start: start, end: end, size: textSize ?? estimatedTextSize(for: drawing.label),
                                               display: display)
                if labelRect.insetBy(dx: -8, dy: -8).contains(point) { return true }
            }
            return false
        case .path(let points):
            if isCurrentlyHovered, bounds.union(dismiss).insetBy(dx: -12, dy: -12).contains(point) { return true }
            guard points.count >= 2 else { return false }
            for index in 0..<(points.count - 1) {
                if distanceFromPoint(point, toSegment: points[index], points[index + 1]) <= hitTolerance {
                    return true
                }
            }
            return false
        }
    }

    /// Finds the topmost hovered drawing at `point` (global CG points). Keeps `currentHoveredID` pinned while the cursor
    /// is directly over its `X` button so clicking dismiss never jumps to another drawing underneath.
    static func hoveredDrawing(at point: CGPoint, items: [(id: Int, drawing: OverlayDrawing)],
                               currentHoveredID: Int?, screens: [CGRect],
                               measuredSizes: [Int: CGSize] = [:]) -> HoveredTarget? {
        func screen(for drawing: OverlayDrawing) -> CGRect? {
            guard !screens.isEmpty else { return nil }
            let index = ScreenGeometry.screen(holding: drawing.bounds, in: screens) ?? 0
            return screens[index]
        }

        if let currentID = currentHoveredID,
           let current = items.first(where: { $0.id == currentID }) {
            let display = screen(for: current.drawing)
            let dismiss = dismissButtonRect(for: current.drawing, display: display, textSize: measuredSizes[currentID])
            if dismiss.insetBy(dx: -6, dy: -6).contains(point) {
                return HoveredTarget(id: current.id, dismissRect: dismiss)
            }
        }

        for item in items.reversed() {
            let display = screen(for: item.drawing)
            let isCurrent = item.id == currentHoveredID
            let size = measuredSizes[item.id]
            if hits(item.drawing, at: point, isCurrentlyHovered: isCurrent, display: display, textSize: size) {
                return HoveredTarget(id: item.id, dismissRect: dismissButtonRect(for: item.drawing, display: display, textSize: size))
            }
        }
        return nil
    }

    private static func clipRay(origin: CGPoint, dirX: CGFloat, dirY: CGFloat, box: CGRect?) -> CGPoint {
        guard let box, box.width > 0, box.height > 0 else { return origin }
        var tMin = CGFloat.greatestFiniteMagnitude
        if abs(dirX) > 1e-6 {
            let edgeX = dirX > 0 ? box.maxX : box.minX
            let t = (edgeX - origin.x) / dirX
            if t > 0 { tMin = min(tMin, t) }
        }
        if abs(dirY) > 1e-6 {
            let edgeY = dirY > 0 ? box.maxY : box.minY
            let t = (edgeY - origin.y) / dirY
            if t > 0 { tMin = min(tMin, t) }
        }
        guard tMin.isFinite && tMin < CGFloat.greatestFiniteMagnitude else { return origin }
        return CGPoint(x: origin.x + dirX * tMin, y: origin.y + dirY * tMin)
    }
}

/// Capture-exclusion and click-through invariants for every panel created by `OverlayController`.
struct OverlayPanelPolicy: Equatable, Sendable {
    var capturable: Bool
    var isDismissButton: Bool

    /// `NSWindow.SharingType.none` unless `--capturable` is set, keeping overlay drawings out of screen capture / Jev.
    var excludedFromCapture: Bool { !capturable }
    /// Full-screen overlay panels stay click-through at all times; only the small hover `X` panel accepts mouse events.
    var ignoresMouseEvents: Bool { !isDismissButton }
    /// Overlay panels never become key or main windows, so clicking `X` never activates Superdive.
    var canBecomeKey: Bool { false }
    var canBecomeMain: Bool { false }
    /// Overlay panels never appear in Accessibility hit-test queries.
    var exposedToAccessibility: Bool { false }
}
