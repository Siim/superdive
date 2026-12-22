import Foundation
import SuperdiveCore
import Synchronization

/// Listens for `superdive mcp` while Settings > Coding agents is on. Off, there is no socket at all.
public final class AgentServer: Sendable {
    private struct Link {
        var wire: AgentWire
        var session: AgentLinkSession
        /// When it was opened, or last asked for something.
        var used = ContinuousClock.now
    }

    private struct State {
        var source: (any DispatchSourceRead)?
        var links: [UUID: Link] = [:]
        /// Connections that wait for an idle one to make room for them. They count: a place that gets free meanwhile is
        /// theirs.
        var joining = 0
        /// Who uses each connection, as it says itself (cleaned).
        var clients: [UUID: String] = [:]
    }

    private let desk: AgentDesk
    private let path: String
    private let onClients: @Sendable ([String]) -> Void
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.superdive.agents", qos: .userInitiated)
    /// Every open session of a coding agent keeps one, and most of them are idle: the longest idle one makes room.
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
        for link in links { link.wire.close() }
        onClients([])
    }

    private func accept(from listener: Int32) {
        while true {
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            guard state.withLock({ $0.source != nil }), UnixSocket.isOwnUser(descriptor) else {
                close(descriptor)
                continue
            }
            let wire = UnixSocket.wire(descriptor)
            let full = state.withLock { state in
                guard state.links.count + state.joining >= Self.maxLinks else { return false }
                state.joining += 1
                return true
            }
            guard full else {
                serve(wire)
                continue
            }
            Task { [weak self] in
                if await self?.makeRoom(for: wire) != true { await AgentLinkSession.turnAway(wire) }
            }
        }
    }

    /// Serves `wire` in the place of the connection that has been idle longest, or in one that got free by itself. False
    /// when all of them are working.
    private func makeRoom(for wire: AgentWire) async -> Bool {
        let idle = await letIdleGo()
        let room = state.withLock { state in
            if idle != nil || state.links.count + state.joining <= Self.maxLinks { return true }
            state.joining -= 1
            return false
        }
        if room { serve(wire, inPlaceOf: idle, joining: true) }
        return room
    }

    /// Hangs up on the connection that has been idle longest. Nil when all of them are working.
    private func letIdleGo() async -> UUID? {
        let links = state.withLock { $0.links.sorted { $0.value.used < $1.value.used } }
        for (id, link) in links where await link.session.letGo() { return id }
        return nil
    }

    private func serve(_ wire: AgentWire, inPlaceOf idle: UUID? = nil, joining: Bool = false) {
        let id = UUID()
        let session = AgentLinkSession(desk: desk, wire: wire) { [weak self] client in self?.named(id, client) }
        let open = state.withLock { state in
            if joining { state.joining -= 1 }
            guard state.source != nil else { return false }
            if let idle {
                state.links[idle] = nil
                state.clients[idle] = nil
            }
            state.links[id] = Link(wire: wire, session: session)
            return true
        }
        guard open else { return wire.close() }
        if idle != nil { tellClients() }
        Task { [weak self] in
            await session.serve()
            self?.ended(id)
        }
    }

    private func named(_ id: UUID, _ client: String) {
        let changed = state.withLock { state in
            guard state.links[id] != nil else { return false }
            state.links[id]?.used = .now
            guard state.clients[id] != client else { return false }
            state.clients[id] = client
            return true
        }
        if changed { tellClients() }
    }

    private func ended(_ id: UUID) {
        let changed = state.withLock { state in
            state.links.removeValue(forKey: id) != nil && state.clients.removeValue(forKey: id) != nil
        }
        if changed { tellClients() }
    }

    /// One after another, each with who is there by then: with many coming and going at once, what is told last is how
    /// it is.
    private func tellClients() {
        queue.async { [weak self] in
            guard let self else { return }
            onClients(state.withLock { $0.clients.values.sorted() })
        }
    }
}
