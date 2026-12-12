#if Server
import Foundation
import Testing
@testable import SwiftMCP

struct KeepAliveDiagnosticsTests {
    @Test func unansweredPingDropsSessionAndItsSubscriptions() async throws {
        let transport = NonSSERecordingTransport()
        let manager = SessionManager(transport: transport)
        let session = await manager.session(id: UUID())
        await session.subscribeResource(uri: "test://agents")
        let (_, stream) = try #require(await manager.createStream(for: session, kind: .general))
        let connection = InMemorySSEConnection()
        #expect(await manager.register(connection: connection, sessionID: session.id,
                                       streamID: stream.streamID) != nil)
        let before = await manager.diagnostics(connections: 1, streams: 1)
        #expect(before.subscriptions == 1)

        await manager.checkKeepAlive(session, timeout: .milliseconds(1))

        #expect(!connection.isConnected)
        #expect(await manager.sessionIDs.isEmpty)
        #expect(await manager.channelCount == 0)
        #expect(await session.resourceSubscriptionCount == 0)
        let after = await manager.diagnostics(connections: 0, streams: 0)
        #expect(after.sessions == 0)
        #expect(after.subscriptions == 0)
        // A ping admitted after expiry cannot register a new waiting continuation.
        await #expect(throws: CancellationError.self) { try await session.request(method: "ping") }
    }

    @Test func closingModernListenDropsAllResourceSubscriptions() async throws {
        let transport = NonSSERecordingTransport()
        let manager = SessionManager(transport: transport)
        let session = await manager.session(id: UUID())
        let filter = try #require(SubscriptionFilter(.object([
            "resourceSubscriptions": .array([.string("test://agents"), .string("test://watches")])
        ])))
        let (_, stream) = try #require(await manager.openListenStream(
            for: session, subscriptionID: .string("idle"), requested: filter, honored: filter))
        let connection = InMemorySSEConnection()
        let registration = try #require(await manager.register(connection: connection, sessionID: session.id,
                                                               streamID: stream.streamID))
        #expect(await manager.diagnostics(connections: 1, streams: 1).subscriptions == 2)
        await manager.markStreamDisconnected(streamID: stream.streamID, connectionToken: registration.token)
        #expect(await manager.diagnostics(connections: 0, streams: 0).subscriptions == 0)
        #expect(await manager.sessionIDs.isEmpty)
    }
}
#endif
