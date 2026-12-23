import Foundation

/// One session's open streams and resource subscriptions (#355).
///
/// `peer` is the remote host, without its port, when the session's attached
/// streams share one. Ports are not part of the identity: one client opens
/// many connections from one host.
public struct SessionDiagnostics: Sendable, Codable, Equatable {
    public let sessionID: UUID
    public let clientName: String?
    public let clientVersion: String?
    public let transport: String
    public let streams: Int
    public let subscriptions: Int
    public let lastActivity: Date?
    public let peer: String?

    public init(
        sessionID: UUID, clientName: String?, clientVersion: String?, transport: String,
        streams: Int, subscriptions: Int, lastActivity: Date?, peer: String? = nil
    ) {
        self.sessionID = sessionID
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.transport = transport
        self.streams = streams
        self.subscriptions = subscriptions
        self.lastActivity = lastActivity
        self.peer = peer
    }
}

/// Sockets that are not attached to a session, grouped by remote host (#355).
///
/// `peer` is nil when the transport cannot name the host.
public struct SessionlessConnectionDiagnostics: Sendable, Codable, Equatable {
    public let peer: String?
    public let transport: String
    public let connections: Int

    public init(peer: String?, transport: String, connections: Int) {
        self.peer = peer
        self.transport = transport
        self.connections = connections
    }

    /// Sockets left after the ones attached streams already explain.
    /// A claim larger than the sockets of that host contributes nothing: the
    /// stream was recorded, but the socket snapshot no longer has it.
    static func grouped(
        transport: String, socketNamed: [String: Int], socketUnnamed: Int,
        claimedNamed: [String: Int], claimedUnnamed: Int
    ) -> [SessionlessConnectionDiagnostics] {
        var rows: [SessionlessConnectionDiagnostics] = []
        for peer in socketNamed.keys.sorted() {
            let leftover = socketNamed[peer, default: 0] - claimedNamed[peer, default: 0]
            guard leftover > 0 else { continue }
            rows.append(SessionlessConnectionDiagnostics(peer: peer, transport: transport, connections: leftover))
        }
        let unnamed = socketUnnamed - claimedUnnamed
        if unnamed > 0 {
            rows.append(SessionlessConnectionDiagnostics(peer: nil, transport: transport, connections: unnamed))
        }
        return rows
    }
}

/// A point-in-time view of server connections and resource subscriptions.
///
/// `perSession` and `sessionlessConnections` are nil from a build that only
/// reported totals, so older JSON still decodes.
public struct TransportDiagnostics: Sendable, Codable, Equatable {
    public let connections: Int
    public let streams: Int
    public let sessions: Int
    public let subscriptions: Int
    public let perSession: [SessionDiagnostics]?
    public let sessionlessConnections: [SessionlessConnectionDiagnostics]?

    public init(
        connections: Int, streams: Int, sessions: Int, subscriptions: Int,
        perSession: [SessionDiagnostics]? = nil,
        sessionlessConnections: [SessionlessConnectionDiagnostics]? = nil
    ) {
        self.connections = connections
        self.streams = streams
        self.sessions = sessions
        self.subscriptions = subscriptions
        self.perSession = perSession
        self.sessionlessConnections = sessionlessConnections
    }
}

/// A connection that can name its remote host. Absent on in-memory doubles.
protocol PeerIdentified: AnyObject {
    var peerDescription: String? { get }
}

