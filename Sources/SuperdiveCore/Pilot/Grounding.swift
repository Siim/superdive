import CoreGraphics
import Foundation

/// Maths that turns a coarse Jev box into a point to act on.
public enum Grounding {
    /// The box in global points, via the frame's linear pixel → display mapping.
    public static func rect(of box: JevBox, in frame: Frame) -> CGRect {
        let display = frame.displayFrame
        let left = clamp(box.left), right = clamp(box.right), top = clamp(box.top), bottom = clamp(box.bottom)
        return CGRect(x: display.minX + min(left, right) * display.width,
                      y: display.minY + min(top, bottom) * display.height,
                      width: abs(right - left) * display.width,
                      height: abs(bottom - top) * display.height)
    }

    /// An [x, y] fraction of the frame's screenshot (a step's `path` point, or `at`) in global points, on the display: 1
    /// is its last point, never its far edge, which is the first of a display beyond it.
    public static func point(fraction: [Double], in frame: Frame) -> CGPoint? {
        guard fraction.count == 2 else { return nil }
        let display = frame.displayFrame
        return CGPoint(x: min(display.minX + clamp(fraction[0]) * display.width, display.maxX - 1),
                       y: min(display.minY + clamp(fraction[1]) * display.height, display.maxY - 1))
    }

    /// A step's `at` in global points: a point becomes a `pointSide` square around it, and a box
    /// [left, top, right, bottom] maps like `rect(of:in:)`.
    /// Nil for anything but 2 or 4 values.
    public static func rect(fractions: [Double], in frame: Frame, pointSide: Double = 24) -> CGRect? {
        guard fractions.count == 4 else {
            guard let center = point(fraction: fractions, in: frame) else { return nil }
            return CGRect(x: center.x - pointSide / 2, y: center.y - pointSide / 2, width: pointSide, height: pointSide)
        }
        return rect(of: JevBox(top: fractions[1], bottom: fractions[3], left: fractions[0], right: fractions[2]), in: frame)
    }

    /// An Accessibility element is the target when it contains the box centre and isn't much bigger than the box.
    /// Floors keep coarse boxes (Jev edges come in 0.01 steps) from rejecting ordinary buttons and wide text fields;
    /// panels and windows stay far above them.
    public static func accepts(_ element: UIElement, for box: CGRect, display: CGRect = .zero) -> Bool {
        let frame = element.frame
        guard frame.width > 0, frame.height > 0, frame.contains(box.center) else { return false }
        let limit = max(4 * box.width * box.height, 48 * 48, 0.015 * display.width * display.height)
        return frame.width * frame.height <= limit
    }

    /// Small boxes get a sharper second look when no element confirms them.
    public static func needsRefine(_ box: JevBox, below threshold: Double) -> Bool {
        box.width < threshold || box.height < threshold
    }

    /// The region to crop for a refine: a square around the box, at least 160 pt, kept inside the display.
    public static func refineRegion(around box: CGRect, display: CGRect) -> CGRect {
        let side = min(max(max(box.width, box.height) * 4, 160), min(display.width, display.height))
        var region = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
        region.origin.x = min(max(region.minX, display.minX), display.maxX - side)
        region.origin.y = min(max(region.minY, display.minY), display.maxY - side)
        return region
    }

    /// Whether a refined centre agrees with the first box. Small first boxes are often one or two 0.01 steps off,
    /// so the slack is one box size (at least 1.5 % of the display) on every side.
    public static func agrees(refined: CGPoint, with box: CGRect, frame: Frame) -> Bool {
        let slack = slack(around: box, display: frame.displayFrame, floor: 0.015)
        return box.insetBy(dx: -slack, dy: -slack).contains(refined)
    }

    /// One box size on every side, but at least `floor` of the display's long side.
    static func slack(around box: CGRect, display: CGRect, floor: Double) -> CGFloat {
        max(box.width, box.height, max(display.width, display.height) * floor)
    }

    // MARK: Controls found by label

    private struct FrameKey: Hashable {
        let x: CGFloat
        let y: CGFloat
        let w: CGFloat
        let h: CGFloat

        @inline(__always)
        init(_ rect: CGRect) {
            let r = (rect.size.width >= 0 && rect.size.height >= 0) ? rect : rect.standardized
            self.x = r.origin.x == 0 ? 0 : r.origin.x
            self.y = r.origin.y == 0 ? 0 : r.origin.y
            self.w = r.size.width == 0 ? 0 : r.size.width
            self.h = r.size.height == 0 ? 0 : r.size.height
        }
    }

    /// Role priority when collapsing duplicate or nested same-label candidates: interactive controls beat clickable
    /// wrappers, which beat passive wrappers, which beat passive leaf text/icons (`<button><span>Save</span></button>`).
    private static func actionableRolePriority(_ element: UIElement) -> Int {
        let role = element.role
        if passiveChildRoles.contains(role) || role == "AXInlineTextBox" {
            return 0
        }
        if passiveWrapperRoles.contains(role) || passiveContainerRoles.contains(role) {
            return element.actions.contains("AXPress") ? 2 : 1
        }
        return 3
    }

    private static let passiveContainerRoles: Set<String> = [
        "AXWindow", "AXSheet", "AXDrawer", "AXSplitGroup", "AXScrollArea", "AXToolbar", "AXTabGroup", "AXLayoutArea",
        "AXList", "AXTable", "AXOutline", "AXBrowser", "AXWebArea", "AXColumn",
    ]

    /// Canonical normalized label key for collapsing nested same-label parent/child pairs.
    private static func normalizedActionableLabel(_ label: String?) -> String? {
        guard let label, !label.isEmpty else { return nil }
        let trimmed = LabelMatch.trimWhitespace(label[...])
        guard !trimmed.isEmpty else { return nil }
        let primary = LabelMatch.stripTrailingHints(String(trimmed)) ?? String(trimmed)
        let keys = LabelMatch.keys(primary)
        return keys.isEmpty ? nil : keys.joined(separator: " ")
    }

    @inline(__always)
    private static func framesNest(_ a: CGRect, _ b: CGRect) -> Bool {
        a.insetBy(dx: -2, dy: -2).contains(b) || b.insetBy(dx: -2, dy: -2).contains(a)
    }

