@preconcurrency import AVFAudio
import CoreMedia
import Foundation
@preconcurrency import SoundAnalysis
import SuperdiveCore
import Synchronization

/// An audio capture source that can opt in to running Apple's on-device `SoundAnalysis` classifier on the session mic.
public protocol SoundAnalyzingAudioSource: AudioCaptureSource {
    /// Enables or disables on-device sound classification. Disabled by default (zero CPU overhead).
    func setSoundAnalysisEnabled(_ enabled: Bool) async
}

/// Opt-in on-device `SoundAnalysis` classifier (`SNClassifierIdentifier.version1`) for the session microphone.
///
/// - Off by default (`isEnabled == false`): allocates no `SNAudioStreamAnalyzer`, loads no CoreML model, copies no
///   audio buffers, and dispatches nothing onto its worker queue (zero CPU overhead).
/// - When enabled, analyzes owned mono PCM buffers off the real-time audio thread on a dedicated serial `.userInitiated`
///   queue and emits `SoundDetection` events through the active capture's `sounds` stream.
/// - Rebuilds `SNAudioStreamAnalyzer` automatically if the input format changes (device switch or voice processing
///   toggle), and tears it down completely when disabled or when capture stops.
public final class SoundAnalysisClassifier: Sendable {
    /// Analysis window duration fed to `SNClassifySoundRequest`. Short enough for responsive triggers while retaining
    /// acoustic context for `finger_snapping`, `clapping`, `whistling`, `knock`, and `tap`.
    public static let defaultWindowDuration: Double = 0.75
    /// 75% overlap gives a classification every 187.5 ms.
    public static let defaultOverlapFactor: Double = 0.75
    /// Minimum time between two distinct `"tap"` windows so one physical tap across overlapping 187.5 ms-hop windows
    /// is never misclassified as a double tap.
    public static let defaultDoubleTapMinInterval: Duration = .milliseconds(250)
    public static let defaultDoubleTapMaxInterval: Duration = .milliseconds(1500)

    private struct ControlState {
        var enabled: Bool = false
        var activeAnalyzer: Bool = false
        var generation: UInt64 = 0
        var sink: AsyncStream<SoundDetection>.Continuation?
        var doubleTap: DoubleTapDetector
    }

    /// Confined exclusively to `queue`.
    private final class WorkerState: @unchecked Sendable {
        var analyzer: SNAudioStreamAnalyzer?
        var observer: Observer?
        var activeFormat: AVAudioFormat?
        var framePosition: AVAudioFramePosition = 0
    }

    /// Wraps a freshly allocated `AVAudioPCMBuffer` whose ownership transfers across the audio-thread boundary.
    private struct OwnedPCMBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private final class Observer: NSObject, SNResultsObserving, @unchecked Sendable {
        private let onScores: @Sendable ([String: Double], Duration) -> Void

        init(onScores: @escaping @Sendable ([String: Double], Duration) -> Void) {
            self.onScores = onScores
        }

        func request(_ request: any SNRequest, didProduce result: any SNResult) {
            guard let classification = result as? SNClassificationResult else { return }
            let start = classification.timeRange.start.seconds
            let duration = classification.timeRange.duration.seconds
            let end = (start.isFinite ? start : 0) + (duration.isFinite ? duration : 0)
            let timestamp: Duration = end.isFinite && end >= 0 ? .seconds(end) : .zero

            var scores: [String: Double] = [:]
            scores.reserveCapacity(SoundKind.monitoredSoundAnalysisIdentifiers.count)
            for identifier in SoundKind.monitoredSoundAnalysisIdentifiers {
                if let item = classification.classification(forIdentifier: identifier) {
                    scores[identifier] = item.confidence
                }
            }
            onScores(scores, timestamp)
        }

        func request(_ request: any SNRequest, didFailWithError error: any Error) {}

        func requestDidComplete(_ request: any SNRequest) {}
    }

    private let control: Mutex<ControlState>
    private let worker = WorkerState()
    private let queue = DispatchQueue(label: "com.haugas.superdive.sound-analysis", qos: .userInitiated)
    private let windowDuration: Double
    private let overlapFactor: Double
    private let doubleTapMinInterval: Duration
    private let doubleTapMaxInterval: Duration

    public init(
        windowDuration: Double = defaultWindowDuration,
        overlapFactor: Double = defaultOverlapFactor,
        doubleTapMinInterval: Duration = defaultDoubleTapMinInterval,
        doubleTapMaxInterval: Duration = defaultDoubleTapMaxInterval
    ) {
        self.windowDuration = max(0.5, windowDuration)
        self.overlapFactor = min(0.9, max(0.0, overlapFactor))
        self.doubleTapMinInterval = doubleTapMinInterval
        self.doubleTapMaxInterval = doubleTapMaxInterval
        control = Mutex(ControlState(
            doubleTap: DoubleTapDetector(minInterval: doubleTapMinInterval, maxInterval: doubleTapMaxInterval)
        ))
    }

