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
        let before = await manager.expiryAttachmentSnapshotCount
        await manager.cleanupExpiredState(force: true)
        #expect(await manager.expiryAttachmentSnapshotCount - before == 2)
        #expect(await manager.streamMeta.isEmpty)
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
                group.addTask { await manager.cleanupExpiredState(force: true) }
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

    func finishInHubForTest(_ streamID: UUID) { hub.finish(streamID: streamID) }
}
#endif
