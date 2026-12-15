import AppKit
import WebKit

// The measuring stick for background mode (`superdive bgcheck`, docs/background-mode.md BG1).
//
// A tiny AppKit app that is only ever launched through LaunchServices with activation off. Its two windows order
// themselves to the back and never become key. It logs, as JSON lines, everything that reaches it: events with the
// fields a target can read (field 51, source pid, user data, private state ID), whether it was active, first-mouse
// questions, button presses, text changes, menu commands, menus opening and closing, scrolling, the sheet, and what
// its web page saw (trusted clicks and keys).
//
// Safety:
// - If it ever becomes active, it logs that and hands activation straight back to the app that had it.
// - Every menu it opens (a context menu, its pop-up, a menu-bar menu) closes itself after 150 ms, so a menu can
//   never keep the user's keyboard.
// - It quits when the process that launched it (SUPERDIVE_FIXTURE_PARENT) is gone, and after 15 minutes at most.
// - It never writes anything but its log (SUPERDIVE_FIXTURE_LOG): the text view is not a document.
// - It logs only the length of what is typed into its password field.

let environment = ProcessInfo.processInfo.environment

@MainActor
final class FixtureLog {
    private let handle: FileHandle?

    init(path: String?) {
        guard let path, !path.isEmpty else {
            handle = nil
            return
        }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = FileHandle(forWritingAtPath: path)
        _ = try? handle?.seekToEnd()
    }

    func write(_ event: String, _ fields: [String: String] = [:]) {
        var line = fields
        line["event"] = event
        line["t"] = String(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        line["active"] = NSApp.isActive ? "true" : "false"
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        let output = data + Data("\n".utf8)
        if let handle {
            handle.write(output)
        } else {
            FileHandle.standardOutput.write(output)
        }
    }
}

/// A coloured box that logs the mouse input reaching it. `acceptsFirst` says whether it takes a click while its window
/// is inactive; a box that refuses swallows such clicks silently, as real views do.
@MainActor
final class ProbeBox: NSView {
    let name: String
    let acceptsFirst: Bool
    let color: NSColor
    var contextMenu: NSMenu?
    let log: FixtureLog

    init(frame: NSRect, name: String, acceptsFirst: Bool, color: NSColor, log: FixtureLog) {
        self.name = name
        self.acceptsFirst = acceptsFirst
        self.color = color
        self.log = log
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(name)
        setAccessibilityIdentifier("fixture.\(name)")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        log.write("firstMouse", ["id": name, "accepted": String(acceptsFirst)])
        return acceptsFirst
    }

    override func mouseDown(with event: NSEvent) {
        log.write("mouseDown", ["id": name, "clicks": String(event.clickCount)])
    }

    override func rightMouseDown(with event: NSEvent) {
        log.write("rightMouseDown", ["id": name, "clicks": String(event.clickCount)])
        super.rightMouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        log.write("scrollWheel", ["id": name, "dy": String(format: "%.1f", event.scrollingDeltaY)])
        super.scrollWheel(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu }
}

final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A content view painted a colour no ordinary window has, so a capture of the covered window can't equal what covers
/// it by chance.
final class PaintedView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.10, green: 0.55, blue: 0.45, alpha: 1).setFill()
        bounds.fill()
        NSColor(srgbRed: 0.95, green: 0.75, blue: 0.10, alpha: 1).setFill()
        for row in stride(from: 0, to: Int(bounds.height), by: 40) {
            for column in stride(from: (row / 40) % 2 * 40, to: Int(bounds.width), by: 80) {
                NSRect(x: column, y: row, width: 40, height: 40).fill()
            }
        }
    }
}