    /// Controls found by label (`Accessibility.labelled`) that may be acted on: with a size, on the observed display
    /// and not secure. The same spot reported twice counts once, and nested same-label parent/child duplicates (such
    /// as Electron/SwiftUI `<button><span>Save</span></button>` where one frame contains the other within 2 pt)
    /// collapse into the interactive control rather than returning `.several`.
    public static func actionable(_ candidates: [UIElement], display: CGRect) -> [UIElement] {
        guard !candidates.isEmpty else { return [] }
        var kept: [UIElement?] = []
        kept.reserveCapacity(candidates.count)
        var seenFrames: [FrameKey: Int] = [:]
        seenFrames.reserveCapacity(candidates.count)
        var byLabel: [String: [Int]] = [:]
        var collapsedAny = false

        for element in candidates {
            guard !element.isSecure else { continue }
            let f = element.frame
            guard f.width > 0, f.height > 0, f.intersects(display) else { continue }
            let frameKey = FrameKey(f)
            let priority = actionableRolePriority(element)

            // 1. Exact same frame: keep the higher-priority interactive control (first wins on tie).
            if let existingIndex = seenFrames[frameKey], let existing = kept[existingIndex] {
                if priority > actionableRolePriority(existing) {
                    kept[existingIndex] = element
                    if let labelKey = normalizedActionableLabel(element.label),
                       labelKey != normalizedActionableLabel(existing.label) {
                        byLabel[labelKey, default: []].append(existingIndex)
                    }
                }
                continue
            }

            // 2. Nested same-label parent/child within 2 pt (same owner): collapse to the interactive control.
            let labelKey = normalizedActionableLabel(element.label)
            if let labelKey, let indices = byLabel[labelKey] {
                var matchedIndices: [Int] = []
                var maxExistingPriority = Int.min
                for idx in indices {
                    guard let existing = kept[idx],
                          existing.ownerBundleID == element.ownerBundleID,
                          framesNest(existing.frame, f) else { continue }
                    matchedIndices.append(idx)
                    let p = actionableRolePriority(existing)
                    if p > maxExistingPriority { maxExistingPriority = p }
                }
                if !matchedIndices.isEmpty {
                    if priority > maxExistingPriority {
                        let primaryIdx = matchedIndices[0]
                        if let old = kept[primaryIdx] {
                            seenFrames.removeValue(forKey: FrameKey(old.frame))
                        }
                        kept[primaryIdx] = element
                        seenFrames[frameKey] = primaryIdx
                        if matchedIndices.count > 1 {
                            for extraIdx in matchedIndices.dropFirst() {
                                if let extra = kept[extraIdx] {
                                    seenFrames.removeValue(forKey: FrameKey(extra.frame))
                                }
                                kept[extraIdx] = nil
                                collapsedAny = true
                            }
                        }
                    }
                    continue
                }
            }

            let newIndex = kept.count
            kept.append(element)
            seenFrames[frameKey] = newIndex
            if let labelKey {
                byLabel[labelKey, default: []].append(newIndex)
            }
        }

        if collapsedAny {
            return kept.compactMap { $0 }
        }
        return kept.map { $0! }
    }

    /// Among the candidates that fit `target` best, the one nearest Jev's box whose centre is within the `agrees`
    /// slack around it. A partial fit never stands in for a better one, wherever that is: with "Export All" outside the
    /// slack, "Export" isn't "the Export All button". A label that contradicts the description ("Send" for "the Don't
    /// Send button", `LabelMatch.contradicts`) never fits. Fits within `labelMargin` of the best
    /// count as equal ("Wi‑Fi" and "Wi‑Fi, connected"). The slack's floor is 2.5 % of the display instead of 1.5 %: a
    /// menu-bar item is about 22 pt, less than the one or two 0.01 steps a box for it lands off on a wide display.
    /// Menu titles and status items count only for a box in the menu bar: one just below it (a toolbar, an open
    /// menu's rows) means something in the window or the menu, never the menu bar. For a target the description places
    /// in the menu bar they count wherever the box landed (Jev's box for a tiny status item can land well below the
    /// bar), but only as a full fit: such a box is no evidence for one naming part of the description ("History" for
    /// "the Clipboard History icon in the menu bar"). `Pilot.locate` doesn't get here with such a box today: it
    /// chooses by label first (`choose(byLabel:)`, the same full fits), so this only keeps the two rules alike.
    public static func nearest(_ candidates: [UIElement], to box: CGRect, frame: Frame, target: String) -> UIElement? {
        guard !candidates.isEmpty else { return nil }
        let display = frame.displayFrame
        let match = LabelMatch(target)
        let inBar = inMenuBar(box, display: display)
        let fullThreshold = fullFit - tolerance
        let marginThreshold = labelMargin - tolerance
        let slack = slack(around: box, display: display, floor: 0.025)
        let area = box.insetBy(dx: -slack, dy: -slack)

        var bestFit = 0.0
        var inArea: [(element: UIElement, fit: Double)] = []

        for element in candidates {
            let score: Double
            if !inBar && isMenuBarItem(element, display: display) {
                guard match.mentionsMenuBar else { continue }
                let s = fit(element, match)
                guard s >= fullThreshold else { continue }
                score = s
            } else {
                let s = fit(element, match)
                guard s > 0 else { continue }
                score = s
            }
            if score > bestFit { bestFit = score }
            if bestFit - score < marginThreshold, area.contains(element.frame.center) {
                inArea.append((element, score))
            }
        }

        guard bestFit > 0, !inArea.isEmpty else { return nil }
        let boxMidX = box.midX
        let boxMidY = box.midY
        var winner: UIElement?
        var winnerDistance = CGFloat.infinity
        for item in inArea where bestFit - item.fit < marginThreshold {
            let d = hypot(item.element.frame.midX - boxMidX, item.element.frame.midY - boxMidY)
            if winner == nil || d < winnerDistance {
                winner = item.element
                winnerDistance = d
            }
        }
        return winner
    }

    /// How far below the top of a display the menu bar reaches: 24 pt, about 37 pt beside a notch, and room for a
    /// box a step off.
    static let menuBarStrip: CGFloat = 40

    /// Whether a box is in the menu bar at the top of `display`: its centre is. A box that only reaches into the strip
    /// (a toolbar button just below a 24 pt menu bar, boxed from y 30) is in the window.
    public static func inMenuBar(_ rect: CGRect, display: CGRect) -> Bool {
        rect.midY < display.minY + menuBarStrip
    }

    /// A menu title or status item: its role says so, or it lies wholly within the menu bar.
    static func isMenuBarItem(_ element: UIElement, display: CGRect) -> Bool {
        element.role == "AXMenuBarItem" || element.frame.maxY <= display.minY + menuBarStrip
    }

    /// Whether a label names any of the words that name the target. "Show Format Bar" shares "format" with "the Format
    /// Bar button", and "Delete Message" shares "delete" with "the Delete button": a hit labelled at more length than
    /// described is likely the control meant, so a lookup by label doesn't replace it.
    public static func label(_ label: String?, overlaps target: String) -> Bool {
        guard let label, !label.isEmpty else { return false }
        let labelKeys = LabelMatch.keys(label[...])
        guard !labelKeys.isEmpty else { return false }
        let head = headSlice(of: target)
        var found = false
        if labelKeys.count <= 4 {
            _ = LabelMatch.forEachKey(in: head) { word in
                if !found && !LabelMatch.fillerWords.contains(word) && labelKeys.contains(word) {
                    found = true
                }
            }
        } else {
            let labelSet = Set(labelKeys)
            _ = LabelMatch.forEachKey(in: head) { word in
                if !found && !LabelMatch.fillerWords.contains(word) && labelSet.contains(word) {
                    found = true
                }
            }
        }
        return found
    }

