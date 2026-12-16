import Foundation
import SuperdiveCore

/// One realtime transcription session.
public protocol SpeechSession: Sendable {
    /// Every event, in order. Finishes when the session ends for any reason.
    var events: AsyncStream<TranscriptEvent> { get }
    /// Opens the session and returns once it accepts audio. Throws `SuperdiveError` (bad key, quota, no network).
    func connect() async throws
    /// Sends 16 kHz mono Int16 PCM. Dropped when the session is not open.
    func send(pcm: Data) async
    /// Sends 16 kHz mono Int16 PCM and returns the number of bytes actually transmitted (0 when dropped or failed).
    func transmit(pcm: Data) async -> Int
    /// Commits the current segment now.
    func commit() async
    /// Ends the session and finishes `events`.
    func close() async
}

extension SpeechSession {
    public func transmit(pcm: Data) async -> Int {
        guard !pcm.isEmpty else { return 0 }
        await send(pcm: pcm)
        return pcm.count
    }
}

/// ElevenLabs Scribe realtime over `URLSessionWebSocketTask`, authenticated with the `xi-api-key` header.
/// Reconnects once after a transient failure (audio sent meanwhile is lost). Never logs audio, text or the key.
public actor ScribeSession: SpeechSession {
    private enum Phase { case idle, opening, open, closed }

    public nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private let request: URLRequest
    private let urlSession: URLSession
    private let startTimeout: Duration
    private var reconnectsLeft: Int
    private var phase = Phase.idle
    private var task: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    /// The last error message the server sent, so a close after it is not taken for a network drop.
    private var serverError: ScribeErrorKind?

    static let sharedURLSession = URLSession(configuration: .ephemeral)

    public init(config: ScribeConfig, apiKey: String, urlSession: URLSession? = nil, reconnects: Int = 1,
                startTimeout: Duration = .seconds(10)) {
        var request = URLRequest(url: ScribeCodec.url(for: config))
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        self.request = request
        self.urlSession = urlSession ?? Self.sharedURLSession
        self.reconnectsLeft = reconnects
        self.startTimeout = startTimeout
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self, bufferingPolicy: .unbounded)
    }

    public func connect() async throws {
        guard phase == .idle else { return }
        phase = .opening
        do {
            try await open()
        } catch {
            finish()
            throw error
        }
        guard phase == .opening else { return } // closed while connecting
        phase = .open
        receiver = Task { await self.receiveLoop() }
    }

    public func send(pcm: Data) async {
        _ = await transmit(pcm: pcm)
    }

    public func transmit(pcm: Data) async -> Int {
        guard phase == .open, let task, !pcm.isEmpty else { return 0 }
        do {
            try await task.send(.string(ScribeCodec.audioChunk(pcm)))
            return pcm.count
        } catch {
            return 0
        }
    }

    public func commit() async {
        guard phase == .open, let task else { return }
        try? await task.send(.string(ScribeCodec.commitChunk()))
    }

    /// Replaces the keyterms of the running session.
    public func updateKeyterms(_ terms: [String]) async {
        guard phase == .open, let task else { return }
        try? await task.send(.string(ScribeCodec.updateKeyterms(terms)))
    }

    public func close() {
        guard phase != .closed else { return }
        task?.cancel(with: .normalClosure, reason: nil)
        finish()
    }

    private func finish() {
        phase = .closed
        task = nil
        receiver?.cancel()
        receiver = nil
        continuation.finish()
    }

    // MARK: Connection

    /// Opens a socket and waits for `session_started`. Errors carry a user-facing message.
    private func open() async throws {
        let task = urlSession.webSocketTask(with: request)
        self.task = task
        serverError = nil
        task.resume()

        let first: URLSessionWebSocketTask.Message?
        do {
            first = try await Self.receive(task, within: startTimeout)
        } catch {
            task.cancel()
            throw Self.failure(of: task, error: error)
        }
        guard let first else {
            task.cancel()
            throw SuperdiveError.timeout("Connecting to ElevenLabs")
        }
        let events = Self.decode(first)
        if case .error(let kind, let message)? = events.first {
            task.cancel()
            throw kind.userError(detail: message)
        }
        events.forEach { continuation.yield($0) }
    }

    private func receiveLoop() async {
        while phase == .open, let task {
            do {
                let message = try await task.receive()
                guard phase == .open, task === self.task else { return }
                for event in Self.decode(message) {
                    switch event {
                    case .error(let kind, _):
                        serverError = kind
                    case .started, .partial, .committed, .committedWords:
                        serverError = nil
                    default:
                        break
                    }
                    continuation.yield(event)
                }
            } catch {
                guard phase == .open, task === self.task else { return }
                await recover(task: task, error: error)
            }
        }
    }

    /// The socket closed under us. Reconnect once when that may help; otherwise end the session.
    private func recover(task: URLSessionWebSocketTask, error: any Error) async {
        let closedNormally = task.closeCode == .normalClosure || task.closeCode == .goingAway
        let kind = serverError ?? (closedNormally ? nil : .connection)
        guard let kind, kind.isTransient, reconnectsLeft > 0 else {
            if serverError == nil, let kind { continuation.yield(.error(kind, "")) }
            finish()
            return
        }
        reconnectsLeft -= 1
        phase = .opening
        do {
            try await open()
            if phase == .opening { phase = .open }
        } catch {
            guard phase != .closed else { return }
            continuation.yield(.error(.connection, (error as? SuperdiveError)?.description ?? ""))
            finish()
        }
    }

    // MARK: Helpers

    /// Every event in one message: a partial with its turn probability is two.
    private static func decode(_ message: URLSessionWebSocketTask.Message) -> [TranscriptEvent] {
        switch message {
        case .string(let text): ScribeCodec.decodeAll(text)
        case .data(let data): ScribeCodec.decodeAll(data)
        @unknown default: []
        }
    }

    /// The first message, or nil when none arrives within `timeout` (the socket is then cancelled).
    private static func receive(_ task: URLSessionWebSocketTask,
                                within timeout: Duration) async throws -> URLSessionWebSocketTask.Message? {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message?.self) { group in
            group.addTask { try await task.receive() }
            group.addTask {
                try await Task.sleep(for: timeout)
                task.cancel(with: .goingAway, reason: nil) // unblocks receive()
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            return first
        }
    }

    /// Why the socket could not open: the upgrade's HTTP status when there is one, else the network.
    private static func failure(of task: URLSessionWebSocketTask, error: any Error) -> SuperdiveError {
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            return ScribeCodec.errorKind(httpStatus: response.statusCode).userError(detail: "HTTP \(response.statusCode)")
        }
        return ScribeErrorKind.connection.userError()
    }
}
