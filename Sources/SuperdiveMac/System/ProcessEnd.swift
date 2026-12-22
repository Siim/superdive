import Foundation

/// How Superdive's own programs end: the app and the command line.
///
/// In `exit()` the native libraries take themselves apart on the main thread: MLX its Metal encoders, onnxruntime its tables.
/// A look at the screen, or a speech model that is still loading, goes on in them on another thread meanwhile, and crashes:
/// "Superdive quit unexpectedly". Nothing in them is worth keeping, so the process ends before they begin.
///
/// Only a program that is about to end calls this, once all of its own is saved. Never a library function that the tests'
/// process runs too: an exit handler can't see the exit code, and a failed run would end with 0.
public enum ProcessEnd {
    /// Waits until `saves` is through, for at most `limit` seconds: a disk that hangs doesn't keep the app from quitting.
    /// For the main thread, which has nothing more to do.
    public static func finish(within limit: Double = 2, _ saves: @escaping @Sendable () async -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await saves()
            done.signal()
        }
        _ = done.wait(timeout: .now() + limit)
    }

    /// For a process that somebody else ends with `exit(0)`, as AppKit does after `applicationWillTerminate`. Asked for last:
    /// macOS runs these in reverse order, so no library's own handler comes before it.
    public static func skipLibraries() {
        // onnxruntime goes on asking for its own while a model first loads, and those would come before ours: that load may
        // end first, which takes about a second and happens once after a start.
        LocalStreamingRecognizerCache.endCalls(within: 1)
        atexit {
            // Settings go to their service in the background. AppKit and Sparkle may have saved some after the app was done.
            UserDefaults.standard.synchronize()
            ProcessEnd.now(0)
        }
    }

    /// Ends this process with `code`, with all of its output written.
    public static func now(_ code: Int32) -> Never {
        // Not `fflush(nil)`: that waits for stdin too, which a thread waiting for a line keeps locked.
        fflush(stdout)
        fflush(stderr)
        _exit(code)
    }
}
