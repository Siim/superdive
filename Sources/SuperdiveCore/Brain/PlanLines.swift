import CoreGraphics
import Foundation
import Synchronization

/// The streamed plan format: one compact Step JSON object per line, then `{"end":true,"reply":…,"more":…}`.
enum PlanLine: Equatable, Sendable {
    case step(Step)
    case end(reply: String?, more: Bool)
    /// A whole `{"reply":…,"steps":[…],"more":…}` object on one line (the one-shot format), accepted as a fallback.
    case plan(Plan)
    /// Blank lines, code fences and prose. Prose can't become an action, and the turn still needs its end line.
    case skip

    private static let decoder = Mutex(JSONDecoder())

    private struct EndLineProbe: Decodable, Sendable {
        let end: Bool?
        let reply: String?
        let more: Bool?
    }

    /// Parses and validates one line. `index` is the step's position in the turn, for messages and the step cap.
    /// `kind` names the harness in messages. `imageSize` is the pixel size of the screenshot the turn sent, nil when it
    /// sent none: `at` and `path` become fractions of it. Every failure is `SuperdiveError.invalidOutput`.
    static func parse(_ raw: String, index: Int, maxSteps: Int, kind: HarnessKind = .claudeCode,
                      imageSize: CGSize? = nil) throws -> PlanLine {
        guard let data = trimmedJSONObjectData(from: raw) else { return .skip }
        let markers = scanMarkers(in: data)

        if !markers.hasUnicodeEscape {
            // Fast path 1: direct end-line decode without JSONSerialization / NSDictionary.
            if markers.hasEnd,
               let probe = try? decoder.withLock({ try $0.decode(EndLineProbe.self, from: data) }),
               probe.end == true {
                let reply = probe.reply?.trimmingCharacters(in: .whitespacesAndNewlines)
                return .end(reply: reply?.isEmpty == false ? reply : nil, more: probe.more ?? false)
            }

            // Fast path 2: direct Step decode without JSONSerialization -> [String: Any] -> JSONSerialization.data.
            if !markers.hasEnd, !markers.hasAlias, index < maxSteps,
               var step = try? decoder.withLock({ try $0.decode(Step.self, from: data) }) {
                do { step = try step.inFractions(of: imageSize) } catch let error as PlanError {
                    throw SuperdiveError.invalidOutput(PlanDecoding.describe(error.atStep(index)))
                }
                return .step(try StepValidation.validated(step, index: index))
            }
        }

        // Fallback path: malformed JSON, whole-plan lines, "key"/"points" slips, maxSteps overflow, or error reporting.
        guard let rawObject = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              var object = rawObject as? [String: Any] else {
            throw SuperdiveError.invalidOutput("\(kind.label) wrote a line that isn't a step.")
        }
        if object["end"] as? Bool == true {
            let reply = (object["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard object["more"] == nil || object["more"] is NSNull || object["more"] as? Bool != nil,
                  object["reply"] == nil || object["reply"] is NSNull || object["reply"] is String else {
                throw SuperdiveError.invalidOutput("\(kind.label) wrote an end line Superdive can't read.")
            }
            return .end(reply: reply?.isEmpty == false ? reply : nil, more: object["more"] as? Bool ?? false)
        }
        if object["kind"] == nil, object["steps"] is [Any] {
            return .plan(try PlanDecoding.plan(from: data, kind: kind, maxSteps: maxSteps, imageSize: imageSize))
        }
        guard index < maxSteps else { throw SuperdiveError.invalidOutput(PlanDecoding.describe(.tooManySteps(index + 1))) }
        // Common slips: "key" for "keys", "points" for "path".
        var mutated = false
        if object["keys"] == nil, let key = object["key"] {
            object["keys"] = key
            mutated = true
        }
        if object["key"] != nil {
            object["key"] = nil
            mutated = true
        }
        if object["path"] == nil, let points = object["points"] {
            object["path"] = points
            mutated = true
        }
        if object["points"] != nil {
            object["points"] = nil
            mutated = true
        }
        var step: Step
        do {
            let stepData = mutated ? try JSONSerialization.data(withJSONObject: object) : data
            step = try decoder.withLock { try $0.decode(Step.self, from: stepData) }
        } catch {
            throw SuperdiveError.invalidOutput("step \(index + 1) of the plan isn't a step Superdive can read")
        }
        do { step = try step.inFractions(of: imageSize) } catch let error as PlanError {
            throw SuperdiveError.invalidOutput(PlanDecoding.describe(error.atStep(index)))
        }
        return .step(try StepValidation.validated(step, index: index))
    }

    /// Trims leading/trailing whitespace on raw UTF-8 bytes and returns the UTF-8 payload only if it starts with `{`.
    private static func trimmedJSONObjectData(from raw: String) -> Data? {
        enum TrimResult {
            case skip
            case data(Data)
            case needsUnicodeTrim
        }
        var copy = raw
        let result: TrimResult = copy.withUTF8 { buf in
            var start = 0
            var end = buf.count
            while start < end {
                let b = buf[start]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    start &+= 1
                } else if b >= 0x80 {
                    return .needsUnicodeTrim
                } else {
                    break
                }
            }
            guard start < end, buf[start] == 0x7B else { // '{'
                return .skip
            }
            while end > start {
                let b = buf[end &- 1]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    end &-= 1
                } else if b >= 0x80 {
                    return .needsUnicodeTrim
                } else {
                    break
                }
            }
            guard let base = buf.baseAddress else { return .skip }
            return .data(Data(bytes: base.advanced(by: start), count: end &- start))
        }
        switch result {
        case .skip:
            return nil
        case .data(let data):
            return data
        case .needsUnicodeTrim:
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") else { return nil }
            return Data(trimmed.utf8)
        }
    }

