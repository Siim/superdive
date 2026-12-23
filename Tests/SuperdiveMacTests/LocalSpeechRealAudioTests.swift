import AVFoundation
import Foundation
import SuperdiveCore
import Testing
@testable import SuperdiveMac

private var englishModel: InstalledLocalSpeechModel? {
    LocalSpeechModelManager.shared.installedModel(forLanguage: "en")
}

/// Real speech through the real on-device recognizer. `say -o` writes the audio to a file, so nothing is ever played.
/// Skipped where no English model is installed (CI runners): by the suite's condition, as `skipLive` fails the check with a
/// compiler that can't cancel one.
@Suite("On-device speech with real audio", .serialized,
       .enabled(if: englishModel != nil, "no English on-device speech model is installed"))
struct LocalSpeechRealAudioTests {
    /// 16 kHz mono Int16 PCM of `text`, spoken by the system voice into a temporary file.
    private static func speech(_ text: String) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("superdive-say-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEI16@16000", text]
        try say.run()
        say.waitUntilExit()
        #expect(say.terminationStatus == 0)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try #require(buffer.int16ChannelData)
        return Data(bytes: samples[0], count: Int(buffer.frameLength) * 2)
    }

    /// Sends `pcm` in 40 ms chunks, as the microphone does.
    private static func stream(_ pcm: Data, into session: LocalStreamingSpeechSession) async {
        var at = pcm.startIndex
        while at < pcm.endIndex {
            let end = min(at + 1280, pcm.endIndex)
            await session.send(pcm: Data(pcm[at..<end]))
            at = end
        }
    }

    private static func words(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0 == " " }
    }

    private static func committed(_ events: [TranscriptEvent]) -> [String] {
        events.compactMap { if case .committed(let text) = $0, !text.isEmpty { words(text) } else { nil } }
    }

    /// The open mic: several sentences in one session, each ended by an explicit commit.
    @Test func everySentenceOfOneSessionIsHeardAfterACommit() async throws {
        let model = try #require(englishModel)
        let session = LocalStreamingSpeechSession(model: model)
        let collector = Task { var all: [TranscriptEvent] = []; for await event in session.events { all.append(event) }; return all }
        try await session.connect()
        for sentence in ["Open the calculator please", "Now close the window", "Scroll down to the bottom"] {
            await Self.stream(try Self.speech(sentence), into: session)
            await session.commit()
        }
        await session.close()
        let heard = Self.committed(await collector.value)
        #expect(heard.count == 3)
        #expect(heard.first?.contains("calculator") == true)
        #expect(heard.dropFirst().first?.contains("window") == true)
        #expect(heard.last?.contains("bottom") == true)
    }

    /// Push to talk and Dictate: one session per utterance, all on the cached recognizer.
    @Test func everySessionOnTheCachedRecognizerIsHeard() async throws {
        let model = try #require(englishModel)
        var heard: [String] = []
        for sentence in ["Open the calculator please", "Now close the window", "Scroll down to the bottom"] {
            let session = LocalStreamingSpeechSession(model: model)
            let collector = Task { var all: [TranscriptEvent] = []; for await event in session.events { all.append(event) }; return all }
            try await session.connect()
            await Self.stream(try Self.speech(sentence), into: session)
            await session.commit()
            await session.close()
            heard.append(Self.committed(await collector.value).joined(separator: " "))
        }
        #expect(heard[0].contains("calculator"))
        #expect(heard[1].contains("window"))
        #expect(heard[2].contains("bottom"))
    }

    /// Stop drops what was being said: none of it may turn up in what is said next, which may go to another app.
    @Test func droppedSpeechNeverReachesTheNextSession() async throws {
        let model = try #require(englishModel)
        let dropped = Self.trimmed(try Self.speech("My secret password is elephant"))
        let next = Self.trimmed(try Self.speech("Close the window"))
        for step in 0..<4 {
            let first = LocalStreamingSpeechSession(model: model)
            try await first.connect()
            await Self.stream(Data(count: step * 10_240) + dropped, into: first)
            await first.close()

            let second = LocalStreamingSpeechSession(model: model)
            let collector = Task { var all: [TranscriptEvent] = []; for await event in second.events { all.append(event) }; return all }
            try await second.connect()
            await Self.stream(next, into: second)
            await second.commit()
            await second.close()
            let heard = Self.committed(await collector.value).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            #expect(heard == "close the window")
        }
    }

    /// Speech cut right after its last sound, as when the shortcut is released on the last word.
    private static func trimmed(_ pcm: Data) -> Data {
        let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let last = samples.lastIndex { abs(Int($0)) > 300 } ?? samples.count - 1
        return samples[0...last].withUnsafeBytes { Data($0) }
    }

    /// The last word is heard wherever the sentence ends within a decoding chunk (up to 1.28 s long).
    @Test(arguments: ["kroko-en-2025-08-06", "taltech-et-en-large-int8-2026-08-10"])
    func theLastWordIsNeverCutOff(modelID: String) async throws {
        guard let model = LocalSpeechModelManager.shared.installedModel(forLanguage: "en", preferredModelID: modelID),
              model.id == modelID else { try skipLive("\(modelID) isn't installed") }
        let pcm = Self.trimmed(try Self.speech("Send it to my manager"))
        for step in 0..<8 {
            let session = LocalStreamingSpeechSession(model: model)
            let collector = Task { var all: [TranscriptEvent] = []; for await event in session.events { all.append(event) }; return all }
            try await session.connect()
            await Self.stream(Data(count: step * 5120) + pcm, into: session)
            await session.commit()
            await session.close()
            let heard = Self.committed(await collector.value).joined(separator: " ")
            #expect(heard.hasSuffix("manager"), "\(step * 160) ms in: \(heard)")
        }
    }
}
