import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit
import SuperdiveCore
import Synchronization

/// What the computer plays (every app but Superdive and the ones the user hides), captured with ScreenCaptureKit, as
/// 16 kHz mono Int16 40 ms chunks. What is heard goes to every task of the next minutes, so an app that the user lets one
/// task see still isn't heard (`HiddenApps.outsideTask`). Needs Screen Recording permission. The video side is a 2×2 px,
/// 1 fps stream that is ignored.
public actor SystemAudioSource: AudioCaptureSource {
    private var stream: SCStream?
    private var output: SystemAudioOutput?
    private var refilter: Task<Void, Never>?
    /// Leave out what Superdive itself plays. ScreenCaptureKit also leaves out audio of processes Superdive launches.
    public let excludesOwnAudio: Bool
    private let hidden: HiddenApps

    public init(excludesOwnAudio: Bool = true, hidden: HiddenApps = .shared) {
        self.excludesOwnAudio = excludesOwnAudio
        self.hidden = hidden.outsideTask
    }

    public func start() async throws -> AudioCapture {
        await stop()

        let made: (filter: SCContentFilter, leftOut: LeftOutApps)
        do {
            made = try await Self.filter(hidden: hidden)
        } catch let error as SuperdiveError {
            throw error
        } catch {
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }

        let (pipeline, capture) = AudioPipeline.make()
        let (stale, staleSink) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let output = SystemAudioOutput(pipeline: pipeline, hidden: hidden, leftOut: made.leftOut) { staleSink.yield() }
        let stream = SCStream(filter: made.filter, configuration: Self.configuration(excludesOwnAudio: excludesOwnAudio),
                              delegate: output)
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
        } catch {
            pipeline.finish()
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }
        self.stream = stream
        self.output = output
        refilter = Task { [weak self] in
            for await _ in stale { await self?.leaveOutHiddenApps() }
        }
        return capture
    }

    public func stop() async {
        let stream = self.stream
        let output = self.output
        self.stream = nil
        self.output = nil
        refilter?.cancel()
        refilter = nil
        try? await stream?.stopCapture()
        output?.pipeline.finish()
    }

    /// Everything on the first display but the hidden apps, whose sound macOS then leaves out as well.
    private static func filter(hidden: HiddenApps) async throws -> (filter: SCContentFilter, leftOut: LeftOutApps) {
        let revision = hidden.revision
        let content = try await DisplayRouter.shareableContent(hidden: hidden)
        guard let display = content.displays.first else {
            throw SuperdiveError.refused("No display to capture audio from.")
        }
        let leftOut = LeftOutApps(revision: revision, pids: DisplayRouter.hiddenPIDs(in: content, hidden: hidden))
        return (DisplayRouter.makeContentFilter(for: display, in: content, excludeOwnWindows: false, hidden: hidden), leftOut)
    }

    /// The running filter doesn't fit what is hidden any more (`HiddenSoundGate`): puts in one that does.
    private func leaveOutHiddenApps() async {
        guard let stream, let output else { return }
        do {
            let made = try await Self.filter(hidden: hidden)
            try await stream.updateContentFilter(made.filter)
            output.refiltered(made.leftOut)
        } catch {
            output.refiltered(nil)
        }
    }

    static func configuration(excludesOwnAudio: Bool = true) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = excludesOwnAudio
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        // ScreenCaptureKit always captures video too; keep it as small and rare as possible.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false
        configuration.queueDepth = 3
        return configuration
    }
}

/// Receives ScreenCaptureKit's buffers on its own queue. Only audio goes on; video frames are dropped.
final class SystemAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let pipeline: AudioPipeline
    let queue = DispatchQueue(label: "superdive.ears.system-audio", qos: .userInitiated)
    private let hidden: HiddenApps
    private let gate: Mutex<HiddenSoundGate>
    /// Asks for a filter that leaves out the hidden apps running now; the answer comes as `refiltered`.
    private let refilter: @Sendable () -> Void

    init(pipeline: AudioPipeline, hidden: HiddenApps, leftOut: LeftOutApps, refilter: @escaping @Sendable () -> Void) {
        self.pipeline = pipeline
        self.hidden = hidden.outsideTask
        self.refilter = refilter
        gate = Mutex(HiddenSoundGate(leftOut: leftOut))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        let verdict = gate.withLock { gate in
            gate.admit(at: .now, revision: hidden.revision, active: hidden.isActive) { DisplayRouter.runningHiddenPIDs(hidden) }
        }
        if verdict.refilter { refilter() }
        if verdict.pass { pipeline.process(sampleBuffer) }
    }

    func refiltered(_ leftOut: LeftOutApps?) {
        gate.withLock { $0.refiltered(leftOut, at: .now) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        pipeline.finish()
    }
}

/// Decides, buffer by buffer, whether computer audio may go on and when the stream needs a new filter, so that what a
/// hidden app plays isn't in it.
///
/// A filter leaves out only apps that ran when it was made. While something is hidden, the hidden apps running are read
/// once a second. One that the filter doesn't know, or a changed list, shuts the gate until a new filter has settled. A
/// hidden app without a window isn't known to ScreenCaptureKit and can't be left out: since it would shut the gate for
/// good, sound goes on then, and a filter with it is tried again every few seconds.
struct HiddenSoundGate {
    static let checkInterval: Duration = .seconds(1)
    static let unlistedInterval: Duration = .seconds(3)
    /// Sound mixed before a new filter took hold may still arrive this long.
    static let settle: Duration = .milliseconds(250)

    private var leftOut: LeftOutApps
    /// The hidden apps running, as last read.
    private var running: Set<Int32> = []
    /// Those the last filter couldn't leave out.
    private var unlisted: Set<Int32> = []
    /// The filter doesn't fit what is hidden: nothing goes on.
    private var shut = false
    private var refiltering = false
    private var nextCheck: ContinuousClock.Instant?
    private var nextFilter: ContinuousClock.Instant?
    private var settled: ContinuousClock.Instant?

    init(leftOut: LeftOutApps) { self.leftOut = leftOut }

    /// Whether a buffer that arrived `now` goes on, and whether to make a new filter now. `running` reads the hidden
    /// apps' processes; it isn't called while nothing is hidden (`active` false).
    mutating func admit(at now: ContinuousClock.Instant, revision: UInt64, active: Bool,
                        running read: () -> Set<Int32>) -> (pass: Bool, refilter: Bool) {
        if active, nextCheck.map({ now >= $0 }) ?? true {
            running = read()
            nextCheck = now + Self.checkInterval
        }
        let unknown = active ? running.subtracting(leftOut.pids) : []
        if leftOut.revision != revision || !unknown.isSubset(of: unlisted) { shut = true }
        var refilter = false
        if !refiltering, shut || !unknown.isEmpty, nextFilter.map({ now >= $0 }) ?? true {
            refiltering = true
            refilter = true
        }
        let pass = !shut && (settled.map { now >= $0 } ?? true)
        return (pass, refilter)
    }

    /// The stream has a new filter, which leaves out `new`. Nil: it couldn't be made, and is tried again.
    mutating func refiltered(_ new: LeftOutApps?, at now: ContinuousClock.Instant) {
        refiltering = false
        guard let new else {
            nextFilter = now + Self.checkInterval
            return
        }
        if shut || !new.pids.isSubset(of: leftOut.pids) { settled = now + Self.settle }
        shut = false
        leftOut = new
        unlisted = running.subtracting(new.pids)
        nextFilter = unlisted.isEmpty ? nil : now + Self.unlistedInterval
    }
}
