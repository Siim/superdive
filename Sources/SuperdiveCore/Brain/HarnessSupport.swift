import Foundation

/// Whether a harness can plan right now, and what the user should do when it can't.
public enum HarnessStatus: Sendable, Equatable {
    case ready(version: String)
    /// Not installed. The hint says how to install it.
    case missing(hint: String)
    /// Installed but signed out. The hint says how to sign in.
    case signedOut(hint: String)
    /// Installed but unusable for another reason (too old, not running, probe failed).
    case unavailable(reason: String)

    public var isReady: Bool { if case .ready = self { true } else { false } }
}

/// A Brain reached through a harness, with discovery and lifecycle.
public protocol HarnessBrain: Brain {
    var kind: HarnessKind { get }
    /// Probes the install and sign-in state. Runs a few short CLI calls; never plans.
    func status() async -> HarnessStatus
    /// Gets ready for a fast first plan (Claude Code pre-spawns its warm spare process, Codex starts its app-server
    /// and a warm spare thread). A no-op elsewhere.
    func prewarm() async
    /// Ends anything kept running. Call before discarding the Brain.
    func shutdown() async
}

extension HarnessBrain {
    public func prewarm() async {}
    public func shutdown() async {}
}

// MARK: - Locating CLIs

enum HarnessLocator {
    /// The first executable named `name` on `PATH`, then in `knownPaths` (`~` expands to `home`).
    static func locate(_ name: String, environment: [String: String], knownPaths: [String], home: URL) -> URL? {
        let manager = FileManager.default
        let searchPath = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent(name).path }
        let known = knownPaths.map { $0.hasPrefix("~/") ? home.appendingPathComponent(String($0.dropFirst(2))).path : $0 }
        for path in searchPath + known {
            var isDirectory: ObjCBool = false
            let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            if manager.isExecutableFile(atPath: path), manager.fileExists(atPath: target, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    static func flags(in help: String) -> Set<String> {
        guard let expression = try? NSRegularExpression(pattern: "--[A-Za-z][A-Za-z0-9-]*") else { return [] }
        return Set(expression.matches(in: help, range: NSRange(help.startIndex..., in: help)).compactMap {
            Range($0.range, in: help).map { String(help[$0]) }
        })
    }

    /// The first `x.y.z` in a `--version` line ("2.1.347 (Claude Code)", "codex-cli 0.164.0").
    static func version(in text: String) -> String? {
        guard let range = text.range(of: #"\d+\.\d+(\.\d+)?"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }
}

// MARK: - Private workspace

/// A private 0700 temporary folder: `cwd` is the CLI's empty working directory, `io` holds schema, output
/// and image files. Ephemeral workspaces are removed when the call returns; stable workspaces (`isStable == true`)
/// are reused across server restarts so the CLI's `<environment_context><cwd>` stays cache-stable.
struct HarnessWorkspace: Sendable {
    let root: URL
    let cwd: URL
    let io: URL
    let isStable: Bool

    init(root: URL, cwd: URL, io: URL, isStable: Bool = false) {
        self.root = root
        self.cwd = cwd
        self.io = io
        self.isStable = isStable
    }

    static func make(in base: URL = FileManager.default.temporaryDirectory) throws -> HarnessWorkspace {
        let manager = FileManager.default
        let parent = base.appendingPathComponent("Superdive-brain", isDirectory: true)
        let root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = HarnessWorkspace(root: root, cwd: root.appendingPathComponent("cwd", isDirectory: true),
                                         io: root.appendingPathComponent("io", isDirectory: true))
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try manager.createDirectory(at: workspace.cwd, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try manager.createDirectory(at: workspace.io, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            try? manager.removeItem(at: root)
            throw SuperdiveError.brain("Couldn't create a private working folder.")
        }
        return workspace
    }

    /// A deterministic private 0700 workspace (`Superdive-brain/<name>/cwd` and `io`), reused across server restarts.
    static func makeStable(named name: String, in base: URL = FileManager.default.temporaryDirectory) throws -> HarnessWorkspace {
        let manager = FileManager.default
        let parent = base.appendingPathComponent("Superdive-brain", isDirectory: true)
        let root = parent.appendingPathComponent(name, isDirectory: true)
        let workspace = HarnessWorkspace(root: root, cwd: root.appendingPathComponent("cwd", isDirectory: true),
                                         io: root.appendingPathComponent("io", isDirectory: true), isStable: true)
        do {
            for dir in [parent, root, workspace.cwd, workspace.io] {
                if let attrs = try? manager.attributesOfItem(atPath: dir.path),
                   (attrs[.type] as? FileAttributeType) != .typeDirectory {
                    try manager.removeItem(at: dir)
                }
                try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
        } catch {
            throw SuperdiveError.brain("Couldn't create a private working folder.")
        }
        return workspace
    }

    func remove() {
        guard !isStable else { return }
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes a file only this user can read.
    func write(_ data: Data, named name: String) throws -> URL {
        let url = io.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw SuperdiveError.brain("Couldn't write a private working file.")
        }
        return url
    }
}

// MARK: - Errors

/// stderr and error-text markers, as in VoxClip's connector catalog.
struct HarnessErrorMarkers: Sendable {
    var auth: [String]
    var limit: [String]
    var overload: [String]
    var model: [String]
    var network: [String] = HarnessErrorMarkers.networkDefaults

    static let networkDefaults = [
        "ECONNREFUSED", "ENETUNREACH", "EHOSTUNREACH", "Connection refused", "connect ETIMEDOUT",
        "getaddrinfo ENOTFOUND", "fetch failed", "error sending request for url", "dns error",
        "failed to lookup address information", "No route to host", "Network is unreachable", "os error 61",
        "os error 65", "tcp connect error",
    ]

    static let claude = HarnessErrorMarkers(
        auth: ["Not logged in", "/login", "Invalid API key", "OAuth token", "authentication_error"],
        limit: ["usage limit", "rate limit", "rate_limit_error", "limit reached", "hit your limit"],
        overload: ["overloaded", "529"],
        model: [
            "model_not_found", "not_found_error", "model not found", "issue with the selected model",
            "invalid model", "unsupported model", "unknown model", "not available", "does not have access",
        ])

    static let codex = HarnessErrorMarkers(
        auth: ["401", "Unauthorized", "Not logged in"],
        limit: ["usage limit", "rate limit", "rate_limit_error", "hit your limit", "usageLimitExceeded", "rateLimitExceeded", "429"],
        overload: ["overloaded"],
        model: [
            "model_not_found", "modelNotFound", "model not found", "does not exist", "not supported",
            "invalid model", "unsupported model", "unknown model", "not available", "does not have access",
        ])

    static let antigravity = HarnessErrorMarkers(
        auth: ["not logged in", "unauthenticated", "sign in", "401"],
        limit: ["quota", "rate limit", "rate_limit_error", "hit your limit", "resource_exhausted", "429"],
        overload: ["overloaded", "unavailable", "503"],
        model: [
            "model not found", "unknown model", "invalid model", "unsupported model",
            "not available", "does not have access",
        ])
}

enum HarnessErrors {
    /// Turns a CLI's error text (and HTTP status, when it reports one) into a user-facing error.
    /// The message shown keeps only the first line, capped, so prompts or screen text never reach the HUD.
    static func classify(_ message: String, status: Int? = nil, kind: HarnessKind, model: String,
                         markers: HarnessErrorMarkers) -> SuperdiveError {
        func has(_ list: [String]) -> Bool { list.contains { message.localizedCaseInsensitiveContains($0) } }
        let name = kind.label
        if status == 401 || has(markers.auth) { return .harnessSignedOut(name) }
        if status == 429 || has(markers.limit) { return .brain("\(name) hit its usage limit. Try again later or switch the Brain.") }
        if status == 529 || has(markers.overload) { return .brain("\(name) is overloaded. Try again in a moment.") }
        if has(markers.model) { return .brain("\(name) can't use the model \(safe(model, limit: 60)). Pick another in Settings.") }
        if status == 403 || (kind == .antigravity && message.localizedCaseInsensitiveContains("403")) {
            return .harnessSignedOut(name)
        }
        if has(markers.network) { return .brain("\(name) can't reach the network.") }
        let line = firstLine(message)
        return .brain(line.isEmpty ? "\(name) stopped without a plan." : "\(name): \(safe(line, limit: 200))")
    }

    static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
    }

    static func safe(_ text: String, limit: Int) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(limit).map(Character.init))
    }

    /// Maps runner failures; passes Superdive errors and cancellation through.
    static func map(_ error: any Error, kind: HarnessKind) -> any Error {
        switch error {
        case is CancellationError, is SuperdiveError: error
        case ProcessFailure.notFound: SuperdiveError.harnessMissing(kind.label)
        case ProcessFailure.timedOut: SuperdiveError.timeout(kind.label)
        case ProcessFailure.outputTooLarge: SuperdiveError.invalidOutput("\(kind.label) wrote too much output.")
        default: SuperdiveError.brain("\(kind.label) couldn't be started.")
        }
    }
}

extension SuperdiveError {
    /// Whether retrying or re-planning the Brain turn cannot fix this failure (such as a missing/signed-out CLI,
    /// invalid/unsupported model, usage limit, missing permission or key, or an explicit refusal).
    public var isNonRetryableBrainError: Bool {
        switch self {
        case .harnessMissing, .harnessSignedOut, .permission, .refused, .missingKey:
            true
        case .brain(let message):
            Self.isNonRetryableBrainMessage(message)
        case .jev, .scribe, .invalidOutput, .timeout:
            false
        }
    }

    /// Whether a Brain error message indicates a permanent configuration or account failure rather than a transient
    /// interruption.
    public static func isNonRetryableBrainMessage(_ message: String) -> Bool {
        let markers = [
            "can't use the model",
            "pick another in settings",
            "pick one in settings",
            "model name isn't valid",
            "model_not_found",
            "model not found",
            "usage limit",
            "api key",
            "not signed in",
            "signed out",
            "logged out",
            "not logged in",
            "isn't installed",
        ]
        if markers.contains(where: { message.localizedCaseInsensitiveContains($0) }) {
            return true
        }
        return message.range(of: #"\bsign in\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

// MARK: - JSON

enum HarnessJSON {
    /// One JSON object from a line, or nil.
    static func object(_ text: some StringProtocol) -> [String: Any]? {
        guard let data = String(text).data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return value as? [String: Any]
    }

    /// The JSON object in a model's text: the whole text, a ```json fence, or the outermost `{…}`.
    static func extractObject(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let object = object(trimmed) { return object }
        if let fence = trimmed.range(of: "```"), let end = trimmed.range(of: "```", range: fence.upperBound..<trimmed.endIndex) {
            var inner = trimmed[fence.upperBound..<end.lowerBound]
            if let newline = inner.firstIndex(of: "\n"), !inner[..<newline].contains("{") { inner = inner[inner.index(after: newline)...] }
            if let object = object(inner.trimmingCharacters(in: .whitespacesAndNewlines)) { return object }
        }
        guard let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}"), open < close else { return nil }
        return object(trimmed[open...close])
    }

    /// A JSON number as an Int. JSON booleans aren't numbers; 0 and 1 are (an NSNumber of 0 or 1 also casts to Bool,
    /// so the check is on the CoreFoundation type).
    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.intValue
    }

    /// A JSON number as a Double (booleans rejected, as in `int(_:)`).
    static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }
}

enum PlanDecoding {
    /// Decodes with `Plan`'s own Decodable, turns `at` and `path` into fractions of the screenshot the turn sent
    /// (`imageSize`, nil when it sent none), then validates the steps and their `unless` branches. Every failure
    /// becomes `SuperdiveError.invalidOutput`.
    static func plan(from object: [String: Any], kind: HarnessKind, maxSteps: Int, imageSize: CGSize? = nil) throws -> Plan {
        let data: Data
        do { data = try JSONSerialization.data(withJSONObject: object) } catch {
            throw SuperdiveError.invalidOutput("\(kind.label) returned a plan that isn't JSON.")
        }
        return try plan(from: data, kind: kind, maxSteps: maxSteps, imageSize: imageSize)
    }

    static func plan(from data: Data, kind: HarnessKind, maxSteps: Int, imageSize: CGSize? = nil) throws -> Plan {
        var decoded: Plan
        do { decoded = try JSONDecoder().decode(Plan.self, from: data) } catch {
            throw SuperdiveError.invalidOutput("\(kind.label) returned a plan Superdive can't read.")
        }
        let validated: Plan
        do {
            for (index, step) in decoded.steps.enumerated() {
                do { decoded.steps[index] = try step.inFractions(of: imageSize) } catch let error as PlanError {
                    throw error.atStep(index)
                }
            }
            validated = try decoded.validated(maxSteps: maxSteps)
        } catch let error as PlanError {
            throw SuperdiveError.invalidOutput(describe(error))
        }
        return try StepValidation.validated(validated)
    }

    static func describe(_ error: PlanError) -> String {
        switch error {
        case .tooManySteps(let count): "the plan has \(count) steps"
        case .missingField(let step, let field): "step \(step + 1) of the plan has no \(field)"
        case .badKeys(let step, let keys): "step \(step + 1) of the plan has unknown keys \"\(HarnessErrors.safe(keys, limit: 40))\""
        case .badCoordinates(let step, let field): "step \(step + 1) of the plan has unusable \(field) coordinates"
        case .noScreenshot(let step): "step \(step + 1) of the plan has a path but no screenshot was sent"
        case .badStyle(let step, let style): "step \(step + 1) of the plan has an unreadable style \"\(HarnessErrors.safe(style, limit: 40))\""
        case .badMacCommand(let step, let text): "step \(step + 1) of the plan has an unknown mac command \"\(HarnessErrors.safe(text, limit: 60))\""
        case .tooManyTargets(let step, let count): "step \(step + 1) of the plan has \(count) targets"
        }
    }
}
