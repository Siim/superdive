import CoreGraphics
import Foundation

public enum MouseButton: String, Sendable, Equatable {
    case left, right
}

/// One thing the hands do. Points are global CoreGraphics points (y down).
public enum Action: Sendable, Equatable {
    case click(at: CGPoint, button: MouseButton, count: Int)
    /// AXPress on a snapshot element.
    case press(UIElement)
    /// Clicks into a field first when `into` is set, then types.
    case type(String, into: CGPoint?)
    case keys(KeyChord)
    case scroll(ScrollDirection, at: CGPoint?)
    case openApp(String)
}
