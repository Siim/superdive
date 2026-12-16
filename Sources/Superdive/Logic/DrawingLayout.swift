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

    private static let defaultArrowHalfAngle: CGFloat = .pi / 6
    private static let defaultArrowCosHalfAngle: CGFloat = 0.86602540378443864676 // cos(pi / 6) = sqrt(3) / 2
    private static let defaultArrowSinHalfAngle: CGFloat = 0.5 // sin(pi / 6)

    /// Arrow start and end points connecting `from` to `to`. When a rect represents a control (width/height > 2),
    /// clips the shaft cleanly to the rect's outer edge so the arrowhead points at the control rather than burying into it.
    static func arrowEndpoints(from: CGRect, to: CGRect) -> (start: CGPoint, end: CGPoint) {
        let fromCenter = CGPoint(x: from.midX, y: from.midY)
        let toCenter = CGPoint(x: to.midX, y: to.midY)
        let dx = toCenter.x - fromCenter.x
        let dy = toCenter.y - fromCenter.y
        let distSq = dx * dx + dy * dy
        guard distSq >= 16 else { return (fromCenter, toCenter) }

        let distance = sqrt(distSq)
        let invDistance = 1 / distance
        let ux = dx * invDistance
        let uy = dy * invDistance

        let start = (from.width > 2 && from.height > 2)
            ? clipCenteredRay(origin: fromCenter, dirX: ux, dirY: uy,
                              halfWidth: from.width * 0.5 + 4, halfHeight: from.height * 0.5 + 4)
            : fromCenter
        let end = (to.width > 2 && to.height > 2)
            ? clipCenteredRay(origin: toCenter, dirX: -ux, dirY: -uy,
                              halfWidth: to.width * 0.5 + 6, halfHeight: to.height * 0.5 + 6)
            : toCenter

        // If the clipped points crossed (overlapping rects), fall back to centres.
        let clippedDot = (end.x - start.x) * ux + (end.y - start.y) * uy
        if clippedDot < 8 { return (fromCenter, toCenter) }
        return (start, end)
    }

    /// The two wing tips of an arrowhead at `end` pointing along `end - start`.
    static func arrowHead(from start: CGPoint, to end: CGPoint, length: CGFloat = 14,
                          halfAngle: CGFloat = .pi / 6) -> (left: CGPoint, right: CGPoint) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let cosA: CGFloat
        let sinA: CGFloat
        let distSq = dx * dx + dy * dy
        if distSq > 0 {
            let invDist = 1 / sqrt(distSq)
            cosA = dx * invDist
            sinA = dy * invDist
        } else {
            cosA = 1
            sinA = 0
        }

        let cosH: CGFloat
        let sinH: CGFloat
        if halfAngle == defaultArrowHalfAngle {
            cosH = defaultArrowCosHalfAngle
            sinH = defaultArrowSinHalfAngle
        } else {
            cosH = cos(halfAngle)
            sinH = sin(halfAngle)
        }

        let lCosA = length * cosA
        let lSinA = length * sinA
        let axialX = lCosA * cosH
        let axialY = lSinA * cosH
        let perpX = lSinA * sinH
        let perpY = lCosA * sinH

        let left = CGPoint(x: end.x - (axialX + perpX), y: end.y - (axialY - perpY))
        let right = CGPoint(x: end.x - (axialX - perpX), y: end.y - (axialY + perpY))
        return (left, right)
    }

    /// Where a floating text callout card sits: centered on a small point anchor, or beside a control rect, clamped inside `display`.
    static func textCalloutRect(anchor: CGRect, size: CGSize, display: CGRect? = nil) -> CGRect {
        let rect: CGRect
        if anchor.width <= 32 && anchor.height <= 32 {
            rect = CGRect(x: anchor.midX - size.width * 0.5, y: anchor.midY - size.height * 0.5,
                          width: size.width, height: size.height)
        } else if let display {
            return AnnotationLayout.label(size: size, ring: anchor, display: display)
        } else {
            rect = CGRect(x: anchor.midX - size.width * 0.5, y: anchor.maxY + 8, width: size.width, height: size.height)
        }
        guard let display else { return rect }
        return HUDPlacement.clamp(rect, into: display.insetBy(dx: 8, dy: 8))
    }

    /// Where an arrow's label pill sits: offset perpendicular to the midpoint so it doesn't obscure the shaft.
    static func arrowLabelRect(start: CGPoint, end: CGPoint, size: CGSize, display: CGRect) -> CGRect {
        let midX = (start.x + end.x) * 0.5
        let midY = (start.y + end.y) * 0.5
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = max(hypot(dx, dy), 1)
        let invLength = 1 / length
        // Normal pointing upward (negative y) when possible.
        var nx = -dy * invLength
        var ny = dx * invLength
        if ny > 0 { nx = -nx; ny = -ny }
        let offset = max(size.height * 0.5 + 12, 24)
        let candidate = CGRect(x: midX + nx * offset - size.width * 0.5,
                               y: midY + ny * offset - size.height * 0.5,
                               width: size.width, height: size.height)
        return HUDPlacement.clamp(candidate, into: display.insetBy(dx: 8, dy: 8))
    }

    /// Fallback size estimate for a floating text callout before SwiftUI reports its measured size.
    static func estimatedTextSize(for label: String?) -> CGSize {
        guard let label, !label.isEmpty else { return CGSize(width: 160, height: 34) }
        let count = label.count
        let width = min(342, max(96, CGFloat(count) * 7.6 + 24))
        let lines = (count + 39) / 40
        let height = CGFloat(min(lines, 6)) * 18 + 16
        return CGSize(width: width, height: height)
    }

    /// Visual bounding box of an arrow using precomputed endpoints `(start, end)`.
    static func arrowVisualBounds(from: CGRect, to: CGRect, start: CGPoint, end: CGPoint,
                                  display: CGRect? = nil) -> CGRect {
        var box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                         width: max(abs(end.x - start.x), 1), height: max(abs(end.y - start.y), 1))
            .insetBy(dx: -12, dy: -12)
        if from.width > 2 && from.height > 2 { box = box.union(from.insetBy(dx: -4, dy: -4)) }
        if to.width > 2 && to.height > 2 { box = box.union(to.insetBy(dx: -4, dy: -4)) }
        guard let display else { return box }
        return HUDPlacement.clamp(box, into: display)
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
            return arrowVisualBounds(from: from, to: to, start: start, end: end, display: display)
        case .path:
            let raw = drawing.bounds.insetBy(dx: -8, dy: -8)
            guard let display else { return raw }
            return HUDPlacement.clamp(raw, into: display)
        case .text(let anchor):
            let resolvedSize = textSize ?? estimatedTextSize(for: drawing.label)
            return textCalloutRect(anchor: anchor, size: resolvedSize, display: display)
        }
    }

    /// Upper-left dismiss button rect derived from already-computed visual `bounds`.
    static func dismissButtonRect(forBounds bounds: CGRect, display: CGRect? = nil) -> CGRect {
        let candidate = CGRect(x: bounds.minX - 6, y: bounds.minY - 6,
                               width: dismissButtonSize, height: dismissButtonSize)
        guard let display else { return candidate }
        return HUDPlacement.clamp(candidate, into: display.insetBy(dx: 4, dy: 4))
    }

    /// The upper-left corner rect of a drawing's hover `X` dismiss button, clamped inside `display` when provided.
    static func dismissButtonRect(for drawing: OverlayDrawing, display: CGRect? = nil,
                                  textSize: CGSize? = nil) -> CGRect {
        let bounds = visualBounds(of: drawing, display: display, textSize: textSize)
        return dismissButtonRect(forBounds: bounds, display: display)
    }

    /// Numbered teach badge center derived from already-computed visual `bounds`.
    static func badgeCenter(forBounds bounds: CGRect, display: CGRect? = nil) -> CGPoint {
        var x = bounds.maxX - 2
        var y = bounds.minY + 2
        if let display {
            let inset = badgeSize * 0.5 + 4
            x = min(max(x, display.minX + inset), display.maxX - inset)
            y = min(max(y, display.minY + inset), display.maxY - inset)
        }
        return CGPoint(x: x, y: y)
    }

    /// Center point of a drawing's numbered teach badge (`1`, `2`, `3`, …) at the upper-right corner, clear of the upper-left `X`.
    static func badgeCenter(for drawing: OverlayDrawing, display: CGRect? = nil,
                            textSize: CGSize? = nil) -> CGPoint {
        let bounds = visualBounds(of: drawing, display: display, textSize: textSize)
        return badgeCenter(forBounds: bounds, display: display)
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
        hitTest(drawing, at: point, isCurrentlyHovered: isCurrentlyHovered,
                display: display, textSize: textSize, precomputed: nil) != nil
    }

    /// Finds the topmost hovered drawing at `point` (global CG points). Keeps `currentHoveredID` pinned while the cursor
    /// is directly over its `X` button so clicking dismiss never jumps to another drawing underneath.
    static func hoveredDrawing(at point: CGPoint, items: [(id: Int, drawing: OverlayDrawing)],
                               currentHoveredID: Int?, screens: [CGRect],
                               measuredSizes: [Int: CGSize] = [:]) -> HoveredTarget? {
        guard !items.isEmpty else { return nil }
        let singleScreen: CGRect? = screens.count == 1 ? screens[0] : nil
        func screen(for drawing: OverlayDrawing) -> CGRect? {
            if let singleScreen { return singleScreen }
            guard !screens.isEmpty else { return nil }
            let index = ScreenGeometry.screen(holding: drawing.bounds, in: screens) ?? 0
            return screens[index]
        }

        var currentPrecomputed: (display: CGRect?, bounds: CGRect, dismiss: CGRect)?
        if let currentID = currentHoveredID,
           let current = items.first(where: { $0.id == currentID }) {
            let display = screen(for: current.drawing)
            let bounds = visualBounds(of: current.drawing, display: display, textSize: measuredSizes[currentID])
            let dismiss = dismissButtonRect(forBounds: bounds, display: display)
            if dismiss.insetBy(dx: -6, dy: -6).contains(point) {
                return HoveredTarget(id: current.id, dismissRect: dismiss)
            }
            currentPrecomputed = (display, bounds, dismiss)
        }

        for item in items.reversed() {
            let isCurrent = item.id == currentHoveredID
            let precomputed = isCurrent ? currentPrecomputed : nil
            let display = precomputed?.display ?? screen(for: item.drawing)
            let size = measuredSizes[item.id]
            if let dismiss = hitTest(item.drawing, at: point, isCurrentlyHovered: isCurrent,
                                     display: display, textSize: size,
                                     precomputed: precomputed.map { ($0.bounds, $0.dismiss) }) {
                return HoveredTarget(id: item.id, dismissRect: dismiss)
            }
        }
        return nil
    }

    private static func hitTest(_ drawing: OverlayDrawing, at point: CGPoint, isCurrentlyHovered: Bool,
                                display: CGRect?, textSize: CGSize?,
                                precomputed: (bounds: CGRect, dismiss: CGRect)?) -> CGRect? {
        switch drawing.geometry {
        case .rect(let rect):
            let bounds = precomputed?.bounds ?? (drawing.shape == .box
                ? boxFrame(around: rect, display: display)
                : circleFrame(around: rect, display: display))
            let dismiss = precomputed?.dismiss ?? dismissButtonRect(forBounds: bounds, display: display)
            if isCurrentlyHovered, precomputed == nil, dismiss.insetBy(dx: -6, dy: -6).contains(point) {
                return dismiss
            }
            return bounds.insetBy(dx: -hitTolerance, dy: -hitTolerance).contains(point) ? dismiss : nil

        case .text(let anchor):
            let bounds = precomputed?.bounds ?? textCalloutRect(
                anchor: anchor,
                size: textSize ?? estimatedTextSize(for: drawing.label),
                display: display
            )
            let dismiss = precomputed?.dismiss ?? dismissButtonRect(forBounds: bounds, display: display)
            if isCurrentlyHovered, precomputed == nil, dismiss.insetBy(dx: -6, dy: -6).contains(point) {
                return dismiss
            }
            return bounds.insetBy(dx: -hitTolerance, dy: -hitTolerance).contains(point) ? dismiss : nil

        case .arrow(let from, let to):
            if let precomputed, isCurrentlyHovered,
               precomputed.bounds.union(precomputed.dismiss).insetBy(dx: -12, dy: -12).contains(point) {
                return precomputed.dismiss
            }
            let (start, end) = arrowEndpoints(from: from, to: to)
            let bounds = precomputed?.bounds ?? arrowVisualBounds(from: from, to: to, start: start, end: end, display: display)
            let dismiss = precomputed?.dismiss ?? dismissButtonRect(forBounds: bounds, display: display)
            if isCurrentlyHovered, precomputed == nil {
                if dismiss.insetBy(dx: -6, dy: -6).contains(point) { return dismiss }
                if bounds.union(dismiss).insetBy(dx: -12, dy: -12).contains(point) { return dismiss }
            }
            if isPoint(point, within: hitTolerance, ofSegment: start, end) { return dismiss }
            if from.width > 2, from.insetBy(dx: -8, dy: -8).contains(point) { return dismiss }
            if to.width > 2, to.insetBy(dx: -8, dy: -8).contains(point) { return dismiss }
            if drawing.label != nil, let display {
                let labelRect = arrowLabelRect(start: start, end: end,
                                               size: textSize ?? estimatedTextSize(for: drawing.label),
                                               display: display)
                if labelRect.insetBy(dx: -8, dy: -8).contains(point) { return dismiss }
            }
            return nil

        case .path(let points):
            if let precomputed, isCurrentlyHovered,
               precomputed.bounds.union(precomputed.dismiss).insetBy(dx: -12, dy: -12).contains(point) {
                return precomputed.dismiss
            }
            let rawBounds = drawing.bounds
            let bounds: CGRect
            if let precomputed {
                bounds = precomputed.bounds
            } else {
                let expanded = rawBounds.insetBy(dx: -8, dy: -8)
                bounds = display.map { HUDPlacement.clamp(expanded, into: $0) } ?? expanded
            }
            let dismiss = precomputed?.dismiss ?? dismissButtonRect(forBounds: bounds, display: display)
            if isCurrentlyHovered, precomputed == nil {
                if dismiss.insetBy(dx: -6, dy: -6).contains(point) { return dismiss }
                if bounds.union(dismiss).insetBy(dx: -12, dy: -12).contains(point) { return dismiss }
            }
            guard points.count >= 2,
                  rawBounds.insetBy(dx: -hitTolerance, dy: -hitTolerance).contains(point) else { return nil }
            for index in 0..<(points.count - 1) {
                if isPoint(point, within: hitTolerance, ofSegment: points[index], points[index + 1]) {
                    return dismiss
                }
            }
            return nil
        }
    }

    private static func isPoint(_ p: CGPoint, within tolerance: CGFloat, ofSegment a: CGPoint, _ b: CGPoint) -> Bool {
        let minX = min(a.x, b.x) - tolerance
        let maxX = max(a.x, b.x) + tolerance
        guard p.x >= minX && p.x <= maxX else { return false }
        let minY = min(a.y, b.y) - tolerance
        let maxY = max(a.y, b.y) + tolerance
        guard p.y >= minY && p.y <= maxY else { return false }

        let vx = b.x - a.x
        let vy = b.y - a.y
        let lenSq = vx * vx + vy * vy
        let tolSq = tolerance * tolerance
        guard lenSq > 1e-6 else {
            let dx = p.x - a.x
            let dy = p.y - a.y
            return dx * dx + dy * dy <= tolSq
        }
        let t = min(max(((p.x - a.x) * vx + (p.y - a.y) * vy) / lenSq, 0), 1)
        let dx = p.x - (a.x + t * vx)
        let dy = p.y - (a.y + t * vy)
        return dx * dx + dy * dy <= tolSq
    }

    private static func clipCenteredRay(origin: CGPoint, dirX: CGFloat, dirY: CGFloat,
                                        halfWidth: CGFloat, halfHeight: CGFloat) -> CGPoint {
        let absX = abs(dirX)
        let absY = abs(dirY)
        var tMin = CGFloat.greatestFiniteMagnitude
        if absX > 1e-6 { tMin = halfWidth / absX }
        if absY > 1e-6 { tMin = min(tMin, halfHeight / absY) }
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
