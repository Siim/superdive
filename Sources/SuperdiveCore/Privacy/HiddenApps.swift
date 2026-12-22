import Foundation
import Synchronization

/// An app the user never wants shown to Superdive (Settings › Hidden apps).
public struct HiddenApp: Codable, Sendable, Hashable, Identifiable {
    public var bundleID: String
    /// Its name as macOS shows it, for the user only.
    public var name: String

    public var id: String { bundleID.lowercased() }

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }

    /// Whether `other` is this app or one shipped as part of it: "com.1password.1password.helper" is 1Password. The same
    /// rule as for sensitive apps.
    public func covers(_ other: String?) -> Bool {
        guard let other = other?.lowercased(), !bundleID.isEmpty else { return false }
        return other == id || other.hasPrefix(id + ".")
    }
}

/// The one rule: may Superdive see this app? Everything that reads the screen, or acts on it, asks here right as it
/// does, so hiding an app works from the next look on, in the middle of a task too.
///
/// Readers (`HiddenAppsReadersTests` fails when a new one doesn't ask):
/// - Pictures: the display stream leaves hidden apps' windows out (`DisplayRouter.makeContentFilter`), and no frame is
///   handed out while a hidden app the stream doesn't leave out has a window on screen (`ScreenCaptureEyes`). Text
///   recognition reads those same frames. A background task's window is never a hidden app's (`TargetFinder`, `WindowEyes`).
/// - Accessibility: `AXAccessibility`, `ScopedAccessibility` and `RecipientField` read nothing from a hidden app.
/// - Names: `InstalledApps` leaves hidden apps out of the list the models get, and the app in front is `AppInfo.hiddenApp`.
/// - Sound: `SystemAudioSource` leaves hidden apps out of computer audio.
/// - Everything that isn't the running task (computer audio, watches, coding agents, the phone, the voice service's hints)
///   asks `outsideTask`: the user's yes is for one task only.
/// - Hands: `CGEventHands` and `BackgroundHands` throw `HiddenAppInTheWay` instead of acting on one.
///
/// With nothing hidden, asking costs one atomic load.
public final class HiddenApps: Sendable {
    /// The user's list, which the app and the CLI set.
    public static let shared = HiddenApps()

    private struct State: Sendable {
        var apps: [HiddenApp] = []
        /// Hidden apps the user lets the running task see.
        var allowed: [HiddenApp] = []
        var hidden: [HiddenApp] { allowed.isEmpty ? apps : apps.filter { app in !allowed.contains { $0.id == app.id } } }
    }

    private let state: Mutex<State>
    private let active: Atomic<Bool>
    private let version = Atomic<UInt64>(0)
    /// The list that no task is let past. Nil in that list itself.
    private let strict: HiddenApps?
    /// The bundle IDs of the app process `pid` belongs to. Nil: ask macOS (`ProcessOwner`).
    public let ownersOf: (@Sendable (Int32) -> [String])?

    public convenience init(_ apps: [HiddenApp] = [], ownersOf: (@Sendable (Int32) -> [String])? = nil) {
        self.init(apps, ownersOf: ownersOf, strict: HiddenApps(apps, ownersOf: ownersOf, strict: nil))
    }

    private init(_ apps: [HiddenApp], ownersOf: (@Sendable (Int32) -> [String])?, strict: HiddenApps?) {
        self.ownersOf = ownersOf
        self.strict = strict
        state = Mutex(State(apps: apps))
        active = Atomic(!apps.isEmpty)
    }

    /// The same list for whatever isn't the running task, and for whatever goes on after it: an app that the user lets
    /// the task see (`allow`) is still hidden here.
    public var outsideTask: HiddenApps { strict ?? self }

    /// Whether anything is hidden now. False costs a reader nothing more.
    public var isActive: Bool { active.load(ordering: .acquiring) }

    /// Moves whenever what is hidden changes, so a capture filter made before knows it is out of date.
    public var revision: UInt64 { version.load(ordering: .acquiring) }

    /// The user's list, whatever a task may see for now.
    public var apps: [HiddenApp] { state.withLock { $0.apps } }

    /// The apps hidden right now: the list without what the running task may see.
    public var hiddenNow: [HiddenApp] { isActive ? state.withLock { $0.hidden } : [] }

    /// The hidden app that `bundleID` is, or is part of. Nil for an app Superdive may see.
    public func app(for bundleID: String?) -> HiddenApp? {
        guard isActive, let bundleID else { return nil }
        return state.withLock { $0.hidden.first { $0.covers(bundleID) } }
    }

    public func hides(_ bundleID: String?) -> Bool { app(for: bundleID) != nil }

    /// The first hidden app among the owners of what a step would act on.
    public func app(among bundleIDs: [String?]) -> HiddenApp? {
        guard isActive else { return nil }
        return bundleIDs.lazy.compactMap { self.app(for: $0) }.first
    }

