import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Darwin
import Foundation
import ImageIO
import SuperdiveCore
import SuperdiveMac
import Synchronization
import UniformTypeIdentifiers
import VideoToolbox

/// Errors produced while parsing `superdive benchmark` arguments.
enum BenchmarkCLIError: Error, Equatable, CustomStringConvertible {
    case missingValue(String)
    case invalidPositiveInt(flag: String, value: String)
    case invalidURL(String)
    case unknownFlag(String)

    var description: String {
        switch self {
        case .missingValue(let flag):
            "missing value for \(flag)"
        case .invalidPositiveInt(let flag, let value):
            "invalid \(flag) '\(value)' (expected positive integer)"
        case .invalidURL(let value):
            "invalid --ollama-url '\(value)' (expected http:// or https:// URL)"
        case .unknownFlag(let flag):
            "unknown benchmark option '\(flag)'"
        }
    }
}

/// Parsed options for `superdive benchmark`.
struct BenchmarkOptions: Equatable, Sendable {
    var runAll: Bool = true
    var runCoreSuite: Bool = true
    var runMLX: Bool = false
    var downloadMLX: Bool = false
    var mlxModels: [String] = []
    var runOllama: Bool = false
    var ollamaURL: String = LocalVisionSettings.defaultOllamaBaseURL
    var ollamaModel: String? = nil
    var runGroq: Bool = false
    var groqModel: String? = nil
    var runJev: Bool = false
    var iterationsOverride: Int? = nil
    var vlmSamples: Int = 3
    var showHelp: Bool = false

    static func parse(_ arguments: [String]) throws -> BenchmarkOptions {
        var options = BenchmarkOptions()
        var explicitAll = false
        var skipCore = false
        var index = 0

        func takeValue(for flag: String, inline: String?) throws -> String {
            if let inline {
                guard !inline.isEmpty else { throw BenchmarkCLIError.missingValue(flag) }
                return inline
            }
            guard index + 1 < arguments.count else { throw BenchmarkCLIError.missingValue(flag) }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let raw = arguments[index]
            let flag: String
            let inlineValue: String?
            if raw.hasPrefix("--"), let eq = raw.firstIndex(of: "=") {
                flag = String(raw[..<eq])
                inlineValue = String(raw[raw.index(after: eq)...])
            } else {
                flag = raw
                inlineValue = nil
            }

            switch flag {
            case "-h", "--help":
                options.showHelp = true
            case "--all":
                explicitAll = true
                options.runAll = true
            case "--skip-core":
                skipCore = true
            case "--mlx":
                options.runMLX = true
            case "--download-mlx":
                options.downloadMLX = true
                options.runMLX = true
            case "--mlx-model":
                let rawList = try takeValue(for: flag, inline: inlineValue)
                let parsed = rawList
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !parsed.isEmpty else { throw BenchmarkCLIError.missingValue(flag) }
                options.mlxModels.append(contentsOf: parsed)
                options.runMLX = true
            case "--ollama":
                options.runOllama = true
            case "--ollama-url":
                let value = try takeValue(for: flag, inline: inlineValue)
                var probe = LocalVisionSettings()
                probe.ollamaBaseURL = value
                guard let normalized = probe.normalizedOllamaURL else {
                    throw BenchmarkCLIError.invalidURL(value)
                }
                options.ollamaURL = normalized.absoluteString
                options.runOllama = true
            case "--ollama-model":
                let value = try takeValue(for: flag, inline: inlineValue)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { throw BenchmarkCLIError.missingValue(flag) }
                options.ollamaModel = value
                options.runOllama = true
            case "--groq":
                options.runGroq = true
            case "--groq-model":
                let value = try takeValue(for: flag, inline: inlineValue)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { throw BenchmarkCLIError.missingValue(flag) }
                options.groqModel = value
                options.runGroq = true
            case "--jev":
                options.runJev = true
            case "--iterations":
                let value = try takeValue(for: flag, inline: inlineValue)
                guard let count = Int(value), count >= 1 else {
                    throw BenchmarkCLIError.invalidPositiveInt(flag: flag, value: value)
                }
                options.iterationsOverride = count
            case "--samples":
                let value = try takeValue(for: flag, inline: inlineValue)
                guard let count = Int(value), count >= 1 else {
                    throw BenchmarkCLIError.invalidPositiveInt(flag: flag, value: value)
                }
                options.vlmSamples = count
            default:
                throw BenchmarkCLIError.unknownFlag(raw)
            }
            index += 1
        }

        if skipCore && !explicitAll {
            options.runCoreSuite = false
            options.runAll = false
        } else {
            options.runCoreSuite = true
            options.runAll = true
        }

        return options
    }
}

/// `superdive benchmark`: comprehensive hardware & local/cloud vision benchmark suite that runs completely
/// self-contained on a synthesized 1440×900 macOS app window screenshot (no Screen Recording permission needed).
enum BenchmarkCommand {
    static let usage = """
      benchmark [--all] [--mlx] [--download-mlx] [--mlx-model <id>] [--ollama] [--ollama-url <url>]
          [--ollama-model <name>] [--groq] [--groq-model <id>] [--jev] [--iterations N] [--samples N] [--skip-core]
                                         Benchmark CPU/Core hot paths, VideoToolbox JPEG, Apple Vision OCR (ANE),
                                         plus optional local MLX VLMs, Ollama VLMs, Groq Cloud VLMs, and live Jev cloud on the same UI frame
    """

    static func run(args: [String]) async throws {
        let options = try BenchmarkOptions.parse(args)
        if options.showHelp {
            print("usage: superdive \(usage.trimmingCharacters(in: .whitespaces))")
            return
        }

        let hardware = HardwareProfile.capture()
        let rssTracker = PeakRSSTracker(initialBytes: PerformanceBenchmark.currentResidentMemoryBytes())

        print("# Superdive Hardware & Vision Benchmark")
        print("")
        print(hardware.formattedSummary)
        print("Baseline RSS: \(formatMB(rssTracker.baselineBytes)) MB")
        print("")

        let fixtureStart = ContinuousClock.now
        let fixture = try BenchmarkUIFixture.synthesize()
        let fixtureMs = fixtureStart.duration(to: .now).milliseconds
        rssTracker.sample()
        print("Synthetic UI frame: \(Int(fixture.displayFrame.width))×\(Int(fixture.displayFrame.height)) Mail window "
              + "(look \(Int(fixture.lookFrame.pixelSize.width))×\(Int(fixture.lookFrame.pixelSize.height)) "
              + "\(formatKB(fixture.lookFrame.image.count)) KB · "
              + "glance \(Int(fixture.glanceFrame.pixelSize.width))×\(Int(fixture.glanceFrame.pixelSize.height)) "
              + "\(formatKB(fixture.glanceFrame.image.count)) KB · "
              + "PNG \(formatKB(fixture.pngFrame.image.count)) KB · "
              + "synthesized in \(EvalStats.format(fixtureMs, decimals: 1)) ms)")
        print("")

        var allSamples: [BenchmarkSample] = []
        var ocrAccuracyRows: [OCRAccuracyRow] = []
        var vlmReports: [VLMModelBenchmarkReport] = []
        var notes: [String] = []

        if options.runCoreSuite {
            print("Running CPU/Core hot-path benchmarks…")
            let coreSamples = runCoreHotPathBenchmarks(fixture: fixture, iterationsOverride: options.iterationsOverride)
            allSamples.append(contentsOf: coreSamples)
            rssTracker.sample()

            print("Running VideoToolbox hardware JPEG benchmarks…")
            let jpegSamples = try runHardwareJPEGBenchmarks(fixture: fixture, iterationsOverride: options.iterationsOverride)
            allSamples.append(contentsOf: jpegSamples)
            rssTracker.sample()

            print("Running Apple Vision OCR (ANE) benchmarks…")
            let (ocrSamples, accuracy) = await runAppleVisionOCRBenchmarks(
                fixture: fixture,
                iterationsOverride: options.iterationsOverride
            )
            allSamples.append(contentsOf: ocrSamples)
            ocrAccuracyRows = accuracy
            rssTracker.sample()
        }

        if options.runMLX {
            print("Running Apple Silicon MLX VLM benchmarks…")
            let (mlxSamples, reports, mlxNotes) = await runMLXBenchmarks(
                fixture: fixture,
                options: options,
                rssTracker: rssTracker
            )
            allSamples.append(contentsOf: mlxSamples)
            vlmReports.append(contentsOf: reports)
            notes.append(contentsOf: mlxNotes)
            rssTracker.sample()
        }

        if options.runOllama {
            print("Running Ollama local VLM benchmarks…")
            let (ollamaSamples, reports, ollamaNotes) = await runOllamaBenchmarks(
                fixture: fixture,
                options: options,
                rssTracker: rssTracker
            )
            allSamples.append(contentsOf: ollamaSamples)
            vlmReports.append(contentsOf: reports)
            notes.append(contentsOf: ollamaNotes)
            rssTracker.sample()
        }

        if options.runGroq {
            print("Running Groq Cloud VLM benchmarks…")
            let (groqSamples, reports, groqNotes) = await runGroqBenchmarks(
                fixture: fixture,
                options: options,
                rssTracker: rssTracker
            )
            allSamples.append(contentsOf: groqSamples)
            vlmReports.append(contentsOf: reports)
            notes.append(contentsOf: groqNotes)
            rssTracker.sample()
        }

        if options.runJev {
            print("Running Jev Cloud comparison benchmarks…")
            let (jevSamples, reports, jevNotes) = await runJevBenchmarks(
                fixture: fixture,
                options: options,
                rssTracker: rssTracker
            )
            allSamples.append(contentsOf: jevSamples)
            vlmReports.append(contentsOf: reports)
            notes.append(contentsOf: jevNotes)
            rssTracker.sample()
        }

        let finalRSS = rssTracker.sample()

        print("")
        print("## Results")
        print("")
        if allSamples.isEmpty {
            print("_No benchmarks were executed._")
        } else {
            print(PerformanceBenchmark.formatMarkdownTable(allSamples))
        }

        if !ocrAccuracyRows.isEmpty {
            print("")
            print("## Tier 0 Apple Vision OCR Grounding Accuracy (1024×640 look frame)")
            print("")
            print(formatOCRAccuracyTable(ocrAccuracyRows))
        }

        if !vlmReports.isEmpty {
            print("")
            print("## Vision Model Latency, Throughput & Grounding Summary")
            print("")
            print(formatVLMReportsMarkdown(vlmReports))

            let comparisons = buildApplesToApplesComparisons(samples: allSamples, reports: vlmReports)
            if !comparisons.isEmpty {
                print("")
                print("## Apples-to-Apples Grounding & Reflex Comparison vs Jev Cloud")
                print("")
                print(PerformanceBenchmark.formatComparisonTable(comparisons))
            }
        }

        if !notes.isEmpty {
            print("")
            print("## Notes")
            print("")
            for note in notes {
                print("- \(note)")
            }
        }

        print("")
        print("## Hardware & Memory Summary")
        print("")
        print("- **System**: \(hardware.formattedSummary)")
        print("- **Baseline RSS**: \(formatMB(rssTracker.baselineBytes)) MB")
        print("- **Peak RSS**: \(formatMB(rssTracker.peakBytes)) MB (+\(formatMB(rssTracker.peakBytes > rssTracker.baselineBytes ? rssTracker.peakBytes - rssTracker.baselineBytes : 0)) MB vs baseline)")
        print("- **Final RSS**: \(formatMB(finalRSS)) MB")
    }
}

// MARK: - CPU / Core Hot-Path Benchmarks

private extension BenchmarkCommand {
    static func runCoreHotPathBenchmarks(
        fixture: BenchmarkUIFixture,
        iterationsOverride: Int?
    ) -> [BenchmarkSample] {
        let fastIters = iterationsOverride ?? 150
        let mediumIters = iterationsOverride ?? 80
        let warmup = min(5, max(1, fastIters / 10))

        var samples: [BenchmarkSample] = []

        // 1. LumaGrid.sample (1440×900 Y-plane -> 64×40 luma grid)
        let yPlane = fixture.yPlaneData
        let width = fixture.pixelWidth
        let height = fixture.pixelHeight
        samples.append(PerformanceBenchmark.measure(
            name: "LumaGrid.sample (1440×900 Y-plane)",
            category: "Core / Eyes",
            warmup: warmup,
            iterations: fastIters
        ) {
            yPlane.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let grid = LumaGrid.sample(lumaPlane: base, width: width, height: height, bytesPerRow: width)
                consume(grid.cells.count)
            }
        })