    /// Single-pass UTF-8 byte scan detecting `"end"`, `"key"`, `"points"`, or `\u` escapes in a JSON line.
    private static func scanMarkers(in data: Data) -> (hasEnd: Bool, hasAlias: Bool, hasUnicodeEscape: Bool) {
        data.withUnsafeBytes { rawBuf in
            let buf = rawBuf.bindMemory(to: UInt8.self)
            let count = buf.count
            var hasEnd = false
            var hasAlias = false
            var hasUnicodeEscape = false
            var i = 0
            while i < count {
                let b = buf[i]
                if b == 0x22 { // '"'
                    if !hasEnd, count &- i >= 5,
                       buf[i &+ 1] == 0x65, buf[i &+ 2] == 0x6E, buf[i &+ 3] == 0x64, buf[i &+ 4] == 0x22 { // "end"
                        hasEnd = true
                    } else if !hasAlias, count &- i >= 5,
                              buf[i &+ 1] == 0x6B, buf[i &+ 2] == 0x65, buf[i &+ 3] == 0x79, buf[i &+ 4] == 0x22 { // "key"
                        hasAlias = true
                    } else if !hasAlias, count &- i >= 8,
                              buf[i &+ 1] == 0x70, buf[i &+ 2] == 0x6F, buf[i &+ 3] == 0x69,
                              buf[i &+ 4] == 0x6E, buf[i &+ 5] == 0x74, buf[i &+ 6] == 0x73,
                              buf[i &+ 7] == 0x22 { // "points"
                        hasAlias = true
                    }
                } else if b == 0x5C, !hasUnicodeEscape, i &+ 1 < count, buf[i &+ 1] == 0x75 { // \u
                    hasUnicodeEscape = true
                }
                i &+= 1
            }
            return (hasEnd, hasAlias, hasUnicodeEscape)
        }
    }
}

/// The same rules as `Plan.validated`, one step at a time, plus the `unless` branches.
enum StepValidation {
    static let maxContingencies = 2
    static let maxContingencySteps = 3

    static func validated(_ step: Step, index: Int) throws -> Step {
        var result: Step
        do { result = try Plan(steps: [step]).validated(maxSteps: 1).steps[0] } catch let error as PlanError {
            throw SuperdiveError.invalidOutput(PlanDecoding.describe(error.atStep(index)))
        }
        if !step.unless.isEmpty {
            result.unless = try contingencies(step.unless, step: index)
        }
        return result
    }

    /// Checks every step's branches after `Plan.validated`, which leaves them alone.
    static func validated(_ plan: Plan) throws -> Plan {
        var plan = plan
        for index in plan.steps.indices where !plan.steps[index].unless.isEmpty {
            plan.steps[index].unless = try contingencies(plan.steps[index].unless, step: index)
        }
        return plan
    }

    static func contingencies(_ branches: [Contingency], step index: Int) throws -> [Contingency] {
        func bad(_ why: String) -> SuperdiveError { .invalidOutput("step \(index + 1) of the plan has \(why)") }
        guard branches.count <= maxContingencies else { throw bad("more than \(maxContingencies) unless branches") }
        return try branches.map { branch in
            let when = branch.when.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !when.isEmpty else { throw bad("an unless branch with no condition") }
            guard (1...maxContingencySteps).contains(branch.steps.count) else {
                throw bad("an unless branch with \(branch.steps.count) steps")
            }
            guard branch.steps.allSatisfy(\.unless.isEmpty) else { throw bad("nested unless branches") }
            let steps: [Step]
            do { steps = try Plan(steps: branch.steps).validated(maxSteps: maxContingencySteps).steps } catch {
                throw bad("an unless branch with an incomplete step")
            }
            return Contingency(when: when, steps: steps)
        }
    }
}