    /// Replaces the user's list. Returns the apps that weren't hidden before.
    @discardableResult
    public func set(_ apps: [HiddenApp]) -> [HiddenApp] {
        var seen = Set<String>()
        let clean = apps.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
        strict?.set(clean)
        return change { state in
            let before = Set(state.apps.map(\.id))
            state.apps = clean
            state.allowed.removeAll { app in !clean.contains { $0.id == app.id } }
            return clean.filter { !before.contains($0.id) }
        }
    }

    /// The user lets the running task see `app`. Nothing else may (`outsideTask`).
    public func allow(_ app: HiddenApp) {
        change { state in
            if !state.allowed.contains(where: { $0.id == app.id }) { state.allowed.append(app) }
        }
    }

    /// The task is over: what it was allowed to see is hidden again. Returns what that was.
    @discardableResult
    public func endAllowances() -> [HiddenApp] {
        guard state.withLock({ !$0.allowed.isEmpty }) else { return [] }
        return change { state in
            defer { state.allowed = [] }
            return state.allowed
        }
    }

    @discardableResult
    private func change<T: Sendable>(_ body: (inout State) -> T) -> T {
        state.withLock { state in
            let before = state.hidden
            let result = body(&state)
            let after = state.hidden
            if before != after {
                active.store(!after.isEmpty, ordering: .releasing)
                version.add(1, ordering: .acquiringAndReleasing)
            }
            return result
        }
    }

    // MARK: What the Pilot and the models get

    /// `app` as Superdive may know it: a hidden one without its name and bundle ID.
    public func masked(_ app: AppInfo) -> AppInfo {
        hides(app.bundleID) || hides(app.ownerBundleID) ? .hiddenApp(pid: app.pid) : app
    }

    /// `observation` without anything that belongs to a hidden app, for the case that one came to the front, or was
    /// hidden, between two of the reads that made it.
    public func masked(_ observation: Observation) -> Observation {
        guard isActive else { return observation }
        var seen = observation
        seen.app = seen.app.map(masked)
        seen.elements.removeAll { hides($0.ownerBundleID) }
        if hides(seen.focus?.ownerBundleID) { seen.focus = nil }
        if hides(seen.elementUnderPointer?.ownerBundleID) { seen.elementUnderPointer = nil }
        if seen.app?.isHiddenApp == true {
            seen.window = nil
            seen.selectedText = nil
        }
        return seen
    }

    // MARK: Saved list

    /// The list in the app's saved preferences (`AppPreferences.hiddenApps`), for the CLI, which has none of its own.
    public static func saved(in preferences: Data?) -> [HiddenApp] {
        struct Saved: Decodable { var hiddenApps: HiddenAppList? }
        guard let preferences else { return [] }
        return (try? JSONDecoder().decode(Saved.self, from: preferences))?.hiddenApps?.apps ?? []
    }
}

/// The saved list, read entry by entry: one this build can't read doesn't show all the others to Superdive again.
public struct HiddenAppList: Decodable, Sendable {
    public var apps: [HiddenApp] = []

    private enum Keys: String, CodingKey { case bundleID, name }

    public init(from decoder: any Decoder) throws {
        var entries = try decoder.unkeyedContainer()
        while !entries.isAtEnd {
            guard let entry = try? entries.nestedContainer(keyedBy: Keys.self) else {
                // Not an app: stepped over.
                guard (try? entries.decode(Skipped.self)) != nil else { break }
                continue
            }
            guard let bundleID = try? entry.decode(String.self, forKey: .bundleID), !bundleID.isEmpty else { continue }
            apps.append(HiddenApp(bundleID: bundleID, name: (try? entry.decode(String.self, forKey: .name)) ?? bundleID))
        }
    }

    private struct Skipped: Decodable { init(from decoder: any Decoder) throws {} }
}

extension AppInfo {
    /// What a hidden app is called wherever its name could reach a model. A plan may name it so, to ask for it.
    public static let hiddenAppName = "the hidden app"

    /// The app in front when the user hides it: only its process, which nothing sends.
    public static func hiddenApp(pid: Int32) -> AppInfo { AppInfo(name: hiddenAppName, pid: pid) }

    public var isHiddenApp: Bool { bundleID == nil && name == Self.hiddenAppName }
}

/// Hands throw this instead of acting: `app` is hidden from Superdive and its window is on top where the action would
/// land, has the keyboard, or is what the step would open. Nothing happened. The Pilot asks the user whether this task
/// may see the app.
public struct HiddenAppInTheWay: Error, Sendable, Equatable, LocalizedError {
    public var app: HiddenApp
    /// The step asked for the app itself, rather than ran into it.
    public var wanted: Bool

    public init(app: HiddenApp, wanted: Bool = false) {
        self.app = app
        self.wanted = wanted
    }

    public var errorDescription: String? { "\(app.name) is hidden from Superdive." }
}
