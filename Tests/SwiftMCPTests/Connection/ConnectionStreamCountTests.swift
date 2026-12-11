#if Server
import Foundation
import Testing
@testable import SwiftMCP

/// Every modern request opens an SSE stream for its reply, so counting all bound
/// streams counts requests. A connection is a stream the client holds open — a
/// GET stream, a `subscriptions/listen` stream, or an `events/stream` push stream —
/// and only those are logged as connections and counted as open connections.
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

    @Test func finishingAnEventStreamLogsRemovalWhileTheSocketStaysUp() async throws {
        let log = ConnectionLog()
        let (transport, manager) = countingManager(log)
        _ = transport

        let generalSession = await manager.session(id: UUID())
        let (_, general) = try #require(await manager.createStream(for: generalSession, kind: .general))
        let generalConn = InMemorySSEConnection()
        #expect(await manager.register(
            connection: generalConn, sessionID: generalSession.id, streamID: general.streamID)?.connection == true)

        let eventSession = await manager.session(id: UUID())
        let (_, event) = try #require(
            await manager.createStream(for: eventSession, kind: .request, resumable: false))
        // Production notes the push stream before the adapter binds it.
        await manager.noteEventPushStream(event.streamID)
        let eventConn = InMemorySSEConnection()
        let bound = try #require(await manager.register(
            connection: eventConn, sessionID: eventSession.id, streamID: event.streamID))
        #expect(bound.connection)
        #expect(log.snapshot().registered == [1, 2])

        // The subscription ended (server close, client cancel, or a rejected
        // request). `finish` drops the sink without closing the socket.
        await manager.finishStream(streamID: event.streamID)
        #expect(eventConn.isConnected)
        #expect(await manager.connectionCount == 1)
        #expect(log.snapshot().removed == [1])
        #expect(await manager.retiredConnectionIDs.contains(event.streamID))

        await reportSocketClose(manager: manager, streamID: event.streamID, token: bound.token, log: log)
        let afterClose = log.snapshot()
        #expect(afterClose.removed == [1])
        #expect(afterClose.suppressed == [true])
        #expect(await !manager.retiredConnectionIDs.contains(event.streamID))
        #expect(generalConn.isConnected)
        #expect(await manager.connectionCount == 1)
    }

    @Test func aRequestReplyDoesNotLogAsAConnection() async throws {
        let log = ConnectionLog()
        let (transport, manager) = countingManager(log)
        _ = transport

        let session = await manager.session(id: UUID())
        let (_, request) = try #require(
            await manager.createStream(for: session, kind: .request, resumable: false))
        let bound = try #require(await manager.register(
            connection: InMemorySSEConnection(), sessionID: session.id, streamID: request.streamID))
        #expect(!bound.connection)
        await manager.finishStream(streamID: request.streamID)
        await reportSocketClose(manager: manager, streamID: request.streamID, token: bound.token, log: log)

        let shot = log.snapshot()
        #expect(shot.registered.isEmpty)
        #expect(shot.removed.isEmpty)
        #expect(shot.suppressed == [false])
    }

    @Test func disconnectingASessionLogsRemovalOnce() async throws {
        let log = ConnectionLog()
        let (transport, manager) = countingManager(log)
        _ = transport

        let session = await manager.session(id: UUID())
        let (_, general) = try #require(await manager.createStream(for: session, kind: .general))
        let connection = InMemorySSEConnection()
        let bound = try #require(await manager.register(
            connection: connection, sessionID: session.id, streamID: general.streamID))
        let streamID = general.streamID
        let token = bound.token
        connection.bind { [manager, log] in
            await reportSocketClose(manager: manager, streamID: streamID, token: token, log: log)
        }

        // DELETE and `disconnectSession` drop the bookkeeping, then close the sink.
        // The info line has to land before that close is reported back.
        await manager.disconnectSession(session)
        #expect(await connectionCloseReported(log))
        #expect(!connection.isConnected)
        let shot = log.snapshot()
        #expect(shot.registered == [1])
        #expect(shot.removed == [0])
        #expect(shot.suppressed == [true])
        #expect(await manager.connectionCount == 0)
    }

    @Test func closingListenStreamsLogsRemovalWhileTheSocketStaysUp() async throws {
        let log = ConnectionLog()
        let (transport, manager) = countingManager(log)
        _ = transport

        let session = await manager.session(id: UUID())
        let filter = try #require(SubscriptionFilter(.object([:])))
        let (_, listen) = try #require(await manager.openListenStream(
            for: session, subscriptionID: .string("listen-1"), requested: filter, honored: filter))
        let connection = InMemorySSEConnection()
        let bound = try #require(await manager.register(
            connection: connection, sessionID: session.id, streamID: listen.streamID))
        #expect(bound.connection)

        await manager.closeListenStreams()
        #expect(connection.isConnected)
        #expect(await manager.connectionCount == 0)
        #expect(log.snapshot().removed == [0])
        #expect(await manager.retiredConnectionIDs.contains(listen.streamID))

        await reportSocketClose(manager: manager, streamID: listen.streamID, token: bound.token, log: log)
        let afterClose = log.snapshot()
        #expect(afterClose.removed == [0])
        #expect(afterClose.suppressed == [true])
        #expect(await !manager.retiredConnectionIDs.contains(listen.streamID))
    }

    @Test func aSocketCloseLogsRemovalOnceAndAReconnectLogsAgain() async throws {
        let log = ConnectionLog()
        let (transport, manager) = countingManager(log)
        _ = transport

        let session = await manager.session(id: UUID())
        let (_, general) = try #require(await manager.createStream(for: session, kind: .general))
        let bound = try #require(await manager.register(
            connection: InMemorySSEConnection(), sessionID: session.id, streamID: general.streamID))

        await manager.markStreamDisconnected(streamID: general.streamID, connectionToken: UUID())
        #expect(log.snapshot().removed.isEmpty)

        await manager.markStreamDisconnected(streamID: general.streamID, connectionToken: bound.token)
        await manager.markStreamDisconnected(streamID: general.streamID, connectionToken: bound.token)
        #expect(log.snapshot().removed == [0])

        // A reconnect resumes the retained stream, then binds again.
        _ = try await manager.resumeStream(for: session, after: "\(general.streamID.uuidString):1")
        let rebound = try #require(await manager.register(
            connection: InMemorySSEConnection(), sessionID: session.id, streamID: general.streamID))
        #expect(rebound.connection)
        #expect(log.snapshot().registered == [1, 1])
    }
}

