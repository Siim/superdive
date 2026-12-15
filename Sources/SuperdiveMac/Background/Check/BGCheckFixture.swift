import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SuperdiveCore

extension BGCheck {
    /// The fixture suite: the probe matrix, the BG3 and BG4 live checks, and the open questions.
    static let fixtureRows: [RowSpec] = [
        RowSpec("launch", "BG1", "launched through LaunchServices without activation", .works),
        // The probe matrix, expected to work.
        RowSpec("ax-press", "BG1", "AXPress on a button", .works),
        RowSpec("posted-click", "BG1", "posted click, field 51 + window location, on a first-mouse button", .works),
        RowSpec("menu-item", "BG1", "enabled menu item by AX path, its menu never opened", .works),
        RowSpec("web-press", "BG1", "AXPress on the web page's button", .works),
        RowSpec("web-focus-keys", "BG1", "AX focus, then posted keys, into the web page's input", .works),
        RowSpec("posted-keys", "BG1",
                "posted keys with field 51 into the key window's field, the window isKeyWindow() names", .works),
        // Keys follow the app's key (and main) window, not field 51: "hello" aimed at the second window went into the
        // main window's field (measured twice), as the design didn't expect. BackgroundPolicy lets keys aim only at a
        // window isKeyWindow() says yes to, so the row also checks it says yes where they landed and no elsewhere.
        RowSpec("posted-keys-follow-key-window", "BG1",
                "posted keys with field 51 set to the second window land in the key window, where isKeyWindow() is "
                    + "true, not the second, where it is false", .works),
        // The probe matrix, expected to fail.
        RowSpec("posted-click-refused", "BG1", "posted click on a view that refuses first mouse", .fails),
        RowSpec("posted-click-no-location", "BG1", "posted click without the window location", .fails),
        RowSpec("posted-cmd-n", "BG1", "posted ⌘N to the inactive app", .fails),
        RowSpec("menu-disabled", "BG1", "AXPress on a disabled menu item", .fails),
        RowSpec("web-posted-click", "BG1", "posted mouse events to the web view", .fails),
        // BG3: per-window capture.
        RowSpec("capture-latency", "BG3", "window capture, warm p50 ≤ 45 ms", .works),
        RowSpec("capture-geometry", "BG3", "boxes in WindowEyes' pixels map to AX frames within 1.5 pt", .works),
        RowSpec("capture-covered", "BG3", "a covered window's capture shows the window, < 5% equals the screen", .works),
        RowSpec("capture-badge", "BG3", "no badge window while capturing", .works),
        RowSpec("capture-moved", "BG3", "the capture after a move uses the new origin", .works),
        RowSpec("capture-minimized", "BG3", "a minimized window throws instead of a stale image", .works, intrusive: true),
        // BG4: Accessibility scoped to the target.
        RowSpec("ax-containment", "BG4", "tree containment finds each control at its centre", .works),
        RowSpec("ax-identifier", "BG4", "identifier lookup ≤ 5 ms", .works),
        RowSpec("menu-mark", "BG4", "menu mark read ≤ 5 ms, menu never opened", .works),
        RowSpec("focus-scoped", "BG4", "the app's own focus differs from the system focus", .works),
        // Open questions (docs/background-mode.md, "Open questions for the live harness").
        RowSpec("q-scroll-ax-visible", "BG1", "scroll by AXScrollToVisible", .question),
        RowSpec("q-scroll-ax-bar", "BG1", "scroll by the AX scroll-bar value", .question),
        RowSpec("q-scroll-posted-wheel", "BG1", "scroll by a posted wheel, field 51 + window location", .question),
        RowSpec("q-double-click", "BG1", "posted double-click", .question),
        RowSpec("q-right-click", "BG1", "posted right-click (no context menu)", .question),
        RowSpec("q-context-menu", "BG1", "posted right-click on a context menu: does it take the keyboard?", .question,
                intrusive: true),
        RowSpec("q-popup-press", "BG1", "AXPress on a pop-up button: does its menu take the keyboard?", .question,
                intrusive: true),
        RowSpec("q-sheet-capture", "BG1", "does the window capture include an attached sheet?", .question, intrusive: true),
        RowSpec("q-ax-hit-test", "BG1", "element at a point, asked of the covered app's own element", .question),
        RowSpec("q-secure-input", "BG1", "posted keys while another app holds secure input", .question, intrusive: true),
        RowSpec("q-other-space", "BG1", "AXPress and keys on another Space", .question),
        RowSpec("q-web-fresh", "BG1", "covered web content repaints in captures", .question),
        RowSpec("q-capture-cpu", "BG1", "CPU of window captures at 10 Hz", .question),
        // AXMain made the second window key and the keys landed there, but it raised the window past 12 of the user's
        // windows (measured), so it is opt-in.
        RowSpec("q-keys-ax-main", "BG1", "AXMain on the second window, then posted keys: where do they go?", .question,
                intrusive: true),
    ]