@MainActor
final class Fixture: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTextViewDelegate, NSMenuDelegate,
    WKScriptMessageHandler, WKNavigationDelegate {
    let log = FixtureLog(path: environment["SUPERDIVE_FIXTURE_LOG"])
    var main: NSWindow!
    var second: NSWindow!
    var sheet: NSWindow!
    var web: WKWebView!
    var scroll: NSScrollView!
    var previousApp: NSRunningApplication?
    var ready = false
    var monitor: Any?
    let launched = Date()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The user's app: whichever other app was frontmost last. Known from launch on, not only once an app deactivates
        // (that notification can come after this app's own activation, or not at all).
        rememberFrontApp()
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier
                MainActor.assumeIsolated {
                    if let app, pid != getpid() { self?.previousApp = app }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handBackActivation() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.log.write("resigned") }
        }
        buildMenus()
        // The second window first, so the main window is the app's main and focused one, as in an app in use.
        buildSecondWindow()
        buildMainWindow()
        buildSheet()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            MainActor.assumeIsolated { self?.logEvent(event) }
            return event
        }
        for window in [main!, second!] {
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.log.write("becameKey", ["window": String(window.windowNumber)]) }
            }
        }
        // Behind everything, never key: the second window at the very back, the main window just above it.
        second.orderBack(nil)
        main.order(.above, relativeTo: second.windowNumber)
        main.makeFirstResponder(main.initialFirstResponder)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdog() }
        }
        // Ready once the page loaded, or after 4 s without it.
        Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.announceReady(web: "timeout") }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func rememberFrontApp() {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() { previousApp = front }
    }

    /// Never stay active: log it, with what may have caused it, and give activation straight back to the user's app.
    func handBackActivation() {
        let event = NSApp.currentEvent
        log.write("activated", ["previous": previousApp?.bundleIdentifier ?? "?",
                                "cause": event.map { "event \($0.type.rawValue) window \($0.windowNumber)" } ?? "no event",
                                "key": String(NSApp.keyWindow?.windowNumber ?? 0)])
        guard let previous = previousApp, !previous.isTerminated else {
            NSApp.deactivate()
            log.write("handBack", ["to": "none known: deactivated"])
            return
        }
        NSApp.yieldActivation(to: previous)
        var handed = previous.activate(from: NSRunningApplication.current, options: [])
        if !handed { handed = previous.activate(options: []) }
        if !handed { NSApp.deactivate() }
        log.write("handBack", ["to": previous.bundleIdentifier ?? "?", "ok": String(handed)])
    }

    func watchdog() {
        if !NSApp.isActive { rememberFrontApp() }
        if let parent = environment["SUPERDIVE_FIXTURE_PARENT"].flatMap(Int32.init), parent > 0, kill(parent, 0) != 0 {
            log.write("parentGone")
            NSApp.terminate(nil)
        }
        if Date().timeIntervalSince(launched) > 15 * 60 {
            log.write("lifetimeOver")
            NSApp.terminate(nil)
        }
    }

    func announceReady(web: String) {
        guard !ready else { return }
        ready = true
        log.write("ready", ["pid": String(getpid()), "main": String(main.windowNumber), "second": String(second.windowNumber),
                            "web": web])
    }

    // MARK: Windows

    func buildMainWindow() {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: visible.minX + 40, y: visible.minY + 40, width: 520, height: 600)
        main = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                        backing: .buffered, defer: false)
        main.title = "Superdive fixture"
        main.isReleasedWhenClosed = false
        let content = PaintedView(frame: NSRect(origin: .zero, size: frame.size))
        main.contentView = content

        let press = NSButton(title: "Press", target: self, action: #selector(pressed(_:)))
        press.frame = NSRect(x: 12, y: 12, width: 90, height: 28)
        press.setAccessibilityIdentifier("fixture.press")
        let firstMouse = FirstMouseButton(title: "First mouse", target: self, action: #selector(pressed(_:)))
        firstMouse.frame = NSRect(x: 108, y: 12, width: 110, height: 28)
        firstMouse.setAccessibilityIdentifier("fixture.firstMouse")
        let refuses = ProbeBox(frame: NSRect(x: 226, y: 12, width: 56, height: 28), name: "noFirstMouse",
                               acceptsFirst: false, color: NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), log: log)
        let accepts = ProbeBox(frame: NSRect(x: 290, y: 12, width: 56, height: 28), name: "clickTarget",
                               acceptsFirst: true, color: NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), log: log)
        let withMenu = ProbeBox(frame: NSRect(x: 354, y: 12, width: 56, height: 28), name: "contextMenu",
                                acceptsFirst: true, color: NSColor(srgbRed: 0.6, green: 0, blue: 0.8, alpha: 1), log: log)
        let context = NSMenu(title: "Context")
        context.addItem(withTitle: "Context item", action: #selector(menuCommand(_:)), keyEquivalent: "")
        context.items.first?.identifier = NSUserInterfaceItemIdentifier("context.item")
        context.items.first?.target = self
        context.delegate = self
        withMenu.contextMenu = context

        let tint = NSColor(srgbRed: 0.80, green: 0.90, blue: 0.40, alpha: 1)
        let field = NSTextField(frame: NSRect(x: 12, y: 52, width: 220, height: 24))
        field.placeholderString = "Field"
        field.setAccessibilityIdentifier("fixture.field")
        field.delegate = self
        field.backgroundColor = tint
        let secure = NSSecureTextField(frame: NSRect(x: 240, y: 52, width: 170, height: 24))
        secure.placeholderString = "Password"
        secure.setAccessibilityIdentifier("fixture.secure")
        secure.delegate = self
        secure.backgroundColor = tint

        let popup = NSPopUpButton(frame: NSRect(x: 12, y: 86, width: 120, height: 26), pullsDown: false)
        popup.addItems(withTitles: ["One", "Two", "Three"])
        popup.setAccessibilityIdentifier("fixture.popup")
        popup.target = self
        popup.action = #selector(popupChanged(_:))
        popup.menu?.delegate = self
        let showSheet = NSButton(title: "Show sheet", target: self, action: #selector(showSheet(_:)))
        showSheet.frame = NSRect(x: 140, y: 86, width: 110, height: 28)
        showSheet.setAccessibilityIdentifier("fixture.showSheet")

        scroll = NSScrollView(frame: NSRect(x: 12, y: 124, width: 240, height: 130))
        scroll.hasVerticalScroller = true
        scroll.setAccessibilityIdentifier("fixture.scroll")
        let rows = FlippedView(frame: NSRect(x: 0, y: 0, width: 220, height: 40 * 30))
        for row in 0..<39 {
            let label = NSTextField(labelWithString: "Row \(row + 1)")
            label.frame = NSRect(x: 8, y: row * 30 + 6, width: 200, height: 18)
            rows.addSubview(label)
        }
        let bottom = NSButton(title: "Bottom", target: self, action: #selector(pressed(_:)))
        bottom.frame = NSRect(x: 8, y: 39 * 30, width: 100, height: 26)
        bottom.setAccessibilityIdentifier("fixture.scrollTarget")
        rows.addSubview(bottom)
        scroll.documentView = rows
        scroll.backgroundColor = NSColor(srgbRed: 0.55, green: 0.75, blue: 0.95, alpha: 1)
        scroll.drawsBackground = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.log.write("scrolled", ["y": String(format: "%.0f", self.scroll.contentView.bounds.origin.y)])
            }
        }

        let textScroll = NSTextView.scrollableTextView()
        textScroll.frame = NSRect(x: 264, y: 124, width: 244, height: 130)
        if let textView = textScroll.documentView as? NSTextView {
            textView.setAccessibilityIdentifier("fixture.textView")
            textView.delegate = self
            textView.isRichText = false
            textView.backgroundColor = NSColor(srgbRed: 0.95, green: 0.70, blue: 0.80, alpha: 1)
        }

        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(self, name: "log")
        web = WKWebView(frame: NSRect(x: 12, y: 266, width: 496, height: 320), configuration: configuration)
        web.setAccessibilityIdentifier("fixture.web")
        web.navigationDelegate = self
        web.loadHTMLString(Self.page, baseURL: nil)

        for view in [press, firstMouse, refuses, accepts, withMenu, field, secure, popup, showSheet, scroll, textScroll, web] as [NSView] {
            content.addSubview(view)
        }
        main.initialFirstResponder = field
        main.makeFirstResponder(field)
    }

    func buildSecondWindow() {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: visible.minX + 580, y: visible.minY + 40, width: 320, height: 120)
        second = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        second.title = "Superdive fixture 2"
        second.isReleasedWhenClosed = false
        let content = FlippedView(frame: NSRect(origin: .zero, size: frame.size))
        second.contentView = content
        let field = NSTextField(frame: NSRect(x: 12, y: 16, width: 296, height: 24))
        field.placeholderString = "Second field"
        field.setAccessibilityIdentifier("fixture.field2")
        field.delegate = self
        content.addSubview(field)
        second.initialFirstResponder = field
        second.makeFirstResponder(field)
    }

    func buildSheet() {
        sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled], backing: .buffered,
                         defer: true)
        let content = FlippedView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        let label = NSTextField(labelWithString: "Fixture sheet")
        label.frame = NSRect(x: 16, y: 16, width: 260, height: 20)
        let close = NSButton(title: "Close sheet", target: self, action: #selector(closeSheet(_:)))
        close.frame = NSRect(x: 16, y: 60, width: 120, height: 28)
        close.setAccessibilityIdentifier("fixture.closeSheet")
        content.addSubview(label)
        content.addSubview(close)
        sheet.contentView = content
    }

    // MARK: Menus

    func buildMenus() {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem], autoenables: Bool = true) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            menu.autoenablesItems = autoenables
            menu.delegate = self
            items.forEach(menu.addItem)
            top.submenu = menu
            bar.addItem(top)
        }
        func item(_ title: String, _ id: String, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
                  enabled: Bool = true, state: NSControl.StateValue = .off) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(menuCommand(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            item.identifier = NSUserInterfaceItemIdentifier(id)
            item.isEnabled = enabled
            item.state = state
            return item
        }
        add("BackgroundFixture", [NSMenuItem(title: "Quit BackgroundFixture", action: #selector(NSApplication.terminate(_:)),
                                             keyEquivalent: "q")])
        add("File", [item("New Window", "file.new", key: "n")])
        add("Edit", [
            NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
            NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ])
        add("Fixture", [
            item("Enabled Item", "fixture.enabled", key: "e"),
            item("Disabled Item", "fixture.disabled", key: "d", enabled: false),
            item("Checked Mode", "fixture.checked", state: .on),
        ], autoenables: false)
        NSApp.mainMenu = bar
    }

    var openMenus: [NSMenu] = []

    func menuWillOpen(_ menu: NSMenu) {
        log.write("menuOpened", ["menu": menu.title])
        openMenus.append(menu)
        // Never hold a menu open: it would keep the user's keyboard.
        let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeOpenMenus() }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    /// Closes menus that are really open: Accessibility reading a menu's items also calls `menuWillOpen`, with no
    /// tracking under way.
    func closeOpenMenus() {
        guard RunLoop.current.currentMode == .eventTracking else { return }
        for menu in openMenus { menu.cancelTracking() }
    }

    func menuDidClose(_ menu: NSMenu) {
        openMenus.removeAll { $0 === menu }
        log.write("menuClosed", ["menu": menu.title])
    }

    // MARK: Actions

    @objc func pressed(_ sender: NSButton) {
        log.write("button", ["id": sender.accessibilityIdentifier().replacingOccurrences(of: "fixture.", with: "")])
    }

    @objc func menuCommand(_ sender: NSMenuItem) {
        log.write("menu", ["id": sender.identifier?.rawValue ?? sender.title])
    }

    @objc func popupChanged(_ sender: NSPopUpButton) {
        log.write("popup", ["selected": sender.titleOfSelectedItem ?? ""])
    }

    @objc func showSheet(_ sender: NSButton) {
        log.write("sheet", ["state": "showing"])
        main.beginSheet(sheet) { [weak self] _ in
            MainActor.assumeIsolated { self?.log.write("sheet", ["state": "closed"]) }
        }
    }

    @objc func closeSheet(_ sender: NSButton) {
        main.endSheet(sheet)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let id = field.accessibilityIdentifier().replacingOccurrences(of: "fixture.", with: "")
        if field is NSSecureTextField {
            log.write("text", ["id": id, "length": String(field.stringValue.count)])
        } else {
            log.write("text", ["id": id, "value": String(field.stringValue.prefix(200))])
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView else { return }
        log.write("text", ["id": "textView", "value": String(view.string.prefix(200))])
    }

    // MARK: Events

    func logEvent(_ event: NSEvent) {
        let types: Set<NSEvent.EventType> = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown,
                                             .rightMouseUp, .otherMouseDown, .scrollWheel, .leftMouseDragged]
        guard types.contains(event.type) else { return }
        let cg = event.cgEvent
        func field(_ number: UInt32) -> String {
            String(cg?.getIntegerValueField(CGEventField(rawValue: number)!) ?? -1)
        }
        var fields = [
            "type": String(event.type.rawValue), "window": String(event.windowNumber),
            "x": String(format: "%.0f", event.locationInWindow.x), "y": String(format: "%.0f", event.locationInWindow.y),
            "f51": field(51), "sourcePID": field(41), "userData": field(42), "stateID": field(45),
            "key": String(NSApp.keyWindow?.windowNumber ?? 0),
        ]
        if event.type == .keyDown || event.type == .keyUp {
            fields["keyCode"] = String(event.keyCode)
            // Never what goes into the password field.
            if !(main.firstResponder is NSSecureTextField || (main.firstResponder as? NSText)?.delegate is NSSecureTextField) {
                fields["chars"] = event.characters ?? ""
            }
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            fields["clicks"] = String(event.clickCount)
        }
        log.write("nsevent", fields)
    }

    // MARK: Web

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><title>Fixture page</title></head>
    <body style="margin:0;font:14px -apple-system;background:#f08a24">
    <button id="b" style="position:absolute;left:16px;top:16px;width:150px;height:36px">Web button</button>
    <a id="lnk" href="#x" style="position:absolute;left:190px;top:26px">Web link</a>
    <input id="inp" aria-label="Web input" style="position:absolute;left:16px;top:70px;width:200px;height:24px">
    <div id="div" style="position:absolute;left:250px;top:64px;width:120px;height:36px;background:#cc88ee">Web div</div>
    <div id="out" style="position:absolute;left:16px;top:120px">not clicked</div>
    <script>
    const L = m => webkit.messageHandlers.log.postMessage(m);
    let clicks = 0;
    document.addEventListener('mousedown', e => L({kind: 'mousedown', target: e.target.id || e.target.tagName, trusted: String(e.isTrusted)}), true);
    document.getElementById('b').addEventListener('click', e => {
      clicks += 1;
      document.body.style.background = clicks % 2 ? '#1060ff' : '#f08a24';
      document.getElementById('out').textContent = 'clicked ' + clicks;
      L({kind: 'click', target: 'b', trusted: String(e.isTrusted), focus: String(document.hasFocus())});
    });
    document.getElementById('lnk').addEventListener('click', e => { e.preventDefault(); L({kind: 'click', target: 'lnk', trusted: String(e.isTrusted)}); });
    document.getElementById('div').addEventListener('click', e => L({kind: 'click', target: 'div', trusted: String(e.isTrusted)}));
    const input = document.getElementById('inp');
    input.addEventListener('keydown', e => L({kind: 'keydown', key: e.key, trusted: String(e.isTrusted)}), true);
    input.addEventListener('input', e => L({kind: 'input', value: e.target.value}));
    document.addEventListener('focusin', e => L({kind: 'focus', target: e.target.id || e.target.tagName}));
    </script></body></html>
    """

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        var fields: [String: String] = [:]
        if let body = message.body as? [String: Any] {
            for (key, value) in body { fields[key] = "\(value)" }
        } else {
            fields["body"] = "\(message.body)"
        }
        log.write("web", fields)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        announceReady(web: "loaded")
    }
}

signal(SIGTERM) { _ in exit(0) }
let application = NSApplication.shared
application.setActivationPolicy(.regular)
// Always light, whatever the Mac uses: the capture rows find coloured boxes and compare pixels with the user's windows,
// and dark controls look like a dark user's windows (10.6% equal instead of 0.5%).
application.appearance = NSAppearance(named: .aqua)
let fixture = Fixture()
application.delegate = fixture
application.run()
