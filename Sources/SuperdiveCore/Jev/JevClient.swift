import Foundation

/// The Jev System One wire client: one multipart request per `ask`, typed questions in, typed answers out.
public struct JevClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.typesafe.ai")!
    /// Jev accepts images whose sides are all within this range (pixels).
    public static let imageSideRange: ClosedRange<CGFloat> = 280...1568
    public static let maxBodyBytes = 32 * 1024 * 1024
    /// Shortest and longest wait before the one retry after 429 or 529.
    public static let minRetryDelay: Duration = .milliseconds(150)
    public static let maxRetryDelay: Duration = .seconds(1)

    public let model: String
    public let baseURL: URL
    private let authHeader: String?
    private let systemOneURL: URL
    private let modelsURL: URL
    private let transport: any HTTPTransport
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(apiKey: String?, model: String, transport: any HTTPTransport,
                baseURL: URL = JevClient.defaultBaseURL) {
        self.init(apiKey: apiKey, model: model, transport: transport, baseURL: baseURL,
                  sleep: { try await Task.sleep(for: $0) })
    }

    /// `sleep` is injectable so tests can observe retry delays.
    init(apiKey: String?, model: String, transport: any HTTPTransport, baseURL: URL,
         sleep: @escaping @Sendable (Duration) async throws -> Void) {
        if let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            self.authHeader = "Bearer \(trimmed)"
        } else {
            self.authHeader = nil
        }
        self.model = model
        self.transport = transport
        self.baseURL = baseURL
        self.systemOneURL = baseURL.appending(path: "v1/systemone")
        self.modelsURL = baseURL.appending(path: "v1/models")
        self.sleep = sleep
    }

    // MARK: - Ask

    /// Asks `questions` (in order) about `state`. When `image` is set, `state` must contain `.image` where the
    /// image belongs, and questions refer to it by that key (e.g. `screen`).
    public func ask(state: JevValue, image: Frame? = nil, questions: [JevNamedQuestion]) async throws -> JevResponse {
        let authorization = try requireAuthorization()
        let request = try makeRequest(state: state, image: image, questions: questions, authorization: authorization)
        let clock = ContinuousClock()
        let start = clock.now
        var attempts = 1
        var (data, response) = try await send(request)
        if Self.isRetryable(response.statusCode) {
            try await sleep(Self.retryDelay(response))
            attempts += 1
            (data, response) = try await send(request)
        }
        guard response.statusCode == 200 else {
            throw SuperdiveError.jev(status: response.statusCode, message: Self.errorMessage(status: response.statusCode, body: data))
        }
        var reply = try JevResponse.decode(data)
        reply.latency = clock.now - start
        reply.attempts = attempts
        return reply
    }

    /// Opens the connection early with a cheap GET /v1/models. Never throws; returns whether it got a 200.
    @discardableResult
    public func prewarm() async -> Bool {
        guard let authorization = authHeader else { return false }
        guard let (_, response) = try? await send(modelsRequest(authorization: authorization)) else { return false }
        return response.statusCode == 200
    }

    /// Model aliases this key can use, e.g. ["jev-latest", "jev-preview"].
    public func models() async throws -> [String] {
        let (data, response) = try await send(modelsRequest(authorization: try requireAuthorization()))
        guard response.statusCode == 200 else {
            throw SuperdiveError.jev(status: response.statusCode, message: Self.errorMessage(status: response.statusCode, body: data))
        }
        struct List: Decodable {
            struct Model: Decodable { var name: String }
            var models: [Model]
        }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else {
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
        var seen = Set<String>(minimumCapacity: questions.count)
        var hasBox = false
        for item in questions {
            guard !item.name.isEmpty, seen.insert(item.name).inserted else {
                throw SuperdiveError.invalidOutput("duplicate or empty Jev question name")
            }
            switch item.question {
            case .choice(_, let options):
                guard (2...JevQuestion.maxOptions).contains(options.count) else {
                    throw SuperdiveError.invalidOutput("Jev choice \(item.name) needs 2 to \(JevQuestion.maxOptions) options")
                }
                var labels = Set<String>(minimumCapacity: options.count)
                for option in options {
                    guard labels.insert(option.label).inserted else {
                        throw SuperdiveError.invalidOutput("Jev choice \(item.name) has duplicate options")
                    }
                }
            case .box:
                hasBox = true
            case .noul, .score:
                break
            }
        }
        guard (image != nil) == state.containsImage else {
            throw SuperdiveError.invalidOutput(image == nil ? "Jev state has an image slot but no image"
                                                           : "Jev image is not referenced in the state")
        }

        let boundary = "superdive-" + UUID().uuidString
        let imageRef = image.map { _ in UUID().uuidString.lowercased() }
        var body: [JevField] = [
            JevField("model", .string(model)),
            JevField("state", state),
            JevField("questions", .object(questions.map { JevField($0.name, $0.question.json) })),
        ]
        var form = MultipartForm(boundary: boundary)
        if let image, let imageRef {
            try Self.validate(image)
            guard image.image.count < Self.maxBodyBytes else {
                throw SuperdiveError.invalidOutput("Jev request is larger than 32 MiB")
            }
            body.append(JevField("assets", [imageRef: ["type": "image", "part": "screen"]]))
            form.json = try JevValue.object(body).encoded(imageRef: imageRef)
            form.files = [MultipartForm.File(name: "screen", filename: "screen.\(image.format.rawValue)",
                                             contentType: image.format.mimeType, data: image.image)]
        } else {
            form.json = try JevValue.object(body).encoded(imageRef: nil)
        }
        let data = form.encoded()
        guard data.count <= Self.maxBodyBytes else {
            throw SuperdiveError.invalidOutput("Jev request is larger than 32 MiB")
        }

        var request = URLRequest(url: systemOneURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.networkServiceType = .responsiveData
        request.assumesHTTP3Capable = true
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        if image != nil || hasBox {
            request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
        }
        request.httpBody = data
        return request
    }

    static func validate(_ frame: Frame) throws {
        let size = frame.pixelSize
        guard imageSideRange.contains(size.width), imageSideRange.contains(size.height) else {
            throw SuperdiveError.invalidOutput(
                "frame is \(Int(size.width))×\(Int(size.height)) px; Jev needs each side within 280–1568 px")
        }
        guard !frame.image.isEmpty else { throw SuperdiveError.invalidOutput("frame has no image data") }
    }

    private func modelsRequest(authorization: String) -> URLRequest {
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.networkServiceType = .responsiveData
        request.assumesHTTP3Capable = true
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func requireAuthorization() throws -> String {
        guard let authHeader else { throw SuperdiveError.missingKey("Jev") }
        return authHeader
    }

    // MARK: - Transport and errors

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as SuperdiveError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw SuperdiveError.timeout("Jev")
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw SuperdiveError.jev(status: 0, message: "network error \(error.code.rawValue)")
        } catch {
            throw SuperdiveError.jev(status: 0, message: "network error")
        }
    }

    static func isRetryable(_ status: Int) -> Bool { status == 429 || status == 529 }

    /// max(Retry-After, 150 ms), capped at 1 s. Retry-After may be seconds or an HTTP date.
    static func retryDelay(_ response: HTTPURLResponse) -> Duration {
        var delay = minRetryDelay
        if let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) {
            var seconds: Double?
            if let number = Double(value), number.isFinite {
                seconds = number
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "GMT")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                seconds = formatter.date(from: value).map { $0.timeIntervalSinceNow }
            }
            if let seconds, seconds > 0 {
                delay = max(delay, .milliseconds(Int((min(seconds, 60) * 1000).rounded(.up))))
            }
        }
        return min(delay, maxRetryDelay)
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
        if let detail = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let text = describe(detail["detail"]) {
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
            let location = (first["loc"] as? [Any])?.map { "\($0)" }.filter { $0 != "body" }.joined(separator: ".")
            let more = list.count > 1 ? " (+\(list.count - 1) more)" : ""
            if let location, !location.isEmpty { return "\(location): \(message)\(more)" }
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

/// multipart/form-data with the JSON `request` part first, then file parts.
struct MultipartForm {
    struct File {
        var name: String
        var filename: String
        var contentType: String
        var data: Data
    }

    var boundary: String
    var json = ""
    var files: [File] = []

    func encoded() -> Data {
        let boundaryCount = boundary.utf8.count
        var estimatedBytes = boundaryCount * (files.count + 2) + json.utf8.count + 128
        for file in files {
            estimatedBytes += file.name.utf8.count + file.filename.utf8.count
                + file.contentType.utf8.count + file.data.count + 96
        }
        var data = Data()
        data.reserveCapacity(estimatedBytes)
        func append(_ text: String) { data.append(contentsOf: text.utf8) }
        append("--")
        append(boundary)
        append("\r\nContent-Disposition: form-data; name=\"request\"\r\nContent-Type: application/json\r\n\r\n")
        append(json)
        append("\r\n")
        for file in files {
            append("--")
            append(boundary)
            append("\r\nContent-Disposition: form-data; name=\"")
            append(file.name)
            append("\"; filename=\"")
            append(file.filename)
            append("\"\r\nContent-Type: ")
            append(file.contentType)
            append("\r\n\r\n")
            data.append(file.data)
            append("\r\n")
        }
        append("--")
        append(boundary)
        append("--\r\n")
        return data
    }
}