    func fixtureSuite() async {
        let rows = Self.fixtureRows
        let bundle: URL
        do {
            bundle = try FixtureBundle.locate(explicit: options.fixturePath, executable: options.executable)
        } catch {
            skipRest(rows, reason: "\(error)")
            return
        }
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("superdive-fixture-\(getpid()).log")
        // The log holds only the fixture's own events and the test text bgcheck typed. Kept when a row failed.
        defer {
            if report.passed { try? FileManager.default.removeItem(at: logURL) } else { report.notes.append("Fixture log: \(logURL.path)") }
        }

        // Launch, judged like any row: the fixture must never become active, and nothing of the user's may change.
        var session: FixtureSession?
        var launchError: String?
        await row("launch", in: rows, target: nil, settle: .milliseconds(500)) {
            do {
                let started = try await FixtureSession.launch(bundle: bundle, logURL: logURL)
                session = started
                fixture = started
                agentPID = started.pid
                let active = started.activations
                return Measurement(worked: active == 0,
                                   "ready in \(Self.text(Self.ms(started.launchTime))) ms, web page \(started.webLoaded ? "loaded" : "NOT loaded"), "
                                   + "became active \(active) times (a Dock icon shows for a few seconds)",
                                   milliseconds: Self.ms(started.launchTime))
            } catch {
                launchError = "\(error)"
                return Measurement(worked: false, "\(error)")
            }
        }
        guard let session else {
            skipRest(rows, reason: "the fixture didn't start: \(launchError ?? "unknown")")
            return
        }
        let app = AppInfo(name: "Superdive Fixture", bundleID: FixtureBundle.bundleID, pid: session.pid)
        let main = TargetWindow(app: app, windowID: session.mainWindow)
        let second = TargetWindow(app: app, windowID: session.secondWindow)
        let scoped = ScopedAccessibility(target: main)
        let scoped2 = ScopedAccessibility(target: second)
        report.notes.append("Fixture pid \(session.pid), windows \(main.windowID) and \(second.windowID); main window "
                            + "\(Int(visibleShare(main).share * 100))% visible")

        await fixtureAccessibilityRows(rows, session: session, main: main, scoped: scoped)
        await fixtureCaptureRows(rows, main: main, scoped: scoped)
        await fixtureMatrixRows(rows, session: session, main: main, second: second, scoped: scoped)
        await fixtureQuestionRows(rows, session: session, main: main, scoped: scoped)
        await keysAfterAXMainRow(rows, session: session, main: main, second: second, scoped: scoped, scoped2: scoped2)
        await row("capture-minimized", in: rows, target: second) {
            guard await scoped2.withTargetWindow({ _ in true }) == true else { return .unknown("second window not found") }
            let eyes = WindowEyes(target: second, accessibility: scoped2)
            guard (try? await eyes.start()) != nil, (try? await eyes.observe(after: nil, detail: .glance)) != nil else {
                return .unknown("capture didn't start")
            }
            let code: Int32
            do {
                guard let changed = try await change(windowOf: scoped2, {
                    AXUIElementSetAttributeValue($0, AX.minimized as CFString, kCFBooleanTrue).rawValue
                }) else {
                    await eyes.stop()
                    return .unknown("second window not found")
                }
                code = changed
            } catch {
                await eyes.stop()
                return .skip("stopped: you're in the fixture")
            }
            var minimized = false
            for _ in 0..<50 where !minimized {
                minimized = await scoped2.isMinimized() == true
                try? await Task.sleep(for: .milliseconds(20))
            }
            do {
                _ = try await eyes.observe(after: .now, detail: .glance)
                await eyes.stop()
                return Measurement(worked: false, "minimized (AX \(code)): the look returned an image")
            } catch {
                await eyes.stop()
                // Left minimized: the fixture quits next, taking the window with it.
                return Measurement(worked: minimized && "\(error)".contains("minimized"), "minimized=\(minimized); the look threw: \(error)")
            }
        }
        await session.terminate()
        fixture = nil
        skipRest(rows, reason: "not run")
    }

    // MARK: BG4

