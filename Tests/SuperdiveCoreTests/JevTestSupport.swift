import CoreGraphics
import Foundation
import Synchronization
@testable import SuperdiveCore

/// Replays canned responses in order and records every request.
final class FakeTransport: HTTPTransport {
    struct Reply: Sendable {
        var status: Int
        var body: String
        var headers: [String: String] = [:]
    }

    private let state: Mutex<(replies: [Reply], requests: [URLRequest])>

    init(_ replies: [Reply]) {
        state = Mutex((replies, []))
    }

    convenience init(status: Int = 200, body: String, headers: [String: String] = [:]) {
        self.init([Reply(status: status, body: body, headers: headers)])
    }

    var requests: [URLRequest] { state.withLock { $0.requests } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply: Reply = try state.withLock { state in
            state.requests.append(request)
            guard !state.replies.isEmpty else { throw URLError(.badServerResponse) }
            return state.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/2",
                                       headerFields: reply.headers)!
        return (Data(reply.body.utf8), response)
    }
}

/// Records requested sleeps instead of sleeping.
final class SleepRecorder: Sendable {
    private let delays = Mutex<[Duration]>([])
    var recorded: [Duration] { delays.withLock { $0 } }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in delays.withLock { $0.append(duration) } }
    }
}

struct MultipartPart: Equatable {
    var headers: [String: String]
    var body: Data

    var name: String? { dispositionValue("name") }
    var filename: String? { dispositionValue("filename") }
    var text: String { String(decoding: body, as: UTF8.self) }

    private func dispositionValue(_ key: String) -> String? {
        guard let disposition = headers["content-disposition"] else { return nil }
        for piece in disposition.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if piece.hasPrefix("\(key)=\"") { return String(piece.dropFirst(key.count + 2).dropLast()) }
        }
        return nil
    }
}

/// Splits a multipart/form-data body. Fails the parse (returns nil) on any framing error.
func parseMultipart(_ request: URLRequest) -> [MultipartPart]? {
    guard let contentType = request.value(forHTTPHeaderField: "Content-Type"),
          let range = contentType.range(of: "boundary="), let body = request.httpBody else { return nil }
    let boundary = String(contentType[range.upperBound...])
    let delimiter = Data("--\(boundary)".utf8)
    let crlf = Data("\r\n".utf8)
    var parts: [MultipartPart] = []
    guard var cursor = body.range(of: delimiter)?.upperBound, body.range(of: delimiter)?.lowerBound == body.startIndex
    else { return nil }
    while true {
        if body[cursor...].starts(with: Data("--".utf8)) {
            return body[(cursor + 2)...] == crlf ? parts : nil
        }
        guard body[cursor...].starts(with: crlf) else { return nil }
        cursor += 2
        guard let headerEnd = body.range(of: Data("\r\n\r\n".utf8), in: cursor..<body.endIndex) else { return nil }
        var headers: [String: String] = [:]
        for line in String(decoding: body[cursor..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let next = body.range(of: crlf + delimiter, in: headerEnd.upperBound..<body.endIndex) else { return nil }
        parts.append(MultipartPart(headers: headers, body: Data(body[headerEnd.upperBound..<next.lowerBound])))
        cursor = next.upperBound
    }
}

func makeFrame(width: CGFloat = 1024, height: CGFloat = 640, sequence: UInt64 = 7, format: ImageFormat = .jpeg) -> Frame {
    Frame(sequence: sequence, capturedAt: ContinuousClock.now, image: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x01, 0xFF, 0xD9]),
          format: format, pixelSize: CGSize(width: width, height: height),
          displayFrame: CGRect(x: 0, y: 0, width: 1512, height: 945))
}

func makeClient(_ transport: FakeTransport, key: String? = "test-key", recorder: SleepRecorder = SleepRecorder()) -> JevClient {
    JevClient(apiKey: key, model: "jev-1.14.0", transport: transport, baseURL: JevClient.defaultBaseURL,
              sleep: recorder.sleep)
}

/// The JSON of the `request` part.
func requestJSON(_ request: URLRequest) -> String? {
    parseMultipart(request)?.first(where: { $0.name == "request" })?.text
}

/// The single asset reference in a request JSON.
func assetRef(_ json: String) throws -> String? {
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    return (object?["assets"] as? [String: Any])?.keys.first
}
