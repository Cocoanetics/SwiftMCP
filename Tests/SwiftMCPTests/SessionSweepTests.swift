#if Server
import Foundation
import Testing
@testable import SwiftMCP

struct SessionSweepTests {
    @Test func thousandAbandonedStreamsUseTwoAttachmentSnapshots() async throws {
        let manager = SessionManager()
        let session = await manager.session(id: UUID())
        for _ in 0..<1_000 {
            _ = try #require(await manager.createStream(for: session, kind: .request))
        }
        await manager.ageStreamsForSweepTest()
        let before = await manager.attachmentSnapshotCount
        await manager.cleanupExpiredState(force: true)
        #expect(await manager.attachmentSnapshotCount - before == 2)
        #expect(await manager.streamMeta.isEmpty)
    }

    /// Working out a session's deadline looks at all its streams, so a sweep does it
    /// once per session, not once per stream it removes. Each time asks the session's
    /// live connection once whether it is still up.
    @Test func thousandExpiredStreamsUpdateTheirSessionsDeadlineOnce() async throws {
        let manager = SessionManager(retentionInterval: -1, sessionRetentionInterval: 3_600)
        let session = await manager.session(id: UUID())
        await manager.postponeSweepForTest()
        let (_, general) = try #require(await manager.createStream(for: session, kind: .general))
        let connection = CountingSweepConnection()
        #expect(await manager.register(
            connection: connection, sessionID: session.id, streamID: general.streamID) != nil)
        for _ in 0..<1_000 {
            let (_, info) = try #require(await manager.createStream(for: session, kind: .request))
            await manager.finishInHubForTest(info.streamID)
        }
        // The same sweep reclaims this one, whose connection never bound.
        _ = try #require(await manager.createStream(for: session, kind: .request))
        let before = connection.livenessChecks
        await manager.cleanupExpiredState(force: true)
        #expect(connection.livenessChecks - before == 1)
        #expect(await Array(manager.streamMeta.keys) == [general.streamID])
        #expect(await manager.sessionStreams == [session.id: [general.streamID]])
        await manager.removeAllSessions()
    }

    @Test func sessionsWithoutStreamsLeftExpireInTheSameSweep() async throws {
        let manager = SessionManager(retentionInterval: -1)
        let session = await manager.session(id: UUID())
        await manager.postponeSweepForTest()
        for _ in 0..<3 {
            let (_, info) = try #require(await manager.createStream(for: session, kind: .request))
            await manager.finishInHubForTest(info.streamID)
        }
        // Only the removal of its last stream starts the session's own clock.
        #expect(await session.expiresAt == nil)
        await manager.cleanupExpiredState(force: true)
        #expect(await manager.streamMeta.isEmpty)
        #expect(await manager.sessionStreams.isEmpty)
        #expect(await manager.sessionIDs.isEmpty)
    }

    @Test func operationsAreThrottledButExpiredSessionsAreRefused() async throws {
        let manager = SessionManager()
        let session = await manager.session(id: UUID())
        await manager.postponeSweepForTest()
        for _ in 0..<100 {
            #expect(await manager.hasSession(id: session.id))
            #expect(await manager.existingSession(id: session.id) === session)
        }
        #expect(await manager.expirySweepCount == 1)
        await session.setExpiresAt(.distantPast)
        #expect(await manager.existingSession(id: session.id) == nil)
        #expect(!(await manager.hasSession(id: session.id)))
        #expect(await manager.createStream(for: session, kind: .general) == nil)
        #expect(await manager.expirySweepCount == 1)
        await manager.cleanupExpiredState(force: true)
        #expect(await manager.expirySweepCount == 2)
    }

    @Test func overlappingSweepsCoalesceAndRecheckNewAttachments() async throws {
        let manager = SessionManager()
        let session = await manager.session(id: UUID())
        let (_, info) = try #require(await manager.createStream(for: session, kind: .general))
        await manager.ageStreamsForSweepTest()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let before = await manager.expirySweepCount
        let sweep = Task {
            await manager.cleanupExpiredState(force: true, beforeRemoval: {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            })
        }
        for await _ in entered.stream { break }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask { await manager.cleanupExpiredState() }
            }
        }
        #expect(await manager.expirySweepCount == before + 1)
        await manager.attachDuringSweepForTest(info.streamID)
        release.continuation.yield(())
        await sweep.value
        #expect(await manager.streamMeta[info.streamID] != nil)
        await manager.removeAllSessions()
    }

    @Test func expiredStreamsCannotSendBindOrResumeBetweenSweeps() async throws {
        let manager = SessionManager(retentionInterval: -1, sessionRetentionInterval: 3_600)
        let session = await manager.session(id: UUID())
        var ids: [UUID] = []
        for _ in 0..<3 {
            let (_, info) = try #require(await manager.createStream(for: session, kind: .general))
            ids.append(info.streamID)
            // No sweep is needed to expire this stream's hub deadline.
            await manager.finishInHubForTest(info.streamID)
            await manager.postponeSweepForTest()
        }
        #expect(!(await manager.sendSSE(SSEMessage(data: "late"), to: ids[0])))
        let registration = await manager.register(
            connection: SweepConnection(), sessionID: session.id, streamID: ids[1])
        #expect(registration == nil)
        do {
            let anchor = SSEEventID(streamID: ids[2], sequence: 1).description
            _ = try await manager.resumeStream(for: session, after: anchor)
            Issue.record("expired stream resumed")
        } catch SessionManager.StreamResumeError.unknownStream {
            // The session remains valid; only the expired stream is refused.
        }
        #expect(await manager.hasSession(id: session.id))
        await manager.removeAllSessions()
    }

    @Test func deadAttachedStreamsDoNotEnumerateAttachmentsOnSend() async throws {
        let manager = SessionManager()
        let session = await manager.session(id: UUID())
        let (_, info) = try #require(await manager.createStream(for: session, kind: .general))
        let connection = DroppedSweepConnection()
        let registered = await manager.register(
            connection: connection, sessionID: session.id, streamID: info.streamID)
        #expect(registered != nil)
        await manager.ageStreamsForSweepTest()
        connection.drop()
        await manager.postponeSweepForTest()
        #expect(await manager.hasDeadAttachmentForTest(info.streamID))
        let before = await manager.attachmentSnapshotCount
        for _ in 0..<100 {
            #expect(await manager.sendSSE(SSEMessage(data: "direct"), to: info.streamID))
            #expect(await manager.routeSSEMessage(SSEMessage(data: "routed"),
                                                sessionID: session.id, preferredStreamID: nil))
        }
        #expect(await manager.attachmentSnapshotCount == before)
        await manager.removeAllSessions()
    }

    @Test func abandonedStreamsAreReclaimedOnlyByTheLoggedSweep() async throws {
        TestLoggingBootstrap.install()
        let logs = TestLogCapture()
        let manager = TestLoggingBootstrap.$sessionManagerLogCapture.withValue(logs) { SessionManager() }
        let session = await manager.session(id: UUID())
        let (_, info) = try #require(await manager.createStream(for: session, kind: .general))
        await manager.ageStreamsForSweepTest()
        await manager.postponeSweepForTest()
        #expect(await manager.sendSSE(SSEMessage(data: "between sweeps"), to: info.streamID))
        #expect(await manager.streamMeta[info.streamID] != nil)
        #expect(logs.streamReclaims.isEmpty)
        await manager.cleanupExpiredState(force: true)
        #expect(await manager.streamMeta[info.streamID] == nil)
        #expect(logs.streamReclaims.count == 1)
        #expect(logs.streamReclaims.first?.level == .warning)
        #expect(logs.streamReclaims.first?.message ==
                "Reclaiming SSE stream \(info.streamID) whose connection never bound")
        await manager.removeAllSessions()
    }

    @Test(.timeLimit(.minutes(1))) func forcedCleanupWaitsForTheActiveSweep() async throws {
        let manager = SessionManager()
        let session = await manager.session(id: UUID())
        let (_, info) = try #require(await manager.createStream(for: session, kind: .general))
        await manager.ageStreamsForSweepTest()
        let expiredSession = await manager.session(id: UUID())
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let before = await manager.expirySweepCount
        let sweep = Task {
            await manager.cleanupExpiredState(force: true, beforeRemoval: {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            })
        }
        for await _ in entered.stream { break }
        let forced = Task {
            await manager.cleanupExpiredState(force: true)
            return await manager.streamMeta[info.streamID] == nil
        }
        let diagnostics = Task { await manager.diagnostics(connections: 0, streams: 0) }
        // Observe both calls parked before releasing the sweep; no timing assumptions.
        while await manager.expirySweepWaiters.count != 2 { await Task.yield() }
        #expect(await manager.streamMeta[info.streamID] != nil)
        await expiredSession.setExpiresAt(.distantPast)
        release.continuation.yield(())
        await sweep.value
        #expect(await forced.value)
        let report = await diagnostics.value
        #expect(report.sessions == 1)
        let sessionID = await session.id
        #expect(report.perSession?.first?.sessionID == sessionID)
        #expect(report.perSession?.first?.streams == 0)
        #expect(await manager.expirySweepCount == before + 1)
        #expect(await manager.expirySweepWaiters.isEmpty)
    }

    @Test func broadcastMeasurement() async throws {
        let manager = SessionManager()
        for _ in 0..<300 {
            let session = await manager.session(id: UUID())
            _ = try #require(await manager.createStream(for: session, kind: .general))
        }
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<1_000 {
            await manager.broadcastResourceUpdated(uri: URL(string: "test://measurement")!)
        }
        print("SessionSweep broadcasts=1000 sessions=300 streams=300 elapsed=\(start.duration(to: clock.now))")
        await manager.removeAllSessions()
    }
}