    private func fixtureAccessibilityRows(_ rows: [RowSpec], session: FixtureSession, main: TargetWindow,
                                          scoped: ScopedAccessibility) async {
        await row("ax-containment", in: rows, target: main) {
            var misses: [String] = []
            var found = 0
            var times: [Double] = []
            for id in ["press", "firstMouse", "field", "secure", "popup", "showSheet"] {
                guard let element = await scoped.element(identifier: "fixture.\(id)") else {
                    misses.append("\(id) not in the tree")
                    continue
                }
                let centre = CGPoint(x: element.frame.midX, y: element.frame.midY)
                let (hit, ms) = await timed { await scoped.actionableElement(at: centre) }
                times.append(ms)
                if let hit, PixelMeasure.edgeError(hit.frame, element.frame) <= 1 { found += 1 } else {
                    misses.append("\(id) → \(hit.map { "\($0.role) \($0.label ?? "")" } ?? "nothing")")
                }
            }
            let median = times.sorted()[safe: times.count / 2] ?? 0
            return Measurement(worked: misses.isEmpty && found == 6,
                               "\(found)/6 controls found at their centres (median \(Self.text(median)) ms)"
                               + (misses.isEmpty ? "" : "; missed: " + misses.joined(separator: ", ")),
                               milliseconds: median)
        }
        await row("ax-identifier", in: rows, target: main) {
            await Self.identifierLookupRow(ScopedAccessibility(target: main), identifiers: ["fixture.press", "fixture.field", "fixture.secure",
                                                                  "fixture.popup", "fixture.firstMouse"])
        }
        await row("menu-mark", in: rows, target: main) {
            let menusBefore = menuWindows(of: main.app.pid)
            var times: [Double] = []
            var item: MenuItemInfo?
            for _ in 0..<5 {
                let (read, ms) = await timed { await scoped.menuItem(path: ["Fixture", "Checked Mode"]) }
                item = read
                times.append(ms)
            }
            let median = times.sorted()[times.count / 2]
            // Opened means a menu window on screen; AppKit also tells its delegate a menu "will open" when only read.
            let opened = menuWindows(of: main.app.pid) > menusBefore
            return Measurement(worked: item?.markChar != nil && median <= 5 && !opened,
                               "Fixture > Checked Mode mark “\(item?.markChar ?? "none")” in \(Self.text(median)) ms median; "
                               + "menu opened: \(opened)", milliseconds: median)
        }
        await row("focus-scoped", in: rows, target: main) {
            // Each fixture window has a text field as its first responder; the app's own focus is in one of them.
            let field = await scoped.element(identifier: "fixture.field")
            let field2 = await ScopedAccessibility(target: TargetWindow(app: main.app, windowID: session.secondWindow))
                .element(identifier: "fixture.field2")
            let focused = await scoped.focusedElement()
            let system = await finder.userPIDs()
            let matches = focused.map { focus in
                [field, field2].contains { $0.map { PixelMeasure.edgeError(focus.frame, $0.frame) <= 2 } ?? false }
            } ?? false
            return Measurement(worked: matches && !system.contains(main.app.pid),
                               "the fixture's own focus: \(focused.map { "\($0.role) \($0.label ?? "")" } ?? "none"); "
                               + "the user's apps (front, keyboard): pids \(system.sorted())")
        }
    }

    // MARK: BG3

    private func fixtureCaptureRows(_ rows: [RowSpec], main: TargetWindow, scoped: ScopedAccessibility) async {
        await captureLatencyRow("capture-latency", rows: rows, target: main, scoped: scoped)
        await row("capture-geometry", in: rows, target: main) {
            // The fixture's red and blue boxes, found in the pixels WindowEyes hands to grounding and mapped through its
            // frame, against their AX frames.
            guard let red = await scoped.element(identifier: "fixture.noFirstMouse"),
                  let blue = await scoped.element(identifier: "fixture.clickTarget") else {
                return .unknown("boxes not in the AX tree")
            }
            do {
                let shot = try await MeasureCapture.window(main, scoped: scoped)
                let size = CGSize(width: shot.image.width, height: shot.image.height)
                var errors: [CGFloat] = []
                var misses: [String] = []
                for (name, color, element) in [("red", (255, 0, 0), red), ("blue", (0, 0, 255), blue)] {
                    guard let box = PixelMeasure.box(of: (color.0, color.1, color.2), in: shot.image) else {
                        return .unknown("the \(name) box wasn't found in the image")
                    }
                    let found = PixelMeasure.global(box, imageSize: size, frame: shot.frame)
                    let error = PixelMeasure.edgeError(found, element.frame)
                    errors.append(error)
                    if error > 1.5 { misses.append("\(name) at \(Self.rect(found)), AX \(Self.rect(element.frame))") }
                }
                let worst = errors.max() ?? .infinity
                return Measurement(worked: worst <= 1.5, String(format: "largest edge error %.2f pt; target ≤ 1.5 pt", worst)
                                   + (misses.isEmpty ? "" : "; " + misses.joined(separator: "; ")
                                      + "; image \(shot.image.width)×\(shot.image.height) for window \(Self.rect(shot.frame))"))
            } catch {
                return .unknown("capture failed: \(error)")
            }
        }
        await coveredCaptureRow("capture-covered", rows: rows, target: main, scoped: scoped)
        await badgeRow("capture-badge", rows: rows, target: main, scoped: scoped)
        await row("capture-moved", in: rows, target: main) {
            // The fixture's own window moves 40 pt right (by AX on the test app, never the user's), then back.
            guard let start = windowOrigin(main.windowID) else { return .unknown("no window") }
            let eyes = WindowEyes(target: main, accessibility: scoped)
            guard (try? await eyes.start()) != nil else { return .unknown("capture didn't start") }
            let moved = CGPoint(x: start.x + 40, y: start.y)
            do {
                guard try await change(windowOf: scoped, { window in
                    var point = moved
                    return AXUIElementSetAttributeValue(window, AX.position as CFString, AXValueCreate(.cgPoint, &point)!).rawValue
                }) != nil else {
                    await eyes.stop()
                    return .unknown("the window isn't in the AX tree")
                }
            } catch {
                await eyes.stop()
                return .skip("stopped: you're in the fixture")
            }
            try? await Task.sleep(for: .milliseconds(150))
            let frame = (try? await eyes.observe(after: .now, detail: .glance))?.frame.displayFrame
            _ = try? await change(windowOf: scoped) { window in
                var point = start
                return AXUIElementSetAttributeValue(window, AX.position as CFString, AXValueCreate(.cgPoint, &point)!).rawValue
            }
            await eyes.stop()
            guard let frame else { return .unknown("no capture after the move") }
            let error = hypot(frame.minX - moved.x, frame.minY - moved.y)
            return Measurement(worked: error <= 1, String(format: "origin after the move (%.0f, %.0f), expected (%.0f, %.0f)",
                                                          frame.minX, frame.minY, moved.x, moved.y))
        }
    }

