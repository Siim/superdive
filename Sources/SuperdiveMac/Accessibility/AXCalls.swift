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
    static let help = "AXHelp"
    static let position = "AXPosition"
    static let size = "AXSize"
    static let enabled = "AXEnabled"
    static let parent = "AXParent"
    static let children = "AXChildren"
    static let visibleChildren = "AXVisibleChildren"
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
    static let selectedTextRange = "AXSelectedTextRange"
    static let numberOfCharacters = "AXNumberOfCharacters"
    static let main = "AXMain"
    static let menuItemMarkChar = "AXMenuItemMarkChar"
    static let menuItemCmdChar = "AXMenuItemCmdChar"
    static let menuItemCmdModifiers = "AXMenuItemCmdModifiers"

    /// Container roles whose full `AXChildren` may include thousands of off-screen rows; query `AXVisibleChildren`
    /// first and fall back to `AXChildren` when empty or unsupported.
    static let visibleChildrenRoles: Set<String> = [
        "AXTable", "AXOutline", "AXList", "AXScrollArea", "AXBrowser",
    ]

    /// The attributes read for every element Superdive reports, in one round trip.
    static let elementAttributes = [role, subrole, title, description, placeholder, position, size, enabled, help]
    /// `elementAttributes` plus the identifier, which names Apple menu extras ("com.apple.menuextra.wifi").
    static let labelledAttributes = elementAttributes + [identifier]

    static let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    // MARK: Pre-allocated CoreFoundation types & attribute constants

    /// Cached CoreFoundation type IDs (process-lifetime constants), avoiding repeated C runtime lookups in hot walks.
    static let axValueTypeID: CFTypeID = AXValueGetTypeID()
    static let axUIElementTypeID: CFTypeID = AXUIElementGetTypeID()
    static let cfNullTypeID: CFTypeID = CFNullGetTypeID()
    static let cfBooleanTypeID: CFTypeID = CFBooleanGetTypeID()
    static let cfNumberTypeID: CFTypeID = CFNumberGetTypeID()

    /// Pre-allocated immutable `CFString` wrapper, eliminating per-IPC `String -> CFString` bridging allocations.
    struct CFAttrName: @unchecked Sendable {
        // @unchecked: wraps an immutable CoreFoundation `CFString` allocated once.
        let raw: CFString

        init(_ name: String) {
            raw = AX.makeCFString(name)
        }
    }

    /// Pre-allocated immutable `CFArray` of `CFString` attribute names, eliminating per-IPC `[String] -> CFArray`
    /// bridging allocations during `AXUIElementCopyMultipleAttributeValues`.
    struct CFAttrList: @unchecked Sendable {
        // @unchecked: wraps an immutable `NSArray`/`CFArray` of immutable `CFString`s allocated once.
        let raw: CFArray
        let count: Int

        init(_ names: [String]) {
            let strings: [Any] = names.map { AX.makeCFString($0) }
            raw = NSArray(array: strings) as CFArray
            count = names.count
        }
    }

    private static func makeCFString(_ name: String) -> CFString {
        let created: CFString? = name.withCString { cstr in
            CFStringCreateWithCString(nil, cstr, CFStringBuiltInEncodings.UTF8.rawValue)
        }
        return created ?? (name as CFString)
    }

    // Hot single-attribute `CFString` constants.
    static let cfChildren = CFAttrName(children)
    static let cfVisibleChildren = CFAttrName(visibleChildren)
    static let cfParent = CFAttrName(parent)
    static let cfValue = CFAttrName(value)
    static let cfHelp = CFAttrName(help)
    static let cfMenuBar = CFAttrName(menuBar)
    static let cfExtrasMenuBar = CFAttrName(extrasMenuBar)
    static let cfFocusedApplication = CFAttrName(focusedApplication)
    static let cfFocusedWindow = CFAttrName(focusedWindow)
    static let cfMainWindow = CFAttrName(mainWindow)
    static let cfWindows = CFAttrName(windows)

    // Hot batched-attribute `CFArray` constants.
    static let cfElementAttributes = CFAttrList(elementAttributes)
    static let cfLabelledAttributes = CFAttrList(labelledAttributes)
    static let cfWindowLookupAttributes = CFAttrList([focusedWindow, mainWindow])
    static let cfMenuBarAndWindowAttributes = CFAttrList([menuBar, focusedWindow, mainWindow])
    static let cfRoleParentAttributes = CFAttrList([role, parent])
    static let cfRoleSubroleParentAttributes = CFAttrList([role, subrole, parent])
    static let cfRoleParentScrollBarAttributes = CFAttrList([role, parent, verticalScrollBar])
    static let cfPeekTextAttributes = CFAttrList([role, subrole, title, description, value])
    static let cfValueTitleAttributes = CFAttrList([value, title])
    static let cfFocusedWindowAndElementAttributes = CFAttrList([focusedWindow, focusedUIElement])

    /// Lock-free lookup table for known single-attribute names so `AX.attribute(_:_:)` avoids bridging.
    private static let cfAttributeNames: [String: CFAttrName] = {
        let names = [
            role, subrole, title, description, placeholder, help, position, size, enabled, parent, children,
            visibleChildren, value, selectedText, window, focusedUIElement, focusedApplication, focusedWindow,
            mainWindow, windows, frontmost, verticalScrollBar, press, cancel, identifier, menuBar, extrasMenuBar,
            minimized, closeButton, cancelButton, edited, document, focused, selected, selectedTextRange,
            numberOfCharacters, main, menuItemMarkChar, menuItemCmdChar, menuItemCmdModifiers, "AXTitleUIElement",
            "AXSelectedRows", "AXSelectedChildren",
        ]
        var table: [String: CFAttrName] = [:]
        table.reserveCapacity(names.count)
        for name in names {
            table[name] = CFAttrName(name)
        }
        return table
    }()

    /// Lock-free lookup table for common attribute bundles so `[String]` callers hit pre-allocated `CFArray`s.
    private static let cfAttributeLists: [[String]: CFAttrList] = {
        let common: [[String]] = [
            [role, subrole],
            [role, identifier],
            [role, position, size],
            [role, subrole, position, size],
            [role, subrole, focused],
            [position, size],
            [title, minimized],
            [menuItemCmdChar, menuItemCmdModifiers],
            [role, title, enabled, menuItemMarkChar, menuItemCmdChar, menuItemCmdModifiers],
            labelledAttributes + [window, parent],
            [role, subrole, title, description, placeholder, "AXTitleUIElement"],
        ]
        var table: [[String]: CFAttrList] = [
            elementAttributes: cfElementAttributes,
            labelledAttributes: cfLabelledAttributes,
            [focusedWindow, mainWindow]: cfWindowLookupAttributes,
            [menuBar, focusedWindow, mainWindow]: cfMenuBarAndWindowAttributes,
            [role, parent]: cfRoleParentAttributes,
            [role, subrole, parent]: cfRoleSubroleParentAttributes,
            [role, parent, verticalScrollBar]: cfRoleParentScrollBarAttributes,
            [role, subrole, title, description, value]: cfPeekTextAttributes,
            [value, title]: cfValueTitleAttributes,
            [focusedWindow, focusedUIElement]: cfFocusedWindowAndElementAttributes,
        ]
        table.reserveCapacity(table.count + common.count)
        for list in common {
            table[list] = CFAttrList(list)
        }
        return table
    }()

    static func isOwnProcess(_ element: AXUIElement) -> Bool {
        pid(element) == ownPID
    }

    /// Result of a batched AX read that also reports whether the IPC hit `.cannotComplete` (messaging timeout / hung app).
    struct RawValuesResult {
        let values: CFArray?
        let timedOut: Bool
    }

    /// Reads `attributes` in one IPC round trip, returning both the raw `CFArray` and whether the call timed out.
    static func copyRawValuesChecked(_ element: AXUIElement, _ attributes: CFAttrList) -> RawValuesResult {
        copyRawValuesChecked(element, attributes.raw, expectedCount: attributes.count)
    }

    static func copyRawValuesChecked(_ element: AXUIElement, _ attributes: CFArray, expectedCount: Int) -> RawValuesResult {
        guard expectedCount > 0, !isOwnProcess(element) else {
            return RawValuesResult(values: nil, timedOut: false)
        }
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element,
            attributes,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &raw
        )
        if error == .cannotComplete {
            return RawValuesResult(values: nil, timedOut: true)
        }
        guard error == .success, let cfResult = raw, CFArrayGetCount(cfResult) == expectedCount else {
            return RawValuesResult(values: nil, timedOut: false)
        }
        return RawValuesResult(values: cfResult, timedOut: false)
    }

    /// Reads `attributes` in one IPC round trip, returning the raw `CFArray` without bridging to Swift arrays.
    /// Individual unsupported attributes stay as `kAXValueAXErrorType` or `kCFNull` placeholders inside the `CFArray`.
    static func copyRawValues(_ element: AXUIElement, _ attributes: CFAttrList) -> CFArray? {
        copyRawValuesChecked(element, attributes).values
    }

    static func copyRawValues(_ element: AXUIElement, _ attributes: CFArray, expectedCount: Int) -> CFArray? {
        copyRawValuesChecked(element, attributes, expectedCount: expectedCount).values
    }

    /// Unpacks a raw `CFArray` from `AXUIElementCopyMultipleAttributeValues`, converting `kAXValueAXErrorType` and
    /// `kCFNull` placeholders to `nil` in a single allocation.
    static func unpackValues(_ raw: CFArray, count: Int) -> [AnyObject?] {
        var result: [AnyObject?] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(raw, i) else {
                result.append(nil)
                continue
            }
            let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            let typeID = CFGetTypeID(obj)
            if typeID == cfNullTypeID {
                result.append(nil)
            } else if typeID == axValueTypeID,
                      AXValueGetType(unsafeDowncast(obj, to: AXValue.self)) == .axError {
                result.append(nil)
            } else {
                result.append(obj)
            }
        }
        return result
    }

    /// Reads pre-allocated `attributes` in one IPC round trip. Missing or failed attributes come back nil.
    static func values(_ element: AXUIElement, _ attributes: CFAttrList) -> [AnyObject?] {
        guard let raw = copyRawValues(element, attributes) else {
            return Array(repeating: nil, count: attributes.count)
        }
        return unpackValues(raw, count: attributes.count)
    }

    /// Reads `attributes` in one IPC round trip. Missing or failed attributes come back nil.
    static func values(_ element: AXUIElement, _ attributes: [String]) -> [AnyObject?] {
        let count = attributes.count
        guard count > 0 else { return [] }
        guard !isOwnProcess(element) else { return Array(repeating: nil, count: count) }
        if count == 1 {
            return [attribute(element, attributes[0])]
        }
        if let cached = cfAttributeLists[attributes] {
            return values(element, cached)
        }
        let strings: [Any] = attributes.map { cfAttributeNames[$0]?.raw ?? ($0 as CFString) }
        let cfArray = NSArray(array: strings) as CFArray
        guard let raw = copyRawValues(element, cfArray, expectedCount: count) else {
            return Array(repeating: nil, count: count)
        }
        return unpackValues(raw, count: count)
    }

    static func attributeChecked(_ element: AXUIElement, _ name: CFAttrName) -> (value: AnyObject?, timedOut: Bool) {
        guard !isOwnProcess(element) else { return (nil, false) }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name.raw, &value)
        if error == .cannotComplete { return (nil, true) }
        guard error == .success, let value else { return (nil, false) }
        if CFGetTypeID(value) == cfNullTypeID { return (nil, false) }
        return (value, false)
    }

    static func attribute(_ element: AXUIElement, _ name: CFAttrName) -> AnyObject? {
        attributeChecked(element, name).value
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        guard !isOwnProcess(element) else { return nil }
        let cfName = cfAttributeNames[name]?.raw ?? (name as CFString)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, cfName, &value) == .success, let value else { return nil }
        if CFGetTypeID(value) == cfNullTypeID { return nil }
        return value
    }

    // MARK: Zero-array raw `CFArray` slot extractors

    static func rawString(_ raw: CFArray, at index: Int) -> String? {
        guard let ptr = CFArrayGetValueAtIndex(raw, index) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        let typeID = CFGetTypeID(obj)
        guard typeID != axValueTypeID, typeID != cfNullTypeID else { return nil }
        return obj as? String
    }

    static func rawBool(_ raw: CFArray, at index: Int) -> Bool? {
        guard let ptr = CFArrayGetValueAtIndex(raw, index) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        let typeID = CFGetTypeID(obj)
        guard typeID == cfBooleanTypeID || typeID == cfNumberTypeID else { return nil }
        return (obj as? NSNumber)?.boolValue
    }

    static func rawElement(_ raw: CFArray, at index: Int) -> AXUIElement? {
        guard let ptr = CFArrayGetValueAtIndex(raw, index) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(obj) == axUIElementTypeID else { return nil }
        return unsafeDowncast(obj, to: AXUIElement.self)
    }

    static func rawPoint(_ raw: CFArray, at index: Int) -> CGPoint? {
        guard let ptr = CFArrayGetValueAtIndex(raw, index) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(obj) == axValueTypeID else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(unsafeDowncast(obj, to: AXValue.self), .cgPoint, &point) ? point : nil
    }

    static func rawSize(_ raw: CFArray, at index: Int) -> CGSize? {
        guard let ptr = CFArrayGetValueAtIndex(raw, index) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(obj) == axValueTypeID else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(unsafeDowncast(obj, to: AXValue.self), .cgSize, &size) ? size : nil
    }

    static func rawFrame(_ raw: CFArray, originIndex: Int, extentIndex: Int) -> CGRect? {
        guard let extent = rawSize(raw, at: extentIndex),
              let origin = rawPoint(raw, at: originIndex) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    // MARK: Value conversions

    static func string(_ value: AnyObject?) -> String? {
        value as? String
    }

    static func bool(_ value: AnyObject?) -> Bool? {
        guard let value else { return nil }
        let typeID = CFGetTypeID(value)
        guard typeID == cfBooleanTypeID || typeID == cfNumberTypeID else { return nil }
        return (value as? NSNumber)?.boolValue
    }

    static func double(_ value: AnyObject?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    static func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == axUIElementTypeID else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    static func point(_ value: AnyObject?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == axValueTypeID else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &point) ? point : nil
    }

    static func size(_ value: AnyObject?) -> CGSize? {
        guard let value, CFGetTypeID(value) == axValueTypeID else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgSize, &size) ? size : nil
    }

    static func int(_ value: AnyObject?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    static func range(_ value: AnyObject?) -> CFRange? {
        guard let value, CFGetTypeID(value) == axValueTypeID else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) ? range : nil
    }

    static func makeRange(location: Int, length: Int) -> AXValue? {
        var range = CFRange(location: max(0, location), length: max(0, length))
        return AXValueCreate(.cfRange, &range)
    }

    static func frame(origin originValue: AnyObject?, extent extentValue: AnyObject?) -> CGRect? {
        guard let extent = size(extentValue), let origin = point(originValue) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    static func actionsChecked(_ element: AXUIElement) -> (actions: [String], timedOut: Bool) {
        guard !isOwnProcess(element) else { return ([], false) }
        var names: CFArray?
        let error = AXUIElementCopyActionNames(element, &names)
        if error == .cannotComplete { return ([], true) }
        guard error == .success, let cfArray = names else { return ([], false) }
        let count = CFArrayGetCount(cfArray)
        guard count > 0 else { return ([], false) }
        var result: [String] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
            if let name = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? String {
                result.append(name)
            }
        }
        return (result, false)
    }

    static func actions(_ element: AXUIElement) -> [String] {
        actionsChecked(element).actions
    }

    /// Reads only the first `AXUIElement` of an array-valued attribute (such as `AXWindows`) without copying the rest.
    static func firstElement(of element: AXUIElement, attribute: CFAttrName) -> AXUIElement? {
        guard !isOwnProcess(element) else { return nil }
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(element, attribute.raw, 0, 1, &raw) == .success,
              let cfArray = raw, CFArrayGetCount(cfArray) > 0,
              let ptr = CFArrayGetValueAtIndex(cfArray, 0) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(obj) == axUIElementTypeID else { return nil }
        return unsafeDowncast(obj, to: AXUIElement.self)
    }

    /// Streams up to `limit` direct children directly from `AXUIElementCopyAttributeValues` batches without allocating
    /// intermediate `[AnyObject]` or `[AXUIElement]` arrays. Returning `false` from `body` stops iteration immediately.
    @discardableResult
    static func forEachChild(
        _ element: AXUIElement,
        attribute: CFAttrName = cfChildren,
        limit: Int,
        body: (AXUIElement) -> Bool
    ) -> (yielded: Int, timedOut: Bool) {
        guard limit > 0, !isOwnProcess(element) else { return (0, false) }
        var yielded = 0
        var index = 0
        while yielded < limit {
            let batch = min(100, limit - yielded)
            var raw: CFArray?
            let error = AXUIElementCopyAttributeValues(element, attribute.raw, index, batch, &raw)
            if error == .cannotComplete {
                return (yielded, true)
            }
            guard error == .success, let cfArray = raw else { break }
            let count = CFArrayGetCount(cfArray)
            guard count > 0 else { break }
            for i in 0..<count {
                guard let ptr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
                let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
                if CFGetTypeID(obj) == axUIElementTypeID {
                    yielded += 1
                    if !body(unsafeDowncast(obj, to: AXUIElement.self)) {
                        return (yielded, false)
                    }
                    if yielded >= limit { return (yielded, false) }
                }
            }
            if count < batch { break }
            index += count
        }
        return (yielded, false)
    }

    /// Streams children of `element`, preferring `AXVisibleChildren` for list/table/scroll containers so off-screen
    /// rows don't starve sibling panes, falling back to `AXChildren` when `AXVisibleChildren` is empty or unsupported.
    @discardableResult
    static func forEachChild(
        of element: AXUIElement,
        role: String,
        limit: Int,
        body: (AXUIElement) -> Bool
    ) -> (yielded: Int, timedOut: Bool) {
        if visibleChildrenRoles.contains(role) {
            let visible = forEachChild(element, attribute: cfVisibleChildren, limit: limit, body: body)
            if visible.timedOut || visible.yielded > 0 {
                return visible
            }
        }
        return forEachChild(element, attribute: cfChildren, limit: limit, body: body)
    }

    /// Up to `limit` children, fetched in batches of 100 so huge tables and lists are never copied whole.
    static func children(_ element: AXUIElement, attribute: CFAttrName = cfChildren, limit: Int) -> [AXUIElement] {
        guard limit > 0, !isOwnProcess(element) else { return [] }
        var result: [AXUIElement] = []
        var index = 0
        while result.count < limit {
            let batch = min(100, limit - result.count)
            var raw: CFArray?
            guard AXUIElementCopyAttributeValues(element, attribute.raw, index, batch, &raw) == .success,
                  let cfArray = raw else { break }
            let count = CFArrayGetCount(cfArray)
            guard count > 0 else { break }
            result.reserveCapacity(result.count + count)
            for i in 0..<count {
                guard let ptr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
                let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
                if CFGetTypeID(obj) == axUIElementTypeID {
                    result.append(unsafeDowncast(obj, to: AXUIElement.self))
                }
            }
            if count < batch { break }
            index += count
        }
        return result
    }

    static func pid(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid > 0 ? pid : nil
    }

    /// The union of every active display's bounds, in global points (y down).
    static func screensBounds() -> CGRect {
        var stackDisplays = (
            CGDirectDisplayID(0), CGDirectDisplayID(0), CGDirectDisplayID(0), CGDirectDisplayID(0),
            CGDirectDisplayID(0), CGDirectDisplayID(0), CGDirectDisplayID(0), CGDirectDisplayID(0)
        )
        var count: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &stackDisplays) { ptr in
            ptr.withMemoryRebound(to: CGDirectDisplayID.self, capacity: 8) { buf in
                CGGetActiveDisplayList(8, buf, &count)
            }
        }
        if status == .success, count > 0, count < 8 {
            return withUnsafePointer(to: &stackDisplays) { ptr in
                ptr.withMemoryRebound(to: CGDirectDisplayID.self, capacity: 8) { buf in
                    var bounds = CGDisplayBounds(buf[0])
                    for i in 1..<Int(count) {
                        bounds = bounds.union(CGDisplayBounds(buf[i]))
                    }
                    return bounds
                }
            }
        }
        var total: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &total) == .success, total > 0 else { return CGDisplayBounds(CGMainDisplayID()) }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(total))
        guard CGGetActiveDisplayList(total, &displays, &total) == .success else { return CGDisplayBounds(CGMainDisplayID()) }
        var bounds = CGRect.null
        for i in 0..<Int(total) {
            bounds = bounds.union(CGDisplayBounds(displays[i]))
        }
        return bounds
    }
}

