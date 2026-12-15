import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore

extension BGCheck {
    static let calculatorRows: [RowSpec] = [
        RowSpec("calc-target", "BG4", "Calculator's main window found, never activated", .works),
        RowSpec("capture-latency", "BG3", "window capture, warm p50 ≤ 45 ms", .works),
        RowSpec("capture-covered", "BG3", "a covered window's capture shows the window, < 5% equals the screen", .works),
        // A coarse cross-check only: OCR reads some digits and a glyph's centre isn't its key's. The exact ≤ 1.5 pt
        // mapping of image to AX frames is the fixture's capture-geometry row, against coloured boxes.
        RowSpec("capture-geometry", "BG3",
                "digits read in the image (6+ of 10) sit inside their AX keys; the ≤ 1.5 pt mapping is the fixture's row", .works),
        RowSpec("capture-badge", "BG3", "no badge window while capturing", .works),
        RowSpec("ax-digits", "BG4", "all 10 digit centres resolve to their keys by tree containment", .works),
        RowSpec("ax-identifier", "BG4", "identifier lookup ≤ 5 ms", .works),
        RowSpec("menu-mark", "BG4", "View > RPN Mode mark read ≤ 5 ms, menu never opened", .works),
        RowSpec("calc-ax-press", "BG1", "AXPress on the 7 key changes the display, then restored", .works),
        RowSpec("calc-posted-click", "BG1", "posted click on the 7 key, field 51 + window location, then restored", .works),
    ]

    static let safariRows: [RowSpec] = [
        RowSpec("safari-launch", "BG1", "Safari started in the background on a local page", .works, intrusive: true),
        RowSpec("web-press", "BG1", "AXPress on a web button: a trusted click", .works),
        RowSpec("web-focus-keys", "BG1", "AX focus, then posted keys, into a web input", .works),
        RowSpec("web-posted-click", "BG1", "posted mouse events to the page", .fails),
        RowSpec("q-web-fresh", "BG1", "covered Safari repaints in captures", .question),
        RowSpec("capture-latency", "BG3", "window capture, warm p50 ≤ 45 ms", .works),
    ]

    static let bundleRows: [RowSpec] = [
        RowSpec("app-target", "BG4", "a usable window found, never activated", .question),
        RowSpec("app-class", "BG2", "the app's class from its bundle", .question),
        RowSpec("ax-tree", "BG4", "Accessibility tree under the window chrome", .question),
        RowSpec("menu-read", "BG4", "menu items read without opening a menu", .question),
        RowSpec("capture-latency", "BG3", "window capture, warm p50 ≤ 45 ms", .question),
    ]

