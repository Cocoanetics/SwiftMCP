#if Server
import Foundation
import Testing
@testable import SwiftMCP

/// Every modern request opens an SSE stream for its reply, so counting all bound
/// streams counts requests. A connection is a stream the client holds open — a
/// GET stream, a `subscriptions/listen` stream, or an `events/stream` push stream —
/// and only those are logged at info and counted as open connections.
@Suite("Connection stream count")
struct ConnectionStreamCountTests {
    @Test func onlyHeldOpenStreamsCountAsConnections() async throws {
        // Both references must be held: `SessionManager.transport` is weak.
        let transport = NonSSERecordingTransport()
        let manager = SessionManager(transport: transport)

        let generalSession = await manager.session(id: UUID())
        let (_, general) = try #require(await manager.createStream(for: generalSession, kind: .general))
        #expect(await manager.register(
            connection: InMemorySSEConnection(), sessionID: generalSession.id, streamID: general.streamID) != nil)

        let requestSession = await manager.session(id: UUID())
        let (_, request) = try #require(
            await manager.createStream(for: requestSession, kind: .request, resumable: false))
        #expect(await manager.register(
            connection: InMemorySSEConnection(), sessionID: requestSession.id, streamID: request.streamID) != nil)

        let listenSession = await manager.session(id: UUID())
        let filter = try #require(SubscriptionFilter(.object([:])))
        let (_, listen) = try #require(await manager.openListenStream(
            for: listenSession, subscriptionID: .string("listen-1"), requested: filter, honored: filter))
        #expect(await manager.register(
            connection: InMemorySSEConnection(), sessionID: listenSession.id, streamID: listen.streamID) != nil)

        let eventSession = await manager.session(id: UUID())
        let (_, event) = try #require(
            await manager.createStream(for: eventSession, kind: .request, resumable: false))
        #expect(await manager.register(
            connection: InMemorySSEConnection(), sessionID: eventSession.id, streamID: event.streamID) != nil)
        await manager.noteEventPushStream(event.streamID)

        #expect(await manager.isConnectionStream(general.streamID))
        #expect(await manager.isConnectionStream(listen.streamID))
        #expect(await manager.isConnectionStream(event.streamID))
        #expect(await !manager.isConnectionStream(request.streamID))
        #expect(await manager.channelCount == 4)
        #expect(await manager.connectionCount == 3)

        await manager.removeSession(id: eventSession.id)
        #expect(await !manager.isConnectionStream(event.streamID))
        #expect(await manager.connectionCount == 2)
        #expect(await manager.channelCount == 3)
    }
}
#endif