        // 2. LumaGrid.diff (64×40 -> 2,560-cell bitmask + dirtyBoundingRect)
        let gridA: LumaGrid = yPlane.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return LumaGrid(repeating: 0) }
            return LumaGrid.sample(lumaPlane: base, width: width, height: height, bytesPerRow: width)
        }
        let gridB: LumaGrid = fixture.yPlaneMutatedData.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return LumaGrid(repeating: 0) }
            return LumaGrid.sample(lumaPlane: base, width: width, height: height, bytesPerRow: width)
        }
        let displayFrame = fixture.displayFrame
        let composeRect = fixture.buttonRects["Compose"] ?? CGRect(x: 248, y: 40, width: 120, height: 32)
        samples.append(PerformanceBenchmark.measure(
            name: "LumaGrid.diff + dirtyBoundingRect",
            category: "Core / Eyes",
            warmup: warmup,
            iterations: fastIters * 4
        ) {
            let mask = gridB.diff(from: gridA)
            let dirty = mask.dirtyBoundingRect(in: displayFrame)
            let hit = mask.intersects(region: composeRect, in: displayFrame)
            consume((mask.changedCount, dirty?.width ?? 0, hit))
        })

        // 3. ChangeHistory (48-frame ring buffer record + dirtyRect + hasChanged)
        let diffMask = gridB.diff(from: gridA)
        let historyBox = BenchmarkBox(ChangeHistory(capacity: EyesLimits.defaultHistoryCapacity))
        let historySeq = BenchmarkCounter(start: 1)
        samples.append(PerformanceBenchmark.measure(
            name: "ChangeHistory.record + dirtyRect + hasChanged",
            category: "Core / Eyes",
            warmup: warmup,
            iterations: fastIters * 2
        ) {
            let seq = historySeq.next()
            let isChanged = (seq & 3) == 0
            let record = FrameChangeRecord(
                sequence: seq,
                displayFrame: displayFrame,
                changedCells: isChanged ? diffMask : CellChangeMask(),
                dirtyRects: isChanged ? [CGRect(x: 660, y: 200, width: 520, height: 180)] : [],
                grid: isChanged ? gridB : gridA
            )
            let result = historyBox.withLock { history -> (Bool, CGFloat) in
                history.record(record)
                let baseline = seq > 10 ? seq - 10 : 0
                let changed = history.hasChanged(in: composeRect, since: baseline)
                let rect = history.dirtyRect(since: baseline, in: displayFrame)
                return (changed, rect?.width ?? 0)
            }
            consume(result)
        })

        // 4. SettleStateMachine.onFrame + evaluate
        let baseInstant = ContinuousClock.now
        let settleBox = BenchmarkBox(SettleStateMachine(config: SettleConfig()))
        let settleTick = BenchmarkCounter(start: 1)
        samples.append(PerformanceBenchmark.measure(
            name: "SettleStateMachine.onFrame + evaluate",
            category: "Core / Eyes",
            warmup: warmup,
            iterations: fastIters * 4
        ) {
            let step = Int64(settleTick.next())
            let now = baseInstant.advanced(by: .milliseconds(step * 16))
            let after = baseInstant.advanced(by: .milliseconds(max(0, step * 16 - 90)))
            let deadline = now.advanced(by: .milliseconds(400))
            let fraction = (step % 15 == 0) ? 0.03 : 0.0
            let eval = settleBox.withLock { machine -> SettleEvaluation in
                machine.onFrame(at: now, changedFraction: fraction, hasDirtyRects: fraction > 0)
                return machine.evaluate(after: after, deadline: deadline, now: now)
            }
            consume(eval)
        })

        // 5. Grammar.parse (deterministic English + Estonian single-action suite)
        let installedApps = [
            "Mail", "Safari", "Google Chrome", "Notes", "Slack", "Messages", "Finder",
            "Terminal", "Xcode", "Visual Studio Code", "System Settings", "Calendar",
        ]
        let grammarRequests = [
            "click the Compose button",
            "open Google Chrome",
            "press cmd+shift+z",
            "scroll down",
            "type: Quarterly launch checklist ready",
            "kliki Saada nupule",
            "ava Safari",
            "open Mail and write a summary to Alex",
        ]
        samples.append(PerformanceBenchmark.measure(
            name: "Grammar.parse (8 EN/ET commands)",
            category: "Core / Pilot",
            warmup: warmup,
            iterations: mediumIters * 2
        ) {
            var matched = 0
            for request in grammarRequests {
                if Grammar.parse(request, apps: installedApps) != nil {
                    matched += 1
                }
            }
            consume(matched)
        })

        // 6. LabelMatch + Grounding.choose across 25 UI elements
        let elements = fixture.elements
        let targets = ["the Compose button", "the Send button", "the Discard button", "Settings", "Search mail"]
        samples.append(PerformanceBenchmark.measure(
            name: "LabelMatch + Grounding.choose (5 targets)",
            category: "Core / Grounding",
            warmup: warmup,
            iterations: mediumIters * 2
        ) {
            var hits = 0
            for target in targets {
                if case .one = Grounding.chooseWindowFallback(byLabel: elements, target: target) {
                    hits += 1
                }
            }
            consume(hits)
        })

        // 7. SensitiveDataScanner.scan + redact
        let sensitivePayload =
            "Transfer invoice to EE382200221020145685, card 4111 1111 1111 1111, "
            + "key sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345, password=supersecret99, pin: 4921."
        samples.append(PerformanceBenchmark.measure(
            name: "SensitiveDataScanner.scan + redact",
            category: "Core / Safety",
            warmup: warmup,
            iterations: mediumIters
        ) {
            let redacted = SensitiveDataScanner.redact(in: sensitivePayload)
            consume(redacted.utf8.count)
        })

        // 8. LocalBoxParser.extractJSONObject + parseBox
        let rawVLMOutput = """
        <think>Locate the primary blue Compose button in the upper-left toolbar.</think>
        ```json
        {"target": [172, 44, 256, 80], "target_visible": 0.98, "target_confidence": 0.94, "target_count": "one", "screen": "ready", "screen_confidence": 0.97}
        ```
        """
        let lookPixelSize = fixture.lookFrame.pixelSize
        samples.append(PerformanceBenchmark.measure(
            name: "LocalBoxParser.extractJSON + parseBox",
            category: "Core / Vision",
            warmup: warmup,
            iterations: fastIters * 2
        ) {
            let parsed = LocalBoxParser.extractJSONObject(from: rawVLMOutput)
            let box = LocalBoxParser.parseBox(parsed?["target"], frameSize: lookPixelSize)
            consume(box?.centerX ?? 0)
        })

        // 9. OCRMatch.match + compactSummary over realistic ScreenTextLine set
        let syntheticLines = fixture.buttons.map { button in
            ScreenTextLine(text: button.label, frame: button.frame, confidence: 0.98)
        }
        samples.append(PerformanceBenchmark.measure(
            name: "OCRMatch.match (7 targets) + compactSummary",
            category: "Core / OCR",
            warmup: warmup,
            iterations: fastIters * 2
        ) {
            var matched = 0
            for target in BenchmarkUIFixture.groundTruthTargets {
                if case .matched = OCRMatch.match(target: target, in: syntheticLines) {
                    matched += 1
                }
            }
            let summary = OCRMatch.compactSummary(of: syntheticLines, in: displayFrame, maxLines: 40)
            consume((matched, summary.utf8.count))
        })

        // 10. PCMChunker + AudioLevel.rms (160 ms of 16 kHz mono Int16 PCM = 4 chunks)
        let pcmSampleBuffer = makeSyntheticPCMData(durationMilliseconds: 160)
        samples.append(PerformanceBenchmark.measure(
            name: "PCMChunker.append + AudioLevel.rms (160ms)",
            category: "Core / Audio",
            warmup: warmup,
            iterations: fastIters * 2
        ) {
            var chunker = PCMChunker()
            let chunks = chunker.append(pcmSampleBuffer)
            var peakRMS: Float = 0
            for chunk in chunks {
                peakRMS = max(peakRMS, AudioLevel.rms(chunk))
            }
            consume(peakRMS)
        })

        return samples
    }

    static func makeSyntheticPCMData(durationMilliseconds: Int) -> Data {
        let sampleRate = 16_000
        let sampleCount = (sampleRate * durationMilliseconds) / 1000
        var data = Data(capacity: sampleCount * MemoryLayout<Int16>.size)
        for index in 0..<sampleCount {
            let phase = (Double(index) * 2.0 * Double.pi * 440.0) / Double(sampleRate)
            let value = Int16(sin(phase) * 12_000.0).littleEndian
            withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
        }
        return data
    }
}

// MARK: - VideoToolbox Hardware JPEG Benchmarks

private extension BenchmarkCommand {
    static func runHardwareJPEGBenchmarks(
        fixture: BenchmarkUIFixture,
        iterationsOverride: Int?
    ) throws -> [BenchmarkSample] {
        let iterations = iterationsOverride ?? 30
        let warmup = min(3, max(1, iterations / 5))

        let encoder = BenchmarkVideoToolboxJPEGEncoder(quality: EyesLimits.defaultQuality)
        defer { encoder.invalidateAll() }

        let glanceSize = EyesGeometry.encodeSize(sourcePixelSize: fixture.displayFrame.size, targetLongSide: SpeedPreset.defaultGlancePixels)
        let lookSize = EyesGeometry.encodeSize(sourcePixelSize: fixture.displayFrame.size, targetLongSide: SpeedPreset.defaultLookPixels)
        let nativeWidth = fixture.pixelWidth
        let nativeHeight = fixture.pixelHeight

        try encoder.warmUp(width: glanceSize.width, height: glanceSize.height)
        try encoder.warmUp(width: lookSize.width, height: lookSize.height)
        try encoder.warmUp(width: nativeWidth, height: nativeHeight)
        try encoder.warmUp(width: 280, height: 280)

        let pixelBuffer = fixture.pixelBuffer420f
        var samples: [BenchmarkSample] = []

        // 1. Glance (768×480)
        let glanceSample = PerformanceBenchmark.measure(
            name: "VT Hardware JPEG \(glanceSize.width)×\(glanceSize.height) (glance 420f)",
            category: "VideoToolbox JPEG",
            warmup: warmup,
            iterations: iterations
        ) {
            if let data = try? encoder.encode(pixelBuffer, targetWidth: glanceSize.width, targetHeight: glanceSize.height) {
                consume(data.count)
            }
        }
        samples.append(glanceSample)

        // 2. Look (1024×640)
        let lookSample = PerformanceBenchmark.measure(
            name: "VT Hardware JPEG \(lookSize.width)×\(lookSize.height) (look 420f)",
            category: "VideoToolbox JPEG",
            warmup: warmup,
            iterations: iterations
        ) {
            if let data = try? encoder.encode(pixelBuffer, targetWidth: lookSize.width, targetHeight: lookSize.height) {
                consume(data.count)
            }
        }
        samples.append(lookSample)

        // 3. Native (1440×900)
        let nativeSample = PerformanceBenchmark.measure(
            name: "VT Hardware JPEG \(nativeWidth)×\(nativeHeight) (native 420f)",
            category: "VideoToolbox JPEG",
            warmup: warmup,
            iterations: iterations
        ) {
            if let data = try? encoder.encode(pixelBuffer, targetWidth: nativeWidth, targetHeight: nativeHeight) {
                consume(data.count)
            }
        }
        samples.append(nativeSample)

        // 4. 280×280 420f refine crop around the Compose button
        let composeRect = fixture.buttonRects["Compose"] ?? CGRect(x: 248, y: 40, width: 120, height: 32)
        let cropPlan = EyesGeometry.planCrop(
            region: Grounding.refineRegion(around: composeRect, display: fixture.displayFrame),
            displayFrame: fixture.displayFrame,
            bufferSize: fixture.displayFrame.size
        )
        let cropSample = PerformanceBenchmark.measure(
            name: "VT Hardware JPEG Crop \(cropPlan.encodedPixelSize.width)×\(cropPlan.encodedPixelSize.height) (420f)",
            category: "VideoToolbox JPEG",
            warmup: warmup,
            iterations: iterations
        ) {
            if let data = try? encoder.encodeCrop(
                pixelBuffer,
                sourcePixelRect: cropPlan.sourcePixelRect,
                targetWidth: cropPlan.encodedPixelSize.width,
                targetHeight: cropPlan.encodedPixelSize.height
            ) {
                consume(data.count)
            }
        }
        samples.append(cropSample)

        return samples
    }
}

// MARK: - Apple Vision OCR (ANE) Benchmarks