    /// Roles that are passive visual content inside an enclosing control (e.g. an `AXButton`'s inner text or icon in
    /// Electron/Chromium) rather than a separate interactive control covering it.
    static let passiveChildRoles: Set<String> = ["AXStaticText", "AXImage"]
    static let passiveWrapperRoles: Set<String> = ["AXGroup", "AXUnknown"]

    /// Whether a hit-test at `chosen`'s centre found `chosen`: the same frame, the control whose label `chosen` is
    /// (a link or button around its text: containing it within 2 pt rounding tolerance, at most 4 times its area, its
    /// own label fitting `target`), or `chosen`'s own passive inner child (`AXStaticText`, `AXImage`, or unlabelled
    /// `AXGroup`/`AXUnknown`) inside `chosen`'s frame (within 2 pt rounding tolerance) in the same app without
    /// contradicting `target`. Anything else there means a click wouldn't land on `chosen`: a sheet, a toolbar or
    /// another window covering it, a different control inside it, or a status item hidden behind the notch where AX
    /// still places it.
    public static func lands(_ hit: UIElement, on chosen: UIElement, target: String) -> Bool {
        if hit.frame == chosen.frame { return true }
        guard hit.ownerBundleID == chosen.ownerBundleID else { return false }

        let hitFrame = hit.frame
        let chosenFrame = chosen.frame
        let enclosingGeometry = hitFrame.insetBy(dx: -2, dy: -2).contains(chosenFrame)
            && hitFrame.width * hitFrame.height <= 4 * chosenFrame.width * chosenFrame.height

        let isPassiveInnerCandidate: Bool
        if !passiveChildRoles.contains(chosen.role),
           hitFrame.width > 0, hitFrame.height > 0,
           chosenFrame.insetBy(dx: -2, dy: -2).contains(hitFrame) {
            if passiveChildRoles.contains(hit.role) {
                isPassiveInnerCandidate = true
            } else if passiveWrapperRoles.contains(hit.role) {
                isPassiveInnerCandidate = hit.label.map { LabelMatch.trimWhitespace($0[...]).isEmpty } ?? true
            } else {
                isPassiveInnerCandidate = false
            }
        } else {
            isPassiveInnerCandidate = false
        }

        guard enclosingGeometry || isPassiveInnerCandidate else { return false }
        let match = LabelMatch(target)
        if enclosingGeometry && isPassiveInnerCandidate {
            let eval = match.evaluate(label: hit.label, identifier: nil)
            return eval.score > 0 || !eval.wholeContradicts
        }
        if enclosingGeometry {
            return match.score(label: hit.label) > 0
        }
        return !match.contradicts(hit.label)
    }

    /// Which control found by label to act on when Jev gave no usable box.
    public enum LabelChoice: Sendable, Equatable {
        case none
        case one(UIElement)
        /// Several fit fully, and only a box could tell them apart.
        case several
    }

    /// Without a box: the one candidate whose label names every word the description names. With nothing on screen
    /// to go by, a label naming only part of it ("History" for "the Clipboard History icon") is no evidence: the
    /// control meant may simply not be there. Several full fits, even a whole label and the name before a comma
    /// ("Wi‑Fi" and "Wi‑Fi, connected"), are `.several`.
    public static func choose(byLabel candidates: [UIElement], target: String) -> LabelChoice {
        guard !candidates.isEmpty else { return .none }
        let match = LabelMatch(target)
        let threshold = fullFit - tolerance
        var found: UIElement?
        for element in candidates {
            if fit(element, match) >= threshold {
                if found != nil { return .several }
                found = element
            }
        }
        return found.map(LabelChoice.one) ?? .none
    }

    /// Minimum superset score for `chooseWindowFallback(byLabel:target:near:)` to accept a window control whose
    /// aria-label adds concise context around every content word of `target` (e.g. "Send message (⌘↩)" → 0.79 for
    /// "the Send button", "New thread in skyclone" → 0.82 for "the New Thread button").
    public static let strongSupersetFit = 0.78

    /// Maximum distance from `near` for proximity tie-breaking in `chooseWindowFallback(byLabel:target:near:)`.
    private static let nearTieMaxDistance: CGFloat = 120
    /// Minimum absolute distance margin over the runner-up when `runnerUp < 2 × best`.
    private static let nearTieMinMargin: CGFloat = 80

    /// Window-button fallback when Jev gives no usable box: excludes `AXMenuBarItem` unless the description names or
    /// may name a menu-bar item, checks exact/full fits first (`>= fullFit`), and only if none exist falls back to
    /// strong superset fits (`!match.content.isEmpty`, `>= strongSupersetFit`, covering every content word of `target`).
    /// When `near` is supplied and multiple candidates tie, picks the closest candidate only if it lies within 120 pt
    /// of `near` and is strictly closer than the runner-up by at least 2× or 80 pt.
    public static func chooseWindowFallback(
        byLabel candidates: [UIElement],
        target: String,
        near: CGPoint? = nil
    ) -> LabelChoice {
        guard !candidates.isEmpty else { return .none }
        let match = LabelMatch(target)
        let allowMenuBar = match.mentionsMenuBar || match.mayNameMenuBarItem
        let fullThreshold = fullFit - tolerance
        let supersetThreshold = strongSupersetFit - tolerance
        let checkSuperset = !match.content.isEmpty

        if near == nil {
            var fullMatch: UIElement?
            var supersetMatch: UIElement?
            var supersetCount = 0

            for element in candidates {
                let isMenuItem = element.role == "AXMenuBarItem"
                if isMenuItem && !allowMenuBar { continue }

                let eval = match.evaluate(label: element.label, identifier: nil)
                let score = isMenuItem ? (eval.score > 0 || eval.wholeContradicts ? eval.score : 1) : eval.score

                if score >= fullThreshold {
                    if fullMatch != nil { return .several }
                    fullMatch = element
                } else if fullMatch == nil, checkSuperset, supersetCount < 2,
                          score >= supersetThreshold, eval.coversContent {
                    supersetCount += 1
                    if supersetMatch == nil { supersetMatch = element }
                }
            }

            if let fullMatch { return .one(fullMatch) }
            if supersetCount == 0 { return .none }
            return supersetCount == 1 ? .one(supersetMatch!) : .several
        }

        var fullMatches: [UIElement] = []
        var supersetMatches: [UIElement] = []

        for element in candidates {
            let isMenuItem = element.role == "AXMenuBarItem"
            if isMenuItem && !allowMenuBar { continue }

            let eval = match.evaluate(label: element.label, identifier: nil)
            let score = isMenuItem ? (eval.score > 0 || eval.wholeContradicts ? eval.score : 1) : eval.score

            if score >= fullThreshold {
                fullMatches.append(element)
            } else if fullMatches.isEmpty, checkSuperset, score >= supersetThreshold, eval.coversContent {
                supersetMatches.append(element)
            }
        }

        if fullMatches.count == 1 { return .one(fullMatches[0]) }
        if fullMatches.count > 1 {
            return disambiguateByNear(fullMatches, near: near!).map(LabelChoice.one) ?? .several
        }
        if supersetMatches.isEmpty { return .none }
        if supersetMatches.count == 1 { return .one(supersetMatches[0]) }
        return disambiguateByNear(supersetMatches, near: near!).map(LabelChoice.one) ?? .several
    }

