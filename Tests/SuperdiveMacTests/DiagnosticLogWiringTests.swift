import Foundation
import SuperdiveCore
import SuperdiveMac
import Testing

@Suite struct DiagnosticLogWiringTests {
    @Test func servicesClassifiesAppsIntoCoarseAppClasses() {
        let sensitive = PilotSettings().sensitiveApps
        #expect(Services.classifyApp(AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 0),
                                     sensitiveApps: sensitive) == .appKit)
        #expect(Services.classifyApp(AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 0),
                                     sensitiveApps: sensitive) == .webKit)
        #expect(Services.classifyApp(AppInfo(name: "Chrome", bundleID: "com.google.Chrome", pid: 0),
                                     sensitiveApps: sensitive) == .chromium)
        #expect(Services.classifyApp(AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 0),
                                     sensitiveApps: sensitive) == .sensitive)
        #expect(Services.classifyApp(AppInfo(name: "Screen Sharing", bundleID: "com.apple.ScreenSharing", pid: 0),
                                     sensitiveApps: sensitive) == .opaque)
        #expect((NoBrain() as any Brain).diagnosticBrainKind == .none)
    }

    /// LiveSessionController wires DiagnosticLog.shared into Pilot with distinct session kinds for typed, voice,
    /// correction, continuation and retry tasks, and AppDelegate flushes on termination.
    @Test func liveSessionControllerAndAppDelegateWireTheDiagnosticLog() throws {
        let controller = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        #expect(controller.text.contains("diagnostics: (any DiagnosticSink)? = DiagnosticLog.shared"))
        #expect(controller.text.contains("diagnostics: diagnostics"))
        #expect(controller.text.contains("pilot.run(text, asked: asked, task: task, origin: origin,"))
        #expect(controller.text.contains("isContinuation: isContinuation, sessionKind: sessionKind, preset: preset,"))
        for kind in [".appTyped", ".appVoice", ".appCorrection", ".appContinuation", ".appRetry"] {
            #expect(controller.text.contains(kind), "LiveSessionController missing session kind \(kind)")
        }

        let app = try AppSource("Sources/Superdive/SuperdiveApp.swift")
        let terminate = try #require(app.body(of: "func applicationWillTerminate("))
        #expect(terminate.contains("DiagnosticLog.shared.flushSync()"))
        // Nothing is saved after the libraries are skipped (`ProcessEnd`).
        let last = terminate.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty && $0 != "}" }
        #expect(last == "ProcessEnd.skipLibraries()")
        let shutdown = try #require(AppSource("Sources/Superdive/AppModel.swift").body(of: "func shutdown()"))
        for save in ["later?.lastSave()", "RecipeStore.shared.flush()", "memory.all()"] { #expect(shutdown.contains(save), "\(save)") }
    }

    /// Every way out of the command line goes past the libraries, and no library function takes it: it would end the tests'
    /// own process with 0 whatever they found.
    @Test func onlyTheProgramsThemselvesSkipTheLibraries() throws {
        let root = DocsTests.root
        let files = try #require(FileManager.default.enumerator(at: root.appending(path: "Sources"), includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 100)
        for file in files where file.lastPathComponent != "ProcessEnd.swift" {
            let text = try String(contentsOf: file, encoding: .utf8), path = file.path
            if path.contains("/superdive-cli/") {
                #expect(text.firstMatch(of: /(^|[^A-Za-z_.])_?exit\(/) == nil, "\(file.lastPathComponent)")
            } else if text.contains("ProcessEnd.now(") || text.contains("ProcessEnd.skipLibraries(") {
                #expect(file.lastPathComponent == "SuperdiveApp.swift")
            }
        }
    }

    /// CLI `run` and `listen` wire DiagnosticLog.shared with `.cliRun` / `.cliListen` and flush before exiting.
    @Test func cliRunAndListenWireTheDiagnosticLog() throws {
        let cli = try AppSource("Sources/superdive-cli/CLI.swift")
        let runBody = try #require(cli.body(of: "enum RunCommand"))
        #expect(runBody.contains("DiagnosticLog.shared"))
        #expect(runBody.contains("diagnostics: diagnostics"))
        #expect(runBody.contains("pilot.run(request, origin: .cli, sessionKind: .cliRun)"))
        #expect(runBody.contains("diagnostics.flushSync()"))

        let listen = try AppSource("Sources/superdive-cli/ListenCommand.swift")
        let listenBody = try #require(listen.body(of: "enum ListenCommand"))
        #expect(listenBody.contains("DiagnosticLog.shared"))
        #expect(listenBody.contains("diagnostics: diagnostics"))
        #expect(listenBody.contains("pilot.run(heard, origin: .openMic, sessionKind: .cliListen)"))
        #expect(listenBody.contains("diagnostics.flushSync()"))
    }
}