private final class SweepConnection: SSEConnection {
    let isConnected = true
    func terminate() {}
}

private final class CountingSweepConnection: SSEConnection {
    private let checks = HTTPTransportBox(0)
    var livenessChecks: Int { checks.value }
    var isConnected: Bool {
        checks.modify { $0 += 1 }
        return true
    }
    func terminate() {}
}

private final class DroppedSweepConnection: SSEConnection {
    private let connected = HTTPTransportBox(true)
    var isConnected: Bool { connected.value }
    func drop() { connected.value = false }
    func terminate() { drop() }
}

private extension SessionManager {
    func postponeSweepForTest() { nextExpirySweepAt = .distantFuture }

    func ageStreamsForSweepTest() {
        for (id, meta) in streamMeta {
            streamMeta[id] = StreamMeta(sessionID: meta.sessionID, kind: meta.kind, attachGraceStart: .distantPast)
        }
    }

    func attachDuringSweepForTest(_ streamID: UUID) {
        _ = hub.attach(sink: SSEConnectionSink(connection: SweepConnection()), streamID: streamID)
    }

    func hasDeadAttachmentForTest(_ streamID: UUID) -> Bool {
        hub.attachedStreamIDs().contains(streamID) && hub.info(streamID: streamID)?.isActive == false
    }

    func finishInHubForTest(_ streamID: UUID) { hub.finish(streamID: streamID) }
}
#endif
