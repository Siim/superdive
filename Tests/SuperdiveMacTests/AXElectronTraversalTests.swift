import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Testing
@testable import SuperdiveMac

/// Deterministic tests for deep Electron/Chromium AX traversal, summary prioritization,
/// Electron/CEF preparation detection, and window-first labelled search routing.
/// Pure: no live Accessibility IPC.
@Suite struct AXElectronTraversalTests {
    private func element(_ id: Int, role: String, subrole: String? = nil, label: String? = nil,
                         actions: [String] = [], inWebArea: Bool = true,
                         frame: CGRect = CGRect(x: 10, y: 10, width: 80, height: 28)) -> UIElement {
        UIElement(id: id, snapshot: 1, role: role, subrole: subrole, label: label,
                  frame: frame, actions: actions, inWebArea: inWebArea)
    }

    private func makeBundle(name: String = "TestApp.app", directories: [String] = []) throws -> URL {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("sd-electron-ax-\(UUID().uuidString)", isDirectory: true)
        let bundle = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        for relative in directories {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent(relative),
                                                    withIntermediateDirectories: true)
        }
        return bundle
    }

    // MARK: Summary Prioritization

    @Test func prioritizeSummaryPreventsStaticTextFromStarvingDeepControls() {
        // Simulate a React/Electron DOM where 140 static text & labelled group wrappers appear
        // shallowly before the interactive composer controls deeper in the tree.
        var input: [UIElement] = []
        for i in 0..<100 {
            input.append(element(i, role: "AXStaticText", label: "Message line \(i)", inWebArea: true))
        }
        for i in 100..<140 {
            input.append(element(i, role: "AXGroup", label: "Wrapper \(i)", inWebArea: true))
        }
        // Web fallback leaves (text/image inside a clickable ancestor).
        input.append(element(140, role: "AXStaticText", label: "Clickable span", actions: ["AXPress"], inWebArea: true))
        input.append(element(141, role: "AXImage", label: "Avatar", actions: ["AXPress"], inWebArea: true))
        // Deep interactive controls (composer textarea, Send button, clickable div, link, tab).
        input.append(element(142, role: "AXTextArea", label: "Ask anything", inWebArea: true))
        input.append(element(143, role: "AXButton", label: "Send", actions: ["AXPress"], inWebArea: true))
        input.append(element(144, role: "AXGroup", label: "New Thread", actions: ["AXPress"], inWebArea: true))
        input.append(element(145, role: "AXGroup", subrole: "AXLink", label: "Docs", inWebArea: true))
        input.append(element(146, role: "AXRadioButton", subrole: "AXTabButton", label: "Terminal", inWebArea: true))

        let summary = AXAccessibility.prioritizeSummary(input, limit: 10)
        #expect(summary.count == 10)
        // First 5 slots: all actionable controls in encounter order.
        #expect(summary.prefix(5).map(\.id) == [142, 143, 144, 145, 146])
        // Next 2 slots: web fallback controls in encounter order.
        #expect(summary[5..<7].map(\.id) == [140, 141])
        // Remaining 3 slots: labelled static context in encounter order.
        #expect(summary[7..<10].map(\.id) == [0, 1, 2])
    }

    @Test func prioritizeSummaryTruncatesActionableToLimitAndHandlesEdgeCases() {
        #expect(AXAccessibility.prioritizeSummary([], limit: 10).isEmpty)
        let buttons = (0..<15).map { element($0, role: "AXButton", label: "Btn \($0)", actions: ["AXPress"]) }
        #expect(AXAccessibility.prioritizeSummary(buttons, limit: 0).isEmpty)
        #expect(AXAccessibility.prioritizeSummary(buttons, limit: -5).isEmpty)

        let capped = AXAccessibility.prioritizeSummary(buttons, limit: 5)
        #expect(capped.map(\.id) == [0, 1, 2, 3, 4])

        // When no actionable controls exist, fallbacks and context fill up to limit in order.
        let contextOnly = [
            element(10, role: "AXStaticText", label: "Heading", inWebArea: false),
            element(11, role: "AXStaticText", label: "Link text", actions: ["AXPress"], inWebArea: true),
            element(12, role: "AXHeading", label: "Subheading", inWebArea: true),
        ]
        #expect(AXAccessibility.prioritizeSummary(contextOnly, limit: 2).map(\.id) == [11, 10])
    }

    // MARK: Electron & Chromium Detection

    @Test func isElectronDetectsAppAndNestedHelperBundles() throws {
        let app = try makeBundle(name: "T3Test.app", directories: [
            "Contents/Frameworks/Electron Framework.framework",
            "Contents/Frameworks/T3Test Helper (Renderer).app/Contents",
        ])
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let helper = app.appendingPathComponent("Contents/Frameworks/T3Test Helper (Renderer).app", isDirectory: true)
        #expect(AXAccessibility.isElectron(bundleURL: app))
        #expect(AXAccessibility.isElectron(bundleURL: helper))

        let attrs = AXAccessibility.preparationAttributes(bundleID: "com.t3tools.t3code", bundleURL: app)
        #expect(attrs == ["AXManualAccessibility", "AXEnhancedUserInterface"])
        #expect(AXAccessibility.preparationAttributes(bundleID: "com.t3tools.t3code.helper", bundleURL: helper)
                == ["AXManualAccessibility", "AXEnhancedUserInterface"])
    }

    @Test func preparationAttributesCoversChromiumCEFAndSkipsNativeAppKit() throws {
        // Known Chromium browsers by bundle ID alone.
        #expect(AXAccessibility.preparationAttributes(bundleID: "com.google.Chrome", bundleURL: nil)
                == ["AXEnhancedUserInterface"])
        #expect(AXAccessibility.preparationAttributes(bundleID: "company.thebrowser.Browser", bundleURL: nil)
                == ["AXEnhancedUserInterface"])

        // CEF app (Spotify / OBS style) without being in chromiumBundleIDs.
        let cef = try makeBundle(name: "CEFApp.app", directories: [
            "Contents/Frameworks/Chromium Embedded Framework.framework",
        ])
        defer { try? FileManager.default.removeItem(at: cef.deletingLastPathComponent()) }
        #expect(!AXAccessibility.isElectron(bundleURL: cef))
        #expect(AXAccessibility.preparationAttributes(bundleID: "com.example.cef", bundleURL: cef)
                == ["AXEnhancedUserInterface"])

        // Unlisted Chromium browser shipping a renderer helper.
        let browser = try makeBundle(name: "Nova.app", directories: [
            "Contents/Frameworks/Nova Framework.framework/Helpers/Nova Helper (Renderer).app",
        ])
        defer { try? FileManager.default.removeItem(at: browser.deletingLastPathComponent()) }
        #expect(!AXAccessibility.isElectron(bundleURL: browser))
        #expect(AXAccessibility.preparationAttributes(bundleID: "com.example.nova", bundleURL: browser)
                == ["AXEnhancedUserInterface"])

        // Plain native AppKit app gets no Chromium/Electron flags.
        let native = try makeBundle(name: "NativeNotes.app")
        defer { try? FileManager.default.removeItem(at: native.deletingLastPathComponent()) }
        #expect(!AXAccessibility.isElectron(bundleURL: native))
        #expect(AXAccessibility.preparationAttributes(bundleID: "com.example.native", bundleURL: native).isEmpty)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/Applications/T3 Code (Nightly).app"), "T3 Code isn't installed"))
    func t3CodeBundleIsRecognizedAsElectronWhenInstalled() {
        let t3Code = URL(fileURLWithPath: "/Applications/T3 Code (Nightly).app", isDirectory: true)
        #expect(AXAccessibility.isElectron(bundleURL: t3Code))
        #expect(AXAccessibility.preparationAttributes(bundleID: "com.t3tools.t3code", bundleURL: t3Code)
                == ["AXManualAccessibility", "AXEnhancedUserInterface"])
    }

    // MARK: Window-First Labelled Search Ordering

    @Test func windowTargetsSkipMenuBarScanningCompletely() {
        let screens = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        for target in [
            "the Send button",
            "the Submit button",
            "the Edit button",
            "the Search field",
            "the Show Menu Bar checkbox",
            "the 7 key",
        ] {
            let match = LabelMatch(target)
            #expect(AXAccessibility.labelledSearchOrder(for: match, near: nil, screens: screens) == [.focusedWindow],
                    "window target without near: \(target)")
            #expect(AXAccessibility.labelledSearchOrder(for: match, near: CGPoint(x: 900, y: 820), screens: screens)
                    == [.focusedWindow], "window target with window near: \(target)")
        }
    }

    @Test func menuBarTargetsAndMenuBarStripNearKeepMenuBarFirst() {
        let primary = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let secondary = CGRect(x: 1728, y: -200, width: 2560, height: 1440)
        let screens = [primary, secondary]

        // Explicit menu-bar targets skip the focused window altogether.
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the Apple logo in the menu bar"),
                                                    near: nil, screens: screens) == [.menuBar])
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the Wi-Fi icon in the menu bar"),
                                                    near: CGPoint(x: 1500, y: 16), screens: screens) == [.menuBar])

        // Targets that may name a menu-bar item search menu bar first when near is absent or in the bar.
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the File menu"),
                                                    near: nil, screens: screens) == [.menuBar, .focusedWindow])
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the Wi-Fi icon"),
                                                    near: nil, screens: screens) == [.menuBar, .focusedWindow])

        // Plain label with `near` inside the top menu-bar strip (on primary or secondary display).
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("Control Center"),
                                                    near: CGPoint(x: 1620, y: 16), screens: screens)
                == [.menuBar, .focusedWindow])
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("Control Center"),
                                                    near: CGPoint(x: 2400, y: -180), screens: screens)
                == [.menuBar, .focusedWindow])

        // `mayNameMenuBarItem` with `near` inside the window searches the focused window FIRST.
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the Share icon"),
                                                    near: CGPoint(x: 800, y: 500), screens: screens)
                == [.focusedWindow, .menuBar])

        // Status bar targets search the focused window FIRST (VS Code / Finder bottom bar), menu bar fallback second.
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the Run button in the status bar"),
                                                    near: nil, screens: screens) == [.focusedWindow, .menuBar])
        #expect(AXAccessibility.labelledSearchOrder(for: LabelMatch("the Dropbox icon in the status bar"),
                                                    near: CGPoint(x: 600, y: 1080), screens: screens)
                == [.focusedWindow, .menuBar])
    }

    @Test func menuBarStripDetectionRespectsDisplayBounds() {
        let primary = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let secondary = CGRect(x: 1728, y: -200, width: 2560, height: 1440)
        let screens = [primary, secondary]

        #expect(AXAccessibility.isInMenuBarStrip(CGPoint(x: 20, y: 0), screens: screens))
        #expect(AXAccessibility.isInMenuBarStrip(CGPoint(x: 1620, y: 39), screens: screens))
        #expect(!AXAccessibility.isInMenuBarStrip(CGPoint(x: 1620, y: 40), screens: screens))
        #expect(!AXAccessibility.isInMenuBarStrip(CGPoint(x: 900, y: 500), screens: screens))
        #expect(AXAccessibility.isInMenuBarStrip(CGPoint(x: 2000, y: -161), screens: screens))
        #expect(!AXAccessibility.isInMenuBarStrip(CGPoint(x: 2000, y: -160), screens: screens))
        #expect(!AXAccessibility.isInMenuBarStrip(CGPoint(x: 20, y: 10), screens: []))
    }

    // MARK: Deep Traversal Budgets

    @Test func traversalBoundsAccommodateDeepElectronDOMs() {
        #expect(AXAccessibility.summaryMaxDepth >= 18)
        #expect(AXAccessibility.summaryMinMaxNodes >= 600)
        #expect(AXAccessibility.summaryNodesPerLimit >= 8)
        #expect(AXAccessibility.labelledWindowMaxDepth >= 22)
        #expect(AXAccessibility.labelledWindowMaxNodes >= 1200)
        #expect(AXAccessibility.defaultMaxChildrenPerNode == 80)
        #expect(AXAccessibility.frontierCapMultiplier == 3)
    }

    // MARK: BFS Sibling Preservation, AXVisibleChildren & Tooltip/Child-Text Label Extraction

    @Test func bfsChildLimitPreservesRoomForSiblingsInsteadOfStarvingWhenQueueFills() {
        // Even with 1500 items already queued for maxNodes=600 (frontierCap=1800), siblings still get full 80-child cap.
        #expect(AXAccessibility.bfsChildLimit(frontierCount: 1500, maxNodes: 600, maxChildrenPerNode: 80) == 80)
        // Only clamps near the 3x frontier cap (1750 -> 50 remaining).
        #expect(AXAccessibility.bfsChildLimit(frontierCount: 1750, maxNodes: 600, maxChildrenPerNode: 80) == 50)
        #expect(AXAccessibility.bfsChildLimit(frontierCount: 1800, maxNodes: 600, maxChildrenPerNode: 80) == 0)
    }

    @Test func bfsDoesNotStarveSiblingToolbarOrComposerBehindOffScreenTranscriptRows() async {
        let tree = FakeAXTree()
        let server = FakeWindowServer()
        let windowFrame = CGRect(x: 100, y: 100, width: 900, height: 700)
        let windowID: UInt32 = 8801
        let pid: pid_t = 9001

        let window = tree.add("AXWindow", parent: tree.app, frame: windowFrame, title: "Chat",
                              subrole: "AXStandardWindow", windowID: windowID,
                              extra: [AX.minimized: false as NSNumber])
        tree.set(tree.app, AX.windows, [window] as NSArray)
        tree.set(tree.app, AX.mainWindow, window)

        // Sibling 0: a scroll area with 200 off-screen transcript rows (all outside windowFrame).
        let transcript = tree.add("AXScrollArea", parent: window, frame: CGRect(x: 100, y: 100, width: 900, height: 550))
        for i in 0..<200 {
            let offscreenY = 1200.0 + Double(i) * 40.0
            let row = tree.add("AXGroup", parent: transcript,
                               frame: CGRect(x: 110, y: offscreenY, width: 880, height: 32))
            tree.add("AXStaticText", parent: row,
                     frame: CGRect(x: 120, y: offscreenY + 6, width: 400, height: 20),
                     value: "Old message \(i)")
        }

        // Sibling 1: a deeply nested (depth 14) composer pane holding the Send button, an icon-only AXHelp button,
        // and an unlabelled AXButton wrapping an inner AXStaticText("Continue").
        var container = tree.add("AXGroup", parent: window, frame: CGRect(x: 100, y: 650, width: 900, height: 150))
        for _ in 0..<12 {
            container = tree.add("AXGroup", parent: container, frame: CGRect(x: 100, y: 650, width: 900, height: 150))
        }
        let sendFrame = CGRect(x: 880, y: 720, width: 80, height: 32)
        tree.add("AXButton", parent: container, frame: sendFrame, title: "Send", actions: ["AXPress"])
        let archiveFrame = CGRect(x: 780, y: 720, width: 32, height: 32)
        tree.add("AXButton", parent: container, frame: archiveFrame, actions: ["AXPress"],
                 extra: [AX.help: "Archive thread" as NSString])
        let continueFrame = CGRect(x: 660, y: 720, width: 96, height: 32)
        let continueButton = tree.add("AXButton", parent: container, frame: continueFrame, actions: ["AXPress"])
        tree.add("AXStaticText", parent: continueButton, frame: CGRect(x: 675, y: 727, width: 66, height: 18),
                 value: "Continue")

        server.running = [pid]
        server.windows = [WindowRecord(id: windowID, pid: pid, bounds: windowFrame, ownerName: "Chat")]
        let target = TargetWindow(app: AppInfo(name: "Chat", bundleID: "com.example.chat", pid: pid), windowID: windowID)
        // Small walkLimit (40 -> maxNodes 80) would starve sibling 1 immediately under the old frontier-room formula.
        let scoped = ScopedAccessibility(target: target, reader: tree, server: server,
                                         walkLimit: 40, walkDeadline: .milliseconds(500))

        let foundSend = await scoped.labelled("the Send button", near: nil)
        #expect(foundSend.first?.frame == sendFrame)

        let foundArchive = await scoped.labelled("the Archive thread button", near: nil)
        #expect(foundArchive.first?.frame == archiveFrame)

        let foundContinue = await scoped.labelled("the Continue button", near: nil)
        #expect(foundContinue.first?.frame == continueFrame)
    }

    @Test func listContainersPreferAXVisibleChildrenOverFullOffScreenChildren() async {
        let tree = FakeAXTree()
        let server = FakeWindowServer()
        let windowFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let windowID: UInt32 = 8802
        let pid: pid_t = 9002

        let window = tree.add("AXWindow", parent: tree.app, frame: windowFrame, title: "Mail",
                              subrole: "AXStandardWindow", windowID: windowID,
                              extra: [AX.minimized: false as NSNumber])
        tree.set(tree.app, AX.windows, [window] as NSArray)
        tree.set(tree.app, AX.mainWindow, window)

        let list = tree.add("AXList", parent: window, frame: CGRect(x: 0, y: 40, width: 300, height: 560))
        // Add 150 rows to AXChildren; only row 140 is currently visible and listed in AXVisibleChildren.
        var targetRowFrame = CGRect.zero
        var visibleRow: AXUIElement?
        for i in 0..<150 {
            let isTarget = (i == 140)
            let frame = isTarget ? CGRect(x: 10, y: 120, width: 280, height: 32)
                                 : CGRect(x: 10, y: 900 + Double(i) * 40, width: 280, height: 32)
            let row = tree.add("AXButton", parent: list, frame: frame,
                               title: isTarget ? "Invoice 2026" : "Row \(i)", actions: ["AXPress"])
            if isTarget {
                visibleRow = row
                targetRowFrame = frame
            }
        }
        if let visibleRow {
            tree.set(list, AX.visibleChildren, [visibleRow] as NSArray)
        }

        server.running = [pid]
        server.windows = [WindowRecord(id: windowID, pid: pid, bounds: windowFrame, ownerName: "Mail")]
        let target = TargetWindow(app: AppInfo(name: "Mail", bundleID: "com.example.mail", pid: pid), windowID: windowID)
        let scoped = ScopedAccessibility(target: target, reader: tree, server: server,
                                         walkLimit: 60, walkDeadline: .milliseconds(500))

        // Row 140 sits past the 80-child per-container cap in AXChildren, so it is ONLY found because
        // AXVisibleChildren is queried first on AXList!
        let found = await scoped.labelled("the Invoice 2026 row", near: nil)
        #expect(found.first?.frame == targetRowFrame)
    }
}