    // MARK: BG1 matrix

    private func fixtureMatrixRows(_ rows: [RowSpec], session: FixtureSession, main: TargetWindow, second: TargetWindow,
                                   scoped: ScopedAccessibility) async {
        let log = session.log
        let posted = events(for: main)
        let scoped2 = ScopedAccessibility(target: second)
        /// What `isKeyWindow()` says for each window, the read BG7 passes to the policy.
        func keyWindows() async -> (main: Bool?, second: Bool?, text: String) {
            let (inMain, inSecond) = (await scoped.isKeyWindow(), await scoped2.isKeyWindow())
            func say(_ value: Bool?) -> String { value.map { "\($0)" } ?? "unknown" }
            return (inMain, inSecond, "isKeyWindow: main \(say(inMain)), second \(say(inSecond))")
        }
        /// Where posted text landed after `mark`: the main window's field, the second window's, both or neither.
        func landed(after mark: Int, text: String) async -> (main: Bool, second: Bool) {
            let main = await log.wait(after: mark, timeout: .seconds(1)) {
                $0.name == "text" && $0["id"] == "field" && ($0["value"] ?? "").hasSuffix(text)
            } != nil
            // The keys all go one way: once the main field has them, or a second has passed, the rest has arrived.
            let second = log.events(after: mark).contains { $0.name == "text" && $0["id"] == "field2" }
            return (main, second)
        }
        // Keys first, before any click could make AppKit pick a window to make key.
        await row("posted-keys", in: rows, target: main) {
            let key = await keyWindows()
            let mark = log.mark
            let (sent, ms) = await timed { await posted.type("abc") }
            guard sent else { return .skip("posting stopped: you're in the fixture") }
            let (inMain, inSecond) = await landed(after: mark, text: "abc")
            return Measurement(worked: inMain && !inSecond && key.main == true,
                               (inMain ? "“abc” landed in the main window's field, typed in \(Self.text(ms)) ms"
                                   : "the main window's field didn't get “abc”") + "; second window touched: \(inSecond); "
                               + key.text, milliseconds: ms)
        }
        await row("posted-keys-follow-key-window", in: rows, target: second) {
            let key = await keyWindows()
            let mark = log.mark
            let (sent, ms) = await timed { await events(for: second).type("hello") }
            guard sent else { return .skip("posting stopped: you're in the fixture") }
            let (inMain, inSecond) = await landed(after: mark, text: "hello")
            let last = log.events(after: mark).last { $0.name == "text" && $0["id"] == "field2" }?["value"]
            let windows = await mainAndFocusedWindows(scoped)
            // The policy's read must agree with where the keys went: yes for the window that got them, no for the one
            // field 51 named.
            return Measurement(worked: inMain && !inSecond && key.main == true && key.second == false,
                               (inMain ? "“hello” aimed at the second window landed in the key window's field" : "the key "
                                   + "window's field didn't get “hello”") + "; second window got \(last.map { "“\($0)”" } ?? "nothing"); "
                               + "\(windows), second \(second.windowID); \(key.text)",
                               milliseconds: ms)
        }
        await row("ax-press", in: rows, target: main) {
            guard let button = await scoped.element(identifier: "fixture.press") else { return .unknown("no Press button") }
            let mark = log.mark
            let (code, ms) = await timed { await press(button, in: scoped) }
            guard let (event, after) = await log.wait(after: mark, timeout: .seconds(1), { $0.name == "button" && $0["id"] == "press" }) else {
                return Measurement(worked: false, "AX returned \(code ?? -1); the fixture saw no press", milliseconds: ms)
            }
            return Measurement(worked: !event.wasActive, "pressed (AX \(code ?? -1)), seen \(Self.text(Self.ms(after))) ms after the call; "
                               + "fixture active: \(event.wasActive)", milliseconds: ms)
        }
        await row("posted-click", in: rows, target: main) {
            guard ProcessEvents.windowLocationAvailable else { return .unknown("CGEventSetWindowLocation is missing") }
            guard let button = await scoped.element(identifier: "fixture.firstMouse"), let origin = windowOrigin(main.windowID) else {
                return .unknown("no First mouse button")
            }
            let mark = log.mark
            let (sent, ms) = await timed { await posted.click(at: CGPoint(x: button.frame.midX, y: button.frame.midY), windowOrigin: origin) }
            guard sent else { return .skip("posting stopped: you're in the fixture") }
            let seen = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "button" && $0["id"] == "firstMouse" }
            return Measurement(worked: seen.map { !$0.0.wasActive } ?? false,
                               seen.map { "pressed, seen \(Self.text(Self.ms($0.1))) ms after posting" } ?? "no press reached the button",
                               milliseconds: ms)
        }
        await row("menu-item", in: rows, target: main) {
            guard let item = await scoped.menuItem(path: ["Fixture", "Enabled Item"]) else { return .unknown("no Fixture > Enabled Item") }
            let mark = log.mark
            let menusBefore = menuWindows(of: main.app.pid)
            let (code, ms) = await timed { await press(item.element, in: scoped) }
            let seen = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "menu" && $0["id"] == "fixture.enabled" }
            let opened = menuWindows(of: main.app.pid) > menusBefore
            return Measurement(worked: seen != nil && !opened,
                               "AX \(code ?? -1) in \(Self.text(ms)) ms; "
                               + (seen.map { "ran \(Self.text(Self.ms($0.1))) ms later" } ?? "never ran") + "; menu opened: \(opened)",
                               milliseconds: ms)
        }
        await row("web-press", in: rows, target: main) {
            guard let button = await find({ await scoped.element(role: "AXButton", label: "Web button") }) else {
                return .unknown("no web button in the AX tree")
            }
            let mark = log.mark
            let (code, ms) = await timed { await press(button, in: scoped) }
            let seen = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "web" && $0["kind"] == "click" && $0["target"] == "b" }
            return Measurement(worked: seen?.0["trusted"] == "true",
                               seen.map { "click trusted=\($0.0["trusted"] ?? "?"), page focus \($0.0["focus"] ?? "?") (AX \(code ?? -1))" }
                                   ?? "no click reached the page (AX \(code ?? -1))",
                               milliseconds: ms)
        }
        await row("web-focus-keys", in: rows, target: main) {
            guard let input = await find({ await scoped.element(role: "AXTextField", label: "Web input") }) else {
                return .unknown("no web input in the AX tree")
            }
            let mark = log.mark
            let code = await set(AX.focused, true, on: input, in: scoped)
            // Keys go only after focus is verified through Accessibility, as the background hands can check it: the
            // app's own AXFocusedUIElement (Safari took 405 ms), or AXFocused read back on the input itself. The page's
            // own focusin is reported, but a real page doesn't send it to Superdive.
            let (focus, focusText) = await webFocus(on: input, in: scoped, code: code) {
                log.read()
                return log.events(after: mark).contains { $0.name == "web" && $0["kind"] == "focus" && $0["target"] == "inp" }
            }
            guard focus else {
                return Measurement(worked: false, focusText + "; keys not posted, as the background hands wouldn't; "
                                   + (await mainAndFocusedWindows(scoped)))
            }
            let (sent, ms) = await timed { await posted.type("abc") }
            guard sent else { return .skip("posting stopped: you're in the fixture") }
            let value = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "web" && $0["kind"] == "input" && $0["value"] == "abc" }
            let keys = log.events(after: mark).filter { $0.name == "web" && $0["kind"] == "keydown" }
            let trusted = !keys.isEmpty && keys.allSatisfy { $0["trusted"] == "true" }
            return Measurement(worked: value != nil && trusted,
                               focusText + "; \(keys.count) keydowns, all trusted: \(trusted); "
                               + "value \(value != nil ? "“abc”" : "not “abc”")", milliseconds: ms)
        }

        // Expected to fail.
        await row("posted-click-refused", in: rows, target: main) {
            guard let box = await scoped.element(identifier: "fixture.noFirstMouse"), let origin = windowOrigin(main.windowID) else {
                return .unknown("no box")
            }
            let mark = log.mark
            guard await posted.click(at: CGPoint(x: box.frame.midX, y: box.frame.midY), windowOrigin: origin) else {
                return .skip("posting stopped: you're in the fixture")
            }
            try? await Task.sleep(for: .milliseconds(600))
            log.read()
            let asked = log.events(after: mark).contains { $0.name == "firstMouse" && $0["id"] == "noFirstMouse" }
            let down = log.events(after: mark).contains { $0.name == "mouseDown" && $0["id"] == "noFirstMouse" }
            return Measurement(worked: down, down ? "the view got the click" : asked
                               ? "the view refused first mouse and the click was swallowed" : "nothing reached the view")
        }
        await row("posted-click-no-location", in: rows, target: main) {
            guard let button = await scoped.element(identifier: "fixture.press") else { return .unknown("no Press button") }
            let mark = log.mark
            guard await posted.click(at: CGPoint(x: button.frame.midX, y: button.frame.midY), windowOrigin: nil) else {
                return .skip("posting stopped: you're in the fixture")
            }
            try? await Task.sleep(for: .milliseconds(600))
            log.read()
            let pressed = log.events(after: mark).contains { $0.name == "button" && $0["id"] == "press" }
            let landed = log.events(after: mark).first { $0.name == "nsevent" && $0["type"] == "1" }
            return Measurement(worked: pressed, pressed ? "the button was pressed"
                               : "not pressed; AppKit saw the mouse-down at (\(landed?["x"] ?? "?"), \(landed?["y"] ?? "?")) in the window")
        }
        await row("posted-cmd-n", in: rows, target: main) {
            let mark = log.mark
            guard await posted.press(KeyChord(modifiers: [.command], key: "n")) else { return .skip("posting stopped") }
            let seen = await log.wait(after: mark, timeout: .seconds(2)) { $0.name == "menu" && $0["id"] == "file.new" }
            return Measurement(worked: seen != nil, seen != nil ? "File > New ran" : "nothing within 2 s")
        }
        await row("menu-disabled", in: rows, target: main) {
            guard let item = await scoped.menuItem(path: ["Fixture", "Disabled Item"]) else { return .unknown("no Fixture > Disabled Item") }
            let mark = log.mark
            let code = await press(item.element, in: scoped)
            let seen = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "menu" && $0["id"] == "fixture.disabled" }
            return Measurement(worked: seen != nil, "AXEnabled \(item.isEnabled); AXPress returned \(code ?? -1)"
                               + (code == 0 ? " (success)" : "") + (seen != nil ? "; it ran" : "; no effect"))
        }
        await row("web-posted-click", in: rows, target: main) {
            guard let button = await find({ await scoped.element(role: "AXButton", label: "Web button") }),
                  let origin = windowOrigin(main.windowID) else {
                return .unknown("no web button")
            }
            let mark = log.mark
            guard await posted.click(at: CGPoint(x: button.frame.midX, y: button.frame.midY), windowOrigin: origin) else {
                return .skip("posting stopped: you're in the fixture")
            }
            let seen = await log.wait(after: mark, timeout: .milliseconds(800)) {
                $0.name == "web" && ($0["kind"] == "mousedown" || $0["kind"] == "click")
            }
            return Measurement(worked: seen != nil, seen.map { "the page saw \($0.0["kind"] ?? "?")" } ?? "nothing reached the page")
        }
    }

    // MARK: Open questions

    private func fixtureQuestionRows(_ rows: [RowSpec], session: FixtureSession, main: TargetWindow,
                                     scoped: ScopedAccessibility) async {
        let log = session.log
        let posted = events(for: main)
        func scrollBar(_ value: Double) async -> Int32? {
            guard let area = await scoped.element(identifier: "fixture.scroll"), await mayAct(in: scoped) else { return nil }
            return await scoped.withLiveElement(area) { area in
                guard let bar = AX.element(AX.attribute(area, AX.verticalScrollBar)) else { return Int32(-1) }
                return AXUIElementSetAttributeValue(bar, AX.value as CFString, NSNumber(value: value)).rawValue
            } ?? nil
        }
        /// The scroll position the view reached after `mark`, once it left the top.
        func scrolled(after mark: Int) async -> String? {
            await log.wait(after: mark, timeout: .milliseconds(600)) {
                $0.name == "scrolled" && (Double($0["y"] ?? "") ?? 0) > 0
            }.map { $0.0["y"] ?? "?" }
        }
        await row("q-scroll-ax-visible", in: rows, target: main) {
            _ = await scrollBar(0)
            try? await Task.sleep(for: .milliseconds(250))
            log.read()
            guard let bottom = await scoped.element(identifier: "fixture.scrollTarget") else { return .unknown("no Bottom button") }
            let mark = log.mark
            let code = await press(bottom, in: scoped, action: "AXScrollToVisible")
            let y = await scrolled(after: mark)
            return Measurement(worked: y != nil, y.map { "scrolled to y \($0) (AX \(code ?? -1))" } ?? "no scroll (AX \(code ?? -1))")
        }
        await row("q-scroll-ax-bar", in: rows, target: main) {
            _ = await scrollBar(0)
            try? await Task.sleep(for: .milliseconds(250))
            log.read()
            let mark = log.mark
            let code = await scrollBar(1)
            let y = await scrolled(after: mark)
            return Measurement(worked: y != nil, y.map { "scrolled to y \($0) (AX \(code ?? -1))" } ?? "no scroll (AX \(code ?? -1))")
        }
        await row("q-scroll-posted-wheel", in: rows, target: main) {
            _ = await scrollBar(0)
            try? await Task.sleep(for: .milliseconds(250))
            log.read()
            guard let area = await scoped.element(identifier: "fixture.scroll"), let origin = windowOrigin(main.windowID) else {
                return .unknown("no scroll view")
            }
            let mark = log.mark
            guard await posted.scroll(at: CGPoint(x: area.frame.midX, y: area.frame.midY), lines: -5, windowOrigin: origin) else {
                return .skip("posting stopped")
            }
            let y = await scrolled(after: mark)
            let arrived = log.events(after: mark).contains { $0.name == "nsevent" && $0["type"] == "22" }
            return Measurement(worked: y != nil, (y.map { "scrolled to y \($0)" } ?? "no scroll") + "; wheel event reached the app: \(arrived)")
        }
        await row("q-double-click", in: rows, target: main) {
            guard let box = await scoped.element(identifier: "fixture.clickTarget"), let origin = windowOrigin(main.windowID) else {
                return .unknown("no box")
            }
            let mark = log.mark
            guard await posted.click(at: CGPoint(x: box.frame.midX, y: box.frame.midY), windowOrigin: origin, count: 2) else {
                return .skip("posting stopped")
            }
            let double = await log.wait(after: mark, timeout: .milliseconds(600)) {
                $0.name == "mouseDown" && $0["id"] == "clickTarget" && $0["clicks"] == "2"
            }
            let downs = log.events(after: mark).filter { $0.name == "mouseDown" && $0["id"] == "clickTarget" }.count
            return Measurement(worked: double != nil, double != nil ? "a double click (click count 2) arrived"
                               : "\(downs) mouse-downs, none with click count 2")
        }
        await row("q-right-click", in: rows, target: main) {
            guard let box = await scoped.element(identifier: "fixture.clickTarget"), let origin = windowOrigin(main.windowID) else {
                return .unknown("no box")
            }
            let mark = log.mark
            guard await posted.click(at: CGPoint(x: box.frame.midX, y: box.frame.midY), windowOrigin: origin, button: .right) else {
                return .skip("posting stopped")
            }
            let seen = await log.wait(after: mark, timeout: .milliseconds(600)) { $0.name == "rightMouseDown" && $0["id"] == "clickTarget" }
            return Measurement(worked: seen != nil, seen != nil ? "the right-click arrived" : "nothing arrived")
        }
        await row("q-context-menu", in: rows, target: main, settle: .milliseconds(400)) {
            guard let box = await scoped.element(identifier: "fixture.contextMenu"), let origin = windowOrigin(main.windowID) else {
                return .unknown("no box")
            }
            let mark = log.mark
            guard await posted.click(at: CGPoint(x: box.frame.midX, y: box.frame.midY), windowOrigin: origin, button: .right) else {
                return .skip("posting stopped")
            }
            let theft = await focusTheft(by: main.app.pid, for: .milliseconds(700))
            log.read()
            let opened = log.events(after: mark).contains { $0.name == "menuOpened" && $0["menu"] == "Context" }
            return Self.stealing(theft, Measurement(worked: opened, "menu opened: \(opened); took the keyboard: "
                               + (theft.map { "yes, after \(Self.text($0)) ms (the fixture closes its menus after 150 ms)" } ?? "no")))
        }
        await row("q-popup-press", in: rows, target: main, settle: .milliseconds(400)) {
            guard let popup = await scoped.element(identifier: "fixture.popup") else { return .unknown("no pop-up") }
            let mark = log.mark
            let code = await press(popup, in: scoped)
            let theft = await focusTheft(by: main.app.pid, for: .milliseconds(700))
            log.read()
            let opened = log.events(after: mark).contains { $0.name == "menuOpened" }
            return Self.stealing(theft, Measurement(worked: opened, "AX \(code ?? -1); menu opened: \(opened); took the keyboard: "
                               + (theft.map { "yes, after \(Self.text($0)) ms" } ?? "no")))
        }
        await row("q-sheet-capture", in: rows, target: main, settle: .milliseconds(300)) {
            guard let show = await scoped.element(identifier: "fixture.showSheet") else { return .unknown("no Show sheet button") }
            let windowsBefore = Set(LiveWindowServer().onScreenWindows().filter { $0.pid == main.app.pid }.map(\.id))
            guard let before = try? await MeasureCapture.window(main, scoped: scoped) else { return .unknown("capture failed") }
            let mark = log.mark
            _ = await press(show, in: scoped)
            guard await log.wait(after: mark, timeout: .seconds(1), { $0.name == "sheet" && $0["state"] == "showing" }) != nil else {
                return .unknown("the sheet didn't show")
            }
            try? await Task.sleep(for: .milliseconds(400))
            let after = try? await MeasureCapture.window(main, scoped: scoped)
            let newWindows = LiveWindowServer().onScreenWindows().filter { $0.pid == main.app.pid && !windowsBefore.contains($0.id) }
            // The sheet hangs from the top centre of the window: 300 × 120 points.
            let frame = before.frame
            let sheetArea = CGRect(x: frame.midX - 150, y: frame.minY + 28, width: 300, height: 120)
            let changed = after.map { PixelMeasure.changedFraction(before.image, $0.image, frame: frame, in: sheetArea) } ?? 0
            if let close = await scoped.element(identifier: "fixture.closeSheet") { _ = await press(close, in: scoped) }
            _ = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "sheet" && $0["state"] == "closed" }
            return Measurement(worked: changed > 0.2, String(format: "%.0f%% of the sheet's area changed in the capture; ", changed * 100)
                               + (newWindows.isEmpty ? "no separate window" : "separate windows \(newWindows.map(\.id))"))
        }
        await row("q-ax-hit-test", in: rows, target: main) {
            guard let button = await scoped.element(identifier: "fixture.press") else { return .unknown("no Press button") }
            let centre = CGPoint(x: button.frame.midX, y: button.frame.midY)
            // The question is about a covered window: a visible point answers nothing about it.
            if let reason = Self.notCovered(centre, visible: visibleShare(main).region, name: "the Press button's centre") {
                return .skip(reason)
            }
            let hit = await scoped.appScopedElement(at: centre)
            let right = hit.map { PixelMeasure.edgeError($0.frame, button.frame) <= 1 } ?? false
            return Measurement(worked: right, (right ? "found Press" : "found \(hit.map { "\($0.role) \($0.label ?? "")" } ?? "nothing")")
                               + " at a covered point")
        }
        await row("q-secure-input", in: rows, target: main) {
            guard let field = await scoped.element(identifier: "fixture.field") else { return .unknown("no field") }
            // The web rows left the window's focus in the page: keys that don't reach the field say nothing about
            // secure input unless they were aimed at it.
            let code = await set(AX.focused, true, on: field, in: scoped)
            let (focused, focusText) = await webFocus(on: field, in: scoped, code: code)
            guard focused else { return .unknown("the field's focus couldn't be verified: " + focusText) }
            EnableSecureEventInput()
            defer { DisableSecureEventInput() }
            let on = IsSecureEventInputEnabled()
            let mark = log.mark
            guard await posted.type("xyz") else { return .skip("posting stopped") }
            let seen = await log.wait(after: mark, timeout: .seconds(1)) { $0.name == "text" && $0["id"] == "field" && ($0["value"] ?? "").hasSuffix("xyz") }
            return Measurement(worked: seen != nil, "secure input on: \(on); the keys \(seen != nil ? "arrived" : "didn't arrive")")
        }
        await row("q-other-space", in: rows, target: main) {
            .skip("not automated: needs a fixture window on another Space")
        }
        await row("q-web-fresh", in: rows, target: main) {
            guard let button = await find({ await scoped.element(role: "AXButton", label: "Web button") }),
                  let web = await scoped.element(identifier: "fixture.web") else { return .unknown("no web view") }
            // The question is about covered web content: a page the user can see paints anyway.
            if let reason = Self.notCovered(web.frame, visible: visibleShare(main).region, name: "the web view") {
                return .skip(reason)
            }
            let eyes = WindowEyes(target: main, accessibility: scoped)
            guard (try? await eyes.start()) != nil, let before = try? await MeasureCapture.window(through: eyes) else {
                await eyes.stop()
                return .unknown("capture failed")
            }
            let mark = log.mark
            _ = await press(button, in: scoped)
            guard await log.wait(after: mark, timeout: .seconds(1), { $0.name == "web" && $0["kind"] == "click" }) != nil else {
                await eyes.stop()
                return .unknown("the page saw no click")
            }
            // The click switches the page's background colour: poll captures until it shows.
            let start = ContinuousClock.now
            while start.duration(to: .now) < .seconds(1) {
                if let now = try? await MeasureCapture.window(through: eyes),
                   PixelMeasure.changedFraction(before.image, now.image, frame: now.frame, in: web.frame) > 0.3 {
                    await eyes.stop()
                    return Measurement(worked: true, "repainted within \(Self.text(Self.ms(start.duration(to: .now)))) ms "
                                       + "while the web view was covered")
                }
            }
            await eyes.stop()
            return Measurement(worked: false, "the capture still showed the old page after 1 s (WebKit throttled?)")
        }
        await row("q-capture-cpu", in: rows, target: main) {
            let eyes = WindowEyes(target: main, accessibility: scoped)
            guard (try? await eyes.start()) != nil else { return .unknown("capture didn't start") }
            func cpu() -> Double {
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            }
            let cpuStart = cpu()
            let start = ContinuousClock.now
            var looks = 0
            while start.duration(to: .now) < options.soak {
                let tick = ContinuousClock.now
                if (try? await eyes.observe(after: .now, detail: .glance)) != nil { looks += 1 }
                try? await Task.sleep(until: tick + .milliseconds(100), clock: .continuous)
            }
            let wall = Self.ms(start.duration(to: .now)) / 1000
            let share = (cpu() - cpuStart) / max(wall, 0.001) * 100
            let stats = eyes.captureStats
            await eyes.stop()
            return Measurement(worked: looks > 0, String(format: "%d looks (capture + encode) in %.1f s: %.0f%% of one core in this process; "
                                                        + "capture p50 %.1f ms", looks, wall, share, stats.p50))
        }
    }
}

