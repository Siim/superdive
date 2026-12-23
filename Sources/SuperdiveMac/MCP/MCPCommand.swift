import AppKit
import Foundation
import SuperdiveCore

/// `Superdive.app/Contents/MacOS/Superdive mcp` and `superdive mcp`: an MCP server on stdin and stdout, for a coding agent
/// to start. It never shows anything and never touches the screen itself: only the app has the permissions, so each tool
/// call goes to the running app, which is started in the background when it isn't running.
public enum MCPCommand {
    /// Runs until the client closes stdin, then exits. For the app's entry point, before there is any window server
    /// connection.
    public static func run() -> Never {
        Task {
            await serve(input: STDIN_FILENO, output: STDOUT_FILENO)
            exit(0)
        }
        dispatchMain()
    }

    /// The same, for a program that is async already.
    public static func serve() async { await serve(input: STDIN_FILENO, output: STDOUT_FILENO) }

    static func serve(input: Int32, output: Int32, app: AgentApp = .live) async {
        signal(SIGPIPE, SIG_IGN)
        let link = AgentLinkClient { await app.reach(mayStart: $0) }
        let server = MCPServer(version: version, call: { tool, arguments, client, progress in
            await link.call(tool, arguments, client: client, progress: progress)
        }, onClient: { client in
            Task { await link.hello(client) }
        }, send: { line in
            _ = LineWriter.write(line, to: output)
        })
        for await line in LineReader.lines(from: input, limit: AgentWire.maxLine) { await server.receive(line) }
        await server.close()
        await link.close()
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
    }
}

/// The running app, from the outside: whether it is open to agents, whether it runs, and how to start it.
struct AgentApp: Sendable {
    var connect: @Sendable () -> AgentWire?
    /// Settings > Coding agents, as the app last saved it.
    var isEnabled: @Sendable () -> Bool
    var isRunning: @Sendable () -> Bool
    /// Starts the app behind everything else. False when there is no app to start.
    var start: @Sendable () async -> Bool
    /// How long the app gets to start and listen.
    var patience: Duration = .seconds(20)

    func reach(mayStart: Bool) async -> AgentLinkClient.Reach {
        if let wire = connect() { return .connected(wire) }
        guard isEnabled() else { return .unreachable(.off) }
        guard mayStart else { return .unreachable(Self.noAnswer) }
        if !isRunning(), await !start() {
            return .unreachable(.init("Superdive isn't running and couldn't be started. Ask the user to open it.",
                                      fields: ["outcome": "unavailable"], isError: true))
        }
        let deadline = ContinuousClock.now + patience
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            if let wire = connect() { return .connected(wire) }
        }
        return .unreachable(Self.noAnswer)
    }

    static let noAnswer = AgentAnswer("Superdive doesn't answer. Ask the user to quit it and open it again.",
                                      fields: ["outcome": "unavailable"], isError: true)

    static let live = AgentApp(
        connect: { UnixSocket.connect(path: CodingAgentSettings.socketURL.path) },
        isEnabled: {
            let domain = AgentAccess.superdiveBundleID as CFString
            // Another process may have changed it since this one last looked.
            CFPreferencesAppSynchronize(domain)
            let saved = CFPreferencesCopyAppValue(CodingAgentSettings.preferencesKey as CFString, domain)
            return CodingAgentSettings.saved(in: saved as? Data).enabled
        },
        isRunning: {
            // This process may be the app's own program, but it isn't the app. And with no main run loop here, macOS
            // may still list an app that has quit, so the process itself is asked for.
            NSRunningApplication.runningApplications(withBundleIdentifier: AgentAccess.superdiveBundleID)
                .contains { $0.processIdentifier != getpid() && $0.activationPolicy != .prohibited
                    && kill($0.processIdentifier, 0) == 0 }
        },
        start: {
            let own = Bundle.main.bundleURL
            let app = own.pathExtension == "app" ? own
                : NSWorkspace.shared.urlForApplication(withBundleIdentifier: AgentAccess.superdiveBundleID)
            guard let app else { return false }
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            // -g: behind everything. The argument keeps the app from opening Setup over the user's work.
            open.arguments = ["-g", app.path, "--args", CodingAgentSettings.backgroundLaunchArgument]
            open.standardInput = FileHandle.nullDevice
            open.standardOutput = FileHandle.nullDevice
            open.standardError = FileHandle.nullDevice
            return await withCheckedContinuation { continuation in
                open.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
                do { try open.run() } catch {
                    open.terminationHandler = nil
                    continuation.resume(returning: false)
                }
            }
        })
}
