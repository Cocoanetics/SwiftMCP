#if Server
import Foundation
import Testing
@testable import SwiftMCP

struct SessionDiagnosticsTests {
    @Test func sessionRowNamesTheClientAndItsOpenStream() async throws {
        let manager = SessionManager(transport: NonSSERecordingTransport())
        let sessionID = UUID()
        let session = await manager.session(id: sessionID)
        await session.setClientInfo(Implementation(name: "MissionControl", version: "1.2"))
        await session.subscribeResource(uri: "test://agents")
        let (_, stream) = try #require(await manager.createStream(for: session, kind: .general))
        let connection = PeerFixtureConnection(peer: "127.0.0.1")
        let registration = try #require(await manager.register(
            connection: connection, sessionID: session.id, streamID: stream.streamID))

        let diag = await manager.diagnostics(
            connections: 3, streams: 1, transport: "http", socketNamed: ["127.0.0.1": 3])
        #expect(diag.sessions == 1)
        #expect(diag.subscriptions == 1)
        let row = try #require(diag.perSession?.first)
        #expect(row.clientName == "MissionControl")
        #expect(row.clientVersion == "1.2")
        #expect(row.transport == "http")
        #expect(row.streams == 1)
        #expect(row.subscriptions == 1)
        #expect(row.peer == "127.0.0.1")
        #expect(row.sessionID == sessionID)
        #expect(diag.sessionlessConnections == [
            SessionlessConnectionDiagnostics(peer: "127.0.0.1", transport: "http", connections: 2)
        ])

        await manager.markStreamDisconnected(streamID: stream.streamID, connectionToken: registration.token)
        let after = await manager.diagnostics(
            connections: 1, streams: 0, transport: "http", socketNamed: ["127.0.0.1": 1])
        #expect(after.perSession?.first?.streams == 0)
        #expect(after.perSession?.first?.peer == nil)
        #expect(after.sessionlessConnections == [
            SessionlessConnectionDiagnostics(peer: "127.0.0.1", transport: "http", connections: 1)
        ])
    }

    @Test func olderTotalsDecodeWithoutTheBreakdown() throws {
        let json = #"{"connections":1,"streams":2,"sessions":3,"subscriptions":4}"#
        let decoded = try JSONDecoder().decode(TransportDiagnostics.self, from: Data(json.utf8))
        #expect(decoded.connections == 1)
        #expect(decoded.streams == 2)
        #expect(decoded.sessions == 3)
        #expect(decoded.subscriptions == 4)
        #expect(decoded.perSession == nil)
        #expect(decoded.sessionlessConnections == nil)
    }

    @Test func sessionlessGroupsByHostAndDropsFullyClaimedPeers() {
        let rows = SessionlessConnectionDiagnostics.grouped(
            transport: "http",
            socketNamed: ["10.0.0.2": 1, "10.0.0.1": 5],
            socketUnnamed: 2,
            claimedNamed: ["10.0.0.1": 1],
            claimedUnnamed: 2)
        #expect(rows == [
            SessionlessConnectionDiagnostics(peer: "10.0.0.1", transport: "http", connections: 4),
            SessionlessConnectionDiagnostics(peer: "10.0.0.2", transport: "http", connections: 1)
        ])
    }
}

private final class PeerFixtureConnection: SSEConnection, PeerIdentified, @unchecked Sendable {
    let peerDescription: String?
    var isConnected = true
    init(peer: String?) { peerDescription = peer }
    func terminate() { isConnected = false }
}
#endif
