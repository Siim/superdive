import AppKit
import Foundation

/// The measuring stick's test app, `BackgroundFixture.app` (Sources/BackgroundFixture).
public enum FixtureBundle {
    public static let bundleID = "com.haugas.superdive.fixture"
    public static let executableName = "BackgroundFixture"
    public static let appName = "BackgroundFixture.app"

    /// The app's Info.plist; the same keys as Sources/BackgroundFixture/Info.plist (a test keeps them equal).
    public static var infoPlist: [String: Any] { [
        "CFBundleIdentifier": bundleID,
        "CFBundleName": "BackgroundFixture",
        "CFBundleDisplayName": "Superdive Fixture",
        "CFBundleExecutable": executableName,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "26.0",
        "LSApplicationCategoryType": "public.app-category.developer-tools",
        "NSHighResolutionCapable": true,
    ] }

    /// Where to find the app: `explicit`, else next to `executable` (the running CLI) or in `dist/` above it, else one
    /// assembled next to `executable` from the `BackgroundFixture` binary built with it.
    public static func locate(explicit: String?, executable: URL) throws -> URL {
        let manager = FileManager.default
        if let explicit {
            let url = URL(fileURLWithPath: explicit)
            guard manager.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path) else {
                throw FixtureError.missing("No app bundle at \(explicit).")
            }
            // bgcheck launches, drives and force-quits what it finds here: only ever the fixture.
            guard Bundle(url: url)?.bundleIdentifier == bundleID else {
                throw FixtureError.missing("\(explicit) isn't \(appName) (bundle ID \(bundleID)).")
            }
            return url
        }
        let folder = executable.deletingLastPathComponent()
        for candidate in [folder.appendingPathComponent(appName), folder.appendingPathComponent("dist/\(appName)")]
        where isCurrent(candidate, binary: folder.appendingPathComponent(executableName)) {
            return candidate
        }
        let binary = folder.appendingPathComponent(executableName)
        guard manager.isExecutableFile(atPath: binary.path) else {
            throw FixtureError.missing("No \(appName) or \(executableName) next to \(executable.path). "
                                       + "Build it with `swift build --product BackgroundFixture` or scripts/bundle.sh.")
        }
        let app = folder.appendingPathComponent(appName)
        try assemble(executable: binary, into: app)
        return app
    }

    /// Whether `app` exists and isn't older than a `binary` built next to it.
    static func isCurrent(_ app: URL, binary: URL) -> Bool {
        let manager = FileManager.default
        let inside = app.appendingPathComponent("Contents/MacOS/\(executableName)")
        guard manager.fileExists(atPath: inside.path) else { return false }
        guard let built = (try? manager.attributesOfItem(atPath: binary.path))?[.modificationDate] as? Date,
              let bundled = (try? manager.attributesOfItem(atPath: inside.path))?[.modificationDate] as? Date else {
            return true
        }
        return bundled >= built
    }

    /// Wraps `executable` into an app bundle at `app` and signs it ad hoc (LaunchServices launches only bundles).
    public static func assemble(executable: URL, into app: URL) throws {
        let manager = FileManager.default
        try? manager.removeItem(at: app)
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try manager.createDirectory(at: macOS, withIntermediateDirectories: true)
        try manager.copyItem(at: executable, to: macOS.appendingPathComponent(executableName))
        let plist = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw FixtureError.missing("Couldn't sign \(app.path).") }
    }
}

public enum FixtureError: Error, Equatable, CustomStringConvertible {
    case missing(String)
    case launch(String)

    public var description: String {
        switch self {
        case .missing(let text), .launch(let text): text
        }
    }
}

/// One line of the fixture's log.
public struct FixtureEvent: Sendable, Equatable {
    public var name: String
    public var fields: [String: String]

    public init(name: String, fields: [String: String] = [:]) {
        self.name = name
        self.fields = fields
    }

    public subscript(key: String) -> String? { fields[key] }

    /// The fixture was active when it logged this.
    public var wasActive: Bool { fields["active"] == "true" }

    /// Events from complete JSON lines; anything else is skipped.
    public static func parse(_ text: String) -> [FixtureEvent] {
        text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = object["event"] as? String else { return nil }
            var fields: [String: String] = [:]
            for (key, value) in object where key != "event" { fields[key] = "\(value)" }
            return FixtureEvent(name: name, fields: fields)
        }
    }
}

