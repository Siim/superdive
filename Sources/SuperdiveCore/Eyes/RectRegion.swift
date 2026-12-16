import CoreGraphics
import Foundation

/// A region as disjoint rectangles, for the visible part of a covered window (global points, y down). Pure: the window
/// list is read in SuperdiveMac (`VisibleArea`).
public enum RectRegion {
    @inline(__always)
    private static func standardizedNonEmpty(_ rect: CGRect) -> CGRect? {
        guard !rect.isNull else { return nil }
        let w = rect.size.width
        let h = rect.size.height
        if w > 0 && h > 0 {
            return rect
        }
        if w == 0 || h == 0 || w.isNaN || h.isNaN {
            return nil
        }
        let x = w < 0 ? rect.origin.x + w : rect.origin.x
        let y = h < 0 ? rect.origin.y + h : rect.origin.y
        return CGRect(x: x, y: y, width: abs(w), height: abs(h))
    }

    @inline(__always)
    private static func appendSubtracting(
        hx0: CGFloat, hy0: CGFloat, hx1: CGFloat, hy1: CGFloat,
        from base: CGRect,
        into output: inout [CGRect]
    ) {
        let bx0 = base.origin.x
        let by0 = base.origin.y
        let bw = base.size.width
        let bh = base.size.height
        let bx1 = bx0 + bw
        let by1 = by0 + bh

        // Fast scalar AABB disjoint / touching-edge check.
        if bx1 <= hx0 || hx1 <= bx0 || by1 <= hy0 || hy1 <= by0 {
            output.append(base)
            return
        }
        // Fast full-coverage check: nothing remains.
        if hx0 <= bx0 && hy0 <= by0 && hx1 >= bx1 && hy1 >= by1 {
            return
        }

        let ox0 = bx0 > hx0 ? bx0 : hx0
        let oy0 = by0 > hy0 ? by0 : hy0
        let ox1 = bx1 < hx1 ? bx1 : hx1
        let oy1 = by1 < hy1 ? by1 : hy1
        let oh = oy1 - oy0
        guard ox1 > ox0 && oh > 0 else {
            output.append(base)
            return
        }

        // Top band, bottom band, left band, right band (disjoint, exact order preserved).
        let topH = oy0 - by0
        if topH > 0 {
            output.append(CGRect(x: bx0, y: by0, width: bw, height: topH))
        }
        let botH = by1 - oy1
        if botH > 0 {
            output.append(CGRect(x: bx0, y: oy1, width: bw, height: botH))
        }
        let leftW = ox0 - bx0
        if leftW > 0 {
            output.append(CGRect(x: bx0, y: oy0, width: leftW, height: oh))
        }
        let rightW = bx1 - ox1
        if rightW > 0 {
            output.append(CGRect(x: ox1, y: oy0, width: rightW, height: oh))
        }
    }

    /// `rect` minus `hole`: up to four disjoint rectangles (the bands above and below the overlap, then left and right
    /// of it). `[rect]` when they don't overlap; empty when `hole` covers it.
    public static func subtract(_ hole: CGRect, from rect: CGRect) -> [CGRect] {
        guard let base = standardizedNonEmpty(rect) else { return [] }
        guard let h = standardizedNonEmpty(hole) else { return [base] }
        let hx0 = h.origin.x
        let hy0 = h.origin.y
        let hx1 = hx0 + h.size.width
        let hy1 = hy0 + h.size.height
        let bx0 = base.origin.x
        let by0 = base.origin.y
        let bx1 = bx0 + base.size.width
        let by1 = by0 + base.size.height

        if bx1 <= hx0 || hx1 <= bx0 || by1 <= hy0 || hy1 <= by0 {
            return [base]
        }
        if hx0 <= bx0 && hy0 <= by0 && hx1 >= bx1 && hy1 >= by1 {
            return []
        }

        var result: [CGRect] = []
        result.reserveCapacity(4)
        appendSubtracting(hx0: hx0, hy0: hy0, hx1: hx1, hy1: hy1, from: base, into: &result)
        return result
    }

    /// `rects` (disjoint) minus every hole. The pieces stay disjoint.
    public static func subtract(_ holes: [CGRect], from rects: [CGRect]) -> [CGRect] {
        var region: [CGRect] = []
        region.reserveCapacity(rects.count)
        for r in rects {
            if let base = standardizedNonEmpty(r) {
                region.append(base)
            }
        }
        return subtractStandardized(holes, from: region)
    }