extension PlanError {
    /// The same error for a step at `index` instead of 0.
    func atStep(_ index: Int) -> PlanError {
        switch self {
        case .tooManySteps: self
        case .missingField(_, let field): .missingField(step: index, field: field)
        case .badKeys(_, let keys): .badKeys(step: index, keys: keys)
        case .badCoordinates(_, let field): .badCoordinates(step: index, field: field)
        case .noScreenshot: .noScreenshot(step: index)
        case .badStyle(_, let style): .badStyle(step: index, style: style)
        case .badMacCommand(_, let text): .badMacCommand(step: index, text: text)
        case .tooManyTargets(_, let count): .tooManyTargets(step: index, count: count)
        }
    }
}

/// Joins text deltas into lines. A delta may end anywhere: mid-line, mid-character (a surrogate pair split across
/// two deltas reaches here as two sentinels, see `HarnessJSON.objectAllowingLoneSurrogates`), or between a CR and LF.
struct PlanLineAssembler: Sendable {
    private var buffer: [UInt8] = []
    private var readCursor = 0
    private var scanCursor = 0

    init() {}

    /// Appends a delta and returns the lines it completed, without their line breaks.
    mutating func append(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var copy = text
        copy.withUTF8 { bytes in
            buffer.append(contentsOf: bytes)
        }
        var lines: [String] = []
        var i = scanCursor
        let count = buffer.count
        while i < count {
            let byte = buffer[i]
            if byte == 0x0A || byte == 0x0D { // '\n' or '\r'
                lines.append(Self.decodeAndRepair(buffer[readCursor..<i]))
                if byte == 0x0D, i &+ 1 < count, buffer[i &+ 1] == 0x0A {
                    i &+= 2
                } else {
                    i &+= 1
                }
                readCursor = i
            } else {
                i &+= 1
            }
        }
        scanCursor = i
        if readCursor == count {
            buffer.removeAll(keepingCapacity: true)
            readCursor = 0
            scanCursor = 0
        } else if readCursor >= 4096 && readCursor &* 2 >= count {
            buffer.removeFirst(readCursor)
            scanCursor &-= readCursor
            readCursor = 0
        }
        return lines
    }

    /// LF and CR only: U+2028, U+2029 and U+0085 may sit unescaped inside a JSON string.
    static func isLineBreak(_ character: Character) -> Bool {
        character == "\n" || character == "\r" || character == "\r\n"
    }

    /// Ends the current line (a text block or the message ended). Nil when nothing is pending.
    mutating func flush() -> String? {
        guard readCursor < buffer.count else {
            if !buffer.isEmpty {
                buffer.removeAll(keepingCapacity: true)
                readCursor = 0
                scanCursor = 0
            }
            return nil
        }
        let line = Self.decodeAndRepair(buffer[readCursor..<buffer.count])
        buffer.removeAll(keepingCapacity: true)
        readCursor = 0
        scanCursor = 0
        return line
    }

    /// Replaces each surrogate sentinel pair with its character, and a lone sentinel with U+FFFD.
    static func repairingSurrogates(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { buf in
            repairingSurrogatesUTF8(buf)
        } ?? text
    }

    private static func decodeAndRepair(_ slice: ArraySlice<UInt8>) -> String {
        guard !slice.isEmpty else { return "" }
        return slice.withUnsafeBufferPointer { buf in
            repairingSurrogatesUTF8(buf) ?? String(decoding: buf, as: UTF8.self)
        }
    }

