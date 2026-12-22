import CoreGraphics
import Foundation

/// Where a window goes. The names are the ones a spec uses.
public enum WindowPlace: String, Sendable, Equatable, CaseIterable {
    case left, right, top, bottom
    case topLeft = "top-left", topRight = "top-right", bottomLeft = "bottom-left", bottomRight = "bottom-right"
    case leftThird = "left-third", middleThird = "middle-third", rightThird = "right-third"
    case leftTwoThirds = "left-two-thirds", rightTwoThirds = "right-two-thirds"
    /// All of the screen but the menu bar and the Dock. Never macOS's full screen.
    case full
    /// In the middle, as big as it is.
    case center
    case otherScreen = "other-screen"

    /// The part of the screen it fills, as fractions from the left and from the top. Nil where the window keeps its size.
    var part: (x: ClosedRange<Double>, y: ClosedRange<Double>)? {
        let third = 1.0 / 3
        return switch self {
        case .left: (0...0.5, 0...1)
        case .right: (0.5...1, 0...1)
        case .top: (0...1, 0...0.5)
        case .bottom: (0...1, 0.5...1)
        case .topLeft: (0...0.5, 0...0.5)
        case .topRight: (0.5...1, 0...0.5)
        case .bottomLeft: (0...0.5, 0.5...1)
        case .bottomRight: (0.5...1, 0.5...1)
        case .leftThird: (0...third, 0...1)
        case .middleThird: (third...(2 * third), 0...1)
        case .rightThird: ((2 * third)...1, 0...1)
        case .leftTwoThirds: (0...(2 * third), 0...1)
        case .rightTwoThirds: (third...1, 0...1)
        case .full: (0...1, 0...1)
        case .center, .otherScreen: nil
        }
    }
}

/// The frames windows get, from the screens as they are. Pure: global points, y down, as Accessibility has them.
public enum WindowLayout {
    public struct Screen: Sendable, Equatable {
        public var frame: CGRect
        /// Without the menu bar and the Dock, wherever the Dock is.
        public var visible: CGRect

        public init(frame: CGRect, visible: CGRect) {
            self.frame = frame
            self.visible = visible
        }
    }

    /// A frame this close to the one asked for is that frame.
    public static let tolerance: CGFloat = 2

    /// Where a window that is at `window` goes for `place`, on the screen `index` (nil: the one it is on). Nil when there
    /// is no such screen: no other one for `otherScreen`.
    public static func frame(for place: WindowPlace, of window: CGRect, on index: Int? = nil, in screens: [Screen]) -> CGRect? {
        guard let own = screen(of: window, in: screens) else { return nil }
        let index = index ?? own
        guard screens.indices.contains(index) else { return nil }
        if let part = place.part { return fill(part, of: screens[index].visible) }
        if place == .center { return centred(window.size, in: screens[index].visible) }
        guard let other = screen(after: own, in: screens) else { return nil }
        let from = screens[own].visible, to = screens[other].visible
        // One that fills a half or a quarter here fills the same one there.
        if let part = WindowPlace.allCases.lazy.compactMap(\.part).first(where: { same(fill($0, of: from), window) }) {
            return fill(part, of: to)
        }
        // Any other keeps its size, and its place between the edges.
        let size = CGSize(width: min(window.width, to.width), height: min(window.height, to.height))
        return CGRect(x: slide(window.minX, window.width, from.minX, from.width, size.width, to.minX, to.width),
                      y: slide(window.minY, window.height, from.minY, from.height, size.height, to.minY, to.height),
                      width: size.width, height: size.height)
    }