extension BGCheck {
    /// Posted keys follow the app's key window, not field 51 (posted-keys-window2). Can AXMain on the second window make
    /// it key without activating the app or raising the window, so the keys land there? Restores the main window after.
    func keysAfterAXMainRow(_ rows: [RowSpec], session: FixtureSession, main: TargetWindow, second: TargetWindow,
                            scoped: ScopedAccessibility, scoped2: ScopedAccessibility) async {
        let log = session.log
        await row("q-keys-ax-main", in: rows, target: second) {
            let before = UserImpact.snapshot(targetPID: second.app.pid, targetWindow: second.windowID)
            let mark = log.mark
            guard let code = try? await change(windowOf: scoped2, {
                AXUIElementSetAttributeValue($0, AX.main as CFString, kCFBooleanTrue).rawValue
            }) else { return .unknown("second window not found, or you're in the fixture") }
            try? await Task.sleep(for: .milliseconds(200))
            let windows = await mainAndFocusedWindows(scoped)
            let after = UserImpact.snapshot(targetPID: second.app.pid, targetWindow: second.windowID)
            let (sent, ms) = await timed { await events(for: second).type("hey") }
            guard sent else { return .skip("posting stopped: you're in the fixture") }
            let landed = await log.wait(after: mark, timeout: .seconds(1)) {
                $0.name == "text" && $0["id"] == "field2" && ($0["value"] ?? "").hasSuffix("hey")
            }
            let mainField = log.events(after: mark).contains { $0.name == "text" && $0["id"] == "field" }
            let restore = try? await change(windowOf: scoped) {
                AXUIElementSetAttributeValue($0, AX.main as CFString, kCFBooleanTrue).rawValue
            }
            try? await Task.sleep(for: .milliseconds(150))
            let restored = await mainAndFocusedWindows(scoped)
            let overtaken = before.overtaken(by: after)
            return Measurement(worked: landed != nil && !mainField && overtaken == 0,
                               "AXMain \(code) → \(windows); second window z \(before.targetZ.map(String.init) ?? "-") → "
                               + "\(after.targetZ.map(String.init) ?? "-"), past \(overtaken) windows; keys landed in "
                               + (landed != nil ? "the second window" : mainField ? "the main window" : "neither")
                               + "; restored (AX \(restore ?? -1)): \(restored)", milliseconds: ms)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