private struct OCRAccuracyRow: Sendable {
    let target: String
    let expectedCenter: CGPoint
    let matchedCenter: CGPoint?
    let matchedText: String?
    let outcomeLabel: String
    let errorPt: Double?
}

private extension BenchmarkCommand {
    static func runAppleVisionOCRBenchmarks(
        fixture: BenchmarkUIFixture,
        iterationsOverride: Int?
    ) async -> (samples: [BenchmarkSample], accuracy: [OCRAccuracyRow]) {
        let iterations = min(iterationsOverride ?? 10, 30)
        let warmup = min(2, max(1, iterations / 5))

        let ocr = AppleVisionOCR()
        let lookFrame = fixture.lookFrame
        let nativeFrame = fixture.nativeFrame
        let seqCounter = BenchmarkCounter(start: 100)

        var samples: [BenchmarkSample] = []

        // 1. Uncached 1024×640 (.look) — production Tier 0 grounding frame
        let lookSample = await PerformanceBenchmark.measureAsync(
            name: "AppleVisionOCR 1024×640 (look, ANE)",
            category: "Apple Vision OCR",
            warmup: warmup,
            iterations: iterations
        ) {
            var frame = lookFrame
            frame.sequence = seqCounter.next()
            let lines = await ocr.recognizeText(in: frame)
            consume(lines.count)
        }
        samples.append(lookSample)

        // 2. Uncached 1440×900 (native)
        let nativeSample = await PerformanceBenchmark.measureAsync(
            name: "AppleVisionOCR 1440×900 (native, ANE)",
            category: "Apple Vision OCR",
            warmup: warmup,
            iterations: iterations
        ) {
            var frame = nativeFrame
            frame.sequence = seqCounter.next()
            let lines = await ocr.recognizeText(in: frame)
            consume(lines.count)
        }
        samples.append(nativeSample)

        // 3. Cached frame hit (same sequence + displayFrame)
        ocr.clearCache()
        let recognizedLookLines = await ocr.recognizeText(in: lookFrame)
        let cacheSample = await PerformanceBenchmark.measureAsync(
            name: "AppleVisionOCR cache hit (same Frame)",
            category: "Apple Vision OCR",
            warmup: 3,
            iterations: iterationsOverride ?? 100
        ) {
            let lines = await ocr.recognizeText(in: lookFrame)
            consume(lines.count)
        }
        samples.append(cacheSample)

        // Ground-truth accuracy verification on the 1024×640 look frame
        var accuracyRows: [OCRAccuracyRow] = []
        for target in BenchmarkUIFixture.groundTruthTargets {
            let expectedRect = fixture.buttonRects[target] ?? .zero
            let expectedCenter = expectedRect.center
            switch OCRMatch.match(target: target, in: recognizedLookLines) {
            case .matched(let line):
                let center = line.frame.center
                let error = hypot(Double(center.x - expectedCenter.x), Double(center.y - expectedCenter.y))
                let inside = expectedRect.insetBy(dx: -10, dy: -10).contains(center)
                accuracyRows.append(OCRAccuracyRow(
                    target: target,
                    expectedCenter: expectedCenter,
                    matchedCenter: center,
                    matchedText: line.text,
                    outcomeLabel: inside ? "HIT" : "OFFSET",
                    errorPt: error
                ))
            case .ambiguous(let candidates):
                accuracyRows.append(OCRAccuracyRow(
                    target: target,
                    expectedCenter: expectedCenter,
                    matchedCenter: nil,
                    matchedText: nil,
                    outcomeLabel: "AMBIGUOUS (\(candidates.count))",
                    errorPt: nil
                ))
            case .none:
                accuracyRows.append(OCRAccuracyRow(
                    target: target,
                    expectedCenter: expectedCenter,
                    matchedCenter: nil,
                    matchedText: nil,
                    outcomeLabel: "MISS",
                    errorPt: nil
                ))
            }
        }

        return (samples, accuracyRows)
    }

