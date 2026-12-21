import Carbon.HIToolbox
import Foundation

/// Global shortcuts through Carbon's RegisterEventHotKey, which needs no permission and swallows the key. A shortcut
/// can also act when it is released (Talk's hold to talk).
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    enum Slot: UInt32, CaseIterable, Sendable {
        case talk = 1
        case type = 2
        /// Command-D, registered only while the mic is live (G16).
        case switchMode = 3
        /// Direct dictation into the active text field.
        case dictate = 4
    }

    private var refs: [Slot: EventHotKeyRef] = [:]
    private var actions: [Slot: @MainActor () -> Void] = [:]
    private var releaseActions: [Slot: @MainActor () -> Void] = [:]
    private var handler: EventHandlerRef?
    /// Paused while a shortcut recorder is listening, so the old shortcut doesn't fire.
    private(set) var suspended = false

    private static let signature: OSType = 0x5344_6976 // 'SDiv'

    private init() {}

    /// Registers `shortcut` for `slot`, replacing what was there: `action` when it is pressed, `onRelease` when it is
    /// released. Returns false when another app holds it.
    @discardableResult
    func register(_ slot: Slot, shortcut: Shortcut, action: @escaping @MainActor () -> Void,
                  onRelease: (@MainActor () -> Void)? = nil) -> Bool {
        installHandler()
        unregister(slot)
        actions[slot] = action
        releaseActions[slot] = onRelease
        guard !suspended else { return true }
        return add(slot, shortcut: shortcut)
    }

    func unregister(_ slot: Slot) {
        if let ref = refs.removeValue(forKey: slot) { UnregisterEventHotKey(ref) }
    }

    /// Tries a shortcut without keeping it: true when it is free.
    func isAvailable(_ shortcut: Shortcut, ignoring slot: Slot) -> Bool {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: 99)
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if let ref { UnregisterEventHotKey(ref) }
        return status == noErr
    }

    func suspend() {
        suspended = true
        for slot in Slot.allCases { unregister(slot) }
    }

    func resume(with shortcuts: [Slot: Shortcut]) {
        suspended = false
        for (slot, shortcut) in shortcuts where actions[slot] != nil { _ = add(slot, shortcut: shortcut) }
    }

    private func add(_ slot: Slot, shortcut: Shortcut) -> Bool {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: slot.rawValue)
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        refs[slot] = ref
        return true
    }

    fileprivate func fire(_ id: UInt32, released: Bool) {
        guard !suspended, let slot = Slot(rawValue: id) else { return }
        if released { releaseActions[slot]?() } else { actions[slot]?() }
    }

    private func installHandler() {
        guard handler == nil else { return }
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == 0x5344_6976 else { return OSStatus(eventNotHandledErr) }
            let released = GetEventKind(event) == UInt32(kEventHotKeyReleased)
            // Carbon delivers hot keys on the main thread's event loop.
            MainActor.assumeIsolated { HotKeyCenter.shared.fire(id.id, released: released) }
            return noErr
        }, specs.count, &specs, nil, &handler)
    }
}
