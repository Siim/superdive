import CoreGraphics
import Foundation
import Synchronization

/// The Jev System One wire client: one multipart request per `ask`, typed questions in, typed answers out.
public struct JevClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.typesafe.ai")!
    /// Jev accepts images whose sides are all within this range (pixels).
    public static let imageSideRange: ClosedRange<CGFloat> = 280...1568
    public static let maxBodyBytes = 32 * 1024 * 1024
    /// Shortest and longest wait before the one retry after 429 or 529.
    public static let minRetryDelay: Duration = .milliseconds(150)
    public static let maxRetryDelay: Duration = .seconds(1)

    private static let jsonDecoder = Mutex<JSONDecoder?>(nil)
    private static let httpDateFormatter = Mutex<DateFormatter?>(nil)
    private static let lowercaseHex: [UInt8] = Array("0123456789abcdef".utf8)
    private static let uppercaseHex: [UInt8] = Array("0123456789ABCDEF".utf8)

    public let model: String
    public let baseURL: URL
    private let authHeader: String?
    private let systemOneRequestTemplate: URLRequest
    private let cachedModelsRequest: URLRequest?
    private let transport: any HTTPTransport
    private let sleep: @Sendable (Duration) async throws -> Void
    private let jitter: @Sendable () -> Duration

    public init(apiKey: String?, model: String, transport: any HTTPTransport,
                baseURL: URL = JevClient.defaultBaseURL) {
        self.init(apiKey: apiKey, model: model, transport: transport, baseURL: baseURL,
                  sleep: { try await Task.sleep(for: $0) },
                  jitter: { .milliseconds(Int.random(in: 0...50)) })
    }

    /// `sleep` and `jitter` are injectable so tests can observe deterministic retry delays.
    init(apiKey: String?, model: String, transport: any HTTPTransport, baseURL: URL,
         sleep: @escaping @Sendable (Duration) async throws -> Void,
         jitter: @escaping @Sendable () -> Duration = { .zero }) {
        let resolvedAuth: String?
        if let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            resolvedAuth = "Bearer \(trimmed)"
        } else {
            resolvedAuth = nil
        }
        self.authHeader = resolvedAuth
        self.model = model
        self.transport = transport
        self.baseURL = baseURL
        self.sleep = sleep
        self.jitter = jitter

        let systemOneURL = baseURL.appending(path: "v1/systemone")
        let modelsURL = baseURL.appending(path: "v1/models")

        var postTemplate = URLRequest(url: systemOneURL)
        postTemplate.httpMethod = "POST"
        postTemplate.timeoutInterval = 3
        postTemplate.cachePolicy = .reloadIgnoringLocalCacheData
        postTemplate.httpShouldHandleCookies = false
        postTemplate.networkServiceType = .responsiveData
        postTemplate.assumesHTTP3Capable = true
        postTemplate.setValue("application/json", forHTTPHeaderField: "Accept")
        if let resolvedAuth {
            postTemplate.setValue(resolvedAuth, forHTTPHeaderField: "Authorization")
            var getRequest = URLRequest(url: modelsURL)
            getRequest.httpMethod = "GET"
            getRequest.timeoutInterval = 3
            getRequest.cachePolicy = .reloadIgnoringLocalCacheData
            getRequest.httpShouldHandleCookies = false
            getRequest.networkServiceType = .responsiveData
            getRequest.assumesHTTP3Capable = true
            getRequest.setValue(resolvedAuth, forHTTPHeaderField: "Authorization")
            getRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            self.cachedModelsRequest = getRequest
        } else {
            self.cachedModelsRequest = nil
        }
        self.systemOneRequestTemplate = postTemplate
    }

    // MARK: - Ask

    /// Asks `questions` (in order) about `state`. When `image` is set, `state` must contain `.image` where the
    /// image belongs, and questions refer to it by that key (e.g. `screen`).
    public func ask(state: JevValue, image: Frame? = nil, questions: [JevNamedQuestion]) async throws -> JevResponse {
        try Task.checkCancellation()
        let authorization = try requireAuthorization()
        let request = try makeRequest(state: state, image: image, questions: questions, authorization: authorization)
        let clock = ContinuousClock()
        let start = clock.now
        var attempts = 1
        var (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError where error.code == .networkConnectionLost {
            try Task.checkCancellation()
            attempts += 1
            (data, response) = try await send(request)
        } catch {
            throw Self.mapTransportError(error)
        }
        if Self.isRetryable(response.statusCode) {
            try await sleep(Self.retryDelay(response, jitter: jitter()))
            try Task.checkCancellation()
            attempts += 1
            (data, response) = try await send(request)
        }
        guard response.statusCode == 200 else {
            throw SuperdiveError.jev(status: response.statusCode, message: Self.errorMessage(status: response.statusCode, body: data))
        }
        var reply = try Self.decodeResponse(data)
        reply.latency = clock.now - start
        reply.attempts = attempts
        return reply
    }

    /// Opens the connection early with a cheap GET /v1/models. Never throws; returns whether it got a 200.
    @discardableResult
    public func prewarm() async -> Bool {
        guard let request = cachedModelsRequest else { return false }
        guard let (_, response) = try? await send(request) else { return false }
        return response.statusCode == 200
    }

    /// Model aliases this key can use, e.g. ["jev-latest", "jev-preview"].
    public func models() async throws -> [String] {
        guard let request = cachedModelsRequest else { throw SuperdiveError.missingKey("Jev") }
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else {
            throw SuperdiveError.jev(status: response.statusCode, message: Self.errorMessage(status: response.statusCode, body: data))
        }
        struct List: Decodable, Sendable {
            struct Model: Decodable, Sendable { var name: String }
            var models: [Model]
        }
        guard let list = try? Self.decodeJSON(List.self, from: data) else {
            throw SuperdiveError.invalidOutput("Jev model list is not valid JSON")
        }
        return list.models.map(\.name)
    }

    // MARK: - Request building

    func makeRequest(state: JevValue, image: Frame?, questions: [JevNamedQuestion], key: String) throws -> URLRequest {
        try makeRequest(state: state, image: image, questions: questions, authorization: "Bearer \(key)")
    }

    private func makeRequest(state: JevValue, image: Frame?, questions: [JevNamedQuestion], authorization: String) throws -> URLRequest {
        guard !questions.isEmpty else { throw SuperdiveError.invalidOutput("no Jev questions to ask") }
        var hasBox = false
        if questions.count <= 8 {
            for i in questions.indices {
                let item = questions[i]
                guard !item.name.isEmpty else {
                    throw SuperdiveError.invalidOutput("duplicate or empty Jev question name")
                }
                for j in 0..<i where questions[j].name == item.name {
                    throw SuperdiveError.invalidOutput("duplicate or empty Jev question name")
                }
                try Self.validateQuestion(item, hasBox: &hasBox)
            }
        } else {
            var seen = Set<String>(minimumCapacity: questions.count)
            for item in questions {
                guard !item.name.isEmpty, seen.insert(item.name).inserted else {
                    throw SuperdiveError.invalidOutput("duplicate or empty Jev question name")
                }
                try Self.validateQuestion(item, hasBox: &hasBox)
            }
        }
        guard (image != nil) == state.containsImage else {
            throw SuperdiveError.invalidOutput(image == nil ? "Jev state has an image slot but no image"
                                                           : "Jev image is not referenced in the state")
        }

        let imageRef: String?
        if let image {
            try Self.validate(image)
            guard image.image.count < Self.maxBodyBytes else {
                throw SuperdiveError.invalidOutput("Jev request is larger than 32 MiB")
            }
            imageRef = Self.makeLowercaseUUID()
        } else {
            imageRef = nil
        }

        try Task.checkCancellation()
        let boundary = Self.makeBoundary()
        let data = try Self.encodeMultipartBody(
            boundary: boundary,
            model: model,
            state: state,
            questions: questions,
            image: image,
            imageRef: imageRef
        )
        guard data.count <= Self.maxBodyBytes else {
            throw SuperdiveError.invalidOutput("Jev request is larger than 32 MiB")
        }

        var request = systemOneRequestTemplate
        if authorization != authHeader {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        if image != nil || hasBox {
            request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
        }
        request.httpBody = data
        return request
    }

    private static func validateQuestion(_ item: JevNamedQuestion, hasBox: inout Bool) throws {
        switch item.question {
        case .choice(_, let options):
            guard (2...JevQuestion.maxOptions).contains(options.count) else {
                throw SuperdiveError.invalidOutput("Jev choice \(item.name) needs 2 to \(JevQuestion.maxOptions) options")
            }
            if options.count <= 8 {
                for i in options.indices {
                    let label = options[i].label
                    for j in 0..<i where options[j].label == label {
                        throw SuperdiveError.invalidOutput("Jev choice \(item.name) has duplicate options")
                    }
                }
            } else {
                var labels = Set<String>(minimumCapacity: options.count)
                for option in options {
                    guard labels.insert(option.label).inserted else {
                        throw SuperdiveError.invalidOutput("Jev choice \(item.name) has duplicate options")
                    }
                }
            }
        case .box:
            hasBox = true
        case .noul, .score:
            break
        }
    }

    static func validate(_ frame: Frame) throws {
        let size = frame.pixelSize
        guard imageSideRange.contains(size.width), imageSideRange.contains(size.height) else {
            throw SuperdiveError.invalidOutput(
                "frame is \(Int(size.width))×\(Int(size.height)) px; Jev needs each side within 280–1568 px")
        }
        guard !frame.image.isEmpty else { throw SuperdiveError.invalidOutput("frame has no image data") }
    }

    private func requireAuthorization() throws -> String {
        guard let authHeader else { throw SuperdiveError.missingKey("Jev") }
        return authHeader
    }

    // MARK: - Single-pass multipart + JSON encoding

    private static func encodeMultipartBody(
        boundary: String,
        model: String,
        state: JevValue,
        questions: [JevNamedQuestion],
        image: Frame?,
        imageRef: String?
    ) throws -> Data {
        var estimatedBytes = 256 + boundary.utf8.count * (image == nil ? 2 : 3) + model.utf8.count
        estimatedBytes += estimateValueBytes(state)
        estimatedBytes += estimateQuestionsBytes(questions)
        if let image {
            estimatedBytes += image.image.count + 192
        }

        var data = Data()
        data.reserveCapacity(estimatedBytes)

        appendASCII("--", to: &data)
        appendUTF8(boundary, to: &data)
        appendASCII("\r\nContent-Disposition: form-data; name=\"request\"\r\nContent-Type: application/json\r\n\r\n", to: &data)

        appendASCII("{\"model\":", to: &data)
        appendJSONString(model, to: &data)
        appendASCII(",\"state\":", to: &data)
        try appendJSONValue(state, imageRef: imageRef, to: &data)
        appendASCII(",\"questions\":{", to: &data)
        for (index, item) in questions.enumerated() {
            if index > 0 { data.append(0x2C) } // ','
            appendJSONString(item.name, to: &data)
            data.append(0x3A) // ':'
            switch item.question {
            case .noul(let instructions):
                appendASCII("{\"type\":\"noul\",\"instructions\":", to: &data)
                appendJSONString(instructions, to: &data)
                data.append(0x7D) // '}'
            case .choice(let instructions, let options):
                appendASCII("{\"type\":\"choice\",\"instructions\":", to: &data)
                appendJSONString(instructions, to: &data)
                appendASCII(",\"criteria\":{", to: &data)
                for (optIndex, option) in options.enumerated() {
                    if optIndex > 0 { data.append(0x2C) } // ','
                    appendJSONString(option.label, to: &data)
                    data.append(0x3A) // ':'
                    appendJSONString(option.description, to: &data)
                }
                appendASCII("}}", to: &data)
            case .score(let instructions, let levels):
                appendASCII("{\"type\":\"score\",\"instructions\":", to: &data)
                appendJSONString(instructions, to: &data)
                appendASCII(",\"criteria\":[", to: &data)
                for (levelIndex, level) in levels.enumerated() {
                    if levelIndex > 0 { data.append(0x2C) } // ','
                    appendJSONString(level, to: &data)
                }
                appendASCII("]}", to: &data)
            case .box(let instructions):
                appendASCII("{\"type\":\"box\",\"instructions\":", to: &data)
                appendJSONString(instructions, to: &data)
                data.append(0x7D) // '}'
            }
        }
        data.append(0x7D) // '}'
        if let imageRef {
            appendASCII(",\"assets\":{\"", to: &data)
            appendUTF8(imageRef, to: &data)
            appendASCII("\":{\"type\":\"image\",\"part\":\"screen\"}}", to: &data)
        }
        appendASCII("}\r\n", to: &data)

        if let image {
            appendASCII("--", to: &data)
            appendUTF8(boundary, to: &data)
            switch image.format {
            case .jpeg:
                appendASCII("\r\nContent-Disposition: form-data; name=\"screen\"; filename=\"screen.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n", to: &data)
            case .png:
                appendASCII("\r\nContent-Disposition: form-data; name=\"screen\"; filename=\"screen.png\"\r\nContent-Type: image/png\r\n\r\n", to: &data)
            }
            data.append(image.image)
            appendASCII("\r\n", to: &data)
        }

        appendASCII("--", to: &data)
        appendUTF8(boundary, to: &data)
        appendASCII("--\r\n", to: &data)
        return data
    }

    private static func estimateValueBytes(_ value: JevValue) -> Int {
        switch value {
        case .string(let text):
            return text.utf8.count + 4
        case .number:
            return 16
        case .bool, .null:
            return 5
        case .image:
            return 38
        case .array(let items):
            var total = 2 + items.count
            for item in items { total += estimateValueBytes(item) }
            return total
        case .object(let fields):
            var total = 2 + fields.count * 4
            for field in fields {
                total += field.key.utf8.count + estimateValueBytes(field.value)
            }
            return total
        }
    }

    private static func estimateQuestionsBytes(_ questions: [JevNamedQuestion]) -> Int {
        var total = 16
        for item in questions {
            total += item.name.utf8.count + 48
            switch item.question {
            case .noul(let instructions), .box(let instructions):
                total += instructions.utf8.count
            case .choice(let instructions, let options):
                total += instructions.utf8.count + 16
                for option in options {
                    total += option.label.utf8.count + option.description.utf8.count + 6
                }
            case .score(let instructions, let levels):
                total += instructions.utf8.count + 16
                for level in levels {
                    total += level.utf8.count + 3
                }
            }
        }
        return total
    }

    private static func appendJSONValue(_ value: JevValue, imageRef: String?, to data: inout Data) throws {
        switch value {
        case .string(let text):
            appendJSONString(text, to: &data)
        case .number(let number):
            guard number.isFinite else { throw SuperdiveError.invalidOutput("non-finite number in Jev request") }
            if number == number.rounded(), abs(number) < 1e15 {
                appendInt64(Int64(number), to: &data)
            } else {
                appendUTF8(String(number), to: &data)
            }
        case .bool(let flag):
            appendASCII(flag ? "true" : "false", to: &data)
        case .null:
            appendASCII("null", to: &data)
        case .array(let items):
            data.append(0x5B) // '['
            for (index, item) in items.enumerated() {
                if index > 0 { data.append(0x2C) } // ','
                try appendJSONValue(item, imageRef: imageRef, to: &data)
            }
            data.append(0x5D) // ']'
        case .object(let fields):
            data.append(0x7B) // '{'
            for (index, field) in fields.enumerated() {
                if index > 0 { data.append(0x2C) } // ','
                appendJSONString(field.key, to: &data)
                data.append(0x3A) // ':'
                try appendJSONValue(field.value, imageRef: imageRef, to: &data)
            }
            data.append(0x7D) // '}'
        case .image:
            guard let imageRef else { throw SuperdiveError.invalidOutput("Jev state has an image slot but no image") }
            data.append(0x22) // '"'
            appendUTF8(imageRef, to: &data)
            data.append(0x22) // '"'
        }
    }

    @inline(__always)
    private static func appendASCII(_ literal: StaticString, to data: inout Data) {
        literal.withUTF8Buffer { data.append($0) }
    }

    @inline(__always)
    private static func appendUTF8(_ text: String, to data: inout Data) {
        let handled = text.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            if let base = buffer.baseAddress, !buffer.isEmpty {
                data.append(base, count: buffer.count)
            }
            return true
        }
        if handled == nil {
            data.append(contentsOf: text.utf8)
        }
    }

    @inline(__always)
    private static func appendJSONString(_ text: String, to data: inout Data) {
        let handled = text.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            appendJSONStringBytes(buffer, to: &data)
            return true
        }
        if handled == nil {
            var native = text
            native.withUTF8 { buffer in
                appendJSONStringBytes(buffer, to: &data)
            }
        }
    }

    private static func appendJSONStringBytes(_ bytes: UnsafeBufferPointer<UInt8>, to data: inout Data) {
        data.append(0x22) // '"'
        let count = bytes.count
        if let base = bytes.baseAddress, count > 0 {
            var chunkStart = 0
            var i = 0
            while i < count {
                let b = base[i]
                let needsEscape: Bool
                if b >= 0x20 && b != 0x22 && b != 0x5C && b != 0xE2 {
                    needsEscape = false
                } else if b == 0xE2 {
                    needsEscape = (i + 2 < count && base[i + 1] == 0x80 && (base[i + 2] == 0xA8 || base[i + 2] == 0xA9))
                } else {
                    needsEscape = true
                }
                if !needsEscape {
                    i += 1
                    continue
                }
                if i > chunkStart {
                    data.append(base + chunkStart, count: i - chunkStart)
                }
                switch b {
                case 0x22: // '"'
                    appendASCII("\\\"", to: &data)
                    i += 1
                case 0x5C: // '\\'
                    appendASCII("\\\\", to: &data)
                    i += 1
                case 0x0A: // '\n'
                    appendASCII("\\n", to: &data)
                    i += 1
                case 0x0D: // '\r'
                    appendASCII("\\r", to: &data)
                    i += 1
                case 0x09: // '\t'
                    appendASCII("\\t", to: &data)
                    i += 1
                case 0x08: // '\b'
                    appendASCII("\\b", to: &data)
                    i += 1
                case 0x0C: // '\f'
                    appendASCII("\\f", to: &data)
                    i += 1
                case 0xE2: // U+2028 or U+2029
                    appendASCII(base[i + 2] == 0xA8 ? "\\u2028" : "\\u2029", to: &data)
                    i += 3
                default: // other control char < 0x20
                    appendASCII("\\u00", to: &data)
                    data.append(lowercaseHex[Int(b >> 4)])
                    data.append(lowercaseHex[Int(b & 0x0F)])
                    i += 1
                }
                chunkStart = i
            }
            if count > chunkStart {
                data.append(base + chunkStart, count: count - chunkStart)
            }
        }
        data.append(0x22) // '"'
    }

    private static func appendInt64(_ value: Int64, to data: inout Data) {
        if value == 0 {
            data.append(0x30) // '0'
            return
        }
        var magnitude: UInt64
        if value < 0 {
            data.append(0x2D) // '-'
            magnitude = UInt64(bitPattern: 0 &- value)
        } else {
            magnitude = UInt64(value)
        }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { buffer in
            var cursor = 20
            while magnitude > 0 {
                cursor -= 1
                buffer[cursor] = 0x30 &+ UInt8(magnitude % 10)
                magnitude /= 10
            }
            data.append(buffer.baseAddress! + cursor, count: 20 - cursor)
        }
    }

    private static func writeUUIDBytes(_ uuid: uuid_t, into dest: UnsafeMutablePointer<UInt8>, hex: [UInt8]) {
        withUnsafeBytes(of: uuid) { raw in
            var out = 0
            for i in 0..<16 {
                if i == 4 || i == 6 || i == 8 || i == 10 {
                    dest[out] = 0x2D // '-'
                    out += 1
                }
                let b = raw[i]
                dest[out] = hex[Int(b >> 4)]
                dest[out + 1] = hex[Int(b & 0x0F)]
                out += 2
            }
        }
    }

    private static func makeLowercaseUUID() -> String {
        let uuid = UUID().uuid
        return String(unsafeUninitializedCapacity: 36) { buffer in
            writeUUIDBytes(uuid, into: buffer.baseAddress!, hex: lowercaseHex)
            return 36
        }
    }

    private static func makeBoundary() -> String {
        let uuid = UUID().uuid
        return String(unsafeUninitializedCapacity: 46) { buffer in
            let dst = buffer.baseAddress!
            let prefix: StaticString = "superdive-"
            prefix.withUTF8Buffer { src in
                dst.initialize(from: src.baseAddress!, count: 10)
            }
            writeUUIDBytes(uuid, into: dst + 10, hex: uppercaseHex)
            return 46
        }
    }

    // MARK: - Response decoding

    private struct DecodedResponse: Decodable, Sendable {
        private struct WireUsage: Decodable {
            var input_tokens: Int?
            var output_tokens: Int?
        }

        private enum RootKey: String, CodingKey {
            case model, answers, usage
        }

        private struct DynamicKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        private enum AnswerKey: String, CodingKey {
            case type, noul, choice, score, box, confidence, probabilities, legend
        }

        let response: JevResponse

        init(from decoder: any Decoder) throws {
            let root = try decoder.container(keyedBy: RootKey.self)
            let model = try root.decodeIfPresent(String.self, forKey: .model)
            let usageWire = try root.decodeIfPresent(WireUsage.self, forKey: .usage)
            let answersContainer = try root.nestedContainer(keyedBy: DynamicKey.self, forKey: .answers)
            let keys = answersContainer.allKeys
            var answers = [String: JevAnswer](minimumCapacity: keys.count)
            for key in keys {
                let name = key.stringValue
                let item = try answersContainer.nestedContainer(keyedBy: AnswerKey.self, forKey: key)
                let type = try item.decode(String.self, forKey: .type)
                switch type {
                case "noul":
                    guard let value = try item.decodeIfPresent(Double.self, forKey: .noul) else {
                        throw SuperdiveError.invalidOutput("Jev answer \(name) has no noul")
                    }
                    answers[name] = .noul(value)
                case "choice":
                    guard let value = try item.decodeIfPresent(String.self, forKey: .choice) else {
                        throw SuperdiveError.invalidOutput("Jev answer \(name) has no choice")
                    }
                    let confidence = try item.decodeIfPresent(Double.self, forKey: .confidence)
                    let probabilities = try item.decodeIfPresent([String: Double].self, forKey: .probabilities) ?? [:]
                    answers[name] = .choice(value, confidence: confidence, probabilities: probabilities)
                case "score":
                    guard let value = try item.decodeIfPresent(Double.self, forKey: .score) else {
                        throw SuperdiveError.invalidOutput("Jev answer \(name) has no score")
                    }
                    let confidence = try item.decodeIfPresent(Double.self, forKey: .confidence)
                    let legend = try item.decodeIfPresent([String: String].self, forKey: .legend) ?? [:]
                    let probabilities = try item.decodeIfPresent([String: Double].self, forKey: .probabilities) ?? [:]
                    answers[name] = .score(value, confidence: confidence, legend: legend, probabilities: probabilities)
                case "box":
                    guard let box = try item.decodeIfPresent(JevBox.self, forKey: .box) else {
                        throw SuperdiveError.invalidOutput("Jev answer \(name) has no box")
                    }
                    let confidence = try item.decodeIfPresent(Double.self, forKey: .confidence)
                    answers[name] = .box(box, confidence: confidence)
                default:
                    throw SuperdiveError.invalidOutput("Jev answer \(name) has unknown type \(type)")
                }
            }
            let usage = Usage(input: usageWire?.input_tokens ?? 0, output: usageWire?.output_tokens ?? 0)
            self.response = JevResponse(model: model, answers: answers, usage: usage)
        }
    }

    private static func decodeJSON<T: Decodable & Sendable>(_ type: T.Type, from data: Data) throws -> T {
        try jsonDecoder.withLock { cached in
            let decoder: JSONDecoder
            if let existing = cached {
                decoder = existing
            } else {
                let created = JSONDecoder()
                cached = created
                decoder = created
            }
            return try decoder.decode(type, from: data)
        }
    }

    private static func decodeResponse(_ data: Data) throws -> JevResponse {
        do {
            return try decodeJSON(DecodedResponse.self, from: data).response
        } catch let error as SuperdiveError {
            throw error
        } catch {
            throw SuperdiveError.invalidOutput("Jev reply is not valid JSON")
        }
    }

    // MARK: - Transport and errors

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    private static func mapTransportError(_ error: any Error) -> any Error {
        switch error {
        case let error as SuperdiveError: return error
        case is CancellationError: return CancellationError()
        case let error as URLError where error.code == .timedOut: return SuperdiveError.timeout("Jev")
        case let error as URLError where error.code == .cancelled: return CancellationError()
        case let error as URLError: return SuperdiveError.jev(status: 0, message: "network error \(error.code.rawValue)")
        default: return SuperdiveError.jev(status: 0, message: "network error")
        }
    }

    static func isRetryable(_ status: Int) -> Bool {
        status == 429 || status == 502 || status == 503 || status == 504 || status == 529
    }

    /// max(Retry-After, 150 ms) + optional jitter, capped at 1 s. Retry-After may be seconds or an HTTP date.
    static func retryDelay(_ response: HTTPURLResponse, jitter: Duration = .zero) -> Duration {
        var delay = minRetryDelay
        if let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) {
            let seconds: Double?
            if let number = Double(value), number.isFinite {
                seconds = number
            } else {
                seconds = httpDateFormatter.withLock { cached in
                    let formatter: DateFormatter
                    if let existing = cached {
                        formatter = existing
                    } else {
                        let created = DateFormatter()
                        created.locale = Locale(identifier: "en_US_POSIX")
                        created.timeZone = TimeZone(identifier: "GMT")
                        created.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                        cached = created
                        formatter = created
                    }
                    return formatter.date(from: value)?.timeIntervalSinceNow
                }
            }
            if let seconds, seconds > 0 {
                delay = max(delay, .milliseconds(Int((min(seconds, 60) * 1000).rounded(.up))))
            }
        }
        let total = jitter > .zero ? delay + jitter : delay
        return min(total, maxRetryDelay)
    }

    /// A short, user-safe message. Never echoes request input (422 details include it).
    static func errorMessage(status: Int, body: Data) -> String {
        switch status {
        case 401: return "the Jev key was rejected"
        case 403: return "this Jev key can't use that"
        case 413: return "request too large"
        case 415: return "unsupported media type"
        case 429: return "rate limited, try again shortly"
        case 529: return "Jev is overloaded, try again shortly"
        default: break
        }
        if !body.isEmpty,
           let detail = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
           let text = describe(detail["detail"]) {
            return shorten(text)
        }
        switch status {
        case 400: return "bad request"
        case 422: return "invalid request"
        case 500...599: return "server error"
        default: return "unexpected status"
        }
    }

    private static func describe(_ detail: Any?) -> String? {
        switch detail {
        case let text as String:
            return text
        case let object as [String: Any]:
            return (object["message"] as? String) ?? (object["msg"] as? String) ?? (object["error_type"] as? String)
        case let list as [[String: Any]]:
            guard let first = list.first else { return nil }
            let message = (first["msg"] as? String) ?? "invalid"
            var location = ""
            if let loc = first["loc"] as? [Any] {
                for segment in loc {
                    let piece = "\(segment)"
                    guard piece != "body" else { continue }
                    if !location.isEmpty { location.append(".") }
                    location.append(piece)
                }
            }
            let more = list.count > 1 ? " (+\(list.count - 1) more)" : ""
            if !location.isEmpty { return "\(location): \(message)\(more)" }
            return message + more
        default:
            return nil
        }
    }

    private static func shorten(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count <= 160 ? flat : String(flat.prefix(157)) + "..."
    }
}
