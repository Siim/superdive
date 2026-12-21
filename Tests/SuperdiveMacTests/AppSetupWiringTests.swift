import Foundation
import Testing

// G23: the app target can't be imported, so these read its sources (as PermissionNamesTests'
// noSourceNamesARenamedListByALiteral does) to check that Setup, Settings and AppModel use the tested helpers in
// Logic/: the shortcut picker and its shared check, each permission row's help, and ending a shortcut recording before
// anything starts.

/// The source of a declaration in the app target: from `signature` to its matching closing brace.
struct AppSource {
    let text: String
    let file: String

    init(_ path: String) throws {
        file = path
        text = try String(contentsOf: DocsTests.root.appending(path: path), encoding: .utf8)
    }

    /// The body of the first declaration starting with `signature`, braces included. Nil when it isn't there.
    func body(of signature: String) -> String? {
        guard let start = text.range(of: signature),
              let open = text[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < text.endIndex {
            switch text[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(text[open...index]) }
            default: break
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// Whether `first` appears in `body` before every one of `later` that appears there.
    static func calls(_ first: String, before later: [String], in body: String) -> Bool {
        guard let firstAt = body.range(of: first)?.lowerBound else { return false }
        return later.allSatisfy { call in body.range(of: call).map { firstAt < $0.lowerBound } ?? true }
    }
}

@Suite struct AppShortcutRecordingTests {
    @Test func endingARecordingPostsTheEndNotification() {
        let center = NotificationCenter()
        nonisolated(unsafe) var heard = 0
        let token = center.addObserver(forName: .superdiveEndShortcutRecording, object: nil, queue: nil) { _ in
            heard += 1
        }
        defer { center.removeObserver(token) }
        ShortcutRecording.end(in: center)
        #expect(heard == 1)
    }

    /// While a recorder records, HotKeyCenter is suspended and a local monitor takes every key press. Talk, Type and
    /// Try it end any recording before they start listening, open the text field or submit a task, so Talk works as
    /// a global shortcut during that task and the HUD's field gets its keys.
    @Test func talkTypeAndTryItEndARecordingFirst() throws {
        let model = try AppSource("Sources/Superdive/AppModel.swift")
        let acting = ["session.submit", "session.prewarm", "hud.stop()", "hud.toggleListening()", "hud.beginComposing()"]
        for function in ["func talk()", "func type()", "func tryFirstTask()"] {
            let body = try #require(model.body(of: function), "no \(function)")
            #expect(AppSource.calls("ShortcutRecording.end()", before: acting, in: body), "\(function)")
        }
    }

    @Test func closingSetupOrSettingsEndsARecording() throws {
        let model = try AppSource("Sources/Superdive/AppModel.swift")
        for function in ["func showSetup()", "func showSettings()"] {
            let body = try #require(model.body(of: function), "no \(function)")
            #expect(body.contains("NSWindow.willCloseNotification"))
            #expect(body.contains("ShortcutRecording.end()"), "\(function)")
        }
    }

    /// The recorder stops on the end notification, and when Superdive stops being the front app (System Settings
    /// opened from Setup, or the app a task brings back), where no key reaches it.
    @Test func theRecorderStopsWhenToldOrWhenSuperdiveLeavesTheFront() throws {
        let recorder = try AppSource("Sources/Superdive/Settings/ShortcutRecorder.swift")
        let body = try #require(recorder.body(of: "struct ShortcutRecorder: View"))
        for name in [".superdiveEndShortcutRecording", "NSApplication.didResignActiveNotification"] {
            #expect(body.contains("NotificationCenter.default.publisher(for: \(name))) { _ in stop() }"), "\(name)")
        }
        #expect(try #require(recorder.body(of: "private func start()")).contains("ShortcutRecording.end()"),
                "only one recorder records at a time")
    }
}

@Suite struct AppSetupWiringTests {
    /// AppModel.shortcutProblem, which Setup's and Settings' recorders both get, is ShortcutCheck's slot check.
    @Test func bothShortcutPickersUseTheSharedCheck() throws {
        let model = try AppSource("Sources/Superdive/AppModel.swift")
        let check = try #require(model.body(of: "func shortcutProblem("))
        #expect(check.contains("ShortcutCheck.problem(shortcut, slot:"))
        #expect(check.contains("HotKeyCenter.shared.isAvailable(shortcut, ignoring: slot)"))
        let dictate = try #require(model.body(of: "func dictate()"), "no func dictate()")
        #expect(AppSource.calls("ShortcutRecording.end()", before: ["hud.", "session."], in: dictate))
        for function in ["func showSetup()", "func showSettings()"] {
            #expect(try #require(model.body(of: function)).contains("self?.shortcutProblem($0, for: $1)"), "\(function)")
        }
    }

    /// SetupView shows every SetupStep, in SetupStep's order, and the Shortcuts step has a recorder for each slot.
    @Test func setupShowsEveryStepWithTheShortcutPicker() throws {
        let setup = try AppSource("Sources/Superdive/Setup/SetupView.swift")
        let view = try #require(setup.body(of: "struct SetupView: View"))
        #expect(view.contains("ForEach(SetupStep.allCases, id: \\.self) { step in"), "every step, unfiltered")
        let content = try #require(setup.body(of: "private func content(of step: SetupStep)"))
        let shortcuts = try #require(content.components(separatedBy: "case .shortcuts:").dropFirst().first?
            .components(separatedBy: "case .voice:").first)
        #expect(shortcuts.contains("shortcut: $settings.app.talkShortcut, problem: { shortcutProblem($0, .talk) }"))
        #expect(shortcuts.contains("shortcut: $settings.app.typeShortcut, problem: { shortcutProblem($0, .type) }"))
        #expect(shortcuts.contains("shortcut: $settings.app.dictateShortcut, problem: { shortcutProblem($0, .dictate) }"))
        #expect(try #require(setup.body(of: "struct ShortcutSetupRow: View")).contains("ShortcutRecorder("))
    }

    /// Each permission row lists PermissionHelp's items: the version's instructions, then the draggable app icon or
    /// why there is none.
    @Test func permissionRowsShowTheirHelp() throws {
        let setup = try AppSource("Sources/Superdive/Setup/SetupView.swift")
        let row = try #require(setup.body(of: "struct PermissionRow: View"))
        #expect(row.contains("ForEach(PermissionHelp.items(for: permission, status: status, app: Permissions.appToAdd())"))
        #expect(row.contains("case .instructions(let text): note(text)"))
        #expect(row.contains("case .dragApp(let app): AddAppHelper(permission: permission, app: app)"))
        #expect(row.contains("case .outsideApp: note(SetupCopy.outsideApp)"))
        let helper = try #require(setup.body(of: "struct AddAppHelper: View"))
        #expect(helper.contains("AppDragSource(app: app)"))
        #expect(helper.contains("Permissions.showForAdding(permission, app: app)"))
    }

    /// Settings' Shortcuts footnote is Setup's, which says how to stop and never that Talk stops a task.
    @Test func settingsDescribesTheShortcutsAsSetupDoes() throws {
        let settings = try AppSource("Sources/Superdive/Settings/SettingsView.swift")
        #expect(try #require(settings.body(of: "private var shortcutsSection")).contains("Text(SetupCopy.shortcutRoles)"))
        #expect(DocsTests.talkStops(in: SetupCopy.shortcutRoles).isEmpty)
        #expect(SetupCopy.shortcuts.hasPrefix(SetupCopy.shortcutRoles))
    }

    /// Setup's steps (this lane) and the Reopen button (the launch permissions PR) met in the same view: the Screen
    /// Recording row still offers Reopen once Superdive has asked for it, under the row's help.
    @Test func theScreenRecordingRowKeepsReopenBesideItsHelp() throws {
        let setup = try AppSource("Sources/Superdive/Setup/SetupView.swift")
        let content = try #require(setup.body(of: "private func content(of step: SetupStep)"))
        let permissions = try #require(content.components(separatedBy: "case .permissions:").dropFirst().first?
            .components(separatedBy: "case .keys:").first)
        #expect(permissions.contains("reopen: permission == .screenRecording"))
        #expect(permissions.contains("&& permissions.askedThisLaunch.contains(permission) ? permissions.reopen : nil"))
        let row = try #require(setup.body(of: "struct PermissionRow: View"))
        #expect(row.contains("var reopen: (() -> Void)? = nil"))
        #expect(AppSource.calls("ForEach(PermissionHelp.items(", before: ["if let reopen {"], in: row))
        #expect(row.contains("Button(\"Reopen\", action: reopen)"))
    }
}