    static func formatOCRAccuracyTable(_ rows: [OCRAccuracyRow]) -> String {
        let hits = rows.filter { $0.outcomeLabel == "HIT" }.count
        let errors = rows.compactMap(\.errorPt)
        let meanErr = errors.isEmpty ? 0 : EvalStats.mean(errors)
        let maxErr = errors.max() ?? 0

        var lines: [String] = [
            "Matched inside ground-truth control bounds: **\(hits)/\(rows.count)** "
                + "(mean center error \(EvalStats.format(meanErr, decimals: 1)) pt · "
                + "max \(EvalStats.format(maxErr, decimals: 1)) pt)",
            "",
            "| Target | Status | OCR Text | Expected Center | OCR Center | Error (pt) |",
            "| --- | --- | --- | --- | --- | ---: |",
        ]
        for row in rows {
            let expectedStr = "(\(EvalStats.format(Double(row.expectedCenter.x), decimals: 0)), \(EvalStats.format(Double(row.expectedCenter.y), decimals: 0)))"
            let matchedStr = row.matchedCenter.map {
                "(\(EvalStats.format(Double($0.x), decimals: 0)), \(EvalStats.format(Double($0.y), decimals: 0)))"
            } ?? "–"
            let errorStr = row.errorPt.map { EvalStats.format($0, decimals: 1) } ?? "–"
            let textStr = row.matchedText.map { "`\($0)`" } ?? "–"
            lines.append("| \(row.target) | \(row.outcomeLabel) | \(textStr) | \(expectedStr) | \(matchedStr) | \(errorStr) |")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - VLM & Cloud Benchmark Reports

private struct VLMWorkloadMetrics: Sendable {
    let workload: String
    let medianMs: Double
    let p95Ms: Double
    let ttftMs: Double?
    let tokensPerSecond: Double?
    let avgTokens: Double?
    let rssMB: Double
    let rssDeltaMB: Double
    let accuracySummary: String
}

private struct VLMModelBenchmarkReport: Sendable {
    let backend: String
    let modelID: String
    let coldLoadMs: Double?
    let loadRSSDeltaMB: Double?
    let diskSizeText: String?
    let workloads: [VLMWorkloadMetrics]
}

private struct CapturedVisionCall: Sendable {
    let latencyMs: Double
    let promptTokens: Int
    let completionTokens: Int
    let text: String
}

/// Transparent `LocalVisionEngine` wrapper that records exact raw inference latency and token counts while
/// allowing production `LocalVisionReflexes` and `HybridLocalFastBrain` codepaths to run unmodified.
private final class MetricsCapturingVisionEngine: LocalVisionEngine, Sendable {
    private let wrapped: any LocalVisionEngine
    private let assumedReadyModelID: String?
    private let calls = Mutex<[CapturedVisionCall]>([])

    init(wrapping wrapped: any LocalVisionEngine, assumedReadyModelID: String? = nil) {
        self.wrapped = wrapped
        self.assumedReadyModelID = assumedReadyModelID
    }

    func resetCapturedCalls() {
        calls.withLock { $0.removeAll(keepingCapacity: true) }
    }

    func capturedCalls() -> [CapturedVisionCall] {
        calls.withLock { $0 }
    }

    func isModelReady(_ modelID: String) async -> Bool {
        if let assumedReadyModelID, assumedReadyModelID == modelID {
            return true
        }
        return await wrapped.isModelReady(modelID)
    }

    func complete(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) async throws -> LocalVisionOutput {
        let output = try await wrapped.complete(
            modelID: modelID,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: image,
            maxTokens: maxTokens,
            temperature: temperature
        )
        let record = CapturedVisionCall(
            latencyMs: output.latency.milliseconds,
            promptTokens: output.promptTokens,
            completionTokens: output.completionTokens,
            text: output.text
        )
        calls.withLock { $0.append(record) }
        return output
    }
}

private enum BenchmarkEscalationError: Error, Sendable {
    case escalatedToCloudFallback
}

/// Sentinel cloud fallback used with `HybridLocalFastBrain` so benchmarks detect cleanly whether the local VLM
/// produced a validated 1–3 step JSON plan or escalated to the cloud Brain.
private struct BenchmarkEscalationBrain: Brain {
    var diagnosticBrainKind: DiagnosticBrainKind { .none }

    func plan(_ request: BrainRequest) async throws -> Plan {
        throw BenchmarkEscalationError.escalatedToCloudFallback
    }
}

// MARK: - Apple Silicon MLX Benchmarks

private extension BenchmarkCommand {
    static func runMLXBenchmarks(
        fixture: BenchmarkUIFixture,
        options: BenchmarkOptions,
        rssTracker: PeakRSSTracker
    ) async -> (samples: [BenchmarkSample], reports: [VLMModelBenchmarkReport], notes: [String]) {
        // Construct MLXVisionEngine first and access its `manager` property so `superdive-cli`
        // never depends directly on transitive HuggingFace/MLXLMCommon module types.
        let mlxEngine = MLXVisionEngine()
        let manager = mlxEngine.manager

        let defaultDownloadTargets = [
            LocalVisionModelPreset.qwen3VL4B.id,
            LocalVisionModelPreset.gemma4E2B.id,
        ]
        let candidateIDs: [String]
        if !options.mlxModels.isEmpty {
            candidateIDs = deduplicatedOrdered(options.mlxModels)
        } else {
            candidateIDs = deduplicatedOrdered(defaultDownloadTargets + LocalVisionModelPreset.all.map(\.id))
        }

        var notes: [String] = []

        if options.downloadMLX {
            let toDownload = options.mlxModels.isEmpty ? defaultDownloadTargets : deduplicatedOrdered(options.mlxModels)
            for modelID in toDownload where !manager.isModelDownloaded(modelID) {
                print("  Downloading \(modelID) from Hugging Face…")
                let lastPrintedPercent = BenchmarkBox<Int>(-1)
                do {
                    _ = try await manager.download(modelID: modelID) { progress in
                        let percent = Int((progress.fractionCompleted * 100.0).rounded())
                        let shouldPrint = lastPrintedPercent.withLock { prev -> Bool in
                            if percent >= prev + 10 || progress.phase == .ready || progress.phase == .failed {
                                prev = percent
                                return true
                            }
                            return false
                        }
                        if shouldPrint {
                            let line = progress.statusText.isEmpty ? "\(modelID): \(percent)%" : progress.statusText
                            print("    \(line)")
                        }
                    }
                } catch {
                    notes.append("MLX download failed for `\(modelID)`: \(error.localizedDescription)")
                }
            }
        }

        let installedIDs = candidateIDs.filter { manager.isModelDownloaded($0) }
        guard !installedIDs.isEmpty else {
            notes.append(
                "MLX: no locally cached MLX VLM models found in `\(manager.modelsRootURL.path)`. "
                + "Re-run with `--mlx --download-mlx` to download `\(LocalVisionModelPreset.qwen3VL4B.id)` "
                + "and `\(LocalVisionModelPreset.gemma4E2B.id)`."
            )
            return ([], [], notes)
        }

        var samples: [BenchmarkSample] = []
        var reports: [VLMModelBenchmarkReport] = []

        for modelID in installedIDs {
            let shortName = LocalVisionModelPreset.find(id: modelID)?.shortName
                ?? String(modelID.split(separator: "/").last ?? Substring(modelID))
            let diskBytes = manager.diskUsageBytes(for: modelID)
            let diskText = ByteCountFormatter.string(fromByteCount: max(0, diskBytes), countStyle: .file)

            print("  Loading MLX model \(shortName) (\(diskText) on disk) onto Apple Silicon GPU…")
            let rssBeforeLoad = PerformanceBenchmark.currentResidentMemoryBytes()
            let loadStart = ContinuousClock.now
            do {
                try await manager.warmUp(modelID: modelID)
            } catch {
                notes.append("MLX warm-up failed for `\(modelID)`: \(error.localizedDescription)")
                continue
            }
            let loadMs = loadStart.duration(to: .now).milliseconds
            let rssAfterLoad = rssTracker.sample()
            let loadRSSDeltaMB = signedMBDelta(from: rssBeforeLoad, to: rssAfterLoad)
            print("    GPU load complete in \(EvalStats.format(loadMs, decimals: 0)) ms "
                  + "(RSS \(formatMB(rssAfterLoad)) MB, Δ \(signedMBString(loadRSSDeltaMB)) MB)")

            let modelSettings = LocalVisionSettings(
                backend: .localMLX,
                mlxProfile: .unified,
                unifiedModelID: modelID,
                fastPlannerEnabled: true,
                visionOCREnabled: true
            )

            let (modelSamples, workloads, modelNotes) = await runLocalVisionWorkloadSuite(
                backendLabel: "MLX",
                shortModelName: shortName,
                modelID: modelID,
                engine: mlxEngine,
                settings: modelSettings,
                fixture: fixture,
                samplesCount: options.vlmSamples,
                rssTracker: rssTracker
            )
            samples.append(contentsOf: modelSamples)
            notes.append(contentsOf: modelNotes)
            reports.append(VLMModelBenchmarkReport(
                backend: "Local MLX",
                modelID: modelID,
                coldLoadMs: loadMs,
                loadRSSDeltaMB: loadRSSDeltaMB,
                diskSizeText: diskText,
                workloads: workloads
            ))

            // Unload weights before loading the next model so RSS measurements stay isolated.
            await manager.unloadAll()
        }

        return (samples, reports, notes)
    }
}

// MARK: - Ollama Local VLM Benchmarks

private extension BenchmarkCommand {
    static func runOllamaBenchmarks(
        fixture: BenchmarkUIFixture,
        options: BenchmarkOptions,
        rssTracker: PeakRSSTracker
    ) async -> (samples: [BenchmarkSample], reports: [VLMModelBenchmarkReport], notes: [String]) {
        guard let baseURL = URL(string: options.ollamaURL) else {
            return ([], [], ["Ollama: invalid URL `\(options.ollamaURL)` — skipped."])
        }

        let transport = OllamaURLSessionTransport(timeoutIntervalForRequest: 60, timeoutIntervalForResource: 180)
        let ollamaEngine = OllamaVisionEngine(baseURL: baseURL, transport: transport, timeout: 60)

        let discovered: [OllamaModelInfo]
        do {
            discovered = try await ollamaEngine.listModels()
        } catch {
            return ([], [], ["Ollama: server not reachable at `\(baseURL.absoluteString)` (\(error.localizedDescription)) — skipped."])
        }

        guard !discovered.isEmpty else {
            return ([], [], ["Ollama: reachable at `\(baseURL.absoluteString)` but no models installed — skipped."])
        }

        let chosenModel: String
        if let explicit = options.ollamaModel {
            chosenModel = explicit
        } else if let visionModel = discovered.first(where: { isLikelyVisionModel($0.name) }) {
            chosenModel = visionModel.name
        } else {
            chosenModel = discovered[0].name
        }

        print("  Benchmarking Ollama model `\(chosenModel)` at \(baseURL.absoluteString)…")
        let settings = LocalVisionSettings(
            backend: .ollama,
            fastPlannerEnabled: true,
            visionOCREnabled: true,
            ollamaBaseURL: baseURL.absoluteString,
            ollamaModel: chosenModel
        )

        let (samples, workloads, notes) = await runLocalVisionWorkloadSuite(
            backendLabel: "Ollama",
            shortModelName: chosenModel,
            modelID: chosenModel,
            engine: ollamaEngine,
            settings: settings,
            fixture: fixture,
            samplesCount: options.vlmSamples,
            rssTracker: rssTracker
        )

        let report = VLMModelBenchmarkReport(
            backend: "Ollama",
            modelID: chosenModel,
            coldLoadMs: nil,
            loadRSSDeltaMB: nil,
            diskSizeText: discovered.first(where: { $0.name == chosenModel })?.sizeBytes.map {
                ByteCountFormatter.string(fromByteCount: max(0, $0), countStyle: .file)
            },
            workloads: workloads
        )
        return (samples, [report], notes)
    }

    static func isLikelyVisionModel(_ name: String) -> Bool {
        let lower = name.lowercased()
        let hints = [
            "vl", "vision", "gemma4", "gemma-4", "gemma3", "gemma-3",
            "llava", "minicpm", "pixtral", "moondream", "ui-tars", "bakllava",
            "qwen2.5vl", "qwen3-vl", "internvl", "cogvlm", "granite3.2-vision",
        ]
        return hints.contains { lower.contains($0) }
    }
}

// MARK: - Groq Cloud VLM Benchmarks

private extension BenchmarkCommand {
    static func runGroqBenchmarks(
        fixture: BenchmarkUIFixture,
        options: BenchmarkOptions,
        rssTracker: PeakRSSTracker
    ) async -> (samples: [BenchmarkSample], reports: [VLMModelBenchmarkReport], notes: [String]) {
        guard let groqKey = DevKeys.groq else {
            return ([], [], [
                "Groq Cloud: no API key found in Keychain, `GROQ_API_KEY`, or `~/.config/superdive/dev.env` — skipped.",
            ])
        }

        let chosenModel = options.groqModel ?? LocalVisionSettings.defaultGroqModel
        let shortName = String(chosenModel.split(separator: "/").last ?? Substring(chosenModel))
        let transport = GroqURLSessionTransport(timeoutIntervalForRequest: 30, timeoutIntervalForResource: 60)
        let groqEngine = GroqVisionEngine(apiKey: groqKey, transport: transport, timeout: 30)

        let prewarmStart = ContinuousClock.now
        let prewarmed = await groqEngine.prewarm()
        let prewarmMs = prewarmStart.duration(to: .now).milliseconds
        guard prewarmed else {
            return ([], [], [
                "Groq Cloud: prewarm failed against `\(groqEngine.baseURL.absoluteString)` (\(EvalStats.format(prewarmMs, decimals: 0)) ms) — skipped.",
            ])
        }

        print("  Benchmarking Groq model `\(chosenModel)` (prewarm \(EvalStats.format(prewarmMs, decimals: 0)) ms)…")
        let settings = LocalVisionSettings(
            backend: .groq,
            fastPlannerEnabled: true,
            visionOCREnabled: true,
            groqModel: chosenModel
        )

        let (samples, workloads, notes) = await runLocalVisionWorkloadSuite(
            backendLabel: "Groq Cloud",
            shortModelName: shortName,
            modelID: chosenModel,
            engine: groqEngine,
            settings: settings,
            fixture: fixture,
            samplesCount: options.vlmSamples,
            rssTracker: rssTracker
        )

        let report = VLMModelBenchmarkReport(
            backend: "Groq Cloud",
            modelID: chosenModel,
            coldLoadMs: prewarmMs,
            loadRSSDeltaMB: nil,
            diskSizeText: nil,
            workloads: workloads
        )
        return (samples, [report], notes)
    }
}

// MARK: - Shared Local VLM Workload Suite (MLX & Ollama)

private extension BenchmarkCommand {
    /// Runs the 4 standard Superdive VLM probes on the exact same rendered macOS UI screenshot:
    /// 1. 1-token TTFT prefill probe (vision encoder + prompt prefill + 1st token)
    /// 2. Reflex `done` + `screen` verdict (`LocalVisionReflexes` on 768×480 glance frame)
    /// 3. Precision UI `box` grounding (`LocalVisionReflexes` on 1024×640 look frame, checked against ground truth)
    /// 4. Tier 1.5 Fast-Plan JSON generation (`HybridLocalFastBrain` strict JSON validation)
    static func runLocalVisionWorkloadSuite(
        backendLabel: String,
        shortModelName: String,
        modelID: String,
        engine: any LocalVisionEngine,
        settings: LocalVisionSettings,
        fixture: BenchmarkUIFixture,
        samplesCount: Int,
        rssTracker: PeakRSSTracker
    ) async -> (samples: [BenchmarkSample], workloads: [VLMWorkloadMetrics], notes: [String]) {
        let spy = MetricsCapturingVisionEngine(wrapping: engine, assumedReadyModelID: modelID)
        let reflexes = LocalVisionReflexes(engine: spy, settings: settings)
        let fastBrain = HybridLocalFastBrain(
            fallback: BenchmarkEscalationBrain(),
            engine: spy,
            settingsProvider: { settings },
            timeout: .seconds(45)
        )

        let category = "\(backendLabel) (\(shortModelName))"
        let iterations = max(1, samplesCount)
        let warmup = 1

        var samples: [BenchmarkSample] = []
        var workloads: [VLMWorkloadMetrics] = []
        var notes: [String] = []

        // 1. 1-token TTFT probe on the 1024×640 look frame
        let ttftErrors = BenchmarkBox<[String]>([])
        let ttftStartRSS = PerformanceBenchmark.currentResidentMemoryBytes()
        let ttftSample = await PerformanceBenchmark.measureAsync(
            name: "\(shortModelName): TTFT probe (1 tok, 1024×640)",
            category: category,
            warmup: warmup,
            iterations: iterations
        ) {
            do {
                let output = try await spy.complete(
                    modelID: modelID,
                    systemPrompt: "Respond with JSON only.",
                    userPrompt: "Is a Mail window visible? Reply {\"done\": 1.0}",
                    image: fixture.lookFrame,
                    maxTokens: 1,
                    temperature: 0.0
                )
                consume(output.text.count)
            } catch {
                ttftErrors.withLock { $0.append(error.localizedDescription) }
            }
        }
        let ttftEndRSS = rssTracker.sample()
        let ttftFailureCount = ttftErrors.withLock { $0.count }
        let measuredTTFTMs: Double? = ttftFailureCount == 0 ? ttftSample.medianMs : nil
        samples.append(ttftSample)
        workloads.append(VLMWorkloadMetrics(
            workload: "TTFT Probe (1 tok, 1024×640)",
            medianMs: ttftSample.medianMs,
            p95Ms: ttftSample.p95Ms,
            ttftMs: measuredTTFTMs,
            tokensPerSecond: nil,
            avgTokens: 1.0,
            rssMB: bytesToMB(ttftEndRSS),
            rssDeltaMB: signedMBDelta(from: ttftStartRSS, to: ttftEndRSS),
            accuracySummary: ttftFailureCount == 0 ? "ok" : "\(ttftFailureCount) error(s)"
        ))
        if let firstErr = ttftErrors.withLock({ $0.first }) {
            notes.append("\(category) TTFT probe error: \(firstErr)")
        }

        // 2. Reflex `done` + `screen` verdict (768×480 glance frame)
        let doneAsk = ReflexAsk(
            doneWhen: "A Mail window showing a Compose button and a New Message draft is visible",
            screen: true
        )
        let doneOutcomes = BenchmarkBox<(seen: Int, pass: Int, total: Int, errors: [String])>((0, 0, 0, []))
        spy.resetCapturedCalls()
        let doneStartRSS = PerformanceBenchmark.currentResidentMemoryBytes()
        let doneSample = await PerformanceBenchmark.measureAsync(
            name: "\(shortModelName): Reflex done+screen (768×480)",
            category: category,
            warmup: warmup,
            iterations: iterations
        ) {
            do {
                let verdict = try await reflexes.verdict(doneAsk, in: fixture.glanceObservation)
                let ok = (verdict.done ?? 0) >= 0.5 && verdict.screen == .ready
                doneOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    if ok { state.pass += 1 }
                }
            } catch {
                doneOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    state.errors.append(error.localizedDescription)
                }
            }
        }
        let doneEndRSS = rssTracker.sample()
        let doneCalls = Array(spy.capturedCalls().suffix(iterations))
        let doneTokStats = computeThroughput(calls: doneCalls, ttftMs: measuredTTFTMs)
        let doneSummary = doneOutcomes.withLock { state -> String in
            if !state.errors.isEmpty { return "err: \(state.errors[0].prefix(40))" }
            return "done+ready \(state.pass)/\(state.total)"
        }
        if let firstErr = doneOutcomes.withLock({ $0.errors.first }) {
            notes.append("\(category) Reflex done+screen error: \(firstErr)")
        }
        samples.append(doneSample)
        workloads.append(VLMWorkloadMetrics(
            workload: "Reflex done+screen (768×480)",
            medianMs: doneSample.medianMs,
            p95Ms: doneSample.p95Ms,
            ttftMs: measuredTTFTMs,
            tokensPerSecond: doneTokStats.tokPerSec,
            avgTokens: doneTokStats.avgTokens,
            rssMB: bytesToMB(doneEndRSS),
            rssDeltaMB: signedMBDelta(from: doneStartRSS, to: doneEndRSS),
            accuracySummary: doneSummary
        ))

        // 3. Precision UI `box` grounding on "the Compose button" (1024×640 look frame)
        let boxAsk = ReflexAsk(target: "the Compose button", screen: true, count: true)
        let composeTruth = fixture.buttonRects["Compose"] ?? CGRect(x: 248, y: 40, width: 120, height: 32)
        let boxOutcomes = BenchmarkBox<(seen: Int, hits: Int, total: Int, errorsPt: [Double], errors: [String])>((0, 0, 0, [], []))
        spy.resetCapturedCalls()
        let boxStartRSS = PerformanceBenchmark.currentResidentMemoryBytes()
        let boxSample = await PerformanceBenchmark.measureAsync(
            name: "\(shortModelName): UI box grounding (1024×640)",
            category: category,
            warmup: warmup,
            iterations: iterations
        ) {
            do {
                let verdict = try await reflexes.verdict(boxAsk, in: fixture.lookObservation)
                boxOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    if let box = verdict.target, (verdict.targetVisible ?? 0) >= 0.5 {
                        let rect = Grounding.rect(of: box, in: fixture.lookFrame)
                        let center = rect.center
                        let dist = hypot(Double(center.x - composeTruth.midX), Double(center.y - composeTruth.midY))
                        state.errorsPt.append(dist)
                        if composeTruth.insetBy(dx: -16, dy: -16).contains(center) {
                            state.hits += 1
                        }
                    }
                }
            } catch {
                boxOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    state.errors.append(error.localizedDescription)
                }
            }
        }
        let boxEndRSS = rssTracker.sample()
        let boxCalls = Array(spy.capturedCalls().suffix(iterations))
        let boxTokStats = computeThroughput(calls: boxCalls, ttftMs: measuredTTFTMs)
        let boxSummary = boxOutcomes.withLock { state -> String in
            if !state.errors.isEmpty { return "err: \(state.errors[0].prefix(40))" }
            let errSuffix = state.errorsPt.isEmpty
                ? "no box"
                : "avg \(EvalStats.format(EvalStats.mean(state.errorsPt), decimals: 0)) pt"
            return "hit \(state.hits)/\(state.total) (\(errSuffix))"
        }
        if let firstErr = boxOutcomes.withLock({ $0.errors.first }) {
            notes.append("\(category) UI box grounding error: \(firstErr)")
        }
        samples.append(boxSample)
        workloads.append(VLMWorkloadMetrics(
            workload: "UI Box Grounding (1024×640)",
            medianMs: boxSample.medianMs,
            p95Ms: boxSample.p95Ms,
            ttftMs: measuredTTFTMs,
            tokensPerSecond: boxTokStats.tokPerSec,
            avgTokens: boxTokStats.avgTokens,
            rssMB: bytesToMB(boxEndRSS),
            rssDeltaMB: signedMBDelta(from: boxStartRSS, to: boxEndRSS),
            accuracySummary: boxSummary
        ))