/// One element's batch-read attributes.
struct AXNodeInfo: Sendable {
    var role: String
    var subrole: String?
    var title: String?
    var description: String?
    var placeholder: String?
    var help: String?
    var frame: CGRect?
    var enabled: Bool

    init(role: String, subrole: String?, title: String?, description: String?, placeholder: String?,
         help: String? = nil, frame: CGRect?, enabled: Bool) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.placeholder = placeholder
        self.help = help
        self.frame = frame
        self.enabled = enabled
    }

    init(_ element: AXUIElement) {
        guard let raw = AX.copyRawValues(element, AX.cfElementAttributes) else {
            self.init(role: "AXUnknown", subrole: nil, title: nil, description: nil, placeholder: nil, help: nil,
                      frame: nil, enabled: true)
            return
        }
        self.init(rawValues: raw)
    }

    /// Decodes directly from a raw `CFArray` returned by `AXUIElementCopyMultipleAttributeValues` in
    /// `AX.elementAttributes` order without allocating an intermediate `[AnyObject?]`.
    init(rawValues raw: CFArray) {
        precondition(CFArrayGetCount(raw) >= AX.elementAttributes.count)
        role = AX.rawString(raw, at: 0) ?? "AXUnknown"
        subrole = AX.rawString(raw, at: 1)
        title = AX.rawString(raw, at: 2)
        description = AX.rawString(raw, at: 3)
        placeholder = AX.rawString(raw, at: 4)
        frame = AX.rawFrame(raw, originIndex: 5, extentIndex: 6)
        enabled = AX.rawBool(raw, at: 7) ?? true
        help = AX.rawString(raw, at: 8)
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
        help = AX.string(values[8])
    }

    var isSecure: Bool { AXRules.isSecure(role: role, subrole: subrole) }

    var label: String? { AXRules.label(title: title, description: description, placeholder: placeholder, help: help) }
}
