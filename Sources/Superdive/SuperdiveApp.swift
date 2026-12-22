import AppKit
import SuperdiveCore
import SuperdiveMac
import SwiftUI

/// The program is two: the app, and with `mcp` the server a coding agent starts. That one is chosen before anything
/// touches AppKit, so it never gets a menu bar mark, a window or a place in the Dock.
@main
enum SuperdiveMain {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "mcp" { MCPCommand.run() }
        SuperdiveApp.main()
    }
}

struct SuperdiveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(app: AppModel.shared)
        } label: {
            MenuBarLabel(session: AppModel.shared.session, later: AppModel.shared.later)
        }
        .menuBarExtraStyle(.menu)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon, also when run as a bare executable outside the .app bundle, unless Settings › Show in Dock is on
        // (`start` applies it).
        NSApp.setActivationPolicy(.accessory)
        AppModel.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.shutdown()
        DiagnosticLog.shared.flushSync()
        // Last, with everything saved. Sparkle's installer only waits for the process to be gone.
        ProcessEnd.skipLibraries()
    }

    /// A click on the Dock icon (Show in Dock) starts a session; opened again any other way, the panel comes back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        !AppModel.shared.reopened()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? { AppModel.shared.dockMenu() }
}

/// The status item: the template mark, with a dot while the mic is live or the screen is observed, and a ring while
/// computer audio is on.
struct MenuBarLabel: View {
    let session: any SessionController
    var later: LaterCenter?

    var body: some View {
        let sensing = session.micLive || session.screenObserved || later?.looksAtScreen == true
        Image(nsImage: BrandMark.menuBarImage(sensing: sensing, computerAudio: session.computerAudioOn))
            .accessibilityLabel(BrandMark.menuBarDescription(sensing: sensing, computerAudio: session.computerAudioOn))
    }
}

struct MenuContent: View {
    let app: AppModel

    private var speakAnswers: Binding<Bool> {
        Binding(
            get: { app.settings.app.voiceReply.enabled },
            set: { app.settings.app.voiceReply.enabled = $0 }
        )
    }

    private var floatingSubtitles: Binding<Bool> {
        Binding(
            get: { app.settings.app.subtitlesEnabled },
            set: { app.settings.app.subtitlesEnabled = $0 }
        )
    }

    var body: some View {
        Button(AppMenuItem.talk.title) { app.talk() }
            .keyboardShortcut(app.settings.app.talkShortcut.keyboardShortcut)
        Button(AppMenuItem.type.title) { app.type() }
            .keyboardShortcut(app.settings.app.typeShortcut.keyboardShortcut)
        Button("Dictate") { app.dictate() }
            .keyboardShortcut(app.settings.app.dictateShortcut.keyboardShortcut)
        if app.session.isSensing {
            Divider()
            if app.session.micLive {
                Text(app.session.micStaysOpen && !app.session.micStreaming ? "Microphone is listening (nothing is sent)"
                     : "Microphone is live")
            }
            if app.session.screenObserved { Text("Screen is being observed") }
            if app.session.computerAudioOn { Text("Computer audio is on") }
        }
        if let later = app.later { LaterMenuSection(later: later) { app.showSettings() } }
        Divider()
        Toggle("Speak Answers", isOn: speakAnswers)
        Toggle("Floating Subtitles", isOn: floatingSubtitles)
        Divider()
        Button(AppMenuItem.forgetRecentTasks.title) { app.forgetRecentTasks() }
        Divider()
        Button(AppMenuItem.settings.title) { app.showSettings() }
            .keyboardShortcut(",")
        Button("Setup…") { app.showSetup() }
        Button(AppMenuItem.sendFeedback.title) { app.sendFeedback() }
        if let updater = app.updater {
            Button(UpdateCopy.menuTitle(ready: updater.ready, available: updater.available)) { app.checkForUpdates() }
        }
        Divider()
        Button(AppMenuItem.quit.title) { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

extension Shortcut {
    /// The menu's display of a global shortcut. Only shown; Carbon does the work.
    var keyboardShortcut: KeyboardShortcut? {
        let equivalent: KeyEquivalent
        switch key {
        case "Space": equivalent = .space
        case "Return": equivalent = .return
        case "Tab": equivalent = .tab
        case "Esc": equivalent = .escape
        case "Delete": equivalent = .delete
        case "↑": equivalent = .upArrow
        case "↓": equivalent = .downArrow
        case "←": equivalent = .leftArrow
        case "→": equivalent = .rightArrow
        default:
            guard key.count == 1, let character = key.lowercased().first else { return nil }
            equivalent = KeyEquivalent(character)
        }
        var flags: EventModifiers = []
        if modifiers & Modifier.command != 0 { flags.insert(.command) }
        if modifiers & Modifier.shift != 0 { flags.insert(.shift) }
        if modifiers & Modifier.option != 0 { flags.insert(.option) }
        if modifiers & Modifier.control != 0 { flags.insert(.control) }
        return KeyboardShortcut(equivalent, modifiers: flags)
    }
}