        // 4. Tier 1.5 Fast-Plan JSON generation (`HybridLocalFastBrain`)
        let fastPlanRequest = BrainRequest(
            task: "Click the Compose button",
            observation: fixture.lookObservation,
            installedApps: ["Mail", "Safari", "Notes", "Finder"]
        )
        let planOutcomes = BenchmarkBox<(seen: Int, validPlans: Int, escalated: Int, total: Int, errors: [String])>((0, 0, 0, 0, []))
        spy.resetCapturedCalls()
        let planStartRSS = PerformanceBenchmark.currentResidentMemoryBytes()
        let planSample = await PerformanceBenchmark.measureAsync(
            name: "\(shortModelName): Tier 1.5 fast-plan JSON",
            category: category,
            warmup: warmup,
            iterations: iterations
        ) {
            do {
                let plan = try await fastBrain.plan(fastPlanRequest)
                planOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    if !plan.steps.isEmpty {
                        state.validPlans += 1
                    }
                }
            } catch BenchmarkEscalationError.escalatedToCloudFallback {
                planOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    state.escalated += 1
                }
            } catch {
                planOutcomes.withLock { state in
                    state.seen += 1
                    guard state.seen > warmup else { return }
                    state.total += 1
                    state.errors.append(error.localizedDescription)
                }
            }
        }
        let planEndRSS = rssTracker.sample()
        let planCalls = Array(spy.capturedCalls().suffix(iterations))
        let planTokStats = computeThroughput(calls: planCalls, ttftMs: measuredTTFTMs)
        let planSummary = planOutcomes.withLock { state -> String in
            if !state.errors.isEmpty { return "err: \(state.errors[0].prefix(40))" }
            return "valid \(state.validPlans)/\(state.total), escalated \(state.escalated)"
        }
        if let firstErr = planOutcomes.withLock({ $0.errors.first }) {
            notes.append("\(category) Tier 1.5 fast-plan error: \(firstErr)")
        }
        samples.append(planSample)
        workloads.append(VLMWorkloadMetrics(
            workload: "Tier 1.5 Fast-Plan JSON",
            medianMs: planSample.medianMs,
            p95Ms: planSample.p95Ms,
            ttftMs: measuredTTFTMs,
            tokensPerSecond: planTokStats.tokPerSec,
            avgTokens: planTokStats.avgTokens,
            rssMB: bytesToMB(planEndRSS),
            rssDeltaMB: signedMBDelta(from: planStartRSS, to: planEndRSS),
            accuracySummary: planSummary
        ))

        return (samples, workloads, notes)
    }

    static func computeThroughput(
        calls: [CapturedVisionCall],
        ttftMs: Double?
    ) -> (tokPerSec: Double?, avgTokens: Double?) {
        guard !calls.isEmpty else { return (nil, nil) }
        let tokenCounts = calls.map { call -> Double in
            if call.completionTokens > 0 { return Double(call.completionTokens) }
            return Double(max(1, call.text.count / 4))
        }
        let avgTokens = EvalStats.mean(tokenCounts)

        var rates: [Double] = []
        for (call, tokens) in zip(calls, tokenCounts) {
            guard call.latencyMs > 0 else { continue }
            if let ttftMs, tokens > 1.0, call.latencyMs > ttftMs + 2.0 {
                // Pure decode tok/s when TTFT probe was measured on the same frame.
                let decodeSeconds = (call.latencyMs - ttftMs) / 1000.0
                rates.append((tokens - 1.0) / decodeSeconds)
            } else {
                // End-to-end effective tok/s.
                rates.append(tokens / (call.latencyMs / 1000.0))
            }
        }
        let medianRate = rates.isEmpty ? nil : EvalStats.percentile(rates, 0.5)
        return (medianRate, avgTokens)
    }
}

// MARK: - Live Jev Cloud Comparison Benchmarks

private extension BenchmarkCommand {
    static func runJevBenchmarks(
        fixture: BenchmarkUIFixture,
        options: BenchmarkOptions,
        rssTracker: PeakRSSTracker
    ) async -> (samples: [BenchmarkSample], reports: [VLMModelBenchmarkReport], notes: [String]) {
        guard let jevKey = DevKeys.jev else {
            return ([], [], [
                "Jev Cloud: no API key found in Keychain, `JEV_API_KEY`, or `~/.config/superdive/dev.env` — skipped.",
            ])
        }

        let service = ServiceSettings()
        let client = JevClient(apiKey: jevKey, model: service.jevModel, transport: URLSessionTransport())
        let reflexes = JevReflexes(client: client)

        let prewarmStart = ContinuousClock.now
        let prewarmed = await client.prewarm()
        let prewarmMs = prewarmStart.duration(to: .now).milliseconds
        guard prewarmed else {
            return ([], [], [
                "Jev Cloud: prewarm failed against `\(client.baseURL.absoluteString)` (\(EvalStats.format(prewarmMs, decimals: 0)) ms) — skipped.",
            ])
        }

        let iterations = max(1, options.vlmSamples)
        let warmup = 1
        let category = "Jev Cloud (\(service.jevModel))"

        var samples: [BenchmarkSample] = []
        var workloads: [VLMWorkloadMetrics] = []
        var notes: [String] = []

        // 1. Jev Reflex `done` + `screen` (768×480 glance)
        let doneAsk = ReflexAsk(
            doneWhen: "A Mail window showing a Compose button and a New Message draft is visible",
            screen: true
        )
        let doneState = BenchmarkBox<(seen: Int, pass: Int, total: Int, tokens: [Double], errors: [String])>((0, 0, 0, [], []))
        let doneStartRSS = PerformanceBenchmark.currentResidentMemoryBytes()
        let doneSample = await PerformanceBenchmark.measureAsync(
            name: "Jev Cloud: Reflex done+screen (768×480)",
            category: category,
            warmup: warmup,
            iterations: iterations
        ) {
            do {
                let verdict = try await reflexes.verdict(doneAsk, in: fixture.glanceObservation)
                let ok = (verdict.done ?? 0) >= 0.5 && verdict.screen == .ready
                doneState.withLock { s in
                    s.seen += 1
                    guard s.seen > warmup else { return }
                    s.total += 1
                    if ok { s.pass += 1 }
                    if verdict.usage.output > 0 { s.tokens.append(Double(verdict.usage.output)) }
                }
            } catch {
                doneState.withLock { s in
                    s.seen += 1
                    guard s.seen > warmup else { return }
                    s.total += 1
                    s.errors.append(error.localizedDescription)
                }
            }
        }
        let doneEndRSS = rssTracker.sample()
        let doneSummary = doneState.withLock { s -> (String, Double?) in
            let text = s.errors.isEmpty ? "done+ready \(s.pass)/\(s.total)" : "err: \(s.errors[0].prefix(40))"
            return (text, s.tokens.isEmpty ? nil : EvalStats.mean(s.tokens))
        }
        if let firstErr = doneState.withLock({ $0.errors.first }) {
            notes.append("\(category) Reflex done+screen error: \(firstErr)")
        }
        samples.append(doneSample)
        workloads.append(VLMWorkloadMetrics(
            workload: "Reflex done+screen (768×480)",
            medianMs: doneSample.medianMs,
            p95Ms: doneSample.p95Ms,
            ttftMs: nil,
            tokensPerSecond: nil,
            avgTokens: doneSummary.1,
            rssMB: bytesToMB(doneEndRSS),
            rssDeltaMB: signedMBDelta(from: doneStartRSS, to: doneEndRSS),
            accuracySummary: doneSummary.0
        ))

        // 2. Jev Precision UI `box` grounding on "the Compose button" (1024×640 look)
        let boxAsk = ReflexAsk(target: "the Compose button", screen: true, count: true)
        let composeTruth = fixture.buttonRects["Compose"] ?? CGRect(x: 248, y: 40, width: 120, height: 32)
        let boxState = BenchmarkBox<(seen: Int, hits: Int, total: Int, errorsPt: [Double], tokens: [Double], errors: [String])>((0, 0, 0, [], [], []))
        let boxStartRSS = PerformanceBenchmark.currentResidentMemoryBytes()
        let boxSample = await PerformanceBenchmark.measureAsync(
            name: "Jev Cloud: UI box grounding (1024×640)",
            category: category,
            warmup: warmup,
            iterations: iterations
        ) {
            do {
                let verdict = try await reflexes.verdict(boxAsk, in: fixture.lookObservation)
                boxState.withLock { s in
                    s.seen += 1
                    guard s.seen > warmup else { return }
                    s.total += 1
                    if verdict.usage.output > 0 { s.tokens.append(Double(verdict.usage.output)) }
                    if let box = verdict.target, (verdict.targetVisible ?? 0) >= 0.5 {
                        let rect = Grounding.rect(of: box, in: fixture.lookFrame)
                        let center = rect.center
                        let dist = hypot(Double(center.x - composeTruth.midX), Double(center.y - composeTruth.midY))
                        s.errorsPt.append(dist)
                        if composeTruth.insetBy(dx: -16, dy: -16).contains(center) {
                            s.hits += 1
                        }
                    }
                }
            } catch {
                boxState.withLock { s in
                    s.seen += 1
                    guard s.seen > warmup else { return }
                    s.total += 1
                    s.errors.append(error.localizedDescription)
                }
            }
        }
        let boxEndRSS = rssTracker.sample()
        let boxSummary = boxState.withLock { s -> (String, Double?) in
            if !s.errors.isEmpty { return ("err: \(s.errors[0].prefix(40))", nil) }
            let errSuffix = s.errorsPt.isEmpty
                ? "no box"
                : "avg \(EvalStats.format(EvalStats.mean(s.errorsPt), decimals: 0)) pt"
            return ("hit \(s.hits)/\(s.total) (\(errSuffix))", s.tokens.isEmpty ? nil : EvalStats.mean(s.tokens))
        }
        if let firstErr = boxState.withLock({ $0.errors.first }) {
            notes.append("\(category) UI box grounding error: \(firstErr)")
        }
        samples.append(boxSample)
        workloads.append(VLMWorkloadMetrics(
            workload: "UI Box Grounding (1024×640)",
            medianMs: boxSample.medianMs,
            p95Ms: boxSample.p95Ms,
            ttftMs: nil,
            tokensPerSecond: nil,
            avgTokens: boxSummary.1,
            rssMB: bytesToMB(boxEndRSS),
            rssDeltaMB: signedMBDelta(from: boxStartRSS, to: boxEndRSS),
            accuracySummary: boxSummary.0
        ))

        let report = VLMModelBenchmarkReport(
            backend: "Jev Cloud",
            modelID: service.jevModel,
            coldLoadMs: prewarmMs,
            loadRSSDeltaMB: nil,
            diskSizeText: nil,
            workloads: workloads
        )
        return (samples, [report], notes)
    }