#if Server
extension SessionManager {
    /// `sessionless` overrides the socket-minus-attached-stream count. TCP passes
    /// one it computed from connections, because a TCP session has no SSE stream
    /// to claim its socket. HTTP leaves it nil and passes the socket snapshot.
    func diagnostics(
        connections: Int, streams: Int, transport: String = "http",
        sessionPeers: [UUID: String] = [:],
        sessionless: [SessionlessConnectionDiagnostics]? = nil,
        socketNamed: [String: Int] = [:], socketUnnamed: Int = 0
    ) async -> TransportDiagnostics {
        await cleanupExpiredState(force: true)
        let attached = Set(hub.attachedStreamIDs())
        var rows: [SessionDiagnostics] = []
        for session in sessions.values {
            let streamIDs = sessionStreams[session.id] ?? []
            let openIDs = streamIDs.filter { attached.contains($0) }
            let listenCount = listenSubscriptions.values.reduce(into: 0) { count, subscription in
                guard subscription.sessionID == session.id else { return }
                count += subscription.filter.resourceSubscriptions.count
            }
            let own = await session.resourceSubscriptionCount
            let info = await session.clientInfo
            let activity = await session.lastActivityAt
            let peers = Set(openIDs.compactMap { streamPeers[$0] })
            let peer = sessionPeers[session.id] ?? (peers.count == 1 ? peers.first : nil)
            rows.append(SessionDiagnostics(
                sessionID: session.id, clientName: info?.name, clientVersion: info?.version,
                transport: transport, streams: openIDs.count, subscriptions: own + listenCount,
                lastActivity: activity, peer: peer))
        }
        rows.sort { $0.sessionID.uuidString < $1.sessionID.uuidString }
        let claimed = attachedStreamPeerCounts()
        let extras = sessionless ?? SessionlessConnectionDiagnostics.grouped(
            transport: transport, socketNamed: socketNamed, socketUnnamed: socketUnnamed,
            claimedNamed: claimed.named, claimedUnnamed: claimed.unnamed)
        var subscriptions = listenSubscriptions.values.reduce(0) { $0 + $1.filter.resourceSubscriptions.count }
        for session in sessions.values {
            subscriptions += await session.resourceSubscriptionCount
        }
        return TransportDiagnostics(
            connections: connections, streams: streams, sessions: sessions.count,
            subscriptions: subscriptions, perSession: rows, sessionlessConnections: extras)
    }

    /// Remote hosts of streams attached right now. A stream with no recorded
    /// host counts as unnamed, so an in-memory connection still claims a socket.
    func attachedStreamPeerCounts() -> (named: [String: Int], unnamed: Int) {
        var named: [String: Int] = [:]
        var unnamed = 0
        for id in hub.attachedStreamIDs() {
            if let peer = streamPeers[id] {
                named[peer, default: 0] += 1
            } else {
                unnamed += 1
            }
        }
        return (named, unnamed)
    }

    func noteStreamPeer(_ streamID: UUID, connection: any SSEConnection) {
        guard let identified = connection as? any PeerIdentified else { return }
        if let peer = identified.peerDescription {
            streamPeers[streamID] = peer
        } else {
            streamPeers.removeValue(forKey: streamID)
        }
    }

    func forgetStreamPeer(_ streamID: UUID) {
        streamPeers.removeValue(forKey: streamID)
    }
}

extension HTTPSSETransport {
    public func diagnostics() async -> TransportDiagnostics {
        let sockets = adapterConnectionPeers
        let total = sockets.named.values.reduce(0, +) + sockets.unnamed
        return await sessionManager.diagnostics(
            connections: total, streams: sessionManager.channelCount, transport: "http",
            socketNamed: sockets.named, socketUnnamed: sockets.unnamed)
    }
}

#if canImport(Network)
extension TCPBonjourTransport {
    public func diagnostics() async -> TransportDiagnostics {
        let peers = await state.connectionPeers()
        let sessionIDs = Set(await sessionManager.sessionIDs)
        var named: [String: Int] = [:]
        var unnamed = 0
        var claimedNamed: [String: Int] = [:]
        var claimedUnnamed = 0
        var sessionPeers: [UUID: String] = [:]
        for entry in peers {
            if let peer = entry.peer {
                named[peer, default: 0] += 1
                guard sessionIDs.contains(entry.id) else { continue }
                claimedNamed[peer, default: 0] += 1
                sessionPeers[entry.id] = peer
            } else {
                unnamed += 1
                if sessionIDs.contains(entry.id) { claimedUnnamed += 1 }
            }
        }
        let sessionless = SessionlessConnectionDiagnostics.grouped(
            transport: "tcp", socketNamed: named, socketUnnamed: unnamed,
            claimedNamed: claimedNamed, claimedUnnamed: claimedUnnamed)
        return await sessionManager.diagnostics(
            connections: peers.count, streams: 0, transport: "tcp",
            sessionPeers: sessionPeers, sessionless: sessionless)
    }
}
#endif
#endif