    private static func disambiguateByNear(_ matches: [UIElement], near: CGPoint) -> UIElement? {
        guard near.x.isFinite, near.y.isFinite, matches.count >= 2 else { return nil }
        var best: UIElement?
        var bestDist = CGFloat.infinity
        var runnerUpDist = CGFloat.infinity
        for element in matches {
            let d = hypot(element.frame.midX - near.x, element.frame.midY - near.y)
            if d < bestDist {
                runnerUpDist = bestDist
                bestDist = d
                best = element
            } else if d < runnerUpDist {
                runnerUpDist = d
            }
        }
        guard let winner = best, bestDist <= nearTieMaxDistance, runnerUpDist > bestDist else { return nil }
        return (runnerUpDist >= bestDist * 2 || runnerUpDist - bestDist >= nearTieMinMargin) ? winner : nil
    }

    static let labelMargin = 0.1
    /// The fit of a label naming every word the description names: 1 as the whole label, 0.95 as the name before its
    /// comma or in its identifier (`LabelMatch.score`). Naming all but one of up to 9 words scores below it.
    static let fullFit = 0.95
    /// Rounding room when comparing fits: 1.0 − 0.9 is 0.0999… in floating point.
    static let tolerance = 1e-9

    /// How well a control found by label fits. One whose label alone doesn't fit was matched by something not shown
    /// here (its identifier), so it counts as a full fit, unless its label contradicts the description (0).
    static func fit(_ element: UIElement, _ match: LabelMatch) -> Double {
        let eval = match.evaluate(label: element.label, identifier: nil)
        return eval.score > 0 || eval.wholeContradicts ? eval.score : 1
    }

    /// Words for where a rect sits on the display, so lookalike controls can be told apart in text.
    public static func region(of rect: CGRect, in display: CGRect) -> String {
        guard display.width > 0, display.height > 0 else { return "on screen" }
        let x = (rect.midX - display.minX) / display.width, y = (rect.midY - display.minY) / display.height
        let vertical = y < 0.33 ? "top" : y > 0.66 ? "bottom" : "middle"
        let horizontal = x < 0.33 ? "left" : x > 0.66 ? "right" : "centre"
        return vertical == "middle" && horizontal == "centre" ? "centre" : "\(vertical) \(horizontal)"
    }

