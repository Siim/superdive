import Foundation

/// Sends one HTTP request. The seam between the Jev client and the network; tests use a fake.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// `HTTPTransport` over a shared ephemeral `URLSession` tuned for short, latency-sensitive requests
/// with persistent HTTP/2, HTTP/3, and TLS session reuse.
public final class URLSessionTransport: HTTPTransport {
    /// Process-wide transport sharing a single warm `URLSession` connection pool.
    public static let shared = URLSessionTransport()

    private static let sharedSession: URLSession = URLSession(configuration: makeDefaultConfiguration())

    private let session: URLSession
    private let ownsSession: Bool

    public init() {
        self.session = Self.sharedSession
        self.ownsSession = false
    }

    public init(configuration: URLSessionConfiguration) {
        self.session = URLSession(configuration: configuration)
        self.ownsSession = true
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    private static func makeDefaultConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.networkServiceType = .responsiveData
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        return configuration
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let effectiveRequest: URLRequest
        if request.networkServiceType == .responsiveData && request.assumesHTTP3Capable {
            effectiveRequest = request
        } else {
            var copy = request
            copy.networkServiceType = .responsiveData
            copy.assumesHTTP3Capable = true
            effectiveRequest = copy
        }
        let (data, response) = try await session.data(for: effectiveRequest)
        guard let http = response as? HTTPURLResponse else {
            throw SuperdiveError.invalidOutput("Jev sent a non-HTTP response")
        }
        return (data, http)
    }
}
