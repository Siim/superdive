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

    /// An Accessibility element is the target when it contains the box centre and isn't much bigger than the box.
    /// Floors keep coarse boxes (Jev edges come in 0.01 steps) from rejecting ordinary buttons and wide text fields;
    /// panels and windows stay far above them.
    public static func accepts(_ element: UIElement, for box: CGRect, display: CGRect = .zero) -> Bool {
        guard element.frame.width > 0, element.frame.height > 0, element.frame.contains(box.center) else { return false }
        let limit = max(4 * box.width * box.height, 48 * 48, 0.015 * display.width * display.height)
        return element.frame.width * element.frame.height <= limit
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
        let slack = max(box.width, box.height, max(frame.displayFrame.width, frame.displayFrame.height) * 0.015)
        return box.insetBy(dx: -slack, dy: -slack).contains(refined)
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

    /// Lowercased words and symbols of a description or label: "the 2 key" → ["the", "2", "key"], "×" stays.
    static func words(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else {
                if !current.isEmpty { result.append(current); current = "" }
                if !character.isWhitespace, !character.isPunctuation || "+−-=%÷×/.".contains(character) {
                    result.append(String(character))
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// The part of a description that names the control itself, before landmarks:
    /// "the multiply button below the divide button" → "the multiply button".
    public static func head(of target: String) -> String {
        let lower = target.lowercased()
        let landmarks = [" below ", " above ", " under ", " next to ", " beside ", " left of ", " right of ", " near ",
                         " on the ", " in the ", " at the ", " of the ", " inside ", " within ", " to the ", " after ",
                         " before ", " between ", ", "]
        let cut = landmarks.compactMap { lower.range(of: $0)?.lowerBound }.min()
        return cut.map { String(target[..<$0]) } ?? target
    }

    /// Whether every word of an element's label appears in the head of the target description.
    public static func label(_ label: String?, fits target: String) -> Bool {
        let labelWords = words(label ?? "")
        guard !labelWords.isEmpty else { return false }
        return Set(labelWords).isSubset(of: Set(words(head(of: target))))
    }

    /// Points to hit-test inside a box when its centre lands between controls.
    public static func probes(in box: CGRect) -> [CGPoint] {
        [0.3, 0.7].flatMap { y in [0.3, 0.7].map { x in CGPoint(x: box.minX + box.width * x, y: box.minY + box.height * y) } }
    }

    /// Jev's box can land one control off (a neighbouring key). When the snapped control's label doesn't fit the
    /// description but a nearby control's label does, the nearby one is meant: "the 2 key" never clicks "3".
    public static func labelCorrection(for hit: UIElement, target: String, box: CGRect,
                                       nearby candidates: [UIElement]) -> UIElement? {
        guard let hitLabel = hit.label, !words(hitLabel).isEmpty, !label(hitLabel, fits: target) else { return nil }
        let radius = max(box.width, box.height, hit.frame.width, hit.frame.height) * 2.5
        let hitArea = max(hit.frame.width * hit.frame.height, 1)
        return candidates
            .filter { $0.id != hit.id || $0.snapshot != hit.snapshot }
            // Only sibling controls: same role and a similar size, never the window or panel around them.
            .filter { $0.role == hit.role && (0.25...4).contains($0.frame.width * $0.frame.height / hitArea) }
            .filter { label($0.label, fits: target) && hypot($0.frame.midX - box.midX, $0.frame.midY - box.midY) <= radius }
            .min { hypot($0.frame.midX - box.midX, $0.frame.midY - box.midY) < hypot($1.frame.midX - box.midX, $1.frame.midY - box.midY) }
    }
}

extension CGRect {
    public var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Words that mark a control whose action can't be undone, read from the real control's label.
public enum RiskWords {
    static let words = ["send", "delete", "remove", "erase", "trash", "pay", "buy", "purchase", "order", "checkout",
                        "post", "publish", "tweet", "submit", "transfer", "confirm", "sign", "share", "reply all",
                        "unsubscribe", "empty", "format", "uninstall", "overwrite", "replace", "discard"]

    public static func isRisky(_ label: String?) -> Bool {
        guard let label = label?.lowercased(), !label.isEmpty else { return false }
        let tokens = label.components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
        let joined = tokens.joined(separator: " ")
        return words.contains { word in word.contains(" ") ? joined.contains(word) : tokens.contains(word) }
    }
}