    /// Fast UTF-8 byte scan for U+FDD0 (`EF B7 90`) sentinels; returns nil when none are present.
    private static func repairingSurrogatesUTF8(_ buf: UnsafeBufferPointer<UInt8>) -> String? {
        let count = buf.count
        guard count >= 7 else { return nil }
        var firstSentinel = -1
        var i = 0
        let scanLimit = count &- 6
        while i < scanLimit {
            if buf[i] == 0xEF, buf[i &+ 1] == 0xB7, buf[i &+ 2] == 0x90 {
                firstSentinel = i
                break
            }
            i &+= 1
        }
        guard firstSentinel >= 0 else { return nil }

        @inline(__always)
        func surrogate(at index: Int) -> UInt32? {
            guard index &+ 6 < count,
                  buf[index] == 0xEF, buf[index &+ 1] == 0xB7, buf[index &+ 2] == 0x90,
                  let value = parseHex4(buf, at: index &+ 3),
                  (0xD800...0xDFFF).contains(value) else { return nil }
            return value
        }

        var output: [UInt8] = []
        output.reserveCapacity(count)
        if firstSentinel > 0 {
            output.append(contentsOf: buf[0..<firstSentinel])
        }
        var index = firstSentinel
        while index < count {
            guard let high = surrogate(at: index) else {
                output.append(buf[index])
                index &+= 1
                continue
            }
            if high < 0xDC00, let low = surrogate(at: index &+ 7), low >= 0xDC00 {
                let cp = 0x10000 &+ ((high &- 0xD800) << 10) &+ (low &- 0xDC00)
                output.append(UInt8(0xF0 | ((cp >> 18) & 0x07)))
                output.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
                output.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
                output.append(UInt8(0x80 | (cp & 0x3F)))
                index &+= 14
            } else {
                // U+FFFD in UTF-8: EF BF BD
                output.append(0xEF)
                output.append(0xBF)
                output.append(0xBD)
                index &+= 7
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}

extension HarnessJSON {
    /// A noncharacter (reserved for internal use) that stands in for a lone surrogate escape, followed by its hex.
    static let surrogateSentinel = Unicode.Scalar(0xFDD0 as UInt32)!

    private static let sentinelEscapeBytes: [UInt8] = Array("\\uFDD0".utf8)
    private static let upperHexBytes: [UInt8] = Array("0123456789ABCDEF".utf8)

    /// Like `object`, but a JSON string holding half a surrogate pair (`"\ud83d"`, the rest in the next delta)
    /// still parses: each lone `\uD800`–`\uDFFF` escape becomes the sentinel plus its four hex digits.
    static func objectAllowingLoneSurrogates(_ line: String) -> [String: Any]? {
        if let object = object(line) { return object }
        var copy = line
        let rewrittenData: Data? = copy.withUTF8 { bytes in
            let count = bytes.count
            var hasUnicodeEscape = false
            var scan = 0
            while scan &+ 1 < count {
                if bytes[scan] == 0x5C, bytes[scan &+ 1] == 0x75 { // \u
                    hasUnicodeEscape = true
                    break
                }
                scan &+= 1
            }
            guard hasUnicodeEscape else { return nil }

            var output: [UInt8] = []
            output.reserveCapacity(count + 16)
            var index = 0
            while index < count {
                guard bytes[index] == 0x5C, index &+ 1 < count else {
                    output.append(bytes[index])
                    index &+= 1
                    continue
                }
                guard bytes[index &+ 1] == 0x75, let value = parseHex4(bytes, at: index &+ 2) else {
                    output.append(bytes[index])
                    output.append(bytes[index &+ 1]) // any other escape, including an escaped backslash
                    index &+= 2
                    continue
                }
                if (0xD800...0xDBFF).contains(value),
                   index &+ 11 < count,
                   bytes[index &+ 6] == 0x5C,
                   bytes[index &+ 7] == 0x75,
                   let low = parseHex4(bytes, at: index &+ 8),
                   (0xDC00...0xDFFF).contains(low) {
                    output.append(contentsOf: bytes[index...(index &+ 11)])
                    index &+= 12
                } else if (0xD800...0xDFFF).contains(value) {
                    output.append(contentsOf: sentinelEscapeBytes)
                    output.append(upperHexBytes[Int((value >> 12) & 0xF)])
                    output.append(upperHexBytes[Int((value >> 8) & 0xF)])
                    output.append(upperHexBytes[Int((value >> 4) & 0xF)])
                    output.append(upperHexBytes[Int(value & 0xF)])
                    index &+= 6
                } else {
                    output.append(contentsOf: bytes[index...(index &+ 5)])
                    index &+= 6
                }
            }
            return Data(output)
        }
        guard let data = rewrittenData,
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return value as? [String: Any]
    }
}

@inline(__always)
private func hexDigit(_ byte: UInt8) -> UInt32? {
    switch byte {
    case 0x30...0x39: UInt32(byte &- 0x30)
    case 0x41...0x46: UInt32(byte &- 0x41 &+ 10)
    case 0x61...0x66: UInt32(byte &- 0x61 &+ 10)
    default: nil
    }
}

@inline(__always)
private func parseHex4(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> UInt32? {
    guard start &+ 3 < buf.count,
          let d0 = hexDigit(buf[start]),
          let d1 = hexDigit(buf[start &+ 1]),
          let d2 = hexDigit(buf[start &+ 2]),
          let d3 = hexDigit(buf[start &+ 3]) else { return nil }
    return (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
}