    /// Subtracts `holes` from already-standardized non-empty `initial` rects using a reusable ping-pong buffer.
    private static func subtractStandardized(_ holes: [CGRect], from initial: [CGRect]) -> [CGRect] {
        guard !initial.isEmpty, !holes.isEmpty else { return initial }
        var region = initial

        // Compute conservative bounding box of `region` once to reject non-overlapping holes in O(1).
        var regMinX = region[0].origin.x
        var regMinY = region[0].origin.y
        var regMaxX = regMinX + region[0].size.width
        var regMaxY = regMinY + region[0].size.height
        for i in 1..<region.count {
            let r = region[i]
            let x0 = r.origin.x
            let y0 = r.origin.y
            let x1 = x0 + r.size.width
            let y1 = y0 + r.size.height
            if x0 < regMinX { regMinX = x0 }
            if y0 < regMinY { regMinY = y0 }
            if x1 > regMaxX { regMaxX = x1 }
            if y1 > regMaxY { regMaxY = y1 }
        }

        var next: [CGRect] = []
        for hole in holes {
            guard let h = standardizedNonEmpty(hole) else { continue }
            let hx0 = h.origin.x
            let hy0 = h.origin.y
            let hx1 = hx0 + h.size.width
            let hy1 = hy0 + h.size.height

            // O(1) region-wide AABB reject.
            if regMaxX <= hx0 || hx1 <= regMinX || regMaxY <= hy0 || hy1 <= regMinY {
                continue
            }

            // Skip allocating/copying into `next` if this hole misses every remaining piece.
            var firstHit = -1
            for i in 0..<region.count {
                let r = region[i]
                let rx0 = r.origin.x
                let ry0 = r.origin.y
                if rx0 + r.size.width > hx0 && hx1 > rx0 && ry0 + r.size.height > hy0 && hy1 > ry0 {
                    firstHit = i
                    break
                }
            }
            if firstHit < 0 { continue }

            next.removeAll(keepingCapacity: true)
            let needed = region.count + 3
            if next.capacity < needed {
                next.reserveCapacity(needed)
            }
            if firstHit > 0 {
                next.append(contentsOf: region[..<firstHit])
            }
            for i in firstHit..<region.count {
                appendSubtracting(hx0: hx0, hy0: hy0, hx1: hx1, hy1: hy1, from: region[i], into: &next)
            }
            swap(&region, &next)
            if region.isEmpty { break }
        }
        return region
    }

    /// The part of `window` the user can see: inside some screen and under none of `occluders` (the windows above it).
    /// Screens don't overlap one another. Empty when the window is fully covered or off every screen.
    public static func visible(window: CGRect, occluders: [CGRect], screens: [CGRect]) -> [CGRect] {
        guard !screens.isEmpty, let win = standardizedNonEmpty(window) else { return [] }
        let wx0 = win.origin.x
        let wy0 = win.origin.y
        let wx1 = wx0 + win.size.width
        let wy1 = wy0 + win.size.height

        var onScreens: [CGRect] = []
        onScreens.reserveCapacity(screens.count)
        for screen in screens {
            guard let s = standardizedNonEmpty(screen) else { continue }
            let sx0 = s.origin.x
            let sy0 = s.origin.y
            let sx1 = sx0 + s.size.width
            let sy1 = sy0 + s.size.height
            if wx1 <= sx0 || sx1 <= wx0 || wy1 <= sy0 || sy1 <= wy0 { continue }
            let ix0 = wx0 > sx0 ? wx0 : sx0
            let iy0 = wy0 > sy0 ? wy0 : sy0
            let ix1 = wx1 < sx1 ? wx1 : sx1
            let iy1 = wy1 < sy1 ? wy1 : sy1
            let iw = ix1 - ix0
            let ih = iy1 - iy0
            if iw > 0 && ih > 0 {
                onScreens.append(CGRect(x: ix0, y: iy0, width: iw, height: ih))
            }
        }
        return subtractStandardized(occluders, from: onScreens)
    }

    /// Total area of disjoint rectangles.
    public static func area(_ rects: [CGRect]) -> CGFloat {
        var total: CGFloat = 0
        for r in rects {
            guard !r.isNull else { continue }
            let w = abs(r.size.width)
            let h = abs(r.size.height)
            if w > 0 && h > 0 {
                total += w * h
            }
        }
        return total
    }

    /// Whether any of `rects` contains `point`.
    public static func contains(_ rects: [CGRect], _ point: CGPoint) -> Bool {
        let px = point.x
        let py = point.y
        for r in rects {
            if r.size.width > 0 && r.size.height > 0 && !r.isNull {
                let x0 = r.origin.x
                let y0 = r.origin.y
                if px >= x0 && px < x0 + r.size.width && py >= y0 && py < y0 + r.size.height {
                    return true
                }
            } else if r.contains(point) {
                return true
            }
        }
        return false
    }

    /// The smallest rectangle holding every piece; nil when there are none.
    public static func bounds(_ rects: [CGRect]) -> CGRect? {
        guard let first = rects.first else { return nil }
        if rects.count == 1 { return first }
        if first.isNull || first.size.width < 0 || first.size.height < 0 {
            var acc = first
            for i in 1..<rects.count {
                acc = acc.union(rects[i])
            }
            return acc
        }
        var minX = first.origin.x
        var minY = first.origin.y
        var maxX = minX + first.size.width
        var maxY = minY + first.size.height
        for i in 1..<rects.count {
            let r = rects[i]
            if r.isNull { continue }
            let rw = r.size.width
            let rh = r.size.height
            let rx0 = rw < 0 ? r.origin.x + rw : r.origin.x
            let ry0 = rh < 0 ? r.origin.y + rh : r.origin.y
            let rx1 = rw < 0 ? r.origin.x : rx0 + rw
            let ry1 = rh < 0 ? r.origin.y : ry0 + rh
            if rx0 < minX { minX = rx0 }
            if ry0 < minY { minY = ry0 }
            if rx1 > maxX { maxX = rx1 }
            if ry1 > maxY { maxY = ry1 }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