    static func formatVLMReportsMarkdown(_ reports: [VLMModelBenchmarkReport]) -> String {
        var sections: [String] = []
        for report in reports {
            var headerParts = ["**\(report.backend)** — `\(report.modelID)`"]
            if let disk = report.diskSizeText {
                headerParts.append("disk \(disk)")
            }
            if let loadMs = report.coldLoadMs {
                let label = (report.backend == "Jev Cloud" || report.backend == "Groq Cloud") ? "prewarm" : "GPU load"
                headerParts.append("\(label) \(EvalStats.format(loadMs, decimals: 0)) ms")
            }
            if let deltaMB = report.loadRSSDeltaMB {
                headerParts.append("weight RSS Δ \(signedMBString(deltaMB)) MB")
            }

            var lines: [String] = [
                "### \(headerParts.joined(separator: " · "))",
                "",
                "| Workload | TTFT (ms) | Median (ms) | p95 (ms) | Tok/s | Avg Tok | RSS (MB) | Quality / Grounding |",
                "| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
            ]
            for item in report.workloads {
                let ttft = item.ttftMs.map { EvalStats.format($0, decimals: 1) } ?? "–"
                let med = EvalStats.format(item.medianMs, decimals: 1)
                let p95 = EvalStats.format(item.p95Ms, decimals: 1)
                let tps = item.tokensPerSecond.map { EvalStats.format($0, decimals: 1) } ?? "–"
                let toks = item.avgTokens.map { EvalStats.format($0, decimals: 0) } ?? "–"
                let rss = "\(EvalStats.format(item.rssMB, decimals: 1)) (\(signedMBString(item.rssDeltaMB)))"
                lines.append("| \(item.workload) | \(ttft) | \(med) | \(p95) | \(tps) | \(toks) | \(rss) | \(item.accuracySummary) |")
            }
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    static func buildApplesToApplesComparisons(
        samples: [BenchmarkSample],
        reports: [VLMModelBenchmarkReport]
    ) -> [BenchmarkComparisonRow] {
        guard let jevReport = reports.first(where: { $0.backend == "Jev Cloud" }) else {
            return []
        }

        var rows: [BenchmarkComparisonRow] = []

        if let jevBox = jevReport.workloads.first(where: { $0.workload.hasPrefix("UI Box Grounding") }),
           jevBox.medianMs > 0 {
            if let ocrLook = samples.first(where: { $0.name == "AppleVisionOCR 1024×640 (look, ANE)" }),
               ocrLook.medianMs > 0 {
                rows.append(BenchmarkComparisonRow(
                    metric: "UI Grounding: Jev Cloud vs Tier 0 Apple Vision OCR",
                    baselineMs: jevBox.medianMs,
                    optimizedMs: ocrLook.medianMs,
                    notes: "1024×640 look frame, ANE on-device"
                ))
            }
            for report in reports where report.backend != "Jev Cloud" {
                if let localBox = report.workloads.first(where: { $0.workload.hasPrefix("UI Box Grounding") }),
                   localBox.medianMs > 0 {
                    rows.append(BenchmarkComparisonRow(
                        metric: "UI Grounding: Jev Cloud vs \(report.backend) (\(report.modelID))",
                        baselineMs: jevBox.medianMs,
                        optimizedMs: localBox.medianMs,
                        notes: localBox.accuracySummary
                    ))
                }
            }
        }

        if let jevDone = jevReport.workloads.first(where: { $0.workload.hasPrefix("Reflex done+screen") }),
           jevDone.medianMs > 0 {
            for report in reports where report.backend != "Jev Cloud" {
                if let localDone = report.workloads.first(where: { $0.workload.hasPrefix("Reflex done+screen") }),
                   localDone.medianMs > 0 {
                    rows.append(BenchmarkComparisonRow(
                        metric: "Reflex done+screen: Jev Cloud vs \(report.backend) (\(report.modelID))",
                        baselineMs: jevDone.medianMs,
                        optimizedMs: localDone.medianMs,
                        notes: localDone.accuracySummary
                    ))
                }
            }
        }

        return rows
    }
}

// MARK: - Synthetic 1440×900 macOS Mail UI Fixture

private struct SyntheticUIButton: Sendable {
    let label: String
    let role: String
    /// Ground-truth bounds in global top-left display points (`0...1440 × 0...900`, y down).
    let frame: CGRect
    let style: Style

    enum Style: Sendable {
        case primaryBlue
        case toolbarSecondary
        case searchField
        case sidebarActive
        case sidebarRow
    }
}

private struct BenchmarkPixelBuffer: @unchecked Sendable {
    /// Immutable synthetic `CVPixelBuffer` (read-only during benchmarks).
    let buffer: CVPixelBuffer
}

private struct BenchmarkUIFixture: Sendable {
    static let width = 1440
    static let height = 900
    static let groundTruthTargets = [
        "Compose",
        "Send",
        "Discard",
        "Inbox",
        "Settings",
        "Archive",
        "Search mail",
    ]

    let pixelWidth: Int
    let pixelHeight: Int
    let displayFrame: CGRect
    let pixelBuffer420f: BenchmarkPixelBuffer
    let yPlaneData: Data
    let yPlaneMutatedData: Data
    let nativeFrame: Frame
    let lookFrame: Frame
    let glanceFrame: Frame
    let pngFrame: Frame
    let buttons: [SyntheticUIButton]
    let buttonRects: [String: CGRect]
    let elements: [UIElement]
    let lookObservation: Observation
    let glanceObservation: Observation

    static func synthesize() throws -> BenchmarkUIFixture {
        let displayFrame = CGRect(x: 0, y: 0, width: width, height: height)

        let buttons: [SyntheticUIButton] = [
            // Top toolbar (y: 28...84)
            SyntheticUIButton(label: "Compose", role: "AXButton", frame: CGRect(x: 248, y: 40, width: 122, height: 34), style: .primaryBlue),
            SyntheticUIButton(label: "Archive", role: "AXButton", frame: CGRect(x: 386, y: 40, width: 96, height: 34), style: .toolbarSecondary),
            SyntheticUIButton(label: "Reply", role: "AXButton", frame: CGRect(x: 496, y: 40, width: 84, height: 34), style: .toolbarSecondary),
            SyntheticUIButton(label: "Delete", role: "AXButton", frame: CGRect(x: 594, y: 40, width: 88, height: 34), style: .toolbarSecondary),
            SyntheticUIButton(label: "Search mail", role: "AXSearchField", frame: CGRect(x: 840, y: 40, width: 420, height: 34), style: .searchField),
            SyntheticUIButton(label: "Settings", role: "AXButton", frame: CGRect(x: 1296, y: 40, width: 108, height: 34), style: .toolbarSecondary),

            // Left sidebar (x: 0...220)
            SyntheticUIButton(label: "Inbox", role: "AXRow", frame: CGRect(x: 16, y: 112, width: 188, height: 36), style: .sidebarActive),
            SyntheticUIButton(label: "Starred", role: "AXRow", frame: CGRect(x: 16, y: 158, width: 188, height: 36), style: .sidebarRow),
            SyntheticUIButton(label: "Sent", role: "AXRow", frame: CGRect(x: 16, y: 204, width: 188, height: 36), style: .sidebarRow),
            SyntheticUIButton(label: "Drafts", role: "AXRow", frame: CGRect(x: 16, y: 250, width: 188, height: 36), style: .sidebarRow),
            SyntheticUIButton(label: "Trash", role: "AXRow", frame: CGRect(x: 16, y: 296, width: 188, height: 36), style: .sidebarRow),

            // Compose footer actions (bottom-right)
            SyntheticUIButton(label: "Discard", role: "AXButton", frame: CGRect(x: 1164, y: 834, width: 112, height: 36), style: .toolbarSecondary),
            SyntheticUIButton(label: "Send", role: "AXButton", frame: CGRect(x: 1292, y: 834, width: 108, height: 36), style: .primaryBlue),
        ]

        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 255, count: bytesPerRow * height)
        let pngData: Data = try rgba.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                throw SuperdiveError.invalidOutput("Failed to allocate synthetic benchmark CGContext.")
            }

            drawMacOSMailWindow(in: context, width: width, height: height, buttons: buttons)
            guard let image = context.makeImage() else {
                throw SuperdiveError.invalidOutput("Failed to snapshot synthetic benchmark CGImage.")
            }
            return try encodePNG(image)
        }

        let (pixelBuffer, yPlaneData) = try make420fPixelBuffer(fromRGBA: rgba, width: width, height: height)