/// The connection-log callbacks ``HTTPSSETransport`` installs on ``SessionManager``.
private final class ConnectionLog: @unchecked Sendable {
    struct Snapshot {
        var registered: [Int]
        var removed: [Int]
        var suppressed: [Bool]
    }

    private let lock = NSLock()
    private var registered: [Int] = []
    private var removed: [Int] = []
    private var suppressed: [Bool] = []

    func noteRegistered(_ open: Int) { lock.withLock { registered.append(open) } }
    func noteRemoved(_ open: Int) { lock.withLock { removed.append(open) } }
    func noteSuppressed(_ value: Bool) { lock.withLock { suppressed.append(value) } }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(registered: registered, removed: removed, suppressed: suppressed) }
    }
}

/// Holds `transport`: `SessionManager.transport` is weak.
private func countingManager(_ log: ConnectionLog) -> (NonSSERecordingTransport, SessionManager) {
    let transport = NonSSERecordingTransport()
    let manager = SessionManager(
        transport: transport,
        onConnectionRegistered: { log.noteRegistered($0) },
        onConnectionRemoved: { log.noteRemoved($0) }
    )
    return (transport, manager)
}

/// The adapter's disconnect hook: skip a request-stream debug line when the
/// info removal was already logged, then mark the stream closed.
private func reportSocketClose(
    manager: SessionManager, streamID: UUID, token: UUID, log: ConnectionLog
) async {
    let suppress = await manager.suppressesRequestRemovalLog(streamID)
    await manager.markStreamDisconnected(streamID: streamID, connectionToken: token)
    await manager.forgetRetiredConnection(streamID)
    log.noteSuppressed(suppress)
}

/// `sink.close()` reports the socket close on a new task.
private func connectionCloseReported(_ log: ConnectionLog) async -> Bool {
    for _ in 0..<10_000 {
        if !log.snapshot().suppressed.isEmpty { return true }
        await Task.yield()
    }
    return !log.snapshot().suppressed.isEmpty
}
#endif
