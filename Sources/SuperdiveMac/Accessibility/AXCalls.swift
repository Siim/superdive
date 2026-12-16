import ApplicationServices
import CoreGraphics
import Foundation

/// Thin wrappers over the AX C API. Call only from `AXAccessibility`'s serial queue.
enum AX {
    static let role = "AXRole"
    static let subrole = "AXSubrole"
    static let title = "AXTitle"
    static let description = "AXDescription"
    static let placeholder = "AXPlaceholderValue"
    static let position = "AXPosition"
    static let size = "AXSize"
    static let enabled = "AXEnabled"
    static let parent = "AXParent"
    static let children = "AXChildren"
    static let value = "AXValue"
    static let selectedText = "AXSelectedText"
    static let window = "AXWindow"
    static let focusedUIElement = "AXFocusedUIElement"
    static let focusedApplication = "AXFocusedApplication"
    static let focusedWindow = "AXFocusedWindow"
    static let mainWindow = "AXMainWindow"
    static let windows = "AXWindows"
    static let frontmost = "AXFrontmost"
    static let verticalScrollBar = "AXVerticalScrollBar"
    static let press = "AXPress"
    static let cancel = "AXCancel"
    static let identifier = "AXIdentifier"
    static let menuBar = "AXMenuBar"
    static let extrasMenuBar = "AXExtrasMenuBar"
    static let minimized = "AXMinimized"
    static let closeButton = "AXCloseButton"
    static let cancelButton = "AXCancelButton"
    static let edited = "AXEdited"
    static let document = "AXDocument"
    static let focused = "AXFocused"
    static let selected = "AXSelected"
    static let selectedText = "AXSelectedText"
    static let selectedTextRange = "AXSelectedTextRange"
    static let numberOfCharacters = "AXNumberOfCharacters"
    static let main = "AXMain"
    static let menuItemMarkChar = "AXMenuItemMarkChar"
    static let menuItemCmdChar = "AXMenuItemCmdChar"
    static let menuItemCmdModifiers = "AXMenuItemCmdModifiers"

    /// The attributes read for every element Superdive reports, in one round trip.
    static let elementAttributes = [role, subrole, title, description, placeholder, position, size, enabled]
    /// `elementAttributes` plus the identifier, which names Apple menu extras ("com.apple.menuextra.wifi").
    static let labelledAttributes = elementAttributes + [identifier]

    static let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    static func isOwnProcess(_ element: AXUIElement) -> Bool {
        pid(element) == ownPID
    }

    /// Reads `attributes` in one IPC round trip. Missing or failed attributes come back nil.
    static func values(_ element: AXUIElement, _ attributes: [String]) -> [AnyObject?] {
        guard !isOwnProcess(element) else { return Array(repeating: nil, count: attributes.count) }
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        guard error == .success, let array = raw as? [AnyObject], array.count == attributes.count else {
            return Array(repeating: nil, count: attributes.count)
        }
        return array.map { value in
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(unsafeDowncast(value, to: AXValue.self)) == .axError {
                return nil
            }
            return value
        }
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        guard !isOwnProcess(element) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func string(_ value: AnyObject?) -> String? {
        value as? String
    }

    static func bool(_ value: AnyObject?) -> Bool? {
        (value as? NSNumber)?.boolValue
    }

    static func double(_ value: AnyObject?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    static func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    static func point(_ value: AnyObject?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &point) ? point : nil
    }

    static func size(_ value: AnyObject?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgSize, &size) ? size : nil
    }

    static func int(_ value: AnyObject?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    static func range(_ value: AnyObject?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) ? range : nil
    }

    static func makeRange(location: Int, length: Int) -> AXValue? {
        var range = CFRange(location: max(0, location), length: max(0, length))
        return AXValueCreate(.cfRange, &range)
    }

    static func frame(origin originValue: AnyObject?, extent extentValue: AnyObject?) -> CGRect? {
        guard let origin = point(originValue), let extent = size(extentValue) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    static func actions(_ element: AXUIElement) -> [String] {
        guard !isOwnProcess(element) else { return [] }
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    /// Up to `limit` children, fetched in batches of 100 so huge tables and lists are never copied whole.
    static func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        guard !isOwnProcess(element) else { return [] }
        var result: [AXUIElement] = []
        var index = 0
        while result.count < limit {
            let batch = min(100, limit - result.count)
            var raw: CFArray?
            guard AXUIElementCopyAttributeValues(element, children as CFString, index, batch, &raw) == .success,
                  let array = raw as? [AnyObject], !array.isEmpty else { break }
            result.append(contentsOf: array.compactMap { Self.element($0) })
            if array.count < batch { break }
            index += array.count
        }
        return result
    }

    static func pid(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid > 0 ? pid : nil
    }

    /// The union of every active display's bounds, in global points (y down).
    static func screensBounds() -> CGRect {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return CGDisplayBounds(CGMainDisplayID()) }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return CGDisplayBounds(CGMainDisplayID()) }
        return displays.prefix(Int(count)).map(CGDisplayBounds).reduce(CGRect.null) { $0.union($1) }
    }
}

/// One element's batch-read attributes.
struct AXNodeInfo {
    var role: String
    var subrole: String?
    var title: String?
    var description: String?
    var placeholder: String?
    var frame: CGRect?
    var enabled: Bool

    init(_ element: AXUIElement) {
        self.init(values: AX.values(element, AX.elementAttributes))
    }

    /// From values read in `AX.elementAttributes` order (extra trailing values are ignored).
    init(values: [AnyObject?]) {
        precondition(values.count >= AX.elementAttributes.count)
        role = AX.string(values[0]) ?? "AXUnknown"
        subrole = AX.string(values[1])
        title = AX.string(values[2])
        description = AX.string(values[3])
        placeholder = AX.string(values[4])
        frame = AX.frame(origin: values[5], extent: values[6])
        enabled = AX.bool(values[7]) ?? true
    }

    var isSecure: Bool { AXRules.isSecure(role: role, subrole: subrole) }

    var label: String? { AXRules.label(title: title, description: description, placeholder: placeholder) }
}
