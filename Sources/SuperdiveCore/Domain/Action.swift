import CoreGraphics
import Foundation

public enum MouseButton: String, Sendable, Equatable {
    case left, right
}

/// One thing the hands do. Points are global CoreGraphics points (y down).
public enum Action: Sendable, Equatable {
    case click(at: CGPoint, button: MouseButton, count: Int)
    /// AXPress on a snapshot element. Where AX can't press it (gone from the registry, or the press failed), a click at
    /// its centre instead, unless `clickIfFails` is false: a re-fire after a click, which a click would only repeat.
    case press(UIElement, clickIfFails: Bool = true)
    /// Clicks into a field first when `into` is set, then types.
    case type(String, into: CGPoint?)
    case keys(KeyChord)
    /// `pages`: how far up or down (`ScrollAmount`); nil is the usual bit.
    case scroll(ScrollDirection, at: CGPoint?, pages: Double? = nil)
    case openApp(String)
    /// The left button goes down at the first point, moves through the rest held, and comes up at the last.
    case drag([CGPoint])
    /// Moves the pointer to a global point without clicking (e.g. mid-sentence pre-positioning).
    case move(to: CGPoint)
}
