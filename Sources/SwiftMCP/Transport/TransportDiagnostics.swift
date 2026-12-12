import Foundation

/// A point-in-time view of server connections and resource subscriptions.
public struct TransportDiagnostics: Sendable, Codable {
    public let connections: Int
    public let streams: Int
    public let sessions: Int
    public let subscriptions: Int
}

#if Server
extension SessionManager {
    func diagnostics(connections: Int, streams: Int) async -> TransportDiagnostics {
        var subscriptions = listenSubscriptions.values.reduce(0) { $0 + $1.filter.resourceSubscriptions.count }
        for session in sessions.values { subscriptions += await session.resourceSubscriptionCount }
        return TransportDiagnostics(connections: connections, streams: streams,
                                    sessions: sessions.count, subscriptions: subscriptions)
    }
}

extension HTTPSSETransport {
    public func diagnostics() async -> TransportDiagnostics {
        await sessionManager.diagnostics(connections: adapterConnectionCount, streams: sessionManager.channelCount)
    }
}

#if canImport(Network)
extension TCPBonjourTransport {
    public func diagnostics() async -> TransportDiagnostics {
        await sessionManager.diagnostics(connections: state.connectionCount, streams: 0)
    }
}
#endif
#endif