    /// The screen most of `window` is on, or the nearest one when it is on none.
    public static func screen(of window: CGRect, in screens: [Screen]) -> Int? {
        func shared(_ screen: Screen) -> CGFloat {
            let common = screen.frame.intersection(window)
            return common.isNull ? 0 : common.width * common.height
        }
        if let best = screens.indices.max(by: { shared(screens[$0]) < shared(screens[$1]) }), shared(screens[best]) > 0 { return best }
        func distance(_ screen: Screen) -> CGFloat {
            hypot(screen.frame.midX - window.midX, screen.frame.midY - window.midY)
        }
        return screens.indices.min { distance(screens[$0]) < distance(screens[$1]) }
    }

    /// `frame` moved and shrunk no more than it takes to be inside the visible part of its screen, as when a window that
    /// didn't get as small as asked would hang over the edge, or its display is gone.
    public static func inside(_ frame: CGRect, of screens: [Screen]) -> CGRect {
        guard let index = screen(of: frame, in: screens) else { return frame }
        let visible = screens[index].visible
        let size = CGSize(width: min(frame.width, visible.width), height: min(frame.height, visible.height))
        return CGRect(x: min(max(frame.minX, visible.minX), visible.maxX - size.width),
                      y: min(max(frame.minY, visible.minY), visible.maxY - size.height), width: size.width, height: size.height)
    }

    /// How a window came out, for what the user is told.
    public enum Fit: Sendable, Equatable {
        case placed
        /// The app's smallest size is bigger than the place.
        case tooBig
        /// It is where it was: the app doesn't let it be moved.
        case stayed
        /// Somewhere else, or a size the app chose.
        case off
    }

    /// The most an app that sizes its window in steps (Terminal's lines and columns) falls short of the size asked for.
    static let step: CGFloat = 40

    public static func fit(_ got: CGRect, wanted: CGRect, before: CGRect) -> Fit {
        if same(got, wanted) { return .placed }
        if same(got, before) { return .stayed }
        if got.width > wanted.width + tolerance || got.height > wanted.height + tolerance { return .tooBig }
        let near = abs(got.minX - wanted.minX) <= step && abs(got.minY - wanted.minY) <= step
            && wanted.width - got.width <= step && wanted.height - got.height <= step
        return near ? .placed : .off
    }

    public static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// AppKit's rectangle (y up from the bottom of the first screen, `primaryHeight` high) in global points, y down.
    public static func flipped(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    // MARK: Pieces

    /// The edges are rounded, not the sizes, so two halves meet without a gap or an overlap.
    private static func fill(_ part: (x: ClosedRange<Double>, y: ClosedRange<Double>), of area: CGRect) -> CGRect {
        func edge(_ start: CGFloat, _ length: CGFloat, _ fraction: Double) -> CGFloat { (start + length * fraction).rounded() }
        let left = edge(area.minX, area.width, part.x.lowerBound), right = edge(area.minX, area.width, part.x.upperBound)
        let top = edge(area.minY, area.height, part.y.lowerBound), bottom = edge(area.minY, area.height, part.y.upperBound)
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private static func centred(_ size: CGSize, in area: CGRect) -> CGRect {
        let width = min(size.width, area.width), height = min(size.height, area.height)
        return CGRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(), width: width, height: height)
    }

    /// Screens go from left to right, then from top to bottom, and round again.
    private static func screen(after index: Int, in screens: [Screen]) -> Int? {
        guard screens.count > 1 else { return nil }
        let order = screens.indices.sorted {
            (screens[$0].frame.minX, screens[$0].frame.minY) < (screens[$1].frame.minX, screens[$1].frame.minY)
        }
        return order.firstIndex(of: index).map { order[($0 + 1) % order.count] }
    }

    /// Where a window's edge goes on the other screen: as far between that screen's edges as it was between its own.
    private static func slide(_ start: CGFloat, _ length: CGFloat, _ from: CGFloat, _ room: CGFloat,
                              _ newLength: CGFloat, _ to: CGFloat, _ newRoom: CGFloat) -> CGFloat {
        let free = room - length
        let share = free > 1 ? min(max((start - from) / free, 0), 1) : 0.5
        return (to + share * (newRoom - newLength)).rounded()
    }
}
