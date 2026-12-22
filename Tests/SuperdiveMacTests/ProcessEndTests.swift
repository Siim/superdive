import AVFoundation
import Foundation
import Metal
import MLX
import SuperdiveCore
import Testing
@testable import SuperdiveMac

private var englishModel: InstalledLocalSpeechModel? {
    LocalSpeechModelManager.shared.installedModel(forLanguage: "en")
}

/// MLX's shaders, which only a build with the Metal toolchain has beside the tests, and a real GPU: a virtual machine's
/// (CI) can't run them.
private let canLook: Bool = {
    final class Here {}
    var isVirtual: Int32 = 0, size = MemoryLayout<Int32>.size
    sysctlbyname("kern.hv_vmm_present", &isVirtual, &size, nil, 0)
    let products = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
    let shaders = products.appending(path: "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib").path
    return isVirtual == 0 && FileManager.default.fileExists(atPath: shaders) && MTLCreateSystemDefaultDevice() != nil
}()

/// Quitting in the middle of what a native library does (`ProcessEnd`). Every check is a process of its own, which starts the
/// work and then ends the way the app does. It took a plain `exit()` a handful of tries to crash, so each runs several.
@Suite(.serialized) struct ProcessEndTests {
    static let tries = 0..<6

    /// Ends this process as AppKit ends the app: on the main thread, a moment after `applicationWillTerminate`.
    @MainActor private static func quit() -> Never {
        ProcessEnd.skipLibraries()
        usleep(20_000)
        exit(0)
    }

    /// Somewhere within `span`, another moment in every process.
    private static func aMoment(within span: ClosedRange<Double>) async {
        try? await Task.sleep(for: .seconds(Double.random(in: span)))
    }

    /// A look is one GPU pass after another.
    @Test(.enabled(if: canLook, "MLX can't use the GPU here"), arguments: tries)
    func quittingInTheMiddleOfALookIsNoCrash(_: Int) async {
        await #expect(processExitsWith: .exitCode(0)) {
            let (passes, isLooking) = AsyncStream.makeStream(of: Void.self)
            Task.detached {
                let picture = MLXRandom.normal([1024, 1024])
                while true {
                    eval(matmul(picture, picture))
                    isLooking.yield()
                }
            }
            for await _ in passes { break }
            await ProcessEndTests.aMoment(within: 0...0.3)
            await ProcessEndTests.quit()
        }
    }

    /// The first Talk after a start loads the model, for a second or more.
    @Test(.enabled(if: englishModel != nil, "no English on-device speech model is installed"), arguments: tries)
    func quittingWhileTheSpeechModelLoadsIsNoCrash(_: Int) async {
        await #expect(processExitsWith: .exitCode(0)) {
            guard let model = englishModel else { exit(9) }
            Task.detached { try await LocalStreamingSpeechSession(model: model).connect() }
            await ProcessEndTests.aMoment(within: 0.05...1.2)
            await ProcessEndTests.quit()
        }
    }

    @Test(.enabled(if: englishModel != nil, "no English on-device speech model is installed"), arguments: tries.prefix(3))
    func quittingWhileItListensIsNoCrash(_: Int) async {
        await #expect(processExitsWith: .exitCode(0)) {
            guard let model = englishModel else { exit(9) }
            let session = LocalStreamingSpeechSession(model: model)
            guard (try? await session.connect()) != nil else { exit(8) }
            Task.detached {
                // Noise, a second at a time: it always has something to decode.
                while true { await session.send(pcm: Data((0..<32_000).map { _ in UInt8.random(in: 0...255) })) }
            }
            await ProcessEndTests.aMoment(within: 0...0.5)
            await ProcessEndTests.quit()
        }
    }

    // MARK: What a program said and how it went

    @Test func theLastWordsAreWrittenBeforeTheAppEnds() async throws {
        let ended = await #expect(processExitsWith: .exitCode(0), observing: [\.standardOutputContent, \.standardErrorContent]) {
            setvbuf(stderr, nil, _IOFBF, 4096)
            fputs("said", stdout)
            fputs("warned", stderr)
            await ProcessEndTests.quit()
        }
        #expect(String(decoding: try #require(ended).standardOutputContent, as: UTF8.self).contains("said"))
        #expect(String(decoding: try #require(ended).standardErrorContent, as: UTF8.self).contains("warned"))
    }

    /// The command line's codes: 130 is a task that was stopped.
    @Test func theCommandLineKeepsItsCodeAndItsWords() async throws {
        let ended = await #expect(processExitsWith: .exitCode(130), observing: [\.standardOutputContent]) {
            // As `superdive run`, which waits for a line that never comes.
            let silent = Pipe()
            dup2(silent.fileHandleForReading.fileDescriptor, STDIN_FILENO)
            Thread.detachNewThread { _ = readLine() }
            try await Task.sleep(for: .milliseconds(200))
            fputs("took 3 s", stdout)
            ProcessEnd.now(130)
        }
        #expect(String(decoding: try #require(ended).standardOutputContent, as: UTF8.self).contains("took 3 s"))
    }

    /// A process that isn't ours to end, as the one these tests run in, keeps the code it ends with: loading a speech model
    /// asks for an exit handler too.
    @Test(.enabled(if: englishModel != nil, "no English on-device speech model is installed"))
    func aSpeechModelLeavesTheExitCodeAlone() async {
        await #expect(processExitsWith: .exitCode(3)) {
            guard let model = englishModel else { exit(9) }
            guard (try? await LocalStreamingSpeechSession(model: model).connect()) != nil else { exit(8) }
            await MainActor.run { exit(3) }
        }
    }

    /// A coding agent's `Superdive mcp`: the agent closes its end, and the program ends well.
    @Test func theCodingAgentsProgramEndsWithZero() async {
        await #expect(processExitsWith: .exitCode(0)) {
            // Nothing to read: closed at once. Then as `MCPCommand.run`, which can't have the main thread here.
            dup2(open("/dev/null", O_RDONLY), STDIN_FILENO)
            await MCPCommand.serve()
            exit(0)
        }
    }

    // MARK: What is still being saved

    @Test func theEndWaitsForTheLastSaveButNotForever() {
        let isSaved = Locked(false)
        ProcessEnd.finish(within: 60) {
            try? await Task.sleep(for: .milliseconds(100))
            isSaved.set(true)
        }
        #expect(isSaved.get())
        let start = ContinuousClock.now
        ProcessEnd.finish(within: 0.1) { try? await Task.sleep(for: Starved.never) }
        #expect(ContinuousClock.now - start < Starved.hang)
    }

    /// The built program itself: what it says and its code, through a pipe.
    @Test(arguments: [(["help"], 0, "usage: superdive"), (["nothing-like-this"], 2, "usage: superdive"), (["mcp"], 0, ""), (["point"], 2, "usage: superdive")])
    func theCommandLinesOwnCodes(arguments: [String], code: Int32, says: String) throws {
        final class Here {}
        let program = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appending(path: "superdive-cli")
        try #require(FileManager.default.isExecutableFile(atPath: program.path))
        let run = Process(), output = Pipe()
        run.executableURL = program
        run.arguments = arguments
        run.standardInput = FileHandle.nullDevice
        run.standardOutput = output
        try run.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        run.waitUntilExit()
        #expect(run.terminationReason == .exit && run.terminationStatus == code)
        #expect(said.hasPrefix(says))
    }
}
