#if Server
import Foundation

extension HTTPSSETransport {
    // MARK: - Handling SSE Connections

    /// Session registry. The connection-log callbacks copy `logger` so they do not
    /// retain this transport, and they run inside the session actor — before
    /// the bind or the removal returns.
    func makeSessionManager() -> SessionManager {
        let connectionLogger = logger
        return SessionManager(
            transport: self,
            retentionInterval: streamRetentionInterval,
            sessionRetentionInterval: sessionRetentionInterval,
            onConnectionRegistered: { open in
                connectionLogger.debug("New SSE connection registered (open: \(open))")
            },
            onConnectionRemoved: { open in
                connectionLogger.debug("SSE connection removed (open: \(open))")
            }
        )
    }

    /// A stream for `session`'s client — `nil` once the session is gone, its client
    /// disconnected: see ``SessionManager/createStream(for:kind:resumable:)``.
    func createSSEStream(
        for session: Session,
        kind: SSEStreamKind,
        resumable: Bool = true
    ) async -> (AsyncStream<Data>, StreamRouteResponseInfo)? {
        await sessionManager.createStream(for: session, kind: kind, resumable: resumable)
    }

    /// The per-request SSE stream for one POST. An `events/stream` request is
    /// noted as a connection the client holds open before this returns: the
    /// adapter binds that connection, and logs it, only after the route returns.
    /// `handleEventsStream` runs the push subscription on this same stream and
    /// does not add it to `listenSubscriptions`.
    func openRequestStream(
        for session: Session,
        messages: [JSONRPCMessage],
        resumable: Bool
    ) async -> (AsyncStream<Data>, StreamRouteResponseInfo)? {
        guard let (stream, info) = await createSSEStream(
            for: session, kind: .request, resumable: resumable
        ) else {
            return nil
        }
        if messages.contains(where: { $0.method == MCPEventsExtension.streamMethod }) {
            await sessionManager.noteEventPushStream(info.streamID)
        }
        return (stream, info)
    }

    func resumeSSEStream(
        for session: Session,
        lastEventID: String
    ) async throws -> (AsyncStream<Data>, StreamRouteResponseInfo) {
        try await sessionManager.resumeStream(for: session, after: lastEventID)
    }

    /// Send a message to a specific client.
    func sendSSE(_ message: SSEMessage, to sessionID: UUID) {
        Task {
            _ = await sessionManager.routeSSEMessage(message, sessionID: sessionID, preferredStreamID: nil)
        }
    }

    @discardableResult
    func routeSSEMessage(_ message: SSEMessage, sessionID: UUID, preferredStreamID: UUID?) async -> Bool {
        await sessionManager.routeSSEMessage(message, sessionID: sessionID, preferredStreamID: preferredStreamID)
    }

    @discardableResult
    func sendJSONRPC(_ message: JSONRPCMessage, to streamID: UUID) async throws -> Bool {
        try await sessionManager.sendJSONRPC(message, to: streamID)
    }

    func finishSSEStream(_ streamID: UUID) async {
        await sessionManager.finishStream(streamID: streamID)
    }
}
#endif