        // Mutated Y-plane simulating a realistic screen update in the compose pane for diff benchmarks.
        var yPlaneMutated = yPlaneData
        yPlaneMutated.withUnsafeMutableBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for row in 220..<420 {
                let rowOffset = row * width
                for col in 680..<1240 {
                    bytes[rowOffset + col] = bytes[rowOffset + col] > 180 ? 120 : 220
                }
            }
        }

        // Encode look (1024×640), glance (768×480), and native (1440×900) JPEGs via hardware VideoToolbox.
        let encoder = BenchmarkVideoToolboxJPEGEncoder(quality: EyesLimits.defaultQuality)
        defer { encoder.invalidateAll() }

        let lookSize = EyesGeometry.encodeSize(sourcePixelSize: displayFrame.size, targetLongSide: SpeedPreset.defaultLookPixels)
        let glanceSize = EyesGeometry.encodeSize(sourcePixelSize: displayFrame.size, targetLongSide: SpeedPreset.defaultGlancePixels)

        let nativeJPEG = try encoder.encode(pixelBuffer, targetWidth: width, targetHeight: height)
        let lookJPEG = try encoder.encode(pixelBuffer, targetWidth: lookSize.width, targetHeight: lookSize.height)
        let glanceJPEG = try encoder.encode(pixelBuffer, targetWidth: glanceSize.width, targetHeight: glanceSize.height)

        let now = ContinuousClock.now
        let nativeFrame = Frame(
            sequence: 1,
            capturedAt: now,
            image: nativeJPEG,
            format: .jpeg,
            pixelSize: CGSize(width: width, height: height),
            displayFrame: displayFrame
        )
        let lookFrame = Frame(
            sequence: 2,
            capturedAt: now,
            image: lookJPEG,
            format: .jpeg,
            pixelSize: lookSize.cgSize,
            displayFrame: displayFrame
        )
        let glanceFrame = Frame(
            sequence: 3,
            capturedAt: now,
            image: glanceJPEG,
            format: .jpeg,
            pixelSize: glanceSize.cgSize,
            displayFrame: displayFrame
        )
        let pngFrame = Frame(
            sequence: 4,
            capturedAt: now,
            image: pngData,
            format: .png,
            pixelSize: CGSize(width: width, height: height),
            displayFrame: displayFrame
        )

        var buttonRects: [String: CGRect] = [:]
        var elements: [UIElement] = []
        for (idx, button) in buttons.enumerated() {
            buttonRects[button.label] = button.frame
            elements.append(UIElement(
                id: idx + 1,
                snapshot: 1,
                role: button.role,
                label: button.label,
                frame: button.frame,
                actions: ["AXPress"],
                isEnabled: true,
                ownerBundleID: "com.apple.mail"
            ))
        }

        let app = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 4242, ownerBundleID: "com.apple.mail")
        let lookObservation = Observation(
            frame: lookFrame,
            app: app,
            elements: elements,
            window: "Mailbox — New Message"
        )
        let glanceObservation = Observation(
            frame: glanceFrame,
            app: app,
            elements: elements,
            window: "Mailbox — New Message"
        )

        return BenchmarkUIFixture(
            pixelWidth: width,
            pixelHeight: height,
            displayFrame: displayFrame,
            pixelBuffer420f: pixelBuffer,
            yPlaneData: yPlaneData,
            yPlaneMutatedData: yPlaneMutated,
            nativeFrame: nativeFrame,
            lookFrame: lookFrame,
            glanceFrame: glanceFrame,
            pngFrame: pngFrame,
            buttons: buttons,
            buttonRects: buttonRects,
            elements: elements,
            lookObservation: lookObservation,
            glanceObservation: glanceObservation
        )
    }

    // MARK: - CoreGraphics Drawing (Top-Down Rects -> Y-Up CGContext)

    private static func drawMacOSMailWindow(
        in context: CGContext,
        width: Int,
        height: Int,
        buttons: [SyntheticUIButton]
    ) {
        let totalHeight = CGFloat(height)
        let totalWidth = CGFloat(width)

        func cgRect(_ topDown: CGRect) -> CGRect {
            CGRect(x: topDown.minX, y: totalHeight - topDown.maxY, width: topDown.width, height: topDown.height)
        }

        func fillRect(_ topDown: CGRect, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1.0) {
            context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: a))
            context.fill(cgRect(topDown))
        }

        func fillRoundedRect(
            _ topDown: CGRect,
            radius: CGFloat,
            fill: CGColor,
            stroke: CGColor? = nil,
            lineWidth: CGFloat = 1.0
        ) {
            let rect = cgRect(topDown)
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.addPath(path)
            context.setFillColor(fill)
            context.fillPath()
            if let stroke {
                context.addPath(path)
                context.setStrokeColor(stroke)
                context.setLineWidth(lineWidth)
                context.strokePath()
            }
        }

        func drawText(
            _ text: String,
            in topDownRect: CGRect,
            fontName: String = "Helvetica-Bold",
            fontSize: CGFloat,
            color: CGColor,
            centered: Bool = false,
            leftPadding: CGFloat = 12
        ) {
            let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
            let attributed = NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                ]
            )
            let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

            let rect = cgRect(topDownRect)
            let x = centered ? rect.minX + (rect.width - textWidth) / 2.0 : rect.minX + leftPadding
            let baselineY = rect.midY - (ascent - descent) / 2.0

            context.textMatrix = .identity
            context.textPosition = CGPoint(x: x, y: baselineY)
            CTLineDraw(line, context)
        }

        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)

        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let darkInk = CGColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
        let mutedInk = CGColor(red: 0.42, green: 0.45, blue: 0.50, alpha: 1)
        let accentBlue = CGColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 1)
        let softBlueFill = CGColor(red: 0.85, green: 0.92, blue: 1.0, alpha: 1)
        let borderGray = CGColor(red: 0.78, green: 0.80, blue: 0.84, alpha: 1)

        // Base canvas
        fillRect(CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight), r: 1, g: 1, b: 1)

        // 1. macOS Menu Bar (y: 0...28)
        fillRect(CGRect(x: 0, y: 0, width: totalWidth, height: 28), r: 0.96, g: 0.96, b: 0.97)
        fillRect(CGRect(x: 0, y: 27, width: totalWidth, height: 1), r: 0.84, g: 0.85, b: 0.87)
        let menuItems: [(String, CGFloat, String)] = [
            ("Mail", 24, "Helvetica-Bold"),
            ("File", 92, "Helvetica"),
            ("Edit", 144, "Helvetica"),
            ("View", 198, "Helvetica"),
            ("Window", 260, "Helvetica"),
            ("Help", 342, "Helvetica"),
        ]
        for (title, x, font) in menuItems {
            drawText(title, in: CGRect(x: x, y: 0, width: 90, height: 28), fontName: font, fontSize: 14, color: darkInk, leftPadding: 0)
        }
        drawText("10:42 AM", in: CGRect(x: 1324, y: 0, width: 100, height: 28), fontName: "Helvetica", fontSize: 14, color: darkInk, leftPadding: 0)

        // 2. Window Toolbar (y: 28...86)
        fillRect(CGRect(x: 0, y: 28, width: totalWidth, height: 58), r: 0.94, g: 0.95, b: 0.96)
        fillRect(CGRect(x: 0, y: 85, width: totalWidth, height: 1), r: 0.82, g: 0.84, b: 0.87)

        // macOS window traffic lights
        let lights: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (24, 0.99, 0.37, 0.34),
            (46, 0.99, 0.74, 0.20),
            (68, 0.16, 0.79, 0.25),
        ]
        for (cx, r, g, b) in lights {
            let dotRect = cgRect(CGRect(x: cx, y: 51, width: 12, height: 12))
            context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
            context.fillEllipse(in: dotRect)
        }

        // 3. Left Sidebar (x: 0...220, y: 86...900)
        fillRect(CGRect(x: 0, y: 86, width: 220, height: totalHeight - 86), r: 0.93, g: 0.94, b: 0.96)
        fillRect(CGRect(x: 219, y: 86, width: 1, height: totalHeight - 86), r: 0.82, g: 0.84, b: 0.87)
        drawText("MAILBOXES", in: CGRect(x: 16, y: 90, width: 188, height: 20), fontName: "Helvetica-Bold", fontSize: 11, color: mutedInk, leftPadding: 8)

        // 4. Message List Pane (x: 220...640, y: 86...900)
        fillRect(CGRect(x: 220, y: 86, width: 420, height: totalHeight - 86), r: 1, g: 1, b: 1)
        fillRect(CGRect(x: 639, y: 86, width: 1, height: totalHeight - 86), r: 0.82, g: 0.84, b: 0.87)
        drawText("Messages", in: CGRect(x: 236, y: 96, width: 200, height: 28), fontName: "Helvetica-Bold", fontSize: 18, color: darkInk, leftPadding: 0)
        fillRect(CGRect(x: 220, y: 132, width: 420, height: 1), r: 0.90, g: 0.91, b: 0.93)

        let messageRows: [(sender: String, subject: String, preview: String, time: String, selected: Bool)] = [
            ("Alex Rivera", "Q4 Launch Checklist", "Updated rollout milestones for Friday.", "10:18 AM", true),
            ("Maya Patel", "Design Review Notes", "Shared updated toolbar spacing specs.", "9:45 AM", false),
            ("Liam Chen", "Benchmark Telemetry", "Apple Silicon latency numbers look solid.", "Yesterday", false),
            ("Sofia Lind", "Weekly Engineering Sync", "Agenda items ready before noon.", "Monday", false),
        ]
        for (idx, row) in messageRows.enumerated() {
            let rowY = CGFloat(140 + idx * 96)
            let rowRect = CGRect(x: 228, y: rowY, width: 404, height: 86)
            if row.selected {
                fillRoundedRect(rowRect, radius: 8, fill: softBlueFill)
            }
            drawText(row.sender, in: CGRect(x: 242, y: rowY + 8, width: 240, height: 22), fontName: "Helvetica-Bold", fontSize: 15, color: darkInk, leftPadding: 0)
            drawText(row.time, in: CGRect(x: 540, y: rowY + 8, width: 84, height: 22), fontName: "Helvetica", fontSize: 12, color: mutedInk, leftPadding: 0)
            drawText(row.subject, in: CGRect(x: 242, y: rowY + 32, width: 376, height: 20), fontName: "Helvetica-Bold", fontSize: 14, color: darkInk, leftPadding: 0)
            drawText(row.preview, in: CGRect(x: 242, y: rowY + 54, width: 376, height: 20), fontName: "Helvetica", fontSize: 13, color: mutedInk, leftPadding: 0)
            fillRect(CGRect(x: 240, y: rowY + 90, width: 380, height: 1), r: 0.92, g: 0.93, b: 0.95)
        }

        // 5. Right Compose / Editor Pane (x: 640...1440, y: 86...900)
        fillRect(CGRect(x: 640, y: 86, width: 800, height: totalHeight - 86), r: 1, g: 1, b: 1)
        drawText("New Message", in: CGRect(x: 672, y: 100, width: 320, height: 32), fontName: "Helvetica-Bold", fontSize: 22, color: darkInk, leftPadding: 0)
        fillRect(CGRect(x: 672, y: 144, width: 728, height: 1), r: 0.88, g: 0.90, b: 0.92)

        drawText("To: alex@example.com", in: CGRect(x: 672, y: 156, width: 700, height: 28), fontName: "Helvetica", fontSize: 16, color: darkInk, leftPadding: 0)
        fillRect(CGRect(x: 672, y: 192, width: 728, height: 1), r: 0.92, g: 0.93, b: 0.95)
        drawText("Subject: Q4 Launch Update", in: CGRect(x: 672, y: 204, width: 700, height: 28), fontName: "Helvetica", fontSize: 16, color: darkInk, leftPadding: 0)
        fillRect(CGRect(x: 672, y: 240, width: 728, height: 1), r: 0.92, g: 0.93, b: 0.95)

        drawText("Hi Alex,", in: CGRect(x: 672, y: 268, width: 720, height: 26), fontName: "Helvetica", fontSize: 16, color: darkInk, leftPadding: 0)
        drawText(
            "Local Apple Silicon vision benchmarks are complete and ready for review.",
            in: CGRect(x: 672, y: 304, width: 720, height: 26),
            fontName: "Helvetica",
            fontSize: 16,
            color: darkInk,
            leftPadding: 0
        )
        drawText(
            "Latency and memory metrics look strong across OCR and local models.",
            in: CGRect(x: 672, y: 336, width: 720, height: 26),
            fontName: "Helvetica",
            fontSize: 16,
            color: darkInk,
            leftPadding: 0
        )

        // Bottom compose action divider
        fillRect(CGRect(x: 640, y: 816, width: 800, height: 1), r: 0.88, g: 0.90, b: 0.92)

        // 6. Ground-Truth Interactive Buttons & Controls
        for button in buttons {
            switch button.style {
            case .primaryBlue:
                fillRoundedRect(button.frame, radius: 8, fill: accentBlue)
                drawText(button.label, in: button.frame, fontName: "Helvetica-Bold", fontSize: 16, color: white, centered: true)

            case .toolbarSecondary:
                fillRoundedRect(button.frame, radius: 8, fill: white, stroke: borderGray, lineWidth: 1.2)
                drawText(button.label, in: button.frame, fontName: "Helvetica-Bold", fontSize: 15, color: darkInk, centered: true)

            case .searchField:
                fillRoundedRect(button.frame, radius: 9, fill: white, stroke: borderGray, lineWidth: 1.2)
                drawText(button.label, in: button.frame, fontName: "Helvetica", fontSize: 15, color: mutedInk, centered: false, leftPadding: 14)

            case .sidebarActive:
                fillRoundedRect(button.frame, radius: 8, fill: softBlueFill)
                drawText(button.label, in: button.frame, fontName: "Helvetica-Bold", fontSize: 16, color: darkInk, centered: false, leftPadding: 14)

            case .sidebarRow:
                drawText(button.label, in: button.frame, fontName: "Helvetica", fontSize: 16, color: darkInk, centered: false, leftPadding: 14)
            }
        }
    }

    /// Converts an RGBA8888 top-down buffer into an IOSurface-backed `420f` bi-planar `CVPixelBuffer`
    /// matching ScreenCaptureKit's native format, plus a contiguous copy of the Y plane.
    private static func make420fPixelBuffer(
        fromRGBA rgba: [UInt8],
        width: Int,
        height: Int
    ) throws -> (BenchmarkPixelBuffer, Data) {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attrs as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let pixelBuffer = created else {
            throw SuperdiveError.invalidOutput("Failed to allocate synthetic 420f CVPixelBuffer (status \(status)).")
        }

        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            throw SuperdiveError.invalidOutput("Synthetic 420f CVPixelBuffer missing luma/chroma planes.")
        }

        let yDest = yRaw.assumingMemoryBound(to: UInt8.self)
        let uvDest = uvRaw.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        var yContiguous = Data(count: width * height)
        let rgbaRowBytes = width * 4

        rgba.withUnsafeBufferPointer { src in
            yContiguous.withUnsafeMutableBytes { yCopyRaw in
                guard let yCopy = yCopyRaw.bindMemory(to: UInt8.self).baseAddress else { return }

                // Plane 0: Full-range BT.601 luma Y
                for row in 0..<height {
                    let srcRow = row * rgbaRowBytes
                    let dstRow = row * yStride
                    let copyRow = row * width
                    for col in 0..<width {
                        let idx = srcRow + col * 4
                        let r = Int(src[idx])
                        let g = Int(src[idx + 1])
                        let b = Int(src[idx + 2])
                        let yVal = UInt8(clamping: (77 * r + 150 * g + 29 * b + 128) >> 8)
                        yDest[dstRow + col] = yVal
                        yCopy[copyRow + col] = yVal
                    }
                }

                // Plane 1: 4:2:0 interleaved CbCr (2×2 box average)
                let uvHeight = height / 2
                let uvWidth = width / 2
                for cy in 0..<uvHeight {
                    let r0 = (cy * 2) * rgbaRowBytes
                    let r1 = (cy * 2 + 1) * rgbaRowBytes
                    let uvRow = cy * uvStride
                    for cx in 0..<uvWidth {
                        let x0 = cx * 8
                        let x1 = x0 + 4
                        let r = (Int(src[r0 + x0]) + Int(src[r0 + x1]) + Int(src[r1 + x0]) + Int(src[r1 + x1]) + 2) >> 2
                        let g = (Int(src[r0 + x0 + 1]) + Int(src[r0 + x1 + 1]) + Int(src[r1 + x0 + 1]) + Int(src[r1 + x1 + 1]) + 2) >> 2
                        let b = (Int(src[r0 + x0 + 2]) + Int(src[r0 + x1 + 2]) + Int(src[r1 + x0 + 2]) + Int(src[r1 + x1 + 2]) + 2) >> 2
                        let cb = ((-43 * r - 85 * g + 128 * b + 128) >> 8) + 128
                        let cr = ((128 * r - 107 * g - 21 * b + 128) >> 8) + 128
                        uvDest[uvRow + cx * 2] = UInt8(clamping: cb)
                        uvDest[uvRow + cx * 2 + 1] = UInt8(clamping: cr)
                    }
                }
            }
        }

        return (BenchmarkPixelBuffer(buffer: pixelBuffer), yContiguous)
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw SuperdiveError.invalidOutput("Failed to create PNG image destination.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SuperdiveError.invalidOutput("Failed to finalize synthetic PNG frame.")
        }
        return output as Data
    }
}

