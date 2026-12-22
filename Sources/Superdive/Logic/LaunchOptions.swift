import Foundation
import struct SuperdiveCore.CodingAgentSettings
import enum SuperdiveCore.HarnessKind

/// Command-line switches.
struct LaunchOptions: Equatable {
    /// `--brain`: this launch's Brain instead of the one in Settings.
    enum Brain: Equatable {
        /// `--brain none`: only the Grammar and Router fast paths.
        case off
        case harness(HarnessKind)
    }

    /// `--demo`: play the scripted session in a loop.
    var demo = false
    /// `--demo-scene <name>`: play up to that scene and hold it (implies --demo).
    var demoScene: String?
    /// `--capturable`: keep the HUD and overlay in screen captures (for screenshots of the UI itself).
    var capturable = false
    /// `--expand-plan`: open the plan list for every task.
    var expandPlan = false
    /// `--show setup|settings`: open that window at launch.
    var show: String?
    /// `--run "<request>"`: submit this request once the app is up, for automation and proof runs.
    var run: String?
    /// `--background`: started by a coding agent's `superdive mcp`, so no window opens over what the user is doing.
    var background = false
    /// `--brain claude-code|codex|antigravity|none`.
    var brain: Brain?
    /// `--audio-file <path>` (debug): the Talk shortcut plays this file into Scribe instead of opening the mic, so voice
    /// can be checked without speaking or speakers (e.g. a file made with `say -o`).
    var audioFile: URL?
    /// `--trace` (debug): Pilot events, HUD phases and sensor changes on stderr, timed from launch (`EventTrace`).
    var trace = false
    /// `--panel open|orb`: open the session panel at launch, in full or minimized to the orb (for screenshots of its
    /// states, with `--demo-scene` and `--capturable`).
    var panel: Panel?
    /// `--reminder-seconds <seconds>` (debug): overrides the 30-minute long-session listening reminder threshold.
    var reminderThreshold: Duration?
    /// `--update-quiet-seconds <seconds>` (debug): how long everything must be quiet before an update installs itself.
    var updateQuiet: Double?

    enum Panel: String, Equatable {
        case open, orb
    }

    init(arguments: [String]) {
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        demo = arguments.contains("--demo")
        capturable = arguments.contains("--capturable")
        expandPlan = arguments.contains("--expand-plan")
        trace = arguments.contains("--trace")
        background = arguments.contains(CodingAgentSettings.backgroundLaunchArgument)
        show = value("--show")
        panel = value("--panel").flatMap(Panel.init(rawValue:))
        if let scene = value("--demo-scene") {
            demoScene = scene
            demo = true
        }
        if let request = value("--run")?.trimmingCharacters(in: .whitespacesAndNewlines), !request.isEmpty {
            run = request
        }
        if let path = value("--audio-file"), !path.isEmpty {
            audioFile = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        if let secondsText = value("--reminder-seconds"), let seconds = Double(secondsText), seconds > 0, seconds.isFinite {
            reminderThreshold = .seconds(seconds)
        }
        if let secondsText = value("--update-quiet-seconds"), let seconds = Double(secondsText), seconds >= 0, seconds.isFinite {
            updateQuiet = seconds
        }
        switch value("--brain") {
        case "none": brain = .off
        case let name?: brain = HarnessKind(rawValue: name).map(Brain.harness)
        case nil: brain = nil
        }
    }
}
