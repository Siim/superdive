import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// Borderless, non-activating cover window placed over Calculator in BG11a so Calculator is genuinely occluded
/// without ever stealing focus or perturbing normal-layer (`layer == 0`) window ordering.
private final class BG11CoveringWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Live BG11 end-to-end background-mode checks (a) Calculator covered 12 × 7 = 84, (b) Fixture text view two-sentence
/// typing with zero activations and nothing written to disk, and BG10 default-off settings invariant
/// (`docs/background-mode.md`, BG10 & BG11).
///
/// Run with: `SUPERDIVE_LIVE=1 swift test --filter BG11CalculatorAndFixtureLiveTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct BG11CalculatorAndFixtureLiveTests {
    // MARK: - BG11(a): Calculator 12 × 7 while covered

    @MainActor @Test func bg11a_calculator12Times7CoveredRestoresStateWithZeroUserImpact() async throws {
        let blocker = CheckEnvironment.screenBlocker()
        #expect(blocker == nil, "Live checks require an unlocked screen with an active display (blocker: \(blocker ?? "none"))")
        #expect(AXIsProcessTrusted(), "Live checks require Accessibility permission")
        guard blocker == nil, AXIsProcessTrusted() else { return }

        let bundleID = "com.apple.calculator"
        let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let running: NSRunningApplication
        let launchedByTest: Bool
        if let existing = alreadyRunning {
            running = existing
            launchedByTest = false
        } else {
            let appURL = try #require(
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
                "Calculator.app is not installed"
            )
            let launched = try await LiveBackgroundAppLauncher().launch(at: appURL, opening: [])
            #expect(!launched.activated, "Calculator must launch in the background without activation")
            running = try #require(NSRunningApplication(processIdentifier: launched.pid))
            launchedByTest = true
        }
        defer {
            if launchedByTest && !running.isActive && !running.isTerminated {
                running.terminate()
            }
        }

        let finder = TargetFinder()
        let appInfo = AppInfo(name: "Calculator", bundleID: bundleID, pid: running.processIdentifier)
        // Never touch Calculator if the user is currently in it.
        guard !(await finder.userPIDs().contains(appInfo.pid)) else { try skipLive("the user is in Calculator") }

        var foundTarget: TargetWindow?
        for _ in 0..<80 where foundTarget == nil {
            foundTarget = await finder.target(in: appInfo)
            if foundTarget == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        let target = try #require(foundTarget, "No usable non-minimized Calculator window found")
        guard !(await finder.userPIDs().contains(target.app.pid)) else { try skipLive("the user is in Calculator") }

        let windowRecord = try #require(
            LiveWindowServer().window(target.windowID),
            "Calculator window \(target.windowID) not found in window server"
        )

        // Position a real non-activating NSWindow directly over Calculator's frame so it is genuinely covered.
        let app = NSApplication.shared
        if app.activationPolicy() == .prohibited {
            _ = app.setActivationPolicy(.accessory)
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        let coverGlobal = windowRecord.bounds.insetBy(dx: -12, dy: -12)
        let coverAppKit = ScreenGeometry.appKitRect(fromGlobal: coverGlobal, primaryHeight: primaryHeight)

        let coverWindow = BG11CoveringWindow(
            contentRect: coverAppKit,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        coverWindow.isReleasedWhenClosed = false
        coverWindow.level = .floating
        coverWindow.backgroundColor = NSColor(srgbRed: 0.14, green: 0.16, blue: 0.22, alpha: 1.0)
        coverWindow.isOpaque = true
        coverWindow.alphaValue = 1.0
        coverWindow.hasShadow = false
        coverWindow.ignoresMouseEvents = true
        coverWindow.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        coverWindow.setFrame(coverAppKit, display: true)
        coverWindow.orderFrontRegardless()
        coverWindow.display()
        defer {
            coverWindow.orderOut(nil)
            coverWindow.close()
            MainRunLoop.pump(0.02)
        }

        // Wait briefly for WindowServer to composite the cover window above Calculator.
        let coverDeadline = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < coverDeadline {
            MainRunLoop.pump(0.02)
            if VisibleArea.region(of: target.windowID).isEmpty { break }
        }
        #expect(coverWindow.windowNumber > 0, "Covering NSWindow should have a live WindowServer window number")
        #expect(VisibleArea.region(of: target.windowID).isEmpty, "Calculator should be fully covered by the test window")
        #expect(!app.isActive, "Ordering the covering window must not activate the test runner")

        let scoped = ScopedAccessibility(target: target)
        let hands = BackgroundHands(target: target, accessibility: scoped)
        // Warm targetWindow caching so ax-identifier measures lookup time rather than one-time window discovery.
        _ = await scoped.isMinimized()

        let impactStart = ContinuousClock.now
        let beforeSnapshot = UserImpact.snapshot(targetPID: target.app.pid, targetWindow: target.windowID)
        #expect(beforeSnapshot.targetActive != true, "Calculator should not be active before acting")

        let eyes = WindowEyes(target: target, accessibility: scoped)
        try await eyes.start()

        var idLatency = LatencyHistogram(capacity: 64)
        var pressLatency = LatencyHistogram(capacity: 64)
        let isRPN: Bool
        let captureStats: (count: Int, p50: Double, p95: Double)
        let lookStats: (p50: Double, p95: Double)

        do {
            // Take warm captures before acting and confirm WindowEyes sees Calculator's own pixels rather than a solid cover.
            for _ in 0..<3 {
                let obs = try await eyes.observe(after: .now, detail: .glance)
                #expect(!obs.frame.image.isEmpty)
                #expect(obs.frame.displayFrame.width > 0 && obs.frame.displayFrame.height > 0)
            }
            let coveredShot = try await MeasureCapture.window(through: eyes)
            #expect(
                PixelMeasure.dominantShare(coveredShot.image) < 0.95,
                "Covered window capture should show Calculator's UI, not a blank/solid cover window"
            )

            // Read Calculator's current mode without opening any menu (Safety rule 11: adapt, never change settings).
            let rpnItem = await scoped.menuItem(path: ["View", "RPN Mode"])
            isRPN = rpnItem?.markChar != nil

            await Self.clearCalculator(scoped: scoped, hands: hands)

            // Compute 12 × 7 in whichever mode Calculator is already in.
            let sequence = isRPN
                ? ["One", "Two", "Enter", "Seven", "Multiply"]
                : ["One", "Two", "Multiply", "Seven", "Equals"]

            for id in sequence {
                let tLookup = ContinuousClock.now
                let button = try #require(
                    await scoped.element(identifier: id),
                    "Calculator button '\(id)' not found via ScopedAccessibility"
                )
                idLatency.record(tLookup.duration(to: .now).milliseconds)

                let tPress = ContinuousClock.now
                try await hands.press(button)
                pressLatency.record(tPress.duration(to: .now).milliseconds)
            }

            // Poll AX static texts briefly until Calculator commits 84 to its display.
            var latestDisplay = ""
            let displayDeadline = ContinuousClock.now + .milliseconds(800)
            while ContinuousClock.now < displayDeadline {
                latestDisplay = await Self.readCalculatorDisplay(scoped)
                if latestDisplay.contains("84") { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let display = latestDisplay
            #expect(display.contains("84"), "Expected 84 in Calculator display (\(isRPN ? "RPN" : "Basic")), saw: \(display)")

            // Take warm captures after the calculation so capture p50 reflects warm WindowEyes latency.
            for _ in 0..<3 {
                let obs = try await eyes.observe(after: .now, detail: .glance)
                #expect(!obs.frame.image.isEmpty)
            }

            captureStats = eyes.captureStats
            lookStats = eyes.lookStats
            await eyes.stop()
        } catch {
            await eyes.stop()
            throw error
        }

        // Restore Calculator's display state via AllClear/Clear.
        await Self.clearCalculator(scoped: scoped, hands: hands)
        var restoredDisplay = ""
        let restoreDeadline = ContinuousClock.now + .milliseconds(600)
        while ContinuousClock.now < restoreDeadline {
            restoredDisplay = await Self.readCalculatorDisplay(scoped)
            if !restoredDisplay.contains("84") { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(!restoredDisplay.contains("84"), "Expected Calculator display to be restored after clear, saw: \(restoredDisplay)")

        try? await Task.sleep(for: .milliseconds(50))
        let afterSnapshot = UserImpact.snapshot(targetPID: target.app.pid, targetWindow: target.windowID)
        let elapsedSeconds = impactStart.duration(to: .now).seconds + 0.05
        let changes = UserImpact.changes(
            from: beforeSnapshot,
            to: afterSnapshot,
            input: .within(elapsedSeconds),
            agent: target.app.pid
        )
        #expect(changes.isEmpty, "Unexpected user impact during covered Calculator run: \(changes)")
        #expect(afterSnapshot.targetActive != true, "Calculator became active")
        #expect(afterSnapshot.frontPID != target.app.pid, "Calculator became frontmost")
        #expect(afterSnapshot.focusPID != target.app.pid, "Calculator took keyboard focus")

        print(
            "[BG11a] mode=\(isRPN ? "RPN" : "Basic") covered=true display=84 "
                + "ax-identifier.p50=\(Self.fmt(idLatency.p50))ms "
                + "ax-press.p50=\(Self.fmt(pressLatency.p50))ms "
                + "window-capture.p50=\(Self.fmt(captureStats.p50))ms (n=\(captureStats.count)) "
                + "look.p50=\(Self.fmt(lookStats.p50))ms changes=0"
        )
    }

    // MARK: - BG11(b): Fixture text view two sentences typed, zero activations, nothing written to disk

    @MainActor @Test func bg11b_fixtureTextViewTwoSentencesTypedZeroActivationsNothingOnDisk() async throws {
        let blocker = CheckEnvironment.screenBlocker()
        #expect(blocker == nil, "Live checks require an unlocked screen with an active display (blocker: \(blocker ?? "none"))")
        #expect(AXIsProcessTrusted(), "Live checks require Accessibility permission")
        guard blocker == nil, AXIsProcessTrusted() else { return }

        let bundle = try Self.locateFixtureBundle()

        let tempRoot = FileManager.default.temporaryDirectory
        let autosaveDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Autosave Information")
        let tempBefore = Self.directoryEntries(at: tempRoot)
        let autosaveBefore = Self.directoryEntries(at: autosaveDir)

        let testDir = tempRoot.appendingPathComponent("bg11b-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testDir) }
        let logURL = testDir.appendingPathComponent("fixture.log")

        let session = try await FixtureSession.launch(bundle: bundle, logURL: logURL)

        let sentence1 = "Background mode works quietly behind your windows."
        let sentence2 = "Every letter lands cleanly in the target text view."
        let expectedText = "\(sentence1) \(sentence2)"

        let lookupMs: Double
        let focusMs: Double
        let typeP50Ms: Double
        let totalTypingMs: Double
        let totalDeliveryMs: Double
        let activations: Int

        do {
            let appInfo = AppInfo(name: "Superdive Fixture", bundleID: FixtureBundle.bundleID, pid: session.pid)
            let main = TargetWindow(app: appInfo, windowID: session.mainWindow)
            let scoped = ScopedAccessibility(target: main)
            let hands = BackgroundHands(target: main, accessibility: scoped)

            let impactStart = ContinuousClock.now
            let beforeSnapshot = UserImpact.snapshot(targetPID: session.pid, targetWindow: session.mainWindow)

            let tLookup = ContinuousClock.now
            let textView = try #require(
                await scoped.element(identifier: "fixture.textView"),
                "BackgroundFixture should expose fixture.textView"
            )
            lookupMs = tLookup.duration(to: .now).milliseconds
            #expect(textView.role == "AXTextArea")

            let tFocus = ContinuousClock.now
            try await hands.focus(textView)
            focusMs = tFocus.duration(to: .now).milliseconds

            let logMark = session.log.mark
            var typeLatencies = LatencyHistogram(capacity: 8)
            let typingStarted = ContinuousClock.now

            let t1 = ContinuousClock.now
            try await hands.type(sentence1, into: textView)
            typeLatencies.record(t1.duration(to: .now).milliseconds)

            let t2 = ContinuousClock.now
            try await hands.type(" \(sentence2)", into: textView)
            typeLatencies.record(t2.duration(to: .now).milliseconds)

            totalTypingMs = typingStarted.duration(to: .now).milliseconds
            typeP50Ms = typeLatencies.p50

            // Poll AXValue via ScopedAccessibility until trailing posted keystrokes are committed.
            var readBack = ""
            let readDeadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < readDeadline {
                readBack = await Self.readAXValue(of: textView, via: scoped) ?? ""
                if readBack.contains(sentence1) && readBack.contains(sentence2) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            totalDeliveryMs = typingStarted.duration(to: .now).milliseconds

            #expect(readBack.contains(sentence1), "AX value missing sentence 1; saw: \"\(readBack)\"")
            #expect(readBack.contains(sentence2), "AX value missing sentence 2; saw: \"\(readBack)\"")
            #expect(
                readBack.trimmingCharacters(in: .whitespacesAndNewlines) == expectedText,
                "Expected exact two sentences in AX value, saw: \"\(readBack)\""
            )

            let focusedValue = await scoped.focusedValue() ?? ""
            #expect(focusedValue.contains(sentence1) && focusedValue.contains(sentence2),
                    "ScopedAccessibility.focusedValue() should reflect both typed sentences, saw: \"\(focusedValue)\"")

            let delegateLogged = await session.log.wait(after: logMark, timeout: .seconds(1)) { event in
                event.name == "text"
                    && event["id"] == "textView"
                    && (event["value"] ?? "").contains(sentence1)
                    && (event["value"] ?? "").contains(sentence2)
            }
            #expect(delegateLogged != nil, "Fixture NSTextView delegate should record both sentences")

            // Confirm the fixture window is not backed by an on-disk document.
            let axDocument = await Self.readWindowDocument(scoped)
            #expect(axDocument == nil || axDocument?.isEmpty == true,
                    "Fixture window should not expose an on-disk AXDocument, saw: \(axDocument ?? "")")
            #expect(await scoped.isEdited() != true, "Fixture text view should not mark an NSDocument dirty")

            try? await Task.sleep(for: .milliseconds(50))
            let afterSnapshot = UserImpact.snapshot(targetPID: session.pid, targetWindow: session.mainWindow)
            let elapsedSeconds = impactStart.duration(to: .now).seconds + 0.05
            let changes = UserImpact.changes(
                from: beforeSnapshot,
                to: afterSnapshot,
                input: .within(elapsedSeconds),
                agent: session.pid
            )
            #expect(changes.isEmpty, "Unexpected user impact during fixture typing: \(changes)")

            activations = session.activations
            #expect(activations == 0, "BackgroundFixture must never become active (saw \(activations))")

            await session.terminate()
        } catch {
            await session.terminate()
            throw error
        }

        try? await Task.sleep(for: .milliseconds(50))

        // Verify the fixture wrote nothing to disk except its own explicit log file.
        let testDirEntries = Self.directoryEntries(at: testDir)
        #expect(
            testDirEntries == [logURL.lastPathComponent],
            "Fixture should write only its explicit log in testDir, saw: \(testDirEntries.sorted())"
        )

        let newTempDocs = Self.directoryEntries(at: tempRoot)
            .subtracting(tempBefore)
            .filter { $0 != testDir.lastPathComponent && Self.looksLikeFixtureOrDocumentArtifact($0) }
        #expect(newTempDocs.isEmpty, "Fixture should not write document files to temporaryDirectory: \(newTempDocs.sorted())")

        let newAutosaves = Self.directoryEntries(at: autosaveDir)
            .subtracting(autosaveBefore)
            .filter { Self.looksLikeFixtureOrDocumentArtifact($0) }
        #expect(newAutosaves.isEmpty, "Fixture should not autosave documents to disk: \(newAutosaves.sorted())")

        let msPerChar = totalTypingMs / Double(max(1, expectedText.count))
        print(
            "[BG11b] target=fixture.textView chars=\(expectedText.count) sentences=2 "
                + "ax-identifier=\(Self.fmt(lookupMs))ms ax-focus=\(Self.fmt(focusMs))ms "
                + "type.p50=\(Self.fmt(typeP50Ms))ms total-typing=\(Self.fmt(totalTypingMs))ms "
                + "(\(Self.fmt(msPerChar))ms/char) delivery=\(Self.fmt(totalDeliveryMs))ms "
                + "activations=\(activations) disk-writes=0"
        )
    }

    // MARK: - BG10: Background mode defaults remain off

    @Test func bg10_backgroundModeRemainsOffByDefault() {
        let defaults = PilotSettings()
        #expect(defaults.backgroundModeEnabled == false)
        #expect(defaults.privateBackgroundClicksEnabled == false)
        #expect(defaults.alwaysInFrontApps.isEmpty)
    }

    // MARK: - Helpers

    private static func fmt(_ ms: Double) -> String {
        String(format: "%.1f", ms)
    }

    private static func locateFixtureBundle() throws -> URL {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let distApp = repoRoot.appendingPathComponent("dist/\(FixtureBundle.appName)")
        let debugBinary = repoRoot.appendingPathComponent(".build/debug/\(FixtureBundle.executableName)")
        if FileManager.default.fileExists(atPath: distApp.appendingPathComponent("Contents/Info.plist").path) {
            return try FixtureBundle.locate(explicit: distApp.path, executable: debugBinary)
        }
        return try FixtureBundle.locate(explicit: nil, executable: debugBinary)
    }

    private static func clearCalculator(scoped: ScopedAccessibility, hands: BackgroundHands) async {
        if let allClear = await scoped.element(identifier: "AllClear") {
            try? await hands.press(allClear)
            try? await Task.sleep(for: .milliseconds(60))
            return
        }
        if let clear = await scoped.element(identifier: "Clear") {
            try? await hands.press(clear)
            try? await Task.sleep(for: .milliseconds(80))
            if let allClear = await scoped.element(identifier: "AllClear") {
                try? await hands.press(allClear)
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }

    private static func readCalculatorDisplay(_ scoped: ScopedAccessibility) async -> String {
        let raw = await scoped.withTargetWindow { window -> String in
            var queue = [window]
            var idx = 0
            var texts: [String] = []
            while idx < queue.count, idx < 400 {
                let node = queue[idx]
                idx += 1
                if AX.string(AX.attribute(node, AX.role)) == "AXStaticText",
                   let value = AX.string(AX.attribute(node, AX.value)) {
                    texts.append(value)
                }
                queue += AX.children(node, limit: 60)
            }
            return texts.joined(separator: " ")
        } ?? ""
        return String(raw.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
    }

    private static func readAXValue(of element: UIElement, via scoped: ScopedAccessibility) async -> String? {
        if let direct = await scoped.withLiveElement(element, { AX.string(AX.attribute($0, AX.value)) }) ?? nil {
            return direct
        }
        return await scoped.focusedValue()
    }

    private static func readWindowDocument(_ scoped: ScopedAccessibility) async -> String? {
        await scoped.withTargetWindow { window -> String? in
            AX.string(AX.attribute(window, AX.document))
        } ?? nil
    }

    private static func directoryEntries(at url: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
    }

    private static func looksLikeFixtureOrDocumentArtifact(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.contains("fixture") || lower.contains("untitled") { return true }
        for suffix in [".rtf", ".rtfd", ".txt", ".doc", ".docx"] where lower.hasSuffix(suffix) {
            return true
        }
        return false
    }
}