/// Reads the fixture's log as it grows.
public final class FixtureLogReader: @unchecked Sendable {
    // @unchecked: used from one task at a time (the bgcheck runner).
    public let url: URL
    private var offset: UInt64 = 0
    private var pending = Data()
    public private(set) var events: [FixtureEvent] = []

    public init(url: URL) {
        self.url = url
    }

    /// Events written since the last call.
    @discardableResult
    public func read() -> [FixtureEvent] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        let data = handle.readDataToEndOfFile()
        offset += UInt64(data.count)
        pending.append(data)
        // Only whole lines; a partial last line waits for the next read.
        guard let lastNewline = pending.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let complete = pending[pending.startIndex...lastNewline]
        pending = Data(pending[(lastNewline + 1)...])
        let new = FixtureEvent.parse(String(decoding: complete, as: UTF8.self))
        events += new
        return new
    }

    /// The number of events read so far: a mark to look for new events after.
    public var mark: Int { events.count }

    /// Events read after `mark`.
    public func events(after mark: Int) -> ArraySlice<FixtureEvent> {
        events[min(mark, events.count)...]
    }

    /// Waits until an event after `mark` matches, reading the log every 5 ms; nil after `timeout`. Returns the event
    /// and how long after the call it was read.
    public func wait(after mark: Int, timeout: Duration, _ matches: @Sendable (FixtureEvent) -> Bool) async -> (FixtureEvent, Duration)? {
        let start = ContinuousClock.now
        while true {
            read()
            if let found = events(after: mark).first(where: matches) { return (found, start.duration(to: .now)) }
            if start.duration(to: .now) >= timeout { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A running fixture, launched through LaunchServices with activation off (never `Process`, which activated a helper
/// and kept the focus for about 29 s, measured).
@MainActor
public final class FixtureSession {
    public let app: NSRunningApplication
    public let pid: Int32
    public let mainWindow: UInt32
    public let secondWindow: UInt32
    public let log: FixtureLogReader
    public let launchTime: Duration
    /// The web page loaded before the fixture said it was ready.
    public let webLoaded: Bool

    private init(app: NSRunningApplication, mainWindow: UInt32, secondWindow: UInt32, log: FixtureLogReader,
                 launchTime: Duration, webLoaded: Bool) {
        self.app = app
        pid = app.processIdentifier
        self.mainWindow = mainWindow
        self.secondWindow = secondWindow
        self.log = log
        self.launchTime = launchTime
        self.webLoaded = webLoaded
    }

    /// Launches a new instance of the fixture at `bundle`, logging to `logURL`, and waits until it is ready.
    public static func launch(bundle: URL, logURL: URL, timeout: Duration = .seconds(10)) async throws -> FixtureSession {
        FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = true
        configuration.environment = [
            "SUPERDIVE_FIXTURE_LOG": logURL.path,
            "SUPERDIVE_FIXTURE_PARENT": String(getpid()),
        ]
        let start = ContinuousClock.now
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        } catch {
            throw FixtureError.launch("The fixture didn't launch: \(error.localizedDescription)")
        }
        let log = FixtureLogReader(url: logURL)
        guard let (ready, _) = await log.wait(after: 0, timeout: timeout, { $0.name == "ready" }),
              let main = ready["main"].flatMap(UInt32.init), let second = ready["second"].flatMap(UInt32.init) else {
            app.forceTerminate()
            throw FixtureError.launch("The fixture didn't say it was ready within \(timeout).")
        }
        return FixtureSession(app: app, mainWindow: main, secondWindow: second, log: log,
                              launchTime: start.duration(to: .now), webLoaded: ready["web"] == "loaded")
    }

    /// The fixture as a background target.
    public func target(_ window: UInt32) -> TargetWindowInfo {
        TargetWindowInfo(pid: pid, windowID: window)
    }

    /// Times the fixture logged that it became active.
    public var activations: Int {
        log.read()
        return log.events.filter { $0.name == "activated" }.count
    }

    /// Quits the fixture (it writes nothing to disk but its log).
    public func terminate() async {
        app.terminate()
        let deadline = ContinuousClock.now + .seconds(2)
        while !app.isTerminated, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        if !app.isTerminated { app.forceTerminate() }
    }
}

/// A pid and window, before an `AppInfo` is attached.
public struct TargetWindowInfo: Sendable, Equatable {
    public var pid: Int32
    public var windowID: UInt32
}