    static func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }

    // MARK: Tokenizing & landmarks

    private static let keptPunctuation: Set<Character> = ["+", "−", "-", "=", "%", "÷", "×", "/", "."]

    @inline(__always)
    static func isASCIILetter(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
    }

    @inline(__always)
    private static func isASCIIKeptStandalone(_ b: UInt8) -> Bool {
        switch b {
        case 0x24, 0x25, 0x2B, 0x2D, 0x2E, 0x2F, // $ % + - . /
             0x3C, 0x3D, 0x3E,                   // < = >
             0x5E, 0x60, 0x7C, 0x7E,             // ^ ` | ~
             0x00...0x08, 0x0E...0x1F, 0x7F:     // non-whitespace ASCII control chars
            return true
        default:
            return false
        }
    }

    @inline(__always)
    static func makeLowerASCIIString(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String {
        let len = end - start
        return String(unsafeUninitializedCapacity: len) { dst in
            for j in 0..<len {
                var b = buf[start + j]
                if b >= 0x41 && b <= 0x5A { b |= 0x20 }
                dst[j] = b
            }
            return len
        }
    }

    @inline(__always)
    private static func makeLowerASCIIWord(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        skippedHyphens: Int
    ) -> String {
        if skippedHyphens == 0 {
            return makeLowerASCIIString(buf, start: start, end: end)
        }
        let len = (end - start) - skippedHyphens
        return String(unsafeUninitializedCapacity: len) { dst in
            var out = 0
            for j in start..<end {
                var b = buf[j]
                if b == 0x2D { continue }
                if b >= 0x41 && b <= 0x5A { b |= 0x20 }
                dst[out] = b
                out += 1
            }
            return out
        }
    }

    /// Single-pass pure-ASCII tokenizer matching `words(_:)` (and `LabelMatch.joinHyphens` when `joinLetterHyphens` is
    /// true). Returns `(succeeded: false, joinedHyphen: false)` without invoking `body` if `text` contains non-ASCII
    /// bytes or non-contiguous storage.
    static func forEachASCIIWord(
        in text: Substring,
        joinLetterHyphens: Bool,
        body: (String) -> Bool
    ) -> (succeeded: Bool, joinedHyphen: Bool) {
        if text.isEmpty { return (true, false) }
        var joinedAnyHyphen = false
        let ok: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let n = buf.count
            var orAll: UInt8 = 0
            for i in 0..<n { orAll |= buf[i] }
            guard (orAll & 0x80) == 0 else { return false }

            var wordStart = -1
            var wordHyphens = 0
            var i = 0
            while i < n {
                let b = buf[i]
                if isASCIIAlnum(b) {
                    if wordStart < 0 {
                        wordStart = i
                        wordHyphens = 0
                    }
                } else if joinLetterHyphens && b == 0x2D && i > 0 && i + 1 < n
                            && isASCIILetter(buf[i - 1]) && isASCIILetter(buf[i + 1]) {
                    wordHyphens += 1
                    joinedAnyHyphen = true
                } else {
                    if wordStart >= 0 {
                        let word = makeLowerASCIIWord(buf, start: wordStart, end: i, skippedHyphens: wordHyphens)
                        wordStart = -1
                        wordHyphens = 0
                        if !body(word) { return true }
                    }
                    if isASCIIKeptStandalone(b) {
                        let sym = String(unsafeUninitializedCapacity: 1) { dst in
                            dst[0] = b
                            return 1
                        }
                        if !body(sym) { return true }
                    }
                }
                i += 1
            }
            if wordStart >= 0 {
                let word = makeLowerASCIIWord(buf, start: wordStart, end: n, skippedHyphens: wordHyphens)
                _ = body(word)
            }
            return true
        }
        return (ok == true, joinedAnyHyphen)
    }

    @inline(__always)
    static func isInvariantNonASCIIScalar(_ v: UInt32) -> Bool {
        if v == 0x00B7 || v == 0x00D7 || v == 0x00F7 || v == 0xF8FF { return true }
        if v >= 0x2000 && v <= 0x206F {
            return v != 0x200C && v != 0x200D
        }
        if v >= 0x2190 && v <= 0x23FF {
            return v != 0x2260 && v != 0x226E && v != 0x226F
        }
        return false
    }

    @inline(__always)
    private static func isKeptInvariantNonASCIIScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0xF8FF || v == 0x00D7 || v == 0x00F7 { return true }
        if v == 0x00B7 { return false }
        let props = scalar.properties
        if props.isWhitespace { return false }
        switch props.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation:
            return false
        default:
            return true
        }
    }

    @inline(__always)
    private static func makeLowerASCIISlice(_ slice: Substring) -> String {
        if let s = slice.utf8.withContiguousStorageIfAvailable({ buf in
            makeLowerASCIIString(buf, start: 0, end: buf.count)
        }) {
            return s
        }
        return slice.lowercased()
    }

    /// Streams words matching `words(_:)` for strings whose non-ASCII scalars are all invariant UI symbols
    /// (dashes, bullets, ellipsis, curly quotes, arrows, math operators, macOS shortcut glyphs, Apple glyph),
    /// avoiding both `Foundation.folding`, `String.lowercased()`, and grapheme breaking. Returns `false` without
    /// invoking `body` if any non-ASCII scalar requires full Unicode lowercasing or folding.
    static func forEachInvariantSymbolWord(
        in text: Substring,
        body: (String) -> Bool
    ) -> Bool {
        let scalars = text.unicodeScalars
        for scalar in scalars {
            let v = scalar.value
            if v >= 0x80 && !isInvariantNonASCIIScalar(v) { return false }
        }
        var wordStart: String.UnicodeScalarView.Index?
        var idx = scalars.startIndex
        let end = scalars.endIndex
        while idx < end {
            let scalar = scalars[idx]
            let v = scalar.value
            if v < 0x80 {
                let b = UInt8(truncatingIfNeeded: v)
                if isASCIIAlnum(b) {
                    if wordStart == nil { wordStart = idx }
                } else {
                    if let ws = wordStart {
                        wordStart = nil
                        if !body(makeLowerASCIISlice(Substring(scalars[ws..<idx]))) { return true }
                    }
                    if isASCIIKeptStandalone(b) {
                        let sym = String(unsafeUninitializedCapacity: 1) { dst in
                            dst[0] = b
                            return 1
                        }
                        if !body(sym) { return true }
                    }
                }
            } else {
                if let ws = wordStart {
                    wordStart = nil
                    if !body(makeLowerASCIISlice(Substring(scalars[ws..<idx]))) { return true }
                }
                if isKeptInvariantNonASCIIScalar(scalar) {
                    if !body(String(scalar)) { return true }
                }
            }
            scalars.formIndex(after: &idx)
        }
        if let ws = wordStart {
            _ = body(makeLowerASCIISlice(Substring(scalars[ws..<end])))
        }
        return true
    }

    /// Lowercased words and symbols of a description or label: "the 2 key" → ["the", "2", "key"], "×" stays.
    static func words(_ text: String) -> [String] {
        words(text[...])
    }

    static func words(_ text: Substring) -> [String] {
        guard !text.isEmpty else { return [] }
        var result: [String] = []
        result.reserveCapacity(4)
        let (asciiOK, _) = forEachASCIIWord(in: text, joinLetterHyphens: false) { word in
            result.append(word)
            return true
        }
        if asciiOK { return result }
        if forEachInvariantSymbolWord(in: text, body: { result.append($0); return true }) {
            return result
        }
        var current = ""
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else {
                if !current.isEmpty { result.append(current); current = "" }
                if !character.isWhitespace, !character.isPunctuation || keptPunctuation.contains(character) {
                    result.append(String(character))
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    @inline(__always)
    private static func asciiLowerMatches(
        _ buf: UnsafeBufferPointer<UInt8>,
        at start: Int,
        _ pattern: StaticString
    ) -> Bool {
        let len = pattern.utf8CodeUnitCount
        guard start + len <= buf.count else { return false }
        let pat = pattern.utf8Start
        for j in 0..<len {
            var b = buf[start + j]
            if b >= 0x41 && b <= 0x5A { b |= 0x20 }
            if b != pat[j] { return false }
        }
        return true
    }

    private static func findLandmarkOffset(in buf: UnsafeBufferPointer<UInt8>) -> Int? {
        let count = buf.count
        var i = 0
        while i + 1 < count {
            let b = buf[i]
            if b == 0x2C { // ','
                if buf[i + 1] == 0x20 { return i } // ", "
            } else if b == 0x20 { // ' '
                var next = buf[i + 1]
                if next >= 0x41 && next <= 0x5A { next |= 0x20 }
                switch next {
                case 0x61: // 'a'
                    if asciiLowerMatches(buf, at: i + 1, "above ")
                        || asciiLowerMatches(buf, at: i + 1, "at the ")
                        || asciiLowerMatches(buf, at: i + 1, "after ") { return i }
                case 0x62: // 'b'
                    if asciiLowerMatches(buf, at: i + 1, "below ")
                        || asciiLowerMatches(buf, at: i + 1, "beside ")
                        || asciiLowerMatches(buf, at: i + 1, "before ")
                        || asciiLowerMatches(buf, at: i + 1, "between ") { return i }
                case 0x69: // 'i'
                    if asciiLowerMatches(buf, at: i + 1, "in the ")
                        || asciiLowerMatches(buf, at: i + 1, "inside ") { return i }
                case 0x6C: // 'l'
                    if asciiLowerMatches(buf, at: i + 1, "left of ") { return i }
                case 0x6E: // 'n'
                    if asciiLowerMatches(buf, at: i + 1, "next to ")
                        || asciiLowerMatches(buf, at: i + 1, "near ") { return i }
                case 0x6F: // 'o'
                    if asciiLowerMatches(buf, at: i + 1, "on the ")
                        || asciiLowerMatches(buf, at: i + 1, "of the ") { return i }
                case 0x72: // 'r'
                    if asciiLowerMatches(buf, at: i + 1, "right of ") { return i }
                case 0x74: // 't'
                    if asciiLowerMatches(buf, at: i + 1, "to the ") { return i }
                case 0x75: // 'u'
                    if asciiLowerMatches(buf, at: i + 1, "under ") { return i }
                case 0x77: // 'w'
                    if asciiLowerMatches(buf, at: i + 1, "within ") { return i }
                default:
                    break
                }
            }
            i += 1
        }
        return nil
    }

    static func headSlice(of target: String) -> Substring {
        guard target.utf8.count >= 2 else { return target[...] }
        let cutOffset: Int? = target.utf8.withContiguousStorageIfAvailable { buf in
            findLandmarkOffset(in: buf)
        } ?? {
            let copy = Array(target.utf8)
            return copy.withUnsafeBufferPointer { findLandmarkOffset(in: $0) }
        }()
        guard let cutOffset else { return target[...] }
        let cutIndex = target.utf8.index(target.utf8.startIndex, offsetBy: cutOffset)
        return target[..<cutIndex]
    }

    /// The part of a description that names the control itself, before landmarks:
    /// "the multiply button below the divide button" → "the multiply button".
    public static func head(of target: String) -> String {
        let slice = headSlice(of: target)
        return slice.endIndex == target.endIndex ? target : String(slice)
    }

    private static func wordsFit(_ labelWords: [String], targetWords: [String], targetSet: Set<String>?,
                                 targetNegated: Bool) -> Bool {
        guard !labelWords.isEmpty, !targetWords.isEmpty else { return false }
        var labelNegated = false
        if let targetSet {
            for word in labelWords {
                if !targetSet.contains(word) { return false }
                if !labelNegated && isNegationWord(word) { labelNegated = true }
            }
        } else {
            for word in labelWords {
                if !targetWords.contains(word) { return false }
                if !labelNegated && isNegationWord(word) { labelNegated = true }
            }
        }
        return labelNegated == targetNegated
    }

    /// Whether every word of an element's label appears in the head of the target description, and the two agree on
    /// "not" (`negated`): "Send" is never "the Don't Send button".
    public static func label(_ label: String?, fits target: String) -> Bool {
        guard let label, !label.isEmpty else { return false }
        let labelWords = words(label[...])
        guard !labelWords.isEmpty else { return false }
        let targetWords = words(headSlice(of: target))
        guard !targetWords.isEmpty else { return false }
        let targetSet: Set<String>? = targetWords.count > 8 ? Set(targetWords) : nil
        return wordsFit(labelWords, targetWords: targetWords, targetSet: targetSet,
                        targetNegated: negated(targetWords))
    }

    @inline(__always)
    static func isNegationWord(_ word: String) -> Bool {
        word == "not" || word == "never" || word == "dont" || word == "t"
    }

    /// Whether words say "not": "Don't Save" ("don", "t"), "Not Now", "Never". A label and a description that differ in
    /// it name opposite controls.
    static func negated(_ words: some Sequence<String>) -> Bool {
        words.contains(where: isNegationWord)
    }

    static func hasNegationWord(in text: Substring) -> Bool {
        guard !text.isEmpty else { return false }
        var found = false
        let (asciiOK, _) = forEachASCIIWord(in: text, joinLetterHyphens: false) { word in
            if isNegationWord(word) {
                found = true
                return false
            }
            return true
        }
        if asciiOK { return found }
        return negated(words(text))
    }

    /// Points to hit-test inside a box when its centre lands between controls.
    public static func probes(in box: CGRect) -> [CGPoint] {
        let minX = box.minX, minY = box.minY, w = box.width, h = box.height
        let x0 = minX + w * 0.3, x1 = minX + w * 0.7
        let y0 = minY + h * 0.3, y1 = minY + h * 0.7
        return [
            CGPoint(x: x0, y: y0),
            CGPoint(x: x1, y: y0),
            CGPoint(x: x0, y: y1),
            CGPoint(x: x1, y: y1),
        ]
    }

    /// Jev's box can land one control off (a neighbouring key). When the snapped control's label doesn't fit the
    /// description but a nearby control's label does, the nearby one is meant: "the 2 key" never clicks "3".
    public static func labelCorrection(for hit: UIElement, target: String, box: CGRect,
                                       nearby candidates: [UIElement]) -> UIElement? {
        guard let hitLabel = hit.label, !hitLabel.isEmpty else { return nil }
        let hitWords = words(hitLabel[...])
        guard !hitWords.isEmpty else { return nil }

        let targetWords = words(headSlice(of: target))
        let targetSet: Set<String>? = targetWords.count > 8 ? Set(targetWords) : nil
        let targetNegated = negated(targetWords)
        guard !wordsFit(hitWords, targetWords: targetWords, targetSet: targetSet, targetNegated: targetNegated) else {
            return nil
        }
        guard !targetWords.isEmpty else { return nil }

        let radius = max(box.width, box.height, hit.frame.width, hit.frame.height) * 2.5
        let hitArea = max(hit.frame.width * hit.frame.height, 1)
        let boxMidX = box.midX
        let boxMidY = box.midY
        let hitID = hit.id
        let hitSnapshot = hit.snapshot
        let hitRole = hit.role

        var best: UIElement?
        var bestDistance = CGFloat.infinity
        for candidate in candidates {
            guard candidate.id != hitID || candidate.snapshot != hitSnapshot else { continue }
            // Only sibling controls: same role and a similar size, never the window or panel around them.
            guard candidate.role == hitRole else { continue }
            let ratio = candidate.frame.width * candidate.frame.height / hitArea
            guard ratio >= 0.25 && ratio <= 4 else { continue }
            let dist = hypot(candidate.frame.midX - boxMidX, candidate.frame.midY - boxMidY)
            guard dist <= radius else { continue }
            if best != nil && dist >= bestDistance { continue }
            guard let candLabel = candidate.label, !candLabel.isEmpty else { continue }
            if wordsFit(words(candLabel[...]), targetWords: targetWords, targetSet: targetSet,
                        targetNegated: targetNegated) {
                best = candidate
                bestDistance = dist
            }
        }
        return best
    }
}

extension CGRect {
    public var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Words that mark a control whose action can't be undone, read from the real control's label. `EstonianControls` has them
/// in Estonian.
public enum RiskWords {
    public static let words = ["send", "delete", "remove", "erase", "trash", "pay", "buy", "purchase", "order", "checkout",
                        "post", "publish", "tweet", "submit", "transfer", "confirm", "sign", "share", "reply all",
                        "unsubscribe", "empty", "format", "uninstall", "overwrite", "replace", "discard",
                        // Every app closes, and what isn't saved may go: a schedule can come up in the middle of work.
                        "restart", "reboot", "shut down", "log out"]

    /// The words of `words` for a control that sends what was written.
    static let sendWords = ["send", "post", "publish", "tweet", "submit"]

    /// Words in a `doneWhen` condition that describe a message, email, post or form having been sent.
    static let sentDoneWords = ["sent", "posted", "published", "tweeted", "submitted"]

    private static let singleRiskWordSet: Set<String> = Set(words.filter { !$0.contains(" ") })
    private static let riskWordPairs: Set<String> = Set(words.filter { $0.contains(" ") })
    /// The words that end one of the pairs, so an ordinary word costs one look and no string.
    private static let riskPairEnds: Set<String> = Set(riskWordPairs.compactMap { $0.split(separator: " ").last.map(String.init) })
    private static let sendWordSet: Set<String> = Set(sendWords)
    private static let sentDoneWordSet: Set<String> = Set(sentDoneWords)
    private static let letterScalars: CharacterSet = .letters

    /// Streams lowercased maximal letter runs, matching `lowercased().components(separatedBy: CharacterSet.letters.inverted)`
    /// without intermediate `[String]` allocations on the ASCII path. Returns `true` if `body` returns `true`.
    static func forEachLetterToken(in text: String, body: (String) -> Bool) -> Bool {
        let asciiResult: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            var orAll: UInt8 = 0
            for i in 0..<n { orAll |= buf[i] }
            guard (orAll & 0x80) == 0 else { return nil }

            var start = -1
            for i in 0..<n {
                if Grounding.isASCIILetter(buf[i]) {
                    if start < 0 { start = i }
                } else if start >= 0 {
                    let token = Grounding.makeLowerASCIIString(buf, start: start, end: i)
                    start = -1
                    if body(token) { return true }
                }
            }
            if start >= 0 {
                let token = Grounding.makeLowerASCIIString(buf, start: start, end: n)
                if body(token) { return true }
            }
            return false
        } ?? nil

        if let asciiResult { return asciiResult }

        let lower = text.lowercased()
        let scalars = lower.unicodeScalars
        var start: String.UnicodeScalarView.Index?
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            if letterScalars.contains(scalars[idx]) {
                if start == nil { start = idx }
            } else if let s = start {
                start = nil
                if body(String(scalars[s..<idx])) { return true }
            }
            scalars.formIndex(after: &idx)
        }
        if let s = start {
            if body(String(scalars[s..<scalars.endIndex])) { return true }
        }
        return false
    }

    public static func isRisky(_ label: String?) -> Bool {
        guard let label, !label.isEmpty else { return false }
        var prev = ""
        let isEnglish = forEachLetterToken(in: label) { token in
            if singleRiskWordSet.contains(token) { return true }
            if !prev.isEmpty && prev.hasSuffix("reply") && token.hasPrefix("all") { return true }
            if !prev.isEmpty && riskPairEnds.contains(token) && riskWordPairs.contains("\(prev) \(token)") { return true }
            prev = token
            return false
        }
        return isEnglish || !EstonianControls.acts(in: label).isEmpty
    }

    /// Whether `label` (a control's label, or a step's description of it) names a control that sends: "the Post button".
    public static func sends(_ label: String?) -> Bool {
        guard let label, !label.isEmpty else { return false }
        return forEachLetterToken(in: label) { sendWordSet.contains($0) } || EstonianControls.acts(in: label).contains(where: \.sends)
    }

    /// Whether `doneWhen` describes a send/post/publish/submit result ("the message is sent", never "not sent").
    public static func describesSendResult(_ doneWhen: String?) -> Bool {
        guard let doneWhen, !doneWhen.isEmpty else { return false }
        guard forEachLetterToken(in: doneWhen, body: { sentDoneWordSet.contains($0) }) else { return false }
        return !Grounding.hasNegationWord(in: doneWhen[...])
    }

    static func names(_ label: String?, anyOf words: [String]) -> Bool {
        guard let label, !label.isEmpty, !words.isEmpty else { return false }
        var hasPhrase = false
        for word in words where word.utf8.contains(0x20) {
            hasPhrase = true
            break
        }
        if !hasPhrase {
            return forEachLetterToken(in: label) { words.contains($0) }
        }
        var tokens: [String] = []
        tokens.reserveCapacity(4)
        let matchedSingle = forEachLetterToken(in: label) { token in
            for word in words where !word.utf8.contains(0x20) {
                if word == token { return true }
            }
            tokens.append(token)
            return false
        }
        if matchedSingle { return true }
        guard tokens.count >= 2 else { return false }
        let joined = tokens.joined(separator: " ")
        for word in words where word.utf8.contains(0x20) {
            if joined.contains(word) { return true }
        }
        return false
    }
}

/// Apps where a drag moves or deletes what it carries: files (Finder), the Dock's items, and mail. Such a drag goes
/// through the Guard whatever the plan says.
public enum DragRisk {
    static let movers: Set<String> = [SafetyRules.finder, "com.apple.dock"]

    /// Whether a drag with `app` in front, over what `owners` own (bundle IDs), may move items: Finder or the Dock
    /// among them, or a mail app by its name or its bundle ID's last part ("com.apple.mail", "com.microsoft.Outlook").
    public static func movesItems(app: AppInfo?, owners: [String?]) -> Bool {
        if let appBundleID = app?.bundleID, movers.contains(appBundleID) { return true }
        for owner in owners {
            if let id = owner, movers.contains(id) { return true }
        }
        if let name = app?.name, SendApps.containsAnyASCII(in: name[...], needles: SendApps.mail) {
            return true
        }
        if let appBundleID = app?.bundleID, matchesBundleLastSegment(appBundleID) {
            return true
        }
        for owner in owners {
            if let id = owner, matchesBundleLastSegment(id) { return true }
        }
        return false
    }

    private static func matchesBundleLastSegment(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        // Match `bundleID.split(separator: ".").last` without allocating `[Substring]`.
        var end = bundleID.endIndex
        while end > bundleID.startIndex {
            let prev = bundleID.index(before: end)
            if bundleID[prev] != "." { break }
            end = prev
        }
        guard end > bundleID.startIndex else { return false }
        var start = end
        while start > bundleID.startIndex {
            let prev = bundleID.index(before: start)
            if bundleID[prev] == "." { break }
            start = prev
        }
        return SendApps.containsAnyASCII(in: bundleID[start..<end], needles: SendApps.mail)
    }
}

/// Chat and mail apps, where Return (or a typed line break) sends. Matched within an app's name, or a window's title for
/// one in a browser ("general - Acme - Slack", "Inbox - Gmail", "Messaging | LinkedIn"; by a whole word in an app not
/// known as one, `names`). "chat" covers WeChat, Google Chat and the like.
public enum SendApps {
    public static let messaging = ["messages", "messenger", "messaging", "chat", "slack", "whatsapp", "telegram", "discord",
                                   "signal", "teams"]
    public static let mail = ["mail", "outlook", "spark", "mimestream", "superhuman", "gmail", "thunderbird"]

    private static let allMatchNeedles: [String] = messaging + mail
    private static let allAppWordSet: Set<String> = Set(messaging + mail)
    private static let alphanumericScalars: CharacterSet = .alphanumerics

    static func containsAnyASCII(in text: Substring, needles: [String]) -> Bool {
        guard !text.isEmpty else { return false }
        let asciiMatch: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            var orAll: UInt8 = 0
            for i in 0..<n { orAll |= buf[i] }
            guard (orAll & 0x80) == 0 else { return nil }

            for needle in needles {
                let matched = needle.utf8.withContiguousStorageIfAvailable { pat -> Bool in
                    let m = pat.count
                    guard m > 0, m <= n else { return false }
                    let first = pat[0]
                    let limit = n - m
                    var i = 0
                    while i <= limit {
                        var b = buf[i]
                        if b >= 0x41 && b <= 0x5A { b |= 0x20 }
                        if b == first {
                            var j = 1
                            while j < m {
                                var c = buf[i + j]
                                if c >= 0x41 && c <= 0x5A { c |= 0x20 }
                                if c != pat[j] { break }
                                j += 1
                            }
                            if j == m { return true }
                        }
                        i += 1
                    }
                    return false
                } ?? false
                if matched { return true }
            }
            return false
        } ?? nil

        if let asciiMatch { return asciiMatch }
        let lower = text.lowercased()
        return needles.contains(where: lower.contains)
    }

    public static func matches(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return containsAnyASCII(in: name[...], needles: allMatchNeedles)
    }

    /// Web browsers, by a whole word of their name ("Google Chrome", "Brave Browser", "Safari Technology Preview"):
    /// the apps whose window's title names the site in front.
    static let browsers: Set<String> = ["safari", "chrome", "chromium", "firefox", "edge", "brave", "arc", "opera",
                                        "vivaldi", "orion", "dia", "zen", "comet", "duckduckgo", "browser"]

    static func isBrowser(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        return containsLetterWord(in: name[...], matching: browsers)
    }

    private static func containsLetterWord(in text: Substring, matching set: Set<String>) -> Bool {
        let asciiMatch: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            var orAll: UInt8 = 0
            for i in 0..<n { orAll |= buf[i] }
            guard (orAll & 0x80) == 0 else { return nil }

            var start = -1
            for i in 0..<n {
                if Grounding.isASCIILetter(buf[i]) {
                    if start < 0 { start = i }
                } else if start >= 0 {
                    if set.contains(Grounding.makeLowerASCIIString(buf, start: start, end: i)) { return true }
                    start = -1
                }
            }
            if start >= 0 {
                if set.contains(Grounding.makeLowerASCIIString(buf, start: start, end: n)) { return true }
            }
            return false
        } ?? nil

        if let asciiMatch { return asciiMatch }

        let lower = text.lowercased()
        var start: String.Index?
        var idx = lower.startIndex
        while idx < lower.endIndex {
            if lower[idx].isLetter {
                if start == nil { start = idx }
            } else if let s = start {
                if set.contains(String(lower[s..<idx])) { return true }
                start = nil
            }
            lower.formIndex(after: &idx)
        }
        if let s = start, set.contains(String(lower[s..<lower.endIndex])) { return true }
        return false
    }

    /// `matches` by a whole word only, for a title that may name a document instead of a site: "general - Acme - Slack"
    /// in a browser not known by name, but not "email-parser.swift — Xcode". A document's file name never counts, even
    /// one that is such a word ("Messages.swift — Xcode", `isFileName`); a site's address does, whatever it ends in
    /// ("mail.mycompany.rs", "https://mail.example.com/index.html").
    static func names(_ title: String?) -> Bool {
        guard let title, !title.isEmpty else { return false }
        var idx = title.startIndex
        while idx < title.endIndex {
            while idx < title.endIndex && title[idx].isWhitespace {
                title.formIndex(after: &idx)
            }
            let chunkStart = idx
            while idx < title.endIndex && !title[idx].isWhitespace {
                title.formIndex(after: &idx)
            }
            if chunkStart < idx {
                let chunk = title[chunkStart..<idx]
                if !isFileName(chunk, lowercasingExtension: true)
                    && containsLetterWord(in: chunk, matching: allAppWordSet) {
                    return true
                }
            }
        }
        return false
    }

    /// Extensions of documents and source files that open in an editor named in the window's title. Only these make a
    /// dotted word a file's name: any other ending may be a site's ("mail.ru", "discord.gg", "mail.yahoo.co.jp"), and a
    /// site's name asks.
    static let fileExtensions: Set<String> = [
        "swift", "m", "h", "c", "cpp", "hpp", "java", "kt", "py", "rb", "go", "rs", "sh", "js", "jsx", "mjs", "ts", "tsx",
        "vue", "svelte", "php", "cs", "dart", "lua", "sql", "html", "htm", "css", "scss", "json", "yaml", "yml", "toml",
        "xml", "plist", "md", "txt", "rtf", "csv", "log", "ipynb", "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "pages", "numbers", "png", "jpg", "jpeg", "gif", "svg", "heic",
    ]

    @inline(__always)
    private static func isAlphanumericScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x80 {
            return (v >= 0x61 && v <= 0x7A) || (v >= 0x41 && v <= 0x5A) || (v >= 0x30 && v <= 0x39)
        }
        return alphanumericScalars.contains(scalar)
    }

    private static func trimNonAlphanumerics(_ slice: Substring) -> Substring {
        let scalars = slice.unicodeScalars
        var start = scalars.startIndex
        let end = scalars.endIndex
        while start < end && !isAlphanumericScalar(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        if start == end { return slice[start..<start] }
        var last = end
        while last > start {
            let prev = scalars.index(before: last)
            if isAlphanumericScalar(scalars[prev]) { break }
            last = prev
        }
        return Substring(scalars[start..<last])
    }

    /// Whether a word of a window's title is a file's name: a name, a dot and a known extension ("messages.swift",
    /// "mail.service.ts", `fileExtensions`), or a path to one ("~/code/app/mail/handler.py"), but not a site's address
    /// ("app.slack.com", "mail.ru") or a version ("4.2"). An address with a scheme or a port, or a path after a host
    /// ("https://mail.example.com/index.html", "mail.example.com/inbox.html"), is a site's, and so is a name of two or
    /// more dots ending in a country's code that is also an extension ("mail.mycompany.rs", `hostEndings`).
    static func isFileName(_ word: Substring) -> Bool {
        isFileName(word, lowercasingExtension: false)
    }

    private static func isFileName(_ word: Substring, lowercasingExtension: Bool) -> Bool {
        guard word.utf8.contains(0x2E) else { return false } // '.'
        let path = trimNonAlphanumerics(word)
        guard !path.isEmpty, !path.utf8.contains(0x3A) else { return false } // ':'

        let name: Substring
        if let firstSlash = path.firstIndex(of: "/") {
            guard !path[..<firstSlash].utf8.contains(0x2E) else { return false }
            let lastSlash = path.lastIndex(of: "/")!
            name = path[path.index(after: lastSlash)...]
        } else {
            name = path
        }

        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let extSlice = name[name.index(after: dot)...]
        let extCount = extSlice.utf8.count
        guard extCount >= 1 && (lowercasingExtension ? extCount <= 15 : extCount <= 7) else { return false }
        let ending = lowercasingExtension ? extSlice.lowercased() : String(extSlice)
        return fileExtensions.contains(ending) && (name.firstIndex(of: ".") == dot || !hostEndings.contains(ending))
    }

    /// Of `fileExtensions`, the countries' codes a site's address may end in (Moldova, Paraguay, Serbia, St Helena).
    static let hostEndings: Set<String> = ["md", "py", "rs", "sh"]
}
