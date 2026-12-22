import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Accessibility reads for grounding, on one serial queue with short messaging timeouts.
///
/// Every AX call runs on `queue` (never the Swift cooperative pool, because AX IPC blocks), except `labelled`'s
/// menu-bar extras reads, which fan out over GCD threads, one app per thread. Every app element gets
/// a messaging timeout of `messagingTimeout` instead of the 6 s default, so a hung app costs at most ~0.1 s per call.
/// Walks are bounded by node count, depth and a deadline; nothing ever crawls a whole tree.
///
/// Elements handed out are remembered in a small registry keyed by `(snapshot, id)` that keeps the last 64 snapshots
/// (a hit test is one snapshot, a walk another), so `CGEventHands` can AXPress them later. Frames are global CoreGraphics points, y down.
public final class AXAccessibility: Accessibility, @unchecked Sendable {
    // @unchecked: all mutable state below is confined to `queue`.

    public static let shared = AXAccessibility()

    /// Chromium-based browsers, which build their AX tree only after `AXEnhancedUserInterface` is set.
    public static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
        "com.brave.Browser", "com.brave.Browser.beta", "com.vivaldi.Vivaldi", "company.thebrowser.Browser",
        "com.operasoftware.Opera", "ai.perplexity.comet", "company.thebrowser.dia",
    ]

    /// The apps the user hides from Superdive. Nothing of theirs is read: not their focused element and window
    /// (`focusedAppElement`), not what is under a point (`elementAtPosition`), not their status items (`readExtras`).
    let hidden: HiddenApps
    public let messagingTimeout: Float
    /// Wall-clock budget for `summary` and `lookalikes` walks.
    public let walkDeadline: Duration

    let queue = DispatchQueue(label: "com.superdive.accessibility", qos: .userInteractive)
    private let systemWide: AXUIElement
    private var registry: ElementRegistry<AXUIElement>
    private var snapshotCounter: UInt64 = 0
    private var preparedPIDs: Set<pid_t> = []
    /// Bundle IDs of the apps that own reported elements, by pid, with when each was looked up (`ownerBundleID`).
    /// Guarded by a `Mutex` so `windowOwner(at:)` can run off `queue` without waiting behind AX walks.
    private let owners = Mutex<[pid_t: (bundleID: String?, at: ContinuousClock.Instant)]>([:])
    /// Per-PID short backoff after consecutive `.cannotComplete` AX timeouts so hung apps fail fast.
    let circuitBreaker = Mutex(TimeoutCircuitBreaker())
    /// Which apps own menu-bar extras, shared with the background discovery in `AXLabelled.swift`.
    let extrasOwners = ExtrasOwnerCache()

    /// Process-wide caches keyed by immutable bundle path so `prepare` and `owningAppBundleID` never repeat
    /// filesystem/Info.plist walks on the serial AX queue.
    private static let preparationCache = Mutex<[String: [String]]>([:])
    private static let outerBundleIDCache = Mutex<[String: String?]>([:])

    static let hitTestDeadline: Duration = .milliseconds(50)
    static let pointerElementDeadline: Duration = .milliseconds(40)
    static let scrollPaneDeadline: Duration = .milliseconds(50)
    static let overlayWindowLayer = Int(CGWindowLevelForKey(.screenSaverWindow))

    /// Per-PID short backoff circuit breaker (1.5 s after 2 consecutive `.cannotComplete` timeouts).
    struct TimeoutCircuitBreaker: Sendable {
        static let defaultBackoff: Duration = .milliseconds(1500)
        static let defaultThreshold = 2

        let backoff: Duration
        let threshold: Int
        private var openUntil: [pid_t: ContinuousClock.Instant] = [:]

        init(backoff: Duration = Self.defaultBackoff, threshold: Int = Self.defaultThreshold) {
            self.backoff = backoff
            self.threshold = max(1, threshold)
        }

        func isOpen(for pid: pid_t, now: ContinuousClock.Instant = .now) -> Bool {
            guard let until = openUntil[pid] else { return false }
            return now < until
        }

        mutating func trip(pid: pid_t, now: ContinuousClock.Instant = .now) {
            if openUntil.count >= 64 {
                openUntil = openUntil.filter { $0.value > now }
            }
            openUntil[pid] = now + backoff
        }

        mutating func clear(pid: pid_t) {
            openUntil.removeValue(forKey: pid)
        }
    }

    func isCircuitOpen(for pid: pid_t) -> Bool {
        circuitBreaker.withLock { $0.isOpen(for: pid) }
    }

    func isCircuitOpen(for element: AXUIElement) -> Bool {
        AX.pid(element).map(isCircuitOpen(for:)) ?? false
    }

    func tripCircuit(for pid: pid_t) {
        guard pid > 0, pid != AX.ownPID else { return }
        circuitBreaker.withLock { $0.trip(pid: pid) }
    }

    func tripCircuit(for element: AXUIElement) {
        if let pid = AX.pid(element) {
            tripCircuit(for: pid)
        }
    }

    enum HitTestTarget: Equatable {
        case systemWide
        case application(pid_t)
        case skip
    }

    public init(messagingTimeout: Float = 0.12, registrySnapshots: Int = 64, walkDeadline: Duration = .milliseconds(80),
                hidden: HiddenApps = .shared) {
        self.hidden = hidden
        self.messagingTimeout = messagingTimeout
        self.walkDeadline = walkDeadline
        registry = ElementRegistry(capacity: registrySnapshots)
        systemWide = AXUIElementCreateSystemWide()
        // On the system-wide element this sets the default for every element this process messages.
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
    }

    // MARK: Accessibility

    public func frontmostApp() async -> AppInfo? {
        await onQueue { self.frontmostAppOnQueue() }
    }

    public func actionableElement(at point: CGPoint) async -> UIElement? {
        await onQueue { self.hitTest(point) }
    }

    public func lookalikes(of element: UIElement) async -> [UIElement] {
        await onQueue { self.findLookalikes(of: element) }
    }

    public func focusedElement() async -> UIElement? {
        await onQueue {
            guard let focused = self.focusedAXElement() else { return nil }
            let info = AXNodeInfo(focused)
            if info.isSecure { return nil }
            let snapshot = self.newSnapshot()
            return self.makeElement(focused, info: info, snapshot: snapshot, id: 0, inWebArea: self.isInWebArea(focused))
        }
    }

    public func focusedValue() async -> String? {
        await onQueue {
            guard let focused = self.focusedAXElement() else { return nil }
            let values = AX.values(focused, [AX.role, AX.subrole])
            guard !AXRules.isSecure(role: AX.string(values[0]), subrole: AX.string(values[1])) else { return nil }
            return AX.string(AX.attribute(focused, AX.value))
        }
    }

    /// `focusedElement` leaves password fields out, so it can't tell one from no focus at all: this can.
    ///
    /// The one read in a hidden app: the user dictates into it themselves, and what this says (a password field or not,
    /// the character before the caret, a terminal or not) only decides here, on this Mac, how their words are put in.
    public func dictationTarget() async -> DictationTarget? {
        await onQueue {
            guard let focused = self.focusedAXElement(forDictation: true), !AX.isOwnProcess(focused) else {
                // Some terminals tell Accessibility nothing of what is in them.
                guard Self.isTerminal(owner: self.keyboardPID().flatMap { self.ownerBundleID(pid: $0) }, label: nil) else { return nil }
                return DictationTarget(isSecure: false, caret: .unknown, isTerminal: true)
            }
            guard Self.isSecure(focused) != true else { return DictationTarget(isSecure: true, caret: .unknown) }
            let isTerminal = Self.isTerminal(owner: self.ownerBundleID(of: focused),
                                             label: self.label(focused, info: AXNodeInfo(focused)))
            guard let text = AX.string(AX.attribute(focused, AX.value)),
                  let selection = AX.range(AX.attribute(focused, AX.selectedTextRange)) else {
                return DictationTarget(isSecure: false, caret: .unknown, isTerminal: isTerminal)
            }
            return DictationTarget(isSecure: false, caret: DictationTarget.caret(in: text, at: selection.location),
                                   place: Self.place(in: focused, at: selection.location), isTerminal: isTerminal)
        }
    }

    static func isTerminal(owner: String?, label: @autoclosure () -> String?) -> Bool {
        owner.map(DictatingField.terminals.contains) == true || SafetyRules.isEditorTerminal(label: label(), owner: owner)
    }

    /// In a hidden app too, as `dictationTarget`: it says only which app and field, not what is in them.
    public func dictationSpot() async -> DictationSpot? {
        await onQueue {
            let secureInput = IsSecureEventInputEnabled()
            guard let pid = self.keyboardPID() else { return nil }
            // The field may be another process's than the keyboard's app: Safari's pages have their own.
            guard pid != AX.ownPID, let focused = self.focusedAXElement(forDictation: true) else {
                return DictationSpot(pid: pid, isSecure: secureInput)
            }
            let selection = AX.range(AX.attribute(focused, AX.selectedTextRange))
            let isTerminal = Self.isTerminal(owner: self.ownerBundleID(of: focused),
                                             label: self.label(focused, info: AXNodeInfo(focused)))
            return DictationSpot(pid: pid, field: CFHash(focused), caret: selection?.location, selects: (selection?.length ?? 0) > 0,
                                 isSecure: secureInput || Self.isSecure(focused) == true, isTerminal: isTerminal)
        }
    }

    /// On `queue`: the process keys go to, Superdive itself while its text field has the keyboard.
    private func keyboardPID() -> pid_t? {
        AX.element(AX.attribute(systemWide, AX.cfFocusedApplication)).flatMap { AX.pid($0) }
            ?? frontPID
    }

    private var frontPID: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    // MARK: Dictated text

    /// The focused field's text and selection, for telling whether something dictated still stands there.
    private struct FocusedText {
        let element: AXUIElement
        let value: String
        let selection: CFRange
        let caret: DictationPlace
    }

    /// On `queue`. Fails with why the text can't be told.
    private func focusedText() -> Result<FocusedText, DictationRefusal> {
        guard !IsSecureEventInputEnabled() else { return .failure(.secure) }
        guard let focused = focusedAXElement(), let secure = Self.isSecure(focused) else { return .failure(.unreadable) }
        guard !secure else { return .failure(.secure) }
        guard let value = AX.string(AX.attribute(focused, AX.value)),
              let selection = AX.range(AX.attribute(focused, AX.selectedTextRange)),
              let caret = Self.place(in: focused, at: selection.location) else { return .failure(.unreadable) }
        return .success(FocusedText(element: focused, value: value, selection: selection, caret: caret))
    }

    private enum DictationRefusal: Error {
        case unreadable, secure

        var standing: DictationStanding { self == .secure ? .secure : .unreadable }
    }

    private static func place(in element: AXUIElement, at location: Int) -> DictationPlace? {
        AX.pid(element).map { DictationPlace(pid: $0, field: CFHash(element), location: location) }
    }

    public func dictatedStanding(of piece: DictatedPiece) async -> DictationStanding {
        guard piece.place != nil else { return isSecureInputActive() ? .secure : .unreadable }
        return await onQueue {
            switch self.focusedText() {
            case .failure(let why): why.standing
            case .success(let text):
                text.selection.length == 0 && piece.stands(in: text.value, caret: text.caret) ? .stands : .changed
            }
        }
    }

    public func selectDictated(_ piece: DictatedPiece) async -> DictationStanding {
        guard let start = piece.place, let end = piece.end, end.location > start.location else { return .unreadable }
        let asked = await onQueue { () -> DictationStanding in
            switch self.focusedText() {
            case .failure(let why): return why.standing
            case .success(let text):
                guard text.selection.length == 0, piece.stands(in: text.value, caret: text.caret) else { return .changed }
                return Self.select(start.location..<end.location, in: text.element) ? .stands : .unreadable
            }
        }
        guard asked == .stands else { return asked }
        // Browsers take a selection a moment later, and some editors say yes and don't: it counts once it reads back.
        for _ in 0..<20 {
            if await onQueue({ self.isSelected(piece) }) { return .stands }
            try? await Task.sleep(for: .milliseconds(15))
        }
        await deselectDictated(piece)
        return .unreadable
    }

    public func deselectDictated(_ piece: DictatedPiece) async {
        await onQueue {
            guard let end = piece.end, let text = try? self.focusedText().get(), Self.selection(of: text, is: piece) else { return }
            _ = Self.select(end.location..<end.location, in: text.element)
        }
    }

    /// On `queue`: exactly `piece` is selected, by its place and by the selected text itself.
    private func isSelected(_ piece: DictatedPiece) -> Bool {
        guard let text = try? focusedText().get(), Self.selection(of: text, is: piece),
              let selected = AX.string(AX.attribute(text.element, AX.selectedText)) else { return false }
        return DictatedPiece.same(selected, piece.text)
    }

    private static func selection(of text: FocusedText, is piece: DictatedPiece) -> Bool {
        text.caret == piece.place && text.selection.length == piece.text.utf16.count
    }

    private static func select(_ range: Range<Int>, in element: AXUIElement) -> Bool {
        guard let value = AX.makeRange(location: range.lowerBound, length: range.count) else { return false }
        return AXUIElementSetAttributeValue(element, AX.selectedTextRange as CFString, value) == .success
    }

    /// How many items the focused list, outline, table or icon view has selected (Finder's files), nil when unknown. The
    /// focus may be a row or cell inside the view, so its parent is asked too.
    public func selectedItemCount() async -> Int? {
        await onQueue {
            guard var element = self.focusedAXElement() else { return nil }
            for _ in 0..<2 {
                for name in ["AXSelectedRows", "AXSelectedChildren"] {
                    if let items = AX.attribute(element, name) as? [AnyObject] { return items.count }
                }
                guard let parent = AX.element(AX.attribute(element, AX.parent)) else { return nil }
                element = parent
            }
            return nil
        }
    }

    public func recipientFieldValue() async -> String? {
        guard let pid = await frontmostApp()?.pid else { return nil }
        return await RecipientField.readAsync(pid: pid).recipient
    }

    public func focusedWindowTitle() async -> String? {
        await onQueue { self.focusedWindow().flatMap { AX.string(AX.attribute($0, AX.title)) } }
    }

    public func focusedWindowFrame() async -> CGRect? {
        await onQueue {
            guard let frame = self.focusedWindow().flatMap({ AXNodeInfo($0).frame }) else { return nil }
            let visible = frame.intersection(AX.screensBounds())
            return visible.isNull || visible.isEmpty ? nil : visible
        }
    }

    public func pointerLocation() async -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    public func elementUnderPointer(at point: CGPoint) async -> UIElement? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return await onQueue { self.pointerElement(at: point) }
    }

    public func selectedText() async -> String? {
        guard !isSecureInputActive() else { return nil }
        return await onQueue { self.focusedSelectedText() }
    }

    public func summary(limit: Int) async -> [UIElement] {
        guard limit > 0 else { return [] }
        return await onQueue { self.walkFocusedWindow(limit: limit) }
    }

    /// Also a hidden app's: it is what the Pilot and Hands ask `HiddenApps` about before they act there.
    public func windowOwner(at point: CGPoint) async -> String? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) else {
            return nil
        }
        return Self.windowOwnerPID(at: point, inCFWindows: windows, excluding: AX.ownPID).flatMap { self.ownerBundleID(pid: $0) }
    }

    public func ownersOnTop() async -> [String] {
        let server = LiveWindowServer(hidden: hidden)
        guard let front = server.frontmostPID() else { return [] }
        return WindowsOnTop.pids(in: server.onScreenWindows(), front: front, own: AX.ownPID)
            .compactMap { ownerBundleID(pid: $0) }
    }

    public func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    // MARK: For Hands

    public enum PressResult: Sendable, Equatable {
        case pressed
        /// The app didn't answer within the messaging timeout. AXPress often blocks until a modal it opened closes,
        /// so the press most likely happened: don't click again.
        case timedOut
        /// The element is no longer in the registry (evicted, or from an unknown snapshot).
        case unknownElement
        case failed(Int32)
    }

    /// AXPress on a registry element.
    public func press(_ element: UIElement) async -> PressResult {
        await onQueue {
            guard let live = self.registry.value(snapshot: element.snapshot, id: element.id),
                  !AX.isOwnProcess(live) else { return .unknownElement }
            switch AXUIElementPerformAction(live, AX.press as CFString) {
            case .success: return .pressed
            case .cannotComplete: return .timedOut
            case let error: return .failed(error.rawValue)
            }
        }
    }

    /// True when the focused element is a password field, or when nothing readable has focus while some app holds
    /// secure event input. Typing is refused in both cases.
    public func focusIsSecure() async -> Bool {
        await onQueue {
            guard let focused = self.focusedAXElement() else { return IsSecureEventInputEnabled() }
            let values = AX.values(focused, [AX.role, AX.subrole])
            return AXRules.isSecure(role: AX.string(values[0]), subrole: AX.string(values[1]))
        }
    }

    /// The vertical scroll position (0 top … 1 bottom) of the scroll area under `point`, or nil.
    /// Skips the upward `focusIsInside` walk used by `scrollPane(at:)`.
    public func verticalScrollPositionOnly(at point: CGPoint) async -> Double? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return await onQueue {
            let deadline = ContinuousClock.now + Self.scrollPaneDeadline
            return self.findScrollArea(at: point, deadline: deadline)?.position
        }
    }

    /// The vertical scroll position (0 top … 1 bottom) of the scroll area under `point`, or nil.
    public func verticalScrollPosition(at point: CGPoint) async -> Double? {
        await verticalScrollPositionOnly(at: point)
    }

    /// The scroll area under `point`, or nil when there is none: its position, and whether the keyboard focus is in it.
    public func scrollPane(at point: CGPoint) async -> ScrollPane? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return await onQueue {
            let deadline = ContinuousClock.now + Self.scrollPaneDeadline
            guard let found = self.findScrollArea(at: point, deadline: deadline) else { return nil }
            let height = AX.frame(origin: AX.attribute(found.area, AX.position), extent: AX.attribute(found.area, AX.size))?.height
            return ScrollPane(position: found.position, holdsFocus: self.focusIsInside(found.area, deadline: deadline), height: height)
        }
    }

    private func findScrollArea(at point: CGPoint,
                                deadline: ContinuousClock.Instant) -> (area: AXUIElement, position: Double?)? {
        guard ContinuousClock.now < deadline, var current = elementAtPosition(point) else { return nil }
        if isCircuitOpen(for: current) { return nil }
        var consecutiveTimeouts = 0
        for _ in 0..<20 {
            guard ContinuousClock.now < deadline else { return nil }
            let read = AX.copyRawValuesChecked(current, AX.cfRoleParentScrollBarAttributes)
            if read.timedOut {
                consecutiveTimeouts += 1
                if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                    tripCircuit(for: current)
                    return nil
                }
                return nil
            }
            consecutiveTimeouts = 0
            guard let raw = read.values else { return nil }
            let role = AX.rawString(raw, at: 0)
            if role == "AXScrollArea" {
                let position: Double?
                if ContinuousClock.now < deadline, let bar = AX.rawElement(raw, at: 2) {
                    let val = AX.attributeChecked(bar, AX.cfValue)
                    position = val.timedOut ? nil : AX.double(val.value)
                } else {
                    position = nil
                }
                return (current, position)
            }
            if let role, AXRules.boundaryRoles.contains(role) { return nil }
            guard let parent = AX.rawElement(raw, at: 1) else { return nil }
            current = parent
        }
        return nil
    }

    /// Whether the keyboard focus is `area` or inside it. On `queue`.
    private func focusIsInside(_ area: AXUIElement, deadline: ContinuousClock.Instant) -> Bool {
        guard ContinuousClock.now < deadline else { return false }
        var current = focusedAXElement()
        for _ in 0..<40 {
            guard ContinuousClock.now < deadline, let element = current else { return false }
            if CFEqual(element, area) { return true }
            let read = AX.attributeChecked(element, AX.cfParent)
            if read.timedOut { return false }
            current = AX.element(read.value)
        }
        return false
    }

    /// Where a scroll that names no point goes (`CGEventHands`): under the pointer while it is over a window of the app
    /// in front, otherwise in the middle of that app's frontmost window on screen. Nil when it has none: a scroll is never
    /// aimed over another app's window.
    public func unaimedScrollPoint() async -> CGPoint? {
        let me = ProcessInfo.processInfo.processIdentifier
        let pointer = CGEvent(source: nil)?.location
        return await onQueue {
            guard let front = self.frontmostAppOnQueue()?.pid, let pointer else { return nil }
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            return Self.unaimedScrollPoint(pointer: pointer, front: front, windows: windows, screens: AX.screensBounds(),
                                           excluding: me)
        }
    }

    /// `unaimedScrollPoint` over `windows` (front to back, as `CGWindowListCopyWindowInfo` lists them), for the app with
    /// pid `front`, on `screens`.
    static func unaimedScrollPoint(pointer: CGPoint, front: pid_t, windows: [[String: Any]], screens: CGRect,
                                   excluding excluded: pid_t) -> CGPoint? {
        if windowOwnerPID(at: pointer, in: windows, excluding: excluded) == front { return pointer }
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == front,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 == 0 else { continue }
            if let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 { continue }
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            let visible = frame.intersection(screens)
            guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
            return CGPoint(x: visible.midX, y: visible.midY)
        }
        return nil
    }

    /// Brings `pid` to the front through Accessibility. Works when a background process can't activate apps itself.
    @discardableResult
    public func raise(pid: pid_t) async -> Bool {
        await onQueue {
            guard pid > 0, pid != AX.ownPID else { return false }
            let app = self.appElement(pid)
            return AXUIElementSetAttributeValue(app, AX.frontmost as CFString, kCFBooleanTrue) == .success
        }
    }

    // MARK: Queue

    func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    func newSnapshot() -> UInt64 {
        snapshotCounter += 1
        return snapshotCounter
    }

    private func appElement(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return app
    }

    /// Turns on the AX tree of Chromium, Electron and CEF apps, once per pid. Returns true the first time.
    @discardableResult
    private func prepare(_ pid: pid_t) -> Bool {
        guard pid > 0, pid != AX.ownPID, !preparedPIDs.contains(pid) else { return false }
        preparedPIDs.insert(pid)
        if preparedPIDs.count > 256 { preparedPIDs = [pid] }
        guard let running = NSRunningApplication(processIdentifier: pid) else { return false }
        let attributes = Self.preparationAttributes(bundleID: running.bundleIdentifier, bundleURL: running.bundleURL)
        guard !attributes.isEmpty else { return false }
        let app = appElement(pid)
        for attribute in attributes {
            AXUIElementSetAttributeValue(app, attribute as CFString, kCFBooleanTrue)
        }
        return true
    }

    /// AX attributes to set to `true` on first contact so Chromium, Electron and CEF apps build their AX tree.
    /// Cached by immutable bundle path so filesystem probes never repeat on the serial AX queue.
    static func preparationAttributes(bundleID: String?, bundleURL: URL?) -> [String] {
        guard let bundleURL else {
            if AppClassifier.isKnownElectron(bundleID) { return ["AXManualAccessibility", "AXEnhancedUserInterface"] }
            if let bundleID, chromiumBundleIDs.contains(bundleID) {
                return ["AXEnhancedUserInterface"]
            }
            return []
        }
        let cacheKey = "\(bundleURL.standardizedFileURL.path)\0\(bundleID ?? "")"
        if let cached = preparationCache.withLock({ $0[cacheKey] }) {
            return cached
        }
        let result: [String]
        if AppClassifier.isKnownElectron(bundleID) || isElectron(bundleURL: bundleURL) {
            result = ["AXManualAccessibility", "AXEnhancedUserInterface"]
        } else if let bundleID, chromiumBundleIDs.contains(bundleID) {
            result = ["AXEnhancedUserInterface"]
        } else if AppClassifier.shipsChromium(bundleURL) {
            result = ["AXEnhancedUserInterface"]
        } else if let outer = outermostApp(containing: bundleURL),
                  outer.standardizedFileURL.path != bundleURL.standardizedFileURL.path,
                  AppClassifier.shipsChromium(outer) {
            result = ["AXEnhancedUserInterface"]
        } else {
            result = []
        }
        preparationCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll() }
            cache[cacheKey] = result
        }
        return result
    }

    static func isElectron(bundleURL: URL) -> Bool {
        let manager = FileManager.default
        let direct = bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        if manager.fileExists(atPath: direct.path) { return true }
        if let outer = outermostApp(containing: bundleURL),
           outer.standardizedFileURL.path != bundleURL.standardizedFileURL.path {
            let outerFramework = outer.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            if manager.fileExists(atPath: outerFramework.path) { return true }
        }
        return false
    }

    /// The app the keyboard is in, for reading it. Nil for a hidden one, but `forDictation`.
    func focusedAppElement(forDictation: Bool = false) -> AXUIElement? {
        if let app = AX.element(AX.attribute(systemWide, AX.cfFocusedApplication)), let pid = AX.pid(app),
           pid != AX.ownPID {
            if isCircuitOpen(for: pid) || (!forDictation && hidden.hides(pid: pid)) { return nil }
            prepare(pid)
            AXUIElementSetMessagingTimeout(app, messagingTimeout)
            return app
        }
        // When Superdive's non-activating HUD panel holds key focus (`KeepFocusMode.automatic`),
        // `AXFocusedApplication` is Superdive while `NSWorkspace.shared.frontmostApplication` remains the
        // target app. Fall through to the frontmost app (still returning nil if Superdive itself is frontmost).
        guard let pid = frontPID, pid != AX.ownPID else { return nil }
        if isCircuitOpen(for: pid) || (!forDictation && hidden.hides(pid: pid)) { return nil }
        prepare(pid)
        return appElement(pid)
    }

    /// The focused element, asked of the focused app (never Superdive): the system-wide focused element would be
    /// Superdive's own when its panel took the keyboard meanwhile, read off the main thread.
    private func focusedAXElement(forDictation: Bool = false) -> AXUIElement? {
        guard let app = focusedAppElement(forDictation: forDictation),
              let focused = AX.element(AX.attribute(app, AX.focusedUIElement)),
              !AX.isOwnProcess(focused) else { return nil }
        return focused
    }

    private func frontmostAppOnQueue() -> AppInfo? {
        var pid: pid_t?
        if let app = AX.element(AX.attribute(systemWide, AX.focusedApplication)),
           let focused = AX.pid(app), focused != AX.ownPID {
            pid = focused
        }
        let running = pid.flatMap { NSRunningApplication(processIdentifier: $0) } ?? NSWorkspace.shared.frontmostApplication
        guard let running else { return nil }
        if hidden.hides(pid: running.processIdentifier) { return .hiddenApp(pid: running.processIdentifier) }
        let name = running.localizedName ?? running.bundleURL?.deletingPathExtension().lastPathComponent ?? "App"
        return AppInfo(name: name, bundleID: running.bundleIdentifier, pid: running.processIdentifier,
                       ownerBundleID: ownerBundleID(pid: running.processIdentifier))
    }

    // MARK: Elements

    /// Every element handed out is made here, so every one carries its owner (`ownerBundleID(of:)`, no message to the
    /// app): the Pilot's sensitive-app gate reads it.
    func makeElement(_ element: AXUIElement, info: AXNodeInfo, snapshot: UInt64, id: Int, inWebArea: Bool,
                     actions: [String]? = nil, label: String?? = nil) -> UIElement {
        registry.insert(element, snapshot: snapshot, id: id)
        return UIElement(id: id, snapshot: snapshot, role: info.role, subrole: info.subrole,
                         label: label ?? self.label(element, info: info), frame: info.frame ?? .zero,
                         actions: actions ?? AX.actions(element), isEnabled: info.enabled, isSecure: info.isSecure,
                         inWebArea: inWebArea, ownerBundleID: ownerBundleID(of: element))
    }

    /// How long a pid's bundle ID is trusted: pids get reused, though rarely this soon.
    static let ownerLifetime: Duration = .seconds(60)

    /// The bundle ID of the app that owns `element`, or nil (a process without a bundle). A helper app shipped inside
    /// another (Passwords' menu-bar extra, a login item) counts as the app containing it (`owningAppBundleID`). Cheap
    /// enough for every element a lookup reports: `AXUIElementGetPid` reads the pid from the reference without
    /// messaging the app, and `NSRunningApplication` is asked once per pid (per `ownerLifetime`).
    func ownerBundleID(of element: AXUIElement) -> String? {
        AX.pid(element).flatMap { ownerBundleID(pid: $0) }
    }

    /// The bundle ID of the app process `pid` belongs to (`ownerBundleID(of:)`), cached per pid behind a `Mutex`.
    func ownerBundleID(pid: pid_t) -> String? {
        let now = ContinuousClock.now
        if let known = owners.withLock({ state -> String?? in
            guard let entry = state[pid], now - entry.at < Self.ownerLifetime else { return nil }
            return .some(entry.bundleID)
        }) {
            return known
        }
        let running = NSRunningApplication(processIdentifier: pid)
        let bundleID = Self.owningAppBundleID(bundleURL: running?.bundleURL, bundleID: running?.bundleIdentifier)
        owners.withLock { state in
            if state.count >= 256 { state.removeAll() }
            state[pid] = (bundleID, now)
        }
        return bundleID
    }

    /// The bundle ID of the app a process belongs to: its own (`bundleID`), or for a helper app inside another one, the
    /// outermost app's. Passwords' menu-bar extra,
    /// `Passwords.app/Contents/Library/LoginItems/PasswordsMenuBarExtra.app` ("com.apple.Passwords.MenuBarExtra"), is
    /// Passwords ("com.apple.Passwords"), so the gate for an app covers the status items and panels its helpers show.
    /// Cached by immutable outer `.app` path so Info.plist reads never repeat.
    static func owningAppBundleID(bundleURL: URL?, bundleID: String?) -> String? {
        guard let bundleURL, let outer = outermostApp(containing: bundleURL) else { return bundleID }
        let outerPath = outer.standardizedFileURL.path
        guard outerPath != bundleURL.standardizedFileURL.path else { return bundleID }
        if let cached = outerBundleIDCache.withLock({ $0[outerPath] }) {
            return cached ?? bundleID
        }
        let outerID = Bundle(url: outer)?.bundleIdentifier
        outerBundleIDCache.withLock { cache in
            if cache.count >= 256 { cache.removeAll() }
            cache[outerPath] = outerID
        }
        return outerID ?? bundleID
    }

    private static let cfDictionaryTypeID: CFTypeID = CFDictionaryGetTypeID()

    private static func cfInt32(_ dict: CFDictionary, key: CFString) -> Int32? {
        guard let ptr = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(obj) == AX.cfNumberTypeID else { return nil }
        return (obj as? NSNumber)?.int32Value
    }

    private static func cfDouble(_ dict: CFDictionary, key: CFString) -> Double? {
        guard let ptr = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(obj) == AX.cfNumberTypeID else { return nil }
        return (obj as? NSNumber)?.doubleValue
    }

    private static func cfString(_ dict: CFDictionary, key: CFString) -> String? {
        guard let ptr = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? String
    }

    /// Direct-CF counterpart to `windowOwnerPID(at:in:excluding:)`, avoiding Swift `[[String: Any]]` bridging of
    /// every window entry returned by `CGWindowListCopyWindowInfo`.
    static func windowOwnerPID(at point: CGPoint, inCFWindows windows: CFArray, excluding excluded: pid_t) -> pid_t? {
        let dockLevel = CGWindowLevelForKey(.dockWindow)
        let count = CFArrayGetCount(windows)
        for i in 0..<count {
            guard let rawDict = CFArrayGetValueAtIndex(windows, i) else { continue }
            let dictObj = Unmanaged<AnyObject>.fromOpaque(rawDict).takeUnretainedValue()
            guard CFGetTypeID(dictObj) == cfDictionaryTypeID else { continue }
            let dict = unsafeDowncast(dictObj, to: CFDictionary.self)
            guard let pid = cfInt32(dict, key: kCGWindowOwnerPID), pid > 0, pid != excluded else { continue }
            if let layer = cfInt32(dict, key: kCGWindowLayer), layer == dockLevel,
               cfString(dict, key: kCGWindowOwnerName) == "Dock" {
                continue
            }
            if let alpha = cfDouble(dict, key: kCGWindowAlpha), alpha <= 0 { continue }
            guard let boundsPtr = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCGWindowBounds).toOpaque()) else {
                continue
            }
            let boundsObj = Unmanaged<AnyObject>.fromOpaque(boundsPtr).takeUnretainedValue()
            guard CFGetTypeID(boundsObj) == cfDictionaryTypeID,
                  let frame = CGRect(dictionaryRepresentation: unsafeDowncast(boundsObj, to: CFDictionary.self)),
                  frame.contains(point) else { continue }
            return pid
        }
        return nil
    }

    /// Of `windows` (`CGWindowListCopyWindowInfo` entries, front to back), the owner pid of the first one that
    /// contains `point` and can take a click there: not fully transparent, not `excluded`'s (Superdive's own
    /// overlays, which let clicks through), and not the Dock's (`isDockOverlay`).
    static func windowOwnerPID(at point: CGPoint, in windows: [[String: Any]], excluding excluded: pid_t) -> pid_t? {
        for window in windows {
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber).map({ pid_t($0.int32Value) }),
                  pid > 0, pid != excluded, !isDockOverlay(window) else { continue }
            if let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 { continue }
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point) else { continue }
            return pid
        }
        return nil
    }

    /// The Dock's window: one window over the whole screen at the Dock's level, with its icons drawn inside it (live,
    /// macOS 27: the first window at every point). Clicks pass through it everywhere but on an icon, so it never counts
    /// as on top; else every drag counted as moving the Dock's items and asked first. A click on an icon is still the
    /// Dock's: the Accessibility hit-test there finds its AXDockItem, which the Dock owns.
    static func isDockOverlay(_ window: [String: Any]) -> Bool {
        (window[kCGWindowOwnerName as String] as? String) == "Dock"
            && (window[kCGWindowLayer as String] as? NSNumber)?.int32Value == CGWindowLevelForKey(.dockWindow)
    }

    /// The outermost `.app` folder on `url`'s path (`url` itself for a top-level app), or nil when none is.
    static func outermostApp(containing url: URL) -> URL? {
        var components: [String] = []
        for component in url.standardizedFileURL.pathComponents {
            components.append(component)
            if component.lowercased().hasSuffix(".app") {
                return URL(fileURLWithPath: NSString.path(withComponents: components), isDirectory: true)
            }
        }
        return nil
    }

    /// The element's label; static text, which keeps its words in AXValue, falls back to that.
    func label(_ element: AXUIElement, info: AXNodeInfo) -> String? {
        if let label = info.label { return label }
        guard info.role == "AXStaticText", !info.isSecure else { return nil }
        return AXRules.label(title: AX.string(AX.attribute(element, AX.value)), description: nil, placeholder: nil)
    }

    private func isInWebArea(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let node = current else { return false }
            let values = AX.values(node, [AX.role, AX.parent])
            guard let role = AX.string(values[0]) else { return false }
            if role == "AXWebArea" { return true }
            if AXRules.boundaryRoles.contains(role) { return false }
            current = AX.element(values[1])
        }
        return false
    }

    /// Selects `.systemWide`, a specific window's `.application(pid)`, or `.skip` so `systemWide` hit-testing never
    /// reaches Superdive's own AppKit/SwiftUI views off the main thread. Under Superdive's window, the app whose window is
    /// next takes the hit-test, never the pointer's window or the system's screen-sized layers over the normal windows
    /// (the Dock's, Notification Center's), which are see-through and take no clicks there (`VisibleArea.isOccluder`).
    static func hitTestTarget(at point: CGPoint, in windows: [[String: Any]], ownPID: pid_t,
                              screens: [CGRect]) -> HitTestTarget {
        var candidate: HitTestTarget?
        var ownsVisibleWindowAtPoint = false
        for window in windows {
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber).map({ pid_t($0.int32Value) }),
                  pid > 0 else { continue }
            if let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 { continue }
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point) else { continue }
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if pid != ownPID, layer > 0,
               layer >= VisibleArea.cursorLayer || screens.contains(where: { frame.insetBy(dx: -1, dy: -1).contains($0) }) {
                continue
            }
            if pid == ownPID {
                // Transparent click-through overlay panels live at `.screenSaver` layer and refuse AX hit-testing.
                if layer >= overlayWindowLayer { continue }
                ownsVisibleWindowAtPoint = true
                if candidate == nil, layer <= 0 { candidate = .skip }
                continue
            }
            if candidate == nil { candidate = .application(pid) }
        }
        guard ownsVisibleWindowAtPoint else { return .systemWide }
        return candidate ?? .skip
    }

    /// The active displays' bounds, in the window list's coordinates.
    static func screens() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map(CGDisplayBounds)
    }

    /// Whether `element` is a hidden app's.
    func isHidden(_ element: AXUIElement) -> Bool {
        guard hidden.isActive, let pid = AX.pid(element) else { return false }
        return hidden.hides(pid: pid)
    }

    /// The processes keys go to: the app in front, and the one whose panel took the keyboard without coming to the front
    /// (a password manager's quick search).
    func keyboardPIDs() async -> Set<pid_t> {
        await onQueue {
            let focused = AX.element(AX.attribute(self.systemWide, AX.cfFocusedApplication)).flatMap(AX.pid)
            return Set([focused, NSWorkspace.shared.frontmostApplication?.processIdentifier].compactMap { $0 })
        }
    }

    private func elementAtPosition(_ point: CGPoint) -> AXUIElement? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        // The displays first, so the window list is read as close to the hit-test as can be. Without it, whether
        // Superdive's own window is at the point is unknown: no hit-test (fail closed).
        let screens = Self.screens()
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let root: AXUIElement
        switch Self.hitTestTarget(at: point, in: windows, ownPID: AX.ownPID, screens: screens) {
        case .systemWide:
            root = systemWide
        case .application(let pid):
            guard pid > 0, pid != AX.ownPID, !isCircuitOpen(for: pid), !hidden.hides(pid: pid) else { return nil }
            root = appElement(pid)
        case .skip:
            return nil
        }
        var raw: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &raw) == .success,
              let hit = raw, !AX.isOwnProcess(hit), !isCircuitOpen(for: hit), !isHidden(hit) else { return nil }
        return hit
    }

    /// Reads `AXSelectedText` from the focused element (bounded to `BrainPrompt.maxSelectedTextCharacters`). Strictly
    /// nil while secure event input is active, for own-process elements, when the element or an enclosing ancestor is
    /// a secure field, or when the element's role cannot be confirmed.
    func focusedSelectedText() -> String? {
        guard !IsSecureEventInputEnabled(), let focused = focusedAXElement() else { return nil }
        return Self.readSelectedText(from: focused, maxLength: BrainPrompt.maxSelectedTextCharacters)
    }

    /// Reads `AXSelectedText` from `element` after verifying it is not own-process and neither it nor its enclosing
    /// ancestors are secure fields.
    static func readSelectedText(from element: AXUIElement, maxLength: Int = BrainPrompt.maxSelectedTextCharacters,
                                 secureInputActive: () -> Bool = { IsSecureEventInputEnabled() }) -> String? {
        // Fail closed if the focused element's own role cannot be read.
        guard !secureInputActive(), isSecure(element) == false, !secureInputActive() else { return nil }
        return AXRules.selectedText(AX.string(AX.attribute(element, AX.selectedText)), maxLength: maxLength)
    }

    /// Whether `element` or an element around it is a password field; nil when its role can't be read, or when it is
    /// Superdive's own.
    private static func isSecure(_ element: AXUIElement) -> Bool? {
        var current: AXUIElement? = element
        for depth in 0..<8 {
            guard let node = current else { break }
            guard !AX.isOwnProcess(node) else { return nil }
            let values = AX.values(node, [AX.role, AX.subrole, AX.parent])
            guard let role = AX.string(values[0]) else {
                if depth == 0 { return nil }
                break
            }
            if AXRules.isSecure(role: role, subrole: AX.string(values[1])) { return true }
            if AXRules.boundaryRoles.contains(role) || role == "AXWebArea" { break }
            current = AX.element(values[2])
        }
        return false
    }

    /// The element under `point` for the Brain's context: the enclosing actionable control when there is one, else the
    /// hit element itself when meaningful. Never inspects Superdive's own windows and never returns secure fields.
    private func pointerElement(at point: CGPoint) -> UIElement? {
        let deadline = ContinuousClock.now + Self.pointerElementDeadline
        guard var hit = elementAtPosition(point) else { return nil }
        if ContinuousClock.now < deadline, let pid = AX.pid(hit), prepare(pid),
           ContinuousClock.now < deadline, let again = elementAtPosition(point) {
            hit = again
        }
        return pointerElement(from: hit, deadline: deadline)
    }

    /// Resolves `hit` into the `UIElement` to report for the pointer context. Guarded against own-process elements and
    /// secure text fields (including any enclosing secure ancestor).
    func pointerElement(from hit: AXUIElement,
                        deadline: ContinuousClock.Instant = ContinuousClock.now + AXAccessibility.pointerElementDeadline) -> UIElement? {
        guard !AX.isOwnProcess(hit), !isCircuitOpen(for: hit) else { return nil }

        struct Link {
            let element: AXUIElement
            let role: String
            let subrole: String?
        }
        var chain: [Link] = []
        var inWebArea = false
        var current: AXUIElement? = hit
        var consecutiveTimeouts = 0
        while let element = current, chain.count < 40, ContinuousClock.now < deadline {
            guard !AX.isOwnProcess(element) else { return nil }
            let read = AX.copyRawValuesChecked(element, AX.cfRoleSubroleParentAttributes)
            if read.timedOut {
                consecutiveTimeouts += 1
                if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                    tripCircuit(for: element)
                    return nil
                }
                break
            }
            consecutiveTimeouts = 0
            guard let raw = read.values, let role = AX.rawString(raw, at: 0) else { break }
            let subrole = AX.rawString(raw, at: 1)
            if AXRules.isSecure(role: role, subrole: subrole) { return nil }
            if role == "AXWebArea" { inWebArea = true; break }
            if AXRules.boundaryRoles.contains(role) { break }
            chain.append(Link(element: element, role: role, subrole: subrole))
            current = AX.rawElement(raw, at: 2)
        }
        guard let first = chain.first else { return nil }

        var fallback: (Link, [String])?
        for link in chain {
            guard ContinuousClock.now < deadline else { break }
            let actions: [String]
            if AXRules.needsActions(role: link.role, inWebArea: inWebArea) {
                let res = AX.actionsChecked(link.element)
                if res.timedOut {
                    consecutiveTimeouts += 1
                    if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                        tripCircuit(for: link.element)
                        return nil
                    }
                    continue
                }
                consecutiveTimeouts = 0
                actions = res.actions
            } else {
                actions = []
            }
            switch AXRules.verdict(role: link.role, subrole: link.subrole, actions: actions, inWebArea: inWebArea) {
            case .actionable:
                let info = AXNodeInfo(link.element)
                guard !info.isSecure else { return nil }
                return makeElement(link.element, info: info, snapshot: newSnapshot(), id: 0,
                                   inWebArea: inWebArea, actions: actions)
            case .fallback where fallback == nil:
                fallback = (link, actions)
            default:
                continue
            }
        }
        if let (link, actions) = fallback, ContinuousClock.now < deadline {
            let info = AXNodeInfo(link.element)
            guard !info.isSecure else { return nil }
            return makeElement(link.element, info: info, snapshot: newSnapshot(), id: 0,
                               inWebArea: inWebArea, actions: actions)
        }
        guard ContinuousClock.now < deadline, !Self.skippedRoles.contains(first.role) else { return nil }
        let info = AXNodeInfo(first.element)
        guard !info.isSecure else { return nil }
        let text = self.label(first.element, info: info)
        guard AXRules.isMeaningfulUnderPointer(role: info.role, label: text) else { return nil }
        return makeElement(first.element, info: info, snapshot: newSnapshot(), id: 0,
                           inWebArea: inWebArea, actions: [], label: .some(text))
    }

    private func hitTest(_ point: CGPoint) -> UIElement? {
        let deadline = ContinuousClock.now + Self.hitTestDeadline
        guard var hit = elementAtPosition(point) else { return nil }
        // The first contact with a Chromium or Electron app turns its tree on; the hit is then worth repeating.
        if ContinuousClock.now < deadline, let pid = AX.pid(hit), prepare(pid),
           ContinuousClock.now < deadline, let again = elementAtPosition(point) {
            hit = again
        }

        // Ancestor chain from the hit up to the web area or window, reading only role, subrole and parent.
        struct Link {
            let element: AXUIElement
            let role: String
            let subrole: String?
        }
        var chain: [Link] = []
        var inWebArea = false
        var current: AXUIElement? = hit
        var consecutiveTimeouts = 0
        while let element = current, chain.count < 40, ContinuousClock.now < deadline {
            let read = AX.copyRawValuesChecked(element, AX.cfRoleSubroleParentAttributes)
            if read.timedOut {
                consecutiveTimeouts += 1
                if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                    tripCircuit(for: element)
                    return nil
                }
                break
            }
            consecutiveTimeouts = 0
            let role = read.values.flatMap { AX.rawString($0, at: 0) } ?? "AXUnknown"
            if role == "AXWebArea" { inWebArea = true; break }
            if AXRules.boundaryRoles.contains(role) { break }
            let subrole = read.values.flatMap { AX.rawString($0, at: 1) }
            chain.append(Link(element: element, role: role, subrole: subrole))
            current = read.values.flatMap { AX.rawElement($0, at: 2) }
        }

        var fallback: (Link, [String])?
        for link in chain {
            guard ContinuousClock.now < deadline else { break }
            let actions: [String]
            if AXRules.needsActions(role: link.role, inWebArea: inWebArea) {
                let res = AX.actionsChecked(link.element)
                if res.timedOut {
                    consecutiveTimeouts += 1
                    if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                        tripCircuit(for: link.element)
                        return nil
                    }
                    continue
                }
                consecutiveTimeouts = 0
                actions = res.actions
            } else {
                actions = []
            }
            switch AXRules.verdict(role: link.role, subrole: link.subrole, actions: actions, inWebArea: inWebArea) {
            case .actionable:
                return makeElement(link.element, info: AXNodeInfo(link.element), snapshot: newSnapshot(), id: 0,
                                   inWebArea: inWebArea, actions: actions)
            case .fallback where fallback == nil:
                fallback = (link, actions)
            default:
                continue
            }
        }
        guard let (link, actions) = fallback, ContinuousClock.now < deadline else { return nil }
        return makeElement(link.element, info: AXNodeInfo(link.element), snapshot: newSnapshot(), id: 0,
                           inWebArea: inWebArea, actions: actions)
    }

    // MARK: Walks

    struct WalkNode {
        let element: AXUIElement
        let info: AXNodeInfo
        let depth: Int
        let inWebArea: Bool
    }

    /// Roles whose subtrees never hold anything worth reporting.
    static let skippedRoles: Set<String> = ["AXScrollBar", "AXSplitter", "AXGrowArea", "AXValueIndicator", "AXRuler"]

    /// Cap on direct children enqueued from any single container so one huge list or chat transcript can't
    /// consume the entire walk budget and starve sibling panes (like a composer or toolbar).
    static let defaultMaxChildrenPerNode = 80

    /// Overall frontier cap multiplier over `maxNodes` so off-screen siblings pruned during traversal never starve
    /// visible toolbar or composer siblings queued later in the same level.
    static let frontierCapMultiplier = 3

    /// Direct children a BFS node may enqueue without starving sibling subtrees.
    static func bfsChildLimit(frontierCount: Int, maxNodes: Int, maxChildrenPerNode: Int) -> Int {
        guard maxNodes > 0, maxChildrenPerNode > 0 else { return 0 }
        let remaining = maxNodes * frontierCapMultiplier - frontierCount
        guard remaining > 0 else { return 0 }
        return min(remaining, maxChildrenPerNode)
    }

    /// Breadth-first walk under `roots`, pruning subtrees that are off-screen or outside their scroll area.
    /// `visit` returns false to stop. `seen` skips elements already walked.
    func walk(roots: [AXUIElement], inWebArea: Bool, clip: CGRect, maxNodes: Int, maxDepth: Int,
              maxChildrenPerNode: Int = AXAccessibility.defaultMaxChildrenPerNode, deadline: ContinuousClock.Instant,
              prefetchedRoot: (element: AXUIElement, info: AXNodeInfo)? = nil,
              seen: inout Set<AXUIElement>, visit: (WalkNode) -> Bool) {
        guard maxNodes > 0, ContinuousClock.now < deadline else { return }
        if let pid = roots.first.flatMap(AX.pid), isCircuitOpen(for: pid) { return }

        var frontier: [(element: AXUIElement, depth: Int, inWebArea: Bool, clip: CGRect)] =
            roots.map { ($0, 0, inWebArea, clip) }
        frontier.reserveCapacity(min(maxNodes * Self.frontierCapMultiplier, 256))
        var head = 0
        var visited = 0
        var consecutiveTimeouts = 0
        var stopped = false

        while !stopped, head < frontier.count, visited < maxNodes, ContinuousClock.now < deadline {
            autoreleasepool {
                var batchSteps = 0
                while !stopped, batchSteps < 64, head < frontier.count, visited < maxNodes,
                      ContinuousClock.now < deadline {
                    batchSteps += 1
                    let item = frontier[head]
                    head += 1
                    guard seen.insert(item.element).inserted else { continue }

                    let info: AXNodeInfo
                    if let prefetched = prefetchedRoot, CFEqual(item.element, prefetched.element) {
                        info = prefetched.info
                    } else {
                        let read = AX.copyRawValuesChecked(item.element, AX.cfElementAttributes)
                        if read.timedOut {
                            consecutiveTimeouts += 1
                            if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                                tripCircuit(for: item.element)
                                stopped = true
                                return
                            }
                            continue
                        }
                        consecutiveTimeouts = 0
                        guard let raw = read.values else { continue }
                        info = AXNodeInfo(rawValues: raw)
                    }

                    if Self.skippedRoles.contains(info.role) || !AXRules.isVisible(info.frame, in: item.clip) {
                        continue
                    }
                    visited += 1
                    guard visit(WalkNode(element: item.element, info: info, depth: item.depth,
                                         inWebArea: item.inWebArea)) else {
                        stopped = true
                        return
                    }
                    guard item.depth < maxDepth, !AXRules.leafRoles.contains(info.role) else { continue }
                    var childClip = item.clip
                    if info.role == "AXScrollArea", let frame = info.frame, frame.width > 0, frame.height > 0 {
                        childClip = childClip.intersection(frame)
                        if childClip.isNull || childClip.isEmpty { continue }
                    }
                    let childLimit = Self.bfsChildLimit(frontierCount: frontier.count, maxNodes: maxNodes,
                                                        maxChildrenPerNode: maxChildrenPerNode)
                    guard childLimit > 0, ContinuousClock.now < deadline else { continue }
                    let childInWeb = item.inWebArea || info.role == "AXWebArea"
                    let nextDepth = item.depth + 1
                    let childResult = AX.forEachChild(of: item.element, role: info.role, limit: childLimit) { child in
                        guard ContinuousClock.now < deadline else { return false }
                        frontier.append((child, nextDepth, childInWeb, childClip))
                        return true
                    }
                    if childResult.timedOut {
                        consecutiveTimeouts += 1
                        if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                            tripCircuit(for: item.element)
                            stopped = true
                            return
                        }
                    } else if childResult.yielded > 0 {
                        consecutiveTimeouts = 0
                    }
                }
            }
        }
    }

    func focusedWindow() -> AXUIElement? {
        guard let app = focusedAppElement() else { return nil }
        if let window = AX.element(AX.attribute(app, AX.focusedWindow)) { return window }
        if let window = AX.element(AX.attribute(app, AX.mainWindow)) { return window }
        return (AX.attribute(app, AX.windows) as? [AnyObject])?.lazy.compactMap { AX.element($0) }.first
    }

    /// Focused-window summary traversal bounds. Deep enough for Electron/Chromium `AXWebArea` DOMs.
    static let summaryMaxDepth = 18
    static let summaryMinMaxNodes = 600
    static let summaryNodesPerLimit = 8

    /// Orders summary elements so interactive `.actionable` controls come first, then `.fallback` web-leaf controls,
    /// then labelled static context, preserving traversal order within each tier up to `limit`.
    static func prioritizeSummary(_ elements: [UIElement], limit: Int) -> [UIElement] {
        guard limit > 0, !elements.isEmpty else { return [] }
        var actionable: [UIElement] = []
        var fallback: [UIElement] = []
        var context: [UIElement] = []
        for element in elements {
            switch AXRules.verdict(role: element.role, subrole: element.subrole, actions: element.actions,
                                   inWebArea: element.inWebArea) {
            case .actionable:
                actionable.append(element)
            case .fallback:
                fallback.append(element)
            case .no:
                context.append(element)
            }
        }
        var result: [UIElement] = []
        result.reserveCapacity(min(limit, elements.count))
        for bucket in [actionable, fallback, context] {
            let remaining = limit - result.count
            guard remaining > 0 else { break }
            result.append(contentsOf: bucket.prefix(remaining))
        }
        return result
    }

    private func walkFocusedWindow(limit: Int) -> [UIElement] {
        guard let window = focusedWindow() else { return [] }
        if isCircuitOpen(for: window) { return [] }
        let deadline = ContinuousClock.now + walkDeadline
        let snapshot = newSnapshot()
        var visible = AX.screensBounds()
        let windowRead = AX.copyRawValuesChecked(window, AX.cfElementAttributes)
        if windowRead.timedOut { return [] }
        guard let windowRaw = windowRead.values else { return [] }
        let windowInfo = AXNodeInfo(rawValues: windowRaw)
        if let frame = windowInfo.frame, frame.width > 0, frame.height > 0 {
            visible = visible.intersection(frame)
            if visible.isNull || visible.isEmpty { return [] }
        }
        var seen = Set<AXUIElement>()

        struct Candidate {
            let element: AXUIElement
            let info: AXNodeInfo
            let inWebArea: Bool
            let actions: [String]
            let label: String?
        }

        var candidates: [Candidate] = []
        var uiCandidates: [UIElement] = []
        var actionableCount = 0
        var fallbackCount = 0
        var contextCount = 0
        let maxNodes = max(limit * Self.summaryNodesPerLimit, Self.summaryMinMaxNodes)

        walk(roots: [window], inWebArea: false, clip: visible, maxNodes: maxNodes, maxDepth: Self.summaryMaxDepth,
             deadline: deadline, prefetchedRoot: (window, windowInfo), seen: &seen) { node in
            let role = node.info.role
            let hasVisibleFrame = node.info.frame.map { $0.width >= 1 && $0.height >= 1 } ?? false

            // Skip extra IPC on leaf text/image nodes that can never be `.actionable` once non-actionable
            // tiers are already saturated (e.g. long Electron/web transcripts before the composer buttons).
            if node.inWebArea, AXRules.webLeafRoles.contains(role), !AXRules.isLinkLike(node.info.subrole),
               actionableCount + fallbackCount >= limit {
                return true
            }
            if !node.inWebArea, role == "AXStaticText", actionableCount + fallbackCount + contextCount >= limit {
                return true
            }

            // Skip `AX.actions` IPC for roles already classified as `.actionable` by role or link-like subrole.
            let isKnownActionable = AXRules.actionableRoles.contains(role)
                || (node.inWebArea && AXRules.isLinkLike(node.info.subrole))
            let shouldReadActions = !isKnownActionable
                && AXRules.needsActions(role: role, inWebArea: node.inWebArea)
                && (hasVisibleFrame || node.info.label != nil)
            let actions = shouldReadActions ? AX.actions(node.element) : []
            let verdict = AXRules.verdict(role: role, subrole: node.info.subrole, actions: actions,
                                          inWebArea: node.inWebArea)

            let label: String?
            if verdict == .no, actionableCount + fallbackCount + contextCount >= limit {
                label = nil
            } else if AXRules.structuralRoles.contains(role) && role != "AXWindow" {
                // Structural containers are context, not targets: report them only when they carry a label.
                label = node.info.label
            } else {
                label = self.label(node.element, info: node.info)
            }

            let hasLabel = label.map { !$0.isEmpty } ?? false
            if (verdict != .no || hasLabel) && (hasVisibleFrame || hasLabel) {
                switch verdict {
                case .actionable:
                    actionableCount += 1
                case .fallback:
                    if actionableCount + fallbackCount >= limit { return true }
                    fallbackCount += 1
                case .no:
                    if actionableCount + fallbackCount + contextCount >= limit { return true }
                    contextCount += 1
                }
                let index = candidates.count
                candidates.append(Candidate(element: node.element, info: node.info, inWebArea: node.inWebArea,
                                            actions: actions, label: label))
                uiCandidates.append(UIElement(id: index, snapshot: snapshot, role: role, subrole: node.info.subrole,
                                              label: label, frame: node.info.frame ?? .zero, actions: actions,
                                              isEnabled: node.info.enabled, isSecure: node.info.isSecure,
                                              inWebArea: node.inWebArea))
            }
            return actionableCount < limit
        }

        let prioritized = Self.prioritizeSummary(uiCandidates, limit: limit)
        return prioritized.enumerated().map { newID, chosen in
            let candidate = candidates[chosen.id]
            return makeElement(candidate.element, info: candidate.info, snapshot: snapshot, id: newID,
                               inWebArea: candidate.inWebArea, actions: candidate.actions, label: .some(candidate.label))
        }
    }

    private func findLookalikes(of target: UIElement) -> [UIElement] {
        let deadline = ContinuousClock.now + walkDeadline
        let live: AXUIElement
        if let known = registry.value(snapshot: target.snapshot, id: target.id) {
            live = known
        } else {
            // Not from this registry: find it again at its centre.
            let centre = CGPoint(x: target.frame.midX, y: target.frame.midY)
            guard let found = hitTest(centre), found.role == target.role, found.label == target.label,
                  let known = registry.value(snapshot: found.snapshot, id: found.id) else { return [] }
            live = known
        }
        guard ContinuousClock.now < deadline, !isCircuitOpen(for: live), !isHidden(live) else { return [] }

        // Ancestors up to the window: start near the element (siblings, cousins) and widen to the window if time allows.
        var ancestors: [AXUIElement] = []
        var window: AXUIElement?
        var consecutiveTimeouts = 0
        let firstParent = AX.attributeChecked(live, AX.cfParent)
        if firstParent.timedOut {
            consecutiveTimeouts += 1
        }
        var current = firstParent.timedOut ? nil : AX.element(firstParent.value)
        while let element = current, ancestors.count < 30, ContinuousClock.now < deadline {
            let read = AX.copyRawValuesChecked(element, AX.cfRoleParentAttributes)
            if read.timedOut {
                consecutiveTimeouts += 1
                if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                    tripCircuit(for: element)
                    return []
                }
                break
            }
            consecutiveTimeouts = 0
            let role = read.values.flatMap { AX.rawString($0, at: 0) }
            if role == "AXWindow" || role == "AXSheet" { window = element; break }
            if role == "AXApplication" { break }
            ancestors.append(element)
            current = read.values.flatMap { AX.rawElement($0, at: 1) }
        }
        var roots: [AXUIElement] = []
        if ancestors.count > 2 { roots.append(ancestors[2]) } else if let last = ancestors.last { roots.append(last) }
        if let window { roots.append(window) }
        guard !roots.isEmpty, ContinuousClock.now < deadline else { return [] }

        var visible = AX.screensBounds()
        var prefetchedWindow: (element: AXUIElement, info: AXNodeInfo)?
        if let window {
            let read = AX.copyRawValuesChecked(window, AX.cfElementAttributes)
            if read.timedOut { return [] }
            if let raw = read.values {
                let info = AXNodeInfo(rawValues: raw)
                prefetchedWindow = (window, info)
                if let frame = info.frame, frame.width > 0, frame.height > 0 {
                    visible = visible.intersection(frame)
                }
            }
        }
        let snapshot = newSnapshot()
        var seen: Set<AXUIElement> = [live]
        var matches: [UIElement] = []
        var budget = 250
        for root in roots where budget > 0 && ContinuousClock.now < deadline {
            var walked = 0
            walk(roots: [root], inWebArea: target.inWebArea, clip: visible, maxNodes: budget, maxDepth: 8,
                 deadline: deadline, prefetchedRoot: prefetchedWindow, seen: &seen) { node in
                walked += 1
                if node.info.role == target.role, !node.info.isSecure, label(node.element, info: node.info) == target.label,
                   let frame = node.info.frame, frame.width > 0, frame.height > 0 {
                    matches.append(makeElement(node.element, info: node.info, snapshot: snapshot, id: matches.count,
                                               inWebArea: node.inWebArea))
                }
                return true
            }
            budget -= walked
        }
        return matches
    }
}

/// The scroll area under a point (`AXAccessibility.scrollPane(at:)`).
public struct ScrollPane: Sendable, Equatable {
    /// Its vertical position, 0 top … 1 bottom; nil without a readable vertical scroll bar.
    public var position: Double?
    /// Whether the keyboard focus is in it, so Home, End and cmd+arrow reach it.
    public var holdsFocus: Bool
    /// How much of it shows; nil when it can't be read.
    public var height: CGFloat?

    public init(position: Double?, holdsFocus: Bool, height: CGFloat? = nil) {
        self.position = position
        self.holdsFocus = holdsFocus
        self.height = height
    }
}