    /// True only when explicitly opted in. Off by default.
    public var isEnabled: Bool {
        control.withLock { $0.enabled }
    }

    /// True while an on-device `SNAudioStreamAnalyzer` instance is currently active. Always `false` when disabled.
    public var hasActiveAnalyzer: Bool {
        control.withLock { $0.activeAnalyzer }
    }

    /// Turns on-device sound classification on or off. Turning it off tears down the analyzer immediately (zero CPU).
    public func setEnabled(_ enabled: Bool) {
        let shouldTeardown: Bool = control.withLock { state in
            guard state.enabled != enabled else { return false }
            state.enabled = enabled
            state.generation &+= 1
            state.doubleTap.reset()
            return !enabled && state.activeAnalyzer
        }
        if shouldTeardown {
            queue.async { [self] in
                self.teardownOnQueue()
            }
        }
    }

    /// Attaches the `sounds` stream continuation for a new microphone capture session.
    func attach(sink: AsyncStream<SoundDetection>.Continuation?) {
        let shouldTeardown: Bool = control.withLock { state in
            state.sink = sink
            state.generation &+= 1
            state.doubleTap.reset()
            return state.activeAnalyzer
        }
        if shouldTeardown {
            queue.async { [self] in
                self.teardownOnQueue()
            }
        }
    }

    /// Ends the current capture session, releasing the active analyzer while keeping `isEnabled` for the next capture.
    func endSession() {
        let shouldTeardown: Bool = control.withLock { state in
            state.sink = nil
            state.generation &+= 1
            state.doubleTap.reset()
            return state.activeAnalyzer
        }
        if shouldTeardown {
            queue.async { [self] in
                self.teardownOnQueue()
            }
        }
    }

    /// Submits an owned mono `AVAudioPCMBuffer` for on-device classification.
    /// Does nothing (zero allocation, zero dispatch, zero CPU) when `isEnabled == false`.
    public func analyze(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return }
        guard let token = control.withLock({ $0.enabled ? $0.generation : nil }) else { return }
        let owned = OwnedPCMBuffer(buffer: buffer)
        queue.async { [self] in
            self.analyzeOnQueue(owned.buffer, token: token)
        }
    }

    /// Waits until all work currently queued on the analysis queue has finished (for deterministic tests).
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    // MARK: - Queue-confined work

    private func analyzeOnQueue(_ buffer: AVAudioPCMBuffer, token: UInt64) {
        guard control.withLock({ $0.enabled && $0.generation == token }) else {
            teardownOnQueue()
            return
        }
        if worker.analyzer == nil || worker.activeFormat != buffer.format {
            rebuildOnQueue(for: buffer.format, token: token)
        }
        guard let analyzer = worker.analyzer else { return }
        analyzer.analyze(buffer, atAudioFramePosition: worker.framePosition)
        worker.framePosition += AVAudioFramePosition(buffer.frameLength)
    }

    private func rebuildOnQueue(for format: AVAudioFormat, token: UInt64) {
        teardownOnQueue()
        guard control.withLock({ $0.enabled && $0.generation == token }) else { return }
        do {
            let analyzer = SNAudioStreamAnalyzer(format: format)
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            request.windowDuration = CMTime(seconds: windowDuration, preferredTimescale: 16_000)
            request.overlapFactor = overlapFactor
            let observer = Observer { [weak self] scores, timestamp in
                self?.emit(scores: scores, timestamp: timestamp, token: token)
            }
            try analyzer.add(request, withObserver: observer)
            worker.analyzer = analyzer
            worker.observer = observer
            worker.activeFormat = format
            worker.framePosition = 0
            control.withLock { $0.activeAnalyzer = true }
        } catch {
            teardownOnQueue()
        }
    }

    private func teardownOnQueue() {
        if let analyzer = worker.analyzer {
            analyzer.completeAnalysis()
            analyzer.removeAllRequests()
        }
        worker.analyzer = nil
        worker.observer = nil
        worker.activeFormat = nil
        worker.framePosition = 0
        control.withLock { state in
            state.activeAnalyzer = false
            state.doubleTap.reset()
        }
    }

    private func emit(scores: [String: Double], timestamp: Duration, token: UInt64) {
        let outcome: (sink: AsyncStream<SoundDetection>.Continuation, detections: [SoundDetection])? =
            control.withLock { state in
                guard state.enabled, state.generation == token, let sink = state.sink else { return nil }
                let detections = SoundClassificationExtractor.extract(
                    from: scores,
                    timestamp: timestamp,
                    doubleTap: &state.doubleTap
                )
                guard !detections.isEmpty else { return nil }
                return (sink, detections)
            }
        guard let outcome else { return }
        for detection in outcome.detections {
            outcome.sink.yield(detection)
        }
    }
}
