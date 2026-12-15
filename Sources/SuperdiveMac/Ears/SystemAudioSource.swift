import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit
import SuperdiveCore

/// What the computer plays (every app but Superdive), captured with ScreenCaptureKit, as 16 kHz mono Int16
/// 40 ms chunks. Needs Screen Recording permission. The video side is a 2×2 px, 1 fps stream that is ignored.
public actor SystemAudioSource: AudioCaptureSource {
    private var stream: SCStream?
    private var output: SystemAudioOutput?
    /// Leave out what Superdive itself plays. ScreenCaptureKit also leaves out audio of processes Superdive launches.
    public let excludesOwnAudio: Bool

    public init(excludesOwnAudio: Bool = true) {
        self.excludesOwnAudio = excludesOwnAudio
    }

    public func start() async throws -> AudioCapture {
        await stop()

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }
        guard let display = content.displays.first else {
            throw SuperdiveError.refused("No display to capture audio from.")
        }

        let (pipeline, capture) = AudioPipeline.make()
        let output = SystemAudioOutput(pipeline: pipeline)
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: Self.configuration(excludesOwnAudio: excludesOwnAudio), delegate: output)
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
        return capture
    }

    public func stop() async {
        let stream = self.stream
        let output = self.output
        self.stream = nil
        self.output = nil
        try? await stream?.stopCapture()
        output?.pipeline.finish()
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

    init(pipeline: AudioPipeline) {
        self.pipeline = pipeline
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        pipeline.process(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        pipeline.finish()
    }
}
