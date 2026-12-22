import Foundation
import SuperdiveCore
import Synchronization

/// Listens for `superdive mcp` while Settings > Coding agents is on. Off, there is no socket at all.
public final class AgentServer: Sendable {
    private struct State {
        var source: (any DispatchSourceRead)?
        var links: [UUID: AgentWire] = [:]
        /// Who uses each connection, as it says itself (cleaned).
        var clients: [UUID: String] = [:]
    }

    private let desk: AgentDesk
    private let path: String
    private let onClients: @Sendable ([String]) -> Void
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.superdive.agents", qos: .userInitiated)
    static let maxLinks = 32

    /// `onClients`: the names of everyone connected, whenever that changes.
    public init(desk: AgentDesk, path: String = CodingAgentSettings.socketURL.path,
                onClients: @escaping @Sendable ([String]) -> Void = { _ in }) {
        self.desk = desk
        self.path = path
        self.onClients = onClients
    }

    deinit { stop() }

    public func start() throws {
        guard state.withLock({ $0.source == nil }) else { return }
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let descriptor = try UnixSocket.listen(path: path)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(from: descriptor) }
        source.setCancelHandler { close(descriptor) }
        state.withLock { $0.source = source }
        source.resume()
    }

    /// Stops listening and hangs up on everyone, which stops whatever they had running.
    public func stop() {
        let (source, links) = state.withLock { state in
            defer { state = State() }
            return (state.source, Array(state.links.values))
        }
        guard let source else { return }
        unlink(path)
        source.cancel()
        for link in links { link.close() }
        onClients([])
    }

    private func accept(from listener: Int32) {
        while true {
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            let full = state.withLock { $0.links.count >= Self.maxLinks || $0.source == nil }
            guard !full, UnixSocket.isOwnUser(descriptor) else {
                close(descriptor)
                continue
            }
            serve(UnixSocket.wire(descriptor))
        }
    }

    private func serve(_ wire: AgentWire) {
        let id = UUID()
        state.withLock { $0.links[id] = wire }
        let session = AgentLinkSession(desk: desk, wire: wire) { [weak self] client in self?.named(id, client) }
        Task { [weak self] in
            await session.serve()
            self?.ended(id)
        }
    }

    private func named(_ id: UUID, _ client: String) {
        let names = state.withLock { state -> [String]? in
            guard state.links[id] != nil, state.clients[id] != client else { return nil }
            state.clients[id] = client
            return state.clients.values.sorted()
        }
        if let names { onClients(names) }
    }

    private func ended(_ id: UUID) {
        let names = state.withLock { state -> [String]? in
            guard state.links.removeValue(forKey: id) != nil else { return nil }
            return state.clients.removeValue(forKey: id) == nil ? nil : state.clients.values.sorted()
        }
        if let names { onClients(names) }
    }
}