    /// Whether OCR text is this digit, allowing the letters Vision reads for a lone 1 or 0.
    static func readsAs(_ digit: Int, _ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespaces)
        switch digit {
        case 1: return ["1", "l", "I", "|", "i"].contains(text)
        case 0: return ["0", "O", "o"].contains(text)
        default: return text == "\(digit)"
        }
    }

    static let digitNames = ["Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"]

    // MARK: Launching

    /// Starts the app at `url` through LaunchServices with activation off and without restoring its saved windows.
    func launchInBackground(_ url: URL, opening documents: [URL] = []) async throws -> NSRunningApplication {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES"]
        if documents.isEmpty {
            return try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        return try await NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration)
    }

    /// Waits up to `timeout` for a usable window of `app`, optionally with `title` in its title.
    func waitForWindow(of app: AppInfo, title: String? = nil, timeout: Duration) async -> TargetWindow? {
        let start = ContinuousClock.now
        while start.duration(to: .now) < timeout {
            if let title {
                if let match = await finder.windows(of: app).first(where: { ($0.title ?? "").contains(title) && !$0.minimized }) {
                    return match.window
                }
            } else if let target = await finder.target(in: app) {
                return target
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // MARK: Calculator

    /// Why a suite doesn't start an app without `--intrusive`.
    static func launchReason(_ name: String) -> String {
        "\(name) isn't running, and starting it can put its window in front of yours (a background app's new window "
            + "lands just behind your front one, measured): start it yourself, or pass --intrusive"
    }

    /// The on-screen normal windows of `pid` now.
    static func appWindows(_ pid: Int32, reads: any WindowServerReads = LiveWindowServer()) -> Set<UInt32> {
        Set(reads.onScreenWindows().filter { $0.pid == pid && $0.layer == 0 }.map(\.id))
    }

    /// Why an app bgcheck started must be left running rather than quit, nil when quitting it takes nothing from the
    /// user: they are in it (front or keyboard), it became active during the run (a link opened from Mail lands in the
    /// running Safari), or it shows windows bgcheck didn't see it open.
    static func leaveRunningReason(name: String, pid: Int32, userPIDs: Set<Int32>, activated: Bool,
                                   windowsAtStart: Set<UInt32>, windowsNow: Set<UInt32>) -> String? {
        if userPIDs.contains(pid) { return "you're in \(name)" }
        if activated { return "\(name) became active during the run, so you may be using it" }
        let new = windowsNow.subtracting(windowsAtStart)
        if !new.isEmpty { return "\(name) has \(new.count) window\(new.count == 1 ? "" : "s") bgcheck didn't open" }
        return nil
    }

    /// Quits an app bgcheck started, unless the user may have started using it meanwhile: then it is left running and
    /// the report says why.
    func quitLaunched(_ running: NSRunningApplication, name: String, windowsAtStart: Set<UInt32>) async {
        guard !running.isTerminated else { return }
        // Lets NSWorkspace deliver the activations that happened since the last snapshot.
        MainRunLoop.pump(0.02)
        let pid = running.processIdentifier
        let reason = Self.leaveRunningReason(name: name, pid: pid, userPIDs: await finder.userPIDs(),
                                             activated: activatedPIDs.contains(pid) || running.isActive,
                                             windowsAtStart: windowsAtStart, windowsNow: Self.appWindows(pid))
        if let reason {
            report.notes.append("Left \(name) running: \(reason).")
        } else {
            running.terminate()
        }
    }

    /// Starts the app with `bundleID` in the background, or takes the one already running, inside a row so the launch
    /// is judged like any action: its windows must not pass the user's, and it must not take the front or the keyboard.
    /// Nil when it couldn't start, has no usable window, or the user is in it (the rest of `rows` is skipped then, and
    /// an app bgcheck started is quit again unless the user took it up). `windows` are the app's windows when its
    /// target was found: any other at the end is not bgcheck's.
    func startOrFind(_ bundleID: String, name: String, rowID: String, in rows: [RowSpec]) async
        -> (app: NSRunningApplication, target: TargetWindow, launched: Bool, windows: Set<UInt32>)? {
        var running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        if running == nil {
            guard url != nil else {
                skipRest(rows, reason: "\(name) isn't installed")
                return nil
            }
            guard options.intrusive else {
                skipRest(rows, reason: Self.launchReason(name))
                return nil
            }
        }
        var started = false
        var target: TargetWindow?
        var windows: Set<UInt32> = []
        await row(rowID, in: rows, target: nil) {
            if running == nil, let url {
                do {
                    running = try await launchInBackground(url)
                    started = true
                } catch {
                    return Measurement(worked: false, "\(name) didn't start: \(error.localizedDescription)")
                }
            }
            guard let running else { return .unknown("\(name) isn't running") }
            agentPID = running.processIdentifier
            let app = AppInfo(name: name, bundleID: bundleID, pid: running.processIdentifier)
            if await finder.userPIDs().contains(app.pid) { return .skip("you're in \(name)") }
            target = await waitForWindow(of: app, timeout: .seconds(started ? 15 : 2))
            windows = Self.appWindows(app.pid)
            return Measurement(worked: target != nil && !running.isActive,
                               target.map { "window \($0.windowID)\(started ? ", \(name) started by bgcheck" : "")" }
                                   ?? "no usable window (minimized?)")
        }
        guard let running, let target else {
            if started, let running { await quitLaunched(running, name: name, windowsAtStart: windows) }
            skipRest(rows, reason: "no usable \(name) window")
            return nil
        }
        return (running, target, started, windows)
    }

    func calculatorSuite() async {
        let rows = Self.calculatorRows
        guard let found = await startOrFind("com.apple.calculator", name: "Calculator", rowID: "calc-target", in: rows)
        else { return }
        let (running, target, launched, windows) = found
        // A Calculator bgcheck started is quit again at the end (unless the user took it up meanwhile); the user's own
        // is left as it was.
        let app = target.app
        let scoped = ScopedAccessibility(target: target)
        report.notes.append("Calculator window \(target.windowID) \(Int(visibleShare(target).share * 100))% visible"
                            + (launched ? "; started by bgcheck, quit at the end" : "; already running: acting rows skipped"))

        await captureLatencyRow("capture-latency", rows: rows, target: target, scoped: scoped)
        await coveredCaptureRow("capture-covered", rows: rows, target: target, scoped: scoped)
        await row("capture-geometry", in: rows, target: target) {
            do {
                let shot = try await MeasureCapture.window(target, scoped: scoped, readText: true)
                let size = CGSize(width: shot.image.width, height: shot.image.height)
                var worst: CGFloat = 0
                var found = 0
                var outside: [String] = []
                var unread: [String] = []
                var noKey: [String] = []
                for (digit, name) in Self.digitNames.enumerated() {
                    guard let key = await find({ await scoped.element(identifier: name) }) else {
                        noKey.append(name)
                        continue
                    }
                    guard let text = shot.text.first(where: { Self.readsAs(digit, $0.text) }) else {
                        unread.append("\(digit)")
                        continue
                    }
                    let box = PixelMeasure.global(text.box, imageSize: size, frame: shot.frame)
                    let centre = CGPoint(x: box.midX, y: box.midY)
                    found += 1
                    worst = max(worst, hypot(centre.x - key.frame.midX, centre.y - key.frame.midY))
                    if !key.frame.contains(centre) { outside.append("\(digit)") }
                }
                // Image to screen is one scale and offset for the whole window, so six digits show it as well as ten;
                // Vision skips a lone "0" or "3" on some keypads (RPN mode). A glyph's centre sits where the font puts
                // it, not at its key's centre, so the offset is reported, not judged: the exact mapping is the fixture's
                // row.
                return Measurement(worked: found >= 6 && noKey.isEmpty && outside.isEmpty,
                                   String(format: "%d/10 digits read, inside their keys; largest glyph-to-key-centre offset "
                                          + "%.2f pt (information: the ≤ 1.5 pt mapping is the fixture's row)", found, worst)
                                   + (noKey.isEmpty ? "" : "; no AX key \(noKey.joined(separator: ", "))")
                                   + (unread.isEmpty ? "" : "; OCR didn't read \(unread.joined(separator: ", ")) "
                                      + "(read: \(shot.text.map { "“\($0.text)”" }.prefix(20).joined(separator: " ")); "
                                      + String(format: "%.0f%% of the image one colour)", PixelMeasure.dominantShare(shot.image) * 100))
                                   + (outside.isEmpty ? "" : "; outside their keys: \(outside.joined(separator: ", "))"))
            } catch {
                return .unknown("capture or OCR failed: \(error)")
            }
        }
        await badgeRow("capture-badge", rows: rows, target: target, scoped: scoped)
        await row("ax-digits", in: rows, target: target) {
            var resolved = 0
            var misses: [String] = []
            for name in Self.digitNames {
                guard let key = await scoped.element(identifier: name) else { misses.append("\(name) missing"); continue }
                let hit = await scoped.actionableElement(at: CGPoint(x: key.frame.midX, y: key.frame.midY))
                if let hit, PixelMeasure.edgeError(hit.frame, key.frame) <= 1 { resolved += 1 } else { misses.append(name) }
            }
            return Measurement(worked: resolved == 10, "\(resolved)/10 digit keys found at their centres"
                               + (misses.isEmpty ? "" : "; missed \(misses.joined(separator: ", "))"))
        }
        await row("ax-identifier", in: rows, target: target) {
            await Self.identifierLookupRow(ScopedAccessibility(target: target), identifiers: Self.digitNames)
        }
        await row("menu-mark", in: rows, target: target) {
            let popups = { LiveWindowServer().onScreenWindows().filter { $0.pid == app.pid && $0.layer != 0 }.count }
            let before = popups()
            var times: [Double] = []
            var item: MenuItemInfo?
            for _ in 0..<5 {
                let (read, ms) = await timed { await scoped.menuItem(path: ["View", "RPN Mode"]) }
                item = read
                times.append(ms)
            }
            let median = times.sorted()[times.count / 2]
            let opened = popups() != before
            return Measurement(worked: item != nil && median <= 5 && !opened,
                               "RPN Mode \(item?.markChar == nil ? "unmarked" : "marked “\(item?.markChar ?? "")”") in "
                               + "\(Self.text(median)) ms median; menu window appeared: \(opened)", milliseconds: median)
        }
        guard launched else {
            skipRest(rows, reason: "Calculator was already running: bgcheck presses keys only in a Calculator it started")
            return
        }
        await row("calc-ax-press", in: rows, target: target) {
            await pressSeven(scoped: scoped, target: target) { key in
                await self.press(key, in: scoped) == AXError.success.rawValue
            }
        }
        await row("calc-posted-click", in: rows, target: target) {
            guard ProcessEvents.windowLocationAvailable else { return .unknown("CGEventSetWindowLocation is missing") }
            let posted = events(for: target)
            return await pressSeven(scoped: scoped, target: target) { key in
                guard let origin = self.windowOrigin(target.windowID) else { return false }
                return await posted.click(at: CGPoint(x: key.frame.midX, y: key.frame.midY), windowOrigin: origin)
            }
        }
        await quitLaunched(running, name: "Calculator", windowsAtStart: windows)
    }

    /// Presses Calculator's 7 key with `press`, times the display change, and puts the display back (Delete, or Clear
    /// and the old digits), as the probes did. Never changes the mode.
    private func pressSeven(scoped: ScopedAccessibility, target: TargetWindow,
                            _ press: (UIElement) async -> Bool) async -> Measurement {
        guard let seven = await scoped.element(identifier: "Seven"), let original = await calculatorDisplay(scoped) else {
            return .unknown("the 7 key or the display wasn't found")
        }
        let start = ContinuousClock.now
        guard await press(seven) else { return .skip("couldn't press: you're in Calculator, or posting is off") }
        var changedAfter: Double?
        while changedAfter == nil, start.duration(to: .now) < .milliseconds(500) {
            if let now = await calculatorDisplay(scoped), now != original { changedAfter = Self.ms(start.duration(to: .now)) }
            else { try? await Task.sleep(for: .milliseconds(5)) }
        }
        let (restored, how) = await restoreDisplay(original, scoped: scoped)
        guard let changedAfter else { return Measurement(worked: false, "the display didn't change; restored: \(how)") }
        return Measurement(worked: restored, "display changed \(Self.text(changedAfter)) ms after the press; restored: \(how)",
                           milliseconds: changedAfter)
    }

    /// The text of Calculator's display, read through Accessibility.
    func calculatorDisplay(_ scoped: ScopedAccessibility) async -> String? {
        await scoped.withTargetWindow { window -> String? in
            var queue = [window]
            var index = 0
            var display: AXUIElement?
            while index < queue.count, index < 400 {
                let element = queue[index]
                index += 1
                if (AX.string(AX.attribute(element, AX.identifier)) ?? "").contains("Display") { display = element; break }
                queue += AX.children(element, limit: 60)
            }
            guard let display else { return nil }
            var texts: [String] = []
            var inner = [display]
            var next = 0
            while next < inner.count, next < 100 {
                let element = inner[next]
                next += 1
                if AX.string(AX.attribute(element, AX.role)) == "AXStaticText", let value = AX.string(AX.attribute(element, AX.value)) {
                    texts.append(value)
                }
                inner += AX.children(element, limit: 30)
            }
            return texts.joined(separator: " | ")
        } ?? nil
    }

    /// Whether the display shows `original` again, and how; never quotes the display. Each key is pressed only while
    /// `mayAct` says yes (`press`), so a user who takes Calculator up mid-row stops it.
    private func restoreDisplay(_ original: String, scoped: ScopedAccessibility) async -> (Bool, String) {
        func pressKey(_ name: String) async {
            if let key = await scoped.element(identifier: name) { _ = await press(key, in: scoped) }
            try? await Task.sleep(for: .milliseconds(60))
        }
        await pressKey("Delete")
        try? await Task.sleep(for: .milliseconds(150))
        if await calculatorDisplay(scoped) == original { return (true, "yes (Delete)") }
        let digits = original.filter { $0.isNumber || $0 == "." }
        guard !digits.isEmpty, original.allSatisfy({ $0.isNumber || $0 == "." || $0.isWhitespace || $0 == "|" || $0.unicodeScalars.allSatisfy { $0.properties.isDefaultIgnorableCodePoint } }) else {
            return (false, "no: the display held more than a number")
        }
        await pressKey("Clear")
        await pressKey("AllClear")
        for character in digits {
            if character == "." { await pressKey("Decimal") } else if let digit = Int(String(character)) { await pressKey(Self.digitNames[digit]) }
        }
        try? await Task.sleep(for: .milliseconds(150))
        return await calculatorDisplay(scoped) == original ? (true, "yes (retyped)") : (false, "no: it doesn't show the old number")
    }

    // MARK: Safari

    static let safariPage = """
    <!doctype html><html><head><meta charset="utf-8"><title>Superdive bgcheck page</title></head>
    <body style="margin:24px;font:16px -apple-system;background:#ffffff">
    <button id="b" style="font-size:18px;width:220px;height:56px">Web button</button>
    <p id="status">status: not clicked</p>
    <input id="inp" aria-label="Web input" value="" style="font-size:18px;width:220px">
    <p id="log">log: none</p>
    <script>
    let n = 0;
    const st = document.getElementById('status'), lg = document.getElementById('log');
    document.getElementById('b').addEventListener('click', e => { n++; document.body.style.background = n % 2 ? '#1060ff' : '#ffffff';
      st.textContent = 'status: clicked ' + n + ' trusted=' + e.isTrusted; });
    document.addEventListener('mousedown', e => { lg.textContent = 'log: mousedown trusted=' + e.isTrusted; }, true);
    document.getElementById('inp').addEventListener('keydown', e => { lg.textContent = 'log: keydown trusted=' + e.isTrusted; }, true);
    </script></body></html>
    """

    func safariSuite() async {
        let rows = Self.safariRows
        let bundleID = "com.apple.Safari"
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
            skipRest(rows, reason: "Safari is running: bgcheck only drives a Safari it starts itself")
            return
        }
        guard let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            skipRest(rows, reason: "Safari isn't installed")
            return
        }
        guard options.intrusive else {
            skipRest(rows, reason: Self.launchReason("Safari"))
            return
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("superdive-bgcheck-\(getpid())")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("page.html")
        try? Self.safariPage.write(to: page, atomically: true, encoding: .utf8)

        var running: NSRunningApplication?
        var target: TargetWindow?
        var windows: Set<UInt32> = []
        // Judged against Safari once it runs: its page window must not land in front of the user's windows.
        await row("safari-launch", in: rows, target: nil, settle: .milliseconds(400)) {
            running = try? await launchInBackground(safariURL, opening: [page])
            guard let running else { return Measurement(worked: false, "Safari didn't start") }
            agentPID = running.processIdentifier
            let app = AppInfo(name: "Safari", bundleID: bundleID, pid: running.processIdentifier)
            target = await waitForWindow(of: app, title: "Superdive bgcheck page", timeout: .seconds(15))
            windows = Self.appWindows(app.pid)
            return Measurement(worked: target != nil && !running.isActive,
                               target.map { "page window \($0.windowID)" } ?? "the page window never appeared")
        }
        guard let running, let target else {
            skipRest(rows, reason: "Safari's page window isn't there")
            // A link the user opened meanwhile lands in this Safari: quit only when nobody took it up.
            if let running { await quitLaunched(running, name: "Safari", windowsAtStart: windows) }
            return
        }
        let scoped = ScopedAccessibility(target: target)
        func pageText(_ prefix: String) async -> String? {
            await scoped.withTargetWindow { window -> String? in
                var queue = [window]
                var index = 0
                while index < queue.count, index < 800 {
                    let element = queue[index]
                    index += 1
                    if AX.string(AX.attribute(element, AX.role)) == "AXStaticText",
                       let value = AX.string(AX.attribute(element, AX.value)), value.hasPrefix(prefix) { return value }
                    queue += AX.children(element, limit: 60)
                }
                return nil
            } ?? nil
        }
        func waitText(_ prefix: String, containing: String, timeout: Duration) async -> String? {
            let start = ContinuousClock.now
            while start.duration(to: .now) < timeout {
                if let text = await pageText(prefix), text.contains(containing) { return text }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }
        await row("web-press", in: rows, target: target) {
            guard let button = await scoped.element(role: "AXButton", label: "Web button") else { return .unknown("no web button") }
            let (code, ms) = await timed { await press(button, in: scoped) }
            // "status: not clicked" until the page handles the click.
            let status = await waitText("status: clicked ", containing: "trusted=", timeout: .seconds(1))
            return Measurement(worked: status?.contains("trusted=true") == true, "\(status ?? "no click") (AX \(code ?? -1))",
                               milliseconds: ms)
        }
        await row("web-focus-keys", in: rows, target: target) {
            guard let input = await scoped.element(role: "AXTextField", label: "Web input") else { return .unknown("no web input") }
            let code = await set(AX.focused, true, on: input, in: scoped)
            let (focused, focusText) = await webFocus(on: input, in: scoped, code: code)
            // Without verified focus the keys would go to the address bar (measured): never post then.
            guard focused else { return Measurement(worked: false, focusText + "; keys not posted") }
            guard await events(for: target).type("abc") else { return .skip("posting stopped: you're in Safari") }
            // The page takes the keys after they are posted: poll for the whole value.
            var value: String?
            let typed = ContinuousClock.now
            repeat {
                value = await scoped.withLiveElement(input) { AX.string(AX.attribute($0, AX.value)) } ?? nil
                if value != "abc" { try? await Task.sleep(for: .milliseconds(20)) }
            } while value != "abc" && typed.duration(to: .now) < .seconds(1)
            let log = await waitText("log:", containing: "keydown", timeout: .seconds(1))
            // Whether the field holds what was typed, never what it holds instead (the user may have typed there).
            return Measurement(worked: value == "abc" && log?.contains("trusted=true") == true,
                               focusText + "; value " + (value == "abc" ? "abc" : value.map { "not abc (\($0.count) characters)" }
                                                         ?? "unreadable") + "; \(log ?? "no keydown")")
        }
        await row("web-posted-click", in: rows, target: target) {
            guard let button = await scoped.element(role: "AXButton", label: "Web button"),
                  let origin = windowOrigin(target.windowID) else { return .unknown("no web button") }
            let before = await pageText("log:")
            guard await events(for: target).click(at: CGPoint(x: button.frame.midX, y: button.frame.midY), windowOrigin: origin) else {
                return .skip("posting stopped")
            }
            let after = await waitText("log:", containing: "mousedown", timeout: .milliseconds(800))
            return Measurement(worked: after != nil && after != before, after.map { "the page saw: \($0)" } ?? "nothing reached the page")
        }
        await row("q-web-fresh", in: rows, target: target) {
            // The question is about a covered page: one the user can see paints anyway.
            let (share, visible, frame) = visibleShare(target)
            guard let frame else { return .unknown("Safari's window isn't on screen") }
            if let reason = Self.notCovered(frame, visible: visible, name: "Safari's window") { return .skip(reason) }
            let eyes = WindowEyes(target: target, accessibility: scoped)
            guard let button = await scoped.element(role: "AXButton", label: "Web button"),
                  (try? await eyes.start()) != nil, let before = try? await MeasureCapture.window(through: eyes) else {
                await eyes.stop()
                return .unknown("capture failed")
            }
            _ = await press(button, in: scoped)
            let start = ContinuousClock.now
            while start.duration(to: .now) < .seconds(1) {
                if let now = try? await MeasureCapture.window(through: eyes),
                   PixelMeasure.changedFraction(before.image, now.image, frame: now.frame, in: now.frame) > 0.3 {
                    await eyes.stop()
                    return Measurement(worked: true, "repainted within \(Self.text(Self.ms(start.duration(to: .now)))) ms; "
                                       + "window \(Int(share * 100))% visible")
                }
            }
            await eyes.stop()
            return Measurement(worked: false, "the capture still showed the old page after 1 s")
        }
        await captureLatencyRow("capture-latency", rows: rows, target: target, scoped: scoped)
        await quitLaunched(running, name: "Safari", windowsAtStart: windows)
    }

    // MARK: Any app

    /// Read-only rows for any app (Chromium, Electron, Catalyst: open question 8). With `--intrusive` it is started in
    /// the background when it isn't running, and quit afterwards; an app the user already runs is only read.
    func bundleSuite(_ bundleID: String) async {
        let rows = Self.bundleRows
        let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map {
                FileManager.default.displayName(atPath: $0.path)
            } ?? bundleID
        guard let found = await startOrFind(bundleID, name: name, rowID: "app-target", in: rows) else { return }
        let (running, target, launched, windows) = found
        let app = target.app
        await row("app-class", in: rows, target: nil) {
            let appClass = AppClassifier.appClass(of: app, sensitiveApps: PilotSettings().sensitiveApps)
            return Measurement(worked: true, "\(appClass.rawValue)")
        }
        let scoped = ScopedAccessibility(target: target)
        await row("ax-tree", in: rows, target: target) {
            let elements = await scoped.summary(limit: 200).filter { $0.role != "AXMenuItem" }
            let content = elements.filter { !["AXWindow", "AXButton"].contains($0.role) || $0.label != nil }.count
            return Measurement(worked: content > 3, "\(elements.count) elements in the window walk"
                               + (content > 3 ? "" : ": looks opaque"))
        }
        await row("menu-read", in: rows, target: target) {
            let (items, ms) = await timed { await scoped.menuItems(limit: 400) }
            return Measurement(worked: !items.isEmpty, "\(items.count) menu items in \(Self.text(ms)) ms", milliseconds: ms)
        }
        await captureLatencyRow("capture-latency", rows: rows, target: target, scoped: scoped)
        if launched { await quitLaunched(running, name: name, windowsAtStart: windows) }
    }
}
