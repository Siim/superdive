import Foundation

/// An app that runs now, as far as finding it by what an agent calls it goes.
public struct RunningApp: Sendable, Equatable {
    public var name: String
    public var bundleID: String?
    /// The `.app`, or the program itself for one that has no bundle (`swift run`). Links resolved.
    public var path: String?
    public var pid: Int32
    public var launched: Date?
    /// Has a Dock icon. Helpers and menu-bar apps don't.
    public var isRegular: Bool

    public init(name: String, bundleID: String? = nil, path: String? = nil, pid: Int32, launched: Date? = nil,
                isRegular: Bool = true) {
        self.name = name
        self.bundleID = bundleID
        self.path = path
        self.pid = pid
        self.launched = launched
        self.isRegular = isRegular
    }

    public var info: AppInfo { AppInfo(name: name, bundleID: bundleID, pid: pid, ownerBundleID: bundleID) }
}

/// Finds the running app an agent means: by pid, path (of the app, its program, or the build folder it is in), bundle id
/// or name, in that order. It never guesses between different apps; between copies of the same one it takes the newest,
/// which is the one just built and started, and says so.
public enum AgentAppMatch {
    public struct Found: Sendable, Equatable {
        public var app: RunningApp
        /// Says which copy was taken, when more than one runs.
        public var note: String?
    }

    public static func find(_ query: String, in apps: [RunningApp]) throws(AgentProblem) -> Found {
        let query = query.trimmingCharacters(in: CharacterSet(charactersIn: "\"'").union(.whitespacesAndNewlines))
        guard !query.isEmpty else { throw AgentProblem("`app` is empty.") }
        let lowered = query.lowercased()
        if lowered.hasPrefix("pid:") || query.allSatisfy(\.isNumber) {
            let digits = lowered.hasPrefix("pid:") ? String(lowered.dropFirst(4)).trimmingCharacters(in: .whitespaces) : query
            guard let pid = Int32(digits), let app = apps.first(where: { $0.pid == pid }) else {
                throw AgentProblem("No app runs with process id \(digits.prefix(20)).")
            }
            return Found(app: app)
        }
        let ways: [(RunningApp) -> Bool] = query.contains("/")
            ? [byPath(query)]
            : [{ $0.bundleID?.lowercased() == lowered }, byName(query), byPartOfName(query)]
        for matches in ways {
            let found = apps.filter(matches)
            // A helper with the same name (or in the same folder) gives way to the app with a Dock icon.
            let regular = found.filter(\.isRegular)
            let candidates = regular.isEmpty ? found : regular
            if !candidates.isEmpty { return try pick(candidates, for: query) }
        }
        throw notRunning(query, apps: apps)
    }

    private static func pick(_ apps: [RunningApp], for query: String) throws(AgentProblem) -> Found {
        guard let newest = apps.max(by: { ($0.launched ?? .distantPast, $0.pid) < ($1.launched ?? .distantPast, $1.pid) }) else {
            throw AgentProblem("No app runs as \"\(query)\".")
        }
        guard apps.count > 1 else { return Found(app: newest) }
        guard Set(apps.map { fold($0.name) }).count == 1 else {
            let names = apps.prefix(6).map { "\($0.name) (pid:\($0.pid))" }.joined(separator: ", ")
            throw AgentProblem("\"\(query)\" could be several apps: \(names). Say which.")
        }
        let place = newest.path.map { " at \($0)" } ?? ""
        return Found(app: newest, note: "\(apps.count) copies of \(newest.name) run. This is the newest, pid:\(newest.pid)\(place).")
    }

    private static func notRunning(_ query: String, apps: [RunningApp]) -> AgentProblem {
        let missing = query.contains("/") ? "Nothing from \(query) is running." : "\"\(query)\" isn't running."
        let start = startCommand(for: query).map { "Start it first, for example `\($0)`, then try again." } ?? "Start it first, then try again."
        let running = apps.filter(\.isRegular).map(\.name).sorted().prefix(20).joined(separator: ", ")
        return AgentProblem("\(missing) \(start) Running now: \(running.isEmpty ? "no apps" : running).")
    }

    /// How to start it behind the user's windows. Nil for a folder or a program without a bundle: `open` shows the one in
    /// Finder and runs the other in Terminal.
    private static func startCommand(for query: String) -> String? {
        guard query.contains("/") else {
            // A bundle id has at least three parts; "draw.io" is a name.
            let isBundleID = !query.contains(" ") && query.split(separator: ".", omittingEmptySubsequences: false).count > 2
            return "open -g \(isBundleID ? "-b" : "-a") \(CodingAgentSetup.shellQuoted(query))"
        }
        // A shell doesn't write out a quoted "~".
        let path = (query as NSString).expandingTildeInPath
        guard let end = (path + "/").range(of: ".app/")?.upperBound else { return nil }
        return "open -g \(CodingAgentSetup.shellQuoted(String((path + "/")[..<end].dropLast())))"
    }

    // MARK: Ways to match

    private static func byName(_ query: String) -> (RunningApp) -> Bool {
        let wanted = fold(query)
        return { app in
            fold(app.name) == wanted || app.path.map { fold(lastComponent($0)) == wanted } ?? false
        }
    }

    private static func byPartOfName(_ query: String) -> (RunningApp) -> Bool {
        let wanted = fold(query)
        guard wanted.count >= 3 else { return { _ in false } }
        return { app in app.isRegular && fold(app.name).contains(wanted) }
    }

    private static func byPath(_ query: String) -> (RunningApp) -> Bool {
        let expanded = (query as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            // From the agent's own folder, which Superdive doesn't know: "build/My.app", its program, or "build/Debug".
            var tail = expanded
            while tail.hasPrefix("./") { tail.removeFirst(2) }
            while tail.hasSuffix("/") { tail.removeLast() }
            guard !tail.isEmpty, !tail.hasPrefix("..") else { return { _ in false } }
            let place = "/" + tail + "/"
            let bundle = place.range(of: ".app/").map { String(place[..<$0.upperBound]) }
            return { app in
                guard let path = app.path.map({ $0 + "/" }) else { return false }
                return path.contains(place) || bundle.map { path.hasSuffix($0) } ?? false
            }
        }
        let wanted = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        return { app in
            guard let path = app.path else { return false }
            return path == wanted || path.hasPrefix(wanted == "/" ? "/" : wanted + "/") || wanted.hasPrefix(path + "/")
        }
    }

    private static func lastComponent(_ path: String) -> String { (path as NSString).lastPathComponent }

    private static func fold(_ text: String) -> String {
        var folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        if folded.hasSuffix(".app") { folded.removeLast(4) }
        return folded.trimmingCharacters(in: .whitespaces)
    }
}