// MARK: - Persistent VideoToolbox Hardware JPEG Encoder (Standalone for CLI Benchmark)

/// Mirrors `SuperdiveMac.HardwareJPEGEncoder`'s persistent VideoToolbox hardware `kCMVideoCodecType_JPEG` session
/// configuration so `superdive benchmark` measures identical Apple Silicon media-engine JPEG performance without
/// needing Screen Recording permission or `internal` access to `SuperdiveMac`.
private final class BenchmarkVideoToolboxJPEGEncoder: Sendable {
    private struct SessionKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let qualityBits: UInt32
    }

    private final class ManagedSession: @unchecked Sendable {
        let session: VTCompressionSession
        init(_ session: VTCompressionSession) { self.session = session }
        func invalidate() { VTCompressionSessionInvalidate(session) }
        deinit { VTCompressionSessionInvalidate(session) }
    }

    private struct CropKey: Hashable, Sendable {
        let width: Int
        let height: Int
    }

    private struct State: Sendable {
        var sessions: [SessionKey: ManagedSession] = [:]
        var cropBuffers: [CropKey: BenchmarkPixelBuffer] = [:]
        var nextPTS: Int64 = 1
    }

    private enum BenchmarkEncoderError: Error, Sendable {
        case encodeFailed(OSStatus)
        case emptyOutput
    }

    private final class ResultBox: Sendable {
        let outcome = Mutex<Result<Data, BenchmarkEncoderError>?>(nil)
    }

    private let state = Mutex<State>(State())
    private let defaultQuality: Float

    init(quality: Float = EyesLimits.defaultQuality) {
        self.defaultQuality = min(max(quality, 0.1), 1.0)
    }

    deinit {
        invalidateAll()
    }

    func warmUp(width: Int, height: Int, quality: Float? = nil) throws {
        let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
        let key = SessionKey(width: width, height: height, qualityBits: q.bitPattern)
        try state.withLock { state in
            _ = try acquireSessionLocked(&state, key: key, quality: q)
        }
    }

    func invalidateAll() {
        let sessions = state.withLock { state -> [ManagedSession] in
            let all = Array(state.sessions.values)
            state.sessions.removeAll(keepingCapacity: false)
            state.cropBuffers.removeAll(keepingCapacity: false)
            return all
        }
        for managed in sessions {
            managed.invalidate()
        }
    }

    func encode(
        _ wrappedBuffer: BenchmarkPixelBuffer,
        targetWidth: Int,
        targetHeight: Int,
        quality: Float? = nil
    ) throws -> Data {
        let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
        let key = SessionKey(width: targetWidth, height: targetHeight, qualityBits: q.bitPattern)
        return try state.withLock { state in
            let managed = try acquireSessionLocked(&state, key: key, quality: q)
            let pts = CMTime(value: state.nextPTS, timescale: 1000)
            state.nextPTS += 1
            return try encodeLocked(session: managed.session, pixelBuffer: wrappedBuffer.buffer, pts: pts)
        }
    }

    func encodeCrop(
        _ wrappedBuffer: BenchmarkPixelBuffer,
        sourcePixelRect: CGRect,
        targetWidth: Int,
        targetHeight: Int,
        quality: Float? = nil
    ) throws -> Data {
        let src = wrappedBuffer.buffer
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)

        let cropX = max(0, min(srcW - 2, Int(sourcePixelRect.minX.rounded()) & ~1))
        let cropY = max(0, min(srcH - 2, Int(sourcePixelRect.minY.rounded()) & ~1))
        let cropW = max(2, min(srcW - cropX, Int(sourcePixelRect.width.rounded()) & ~1))
        let cropH = max(2, min(srcH - cropY, Int(sourcePixelRect.height.rounded()) & ~1))

        let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
        let key = SessionKey(width: targetWidth, height: targetHeight, qualityBits: q.bitPattern)

        return try state.withLock { state in
            let dst = try acquire420fCropBufferLocked(&state, width: cropW, height: cropH)
            try copy420fSubRect(from: src, x: cropX, y: cropY, width: cropW, height: cropH, to: dst)
            let managed = try acquireSessionLocked(&state, key: key, quality: q)
            let pts = CMTime(value: state.nextPTS, timescale: 1000)
            state.nextPTS += 1
            return try encodeLocked(session: managed.session, pixelBuffer: dst, pts: pts)
        }
    }

    private func acquireSessionLocked(
        _ state: inout State,
        key: SessionKey,
        quality: Float
    ) throws -> ManagedSession {
        if let existing = state.sessions[key] {
            return existing
        }
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
        ]
        var rawSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(key.width),
            height: Int32(key.height),
            codecType: kCMVideoCodecType_JPEG,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &rawSession
        )
        guard status == noErr, let session = rawSession else {
            throw SuperdiveError.invalidOutput("VideoToolbox session creation failed (status \(status)).")
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: quality))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let transferProps: [CFString: Any] = [
            kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Normal,
        ]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PixelTransferProperties, value: transferProps as CFDictionary)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let managed = ManagedSession(session)
        state.sessions[key] = managed
        return managed
    }

    private func encodeLocked(
        session: VTCompressionSession,
        pixelBuffer: CVPixelBuffer,
        pts: CMTime
    ) throws -> Data {
        let box = ResultBox()
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr else {
                box.outcome.withLock { $0 = .failure(.encodeFailed(status)) }
                return
            }
            guard let sampleBuffer, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                box.outcome.withLock { $0 = .failure(.emptyOutput) }
                return
            }
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<CChar>?
            let ptrStatus = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )
            if ptrStatus == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 {
                box.outcome.withLock { $0 = .success(Data(bytes: dataPointer, count: totalLength)) }
                return
            }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else {
                box.outcome.withLock { $0 = .failure(.emptyOutput) }
                return
            }
            var copied = Data(count: length)
            let copyStatus = copied.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
            }
            if copyStatus == kCMBlockBufferNoErr {
                box.outcome.withLock { $0 = .success(copied) }
            } else {
                box.outcome.withLock { $0 = .failure(.encodeFailed(copyStatus)) }
            }
        }

        guard encodeStatus == noErr else {
            throw SuperdiveError.invalidOutput("VTCompressionSessionEncodeFrame failed (\(encodeStatus)).")
        }
        let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        guard completeStatus == noErr else {
            throw SuperdiveError.invalidOutput("VTCompressionSessionCompleteFrames failed (\(completeStatus)).")
        }
        guard let result = box.outcome.withLock({ $0 }) else {
            throw SuperdiveError.invalidOutput("VT JPEG encode produced no result.")
        }
        return try result.get()
    }

    private func acquire420fCropBufferLocked(
        _ state: inout State,
        width: Int,
        height: Int
    ) throws -> CVPixelBuffer {
        let key = CropKey(width: width, height: height)
        if let existing = state.cropBuffers[key] {
            return existing.buffer
        }
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attrs as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let buffer = created else {
            throw SuperdiveError.invalidOutput("Failed to create crop CVPixelBuffer (\(status)).")
        }
        state.cropBuffers[key] = BenchmarkPixelBuffer(buffer: buffer)
        return buffer
    }

    private func copy420fSubRect(
        from src: CVPixelBuffer,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        to dst: CVPixelBuffer
    ) throws {
        CVBufferPropagateAttachments(src, dst)
        CVBufferRemoveAttachment(dst, kCVImageBufferCleanApertureKey)

        CVPixelBufferLockBaseAddress(src, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let srcY = CVPixelBufferGetBaseAddressOfPlane(src, 0),
              let dstY = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
              let srcUV = CVPixelBufferGetBaseAddressOfPlane(src, 1),
              let dstUV = CVPixelBufferGetBaseAddressOfPlane(dst, 1) else {
            throw SuperdiveError.invalidOutput("420f crop buffer planes unavailable.")
        }

        let srcYStride = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
        let dstYStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        for row in 0..<height {
            memcpy(dstY.advanced(by: row * dstYStride), srcY.advanced(by: (y + row) * srcYStride + x), width)
        }

        let srcUVStride = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
        let dstUVStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
        let uvHeight = height / 2
        let uvY = y / 2
        for row in 0..<uvHeight {
            memcpy(dstUV.advanced(by: row * dstUVStride), srcUV.advanced(by: (uvY + row) * srcUVStride + x), width)
        }
    }
}

// MARK: - Hardware Info, Concurrency Boxes & Formatting Helpers

private struct HardwareProfile: Sendable {
    let cpuBrand: String
    let machineModel: String
    let processorCount: Int
    let physicalMemoryBytes: UInt64
    let osVersion: String

    var formattedSummary: String {
        let ramGB = Double(physicalMemoryBytes) / Double(1024 * 1024 * 1024)
        let ramText = EvalStats.format(ramGB, decimals: 0)
        return "\(cpuBrand) (\(machineModel)) · \(processorCount) cores · \(ramText) GB RAM · macOS \(osVersion)"
    }

    static func capture() -> HardwareProfile {
        let info = ProcessInfo.processInfo
        return HardwareProfile(
            cpuBrand: sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon",
            machineModel: sysctlString("hw.model") ?? "Mac",
            processorCount: info.processorCount,
            physicalMemoryBytes: info.physicalMemory,
            osVersion: info.operatingSystemVersionString
        )
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let utf8 = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: utf8, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

private final class PeakRSSTracker: Sendable {
    let baselineBytes: UInt64
    private let peak = Mutex<UInt64>(0)

    init(initialBytes: UInt64) {
        self.baselineBytes = initialBytes
        self.peak.withLock { $0 = initialBytes }
    }

    var peakBytes: UInt64 {
        peak.withLock { $0 }
    }

    @discardableResult
    func sample() -> UInt64 {
        let current = PerformanceBenchmark.currentResidentMemoryBytes()
        peak.withLock { value in
            if current > value { value = current }
        }
        return current
    }
}

private final class BenchmarkCounter: Sendable {
    private let value: Mutex<UInt64>

    init(start: UInt64 = 0) {
        self.value = Mutex(start)
    }

    func next() -> UInt64 {
        value.withLock { current in
            let out = current
            current &+= 1
            return out
        }
    }
}

private final class BenchmarkBox<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    init(_ initial: Value) {
        self.storage = Mutex(initial)
    }

    func withLock<R: Sendable>(_ body: (inout Value) -> R) -> R {
        storage.withLock { body(&$0) }
    }
}

private extension BenchmarkCommand {
    @inline(never)
    static func consume<T>(_ value: T) {
        _ = value
    }

    static func bytesToMB(_ bytes: UInt64) -> Double {
        Double(bytes) / (1024.0 * 1024.0)
    }

    static func formatMB(_ bytes: UInt64) -> String {
        EvalStats.format(bytesToMB(bytes), decimals: 1)
    }

    static func formatKB(_ bytes: Int) -> String {
        EvalStats.format(Double(bytes) / 1024.0, decimals: 1)
    }

    static func signedMBDelta(from before: UInt64, to after: UInt64) -> Double {
        (Double(after) - Double(before)) / (1024.0 * 1024.0)
    }

    static func signedMBString(_ deltaMB: Double) -> String {
        let formatted = EvalStats.format(abs(deltaMB), decimals: 1)
        return deltaMB >= 0 ? "+\(formatted)" : "-\(formatted)"
    }

    static func deduplicatedOrdered(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
