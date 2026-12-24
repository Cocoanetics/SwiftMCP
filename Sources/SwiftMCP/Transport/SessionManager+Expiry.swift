#if Server
import Foundation

extension SessionManager {
    /// A targeted check stays authoritative even when the global sweep is skipped.
    internal func unexpiredSession(id: UUID) async -> Session? {
        guard let session = sessions[id] else { return nil }
        let expiresAt = await session.expiresAt
        guard sessions[id] === session else { return nil }
        if let expiresAt, expiresAt <= Date() {
            await destroySession(id: id)
            return nil
        }
        return session
    }

    internal func unexpiredStreamMeta(id: UUID) async -> StreamMeta? {
        guard let owner = streamMeta[id]?.sessionID,
              await unexpiredSession(id: owner) != nil,
              let meta = streamMeta[id],
              let info = hub.info(streamID: id) else { return nil }
        // Grace-based abandonment needs attachment state and belongs exclusively
        // to the bounded sweep. Per-entry operations only inspect this deadline.
        if let expiresAt = info.expiresAt, expiresAt <= Date() {
            await removeStream(id: id)
            return nil
        }
        return meta
    }

    /// At most one scan per short interval, and never another while suspended.
    /// Diagnostics/tests bypass the interval and wait for an in-progress scan.
    /// Routine operations skip overlapping scans without waiting.
    /// `beforeRemoval` is an internal suspension seam for deterministic race tests.
    internal func cleanupExpiredState(
        force: Bool = false,
        beforeRemoval: (@Sendable () async -> Void)? = nil
    ) async {
        let now = Date()
        if expirySweepInProgress {
            if force {
                await withCheckedContinuation { expirySweepWaiters.append($0) }
            }
            return
        }
        guard force || now >= nextExpirySweepAt else { return }
        expirySweepInProgress = true
        expirySweepCount += 1
        defer { completeExpirySweep() }

        // Removed as one batch: nothing suspends in between, so no resume can revive a
        // stream already listed as expired. Each session's deadline is worked out once
        // afterwards. That looks at all its streams, so doing it for every removed one
        // would make the sweep quadratic in the streams of a session.
        var affectedSessions: Set<UUID> = []
        for streamID in hub.expiredStreamIDs(now: now) {
            if let sessionID = removeStreamState(id: streamID) { affectedSessions.insert(sessionID) }
        }

        let attached = Set(attachedStreamIDs())
        let abandoned = streamMeta.keys.filter { isAbandoned(streamID: $0, now: now, attached: attached) }
        await beforeRemoval?()
        if !abandoned.isEmpty {
            // Refresh after the last suspension, then remove the batch atomically.
            // Connections that bound meanwhile survive. No per-candidate set rebuild.
            let currentAttached = Set(attachedStreamIDs())
            for streamID in abandoned where isAbandoned(streamID: streamID, now: now, attached: currentAttached) {
                logger.warning("Reclaiming SSE stream \(streamID) whose connection never bound")
                if let sessionID = removeStreamState(id: streamID) { affectedSessions.insert(sessionID) }
            }
        }
        for sessionID in affectedSessions { await updateSessionExpiry(for: sessionID) }

        for sessionID in Array(sessions.keys) {
            _ = await unexpiredSession(id: sessionID)
        }
    }

    private func completeExpirySweep() {
        expirySweepInProgress = false
        let interval = max(0, min(1, retentionInterval / 4, sessionRetentionInterval / 4))
        nextExpirySweepAt = Date().addingTimeInterval(interval)
        let waiters = expirySweepWaiters
        expirySweepWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func isAbandoned(streamID: UUID, now: Date, attached: Set<UUID>) -> Bool {
        guard let meta = streamMeta[streamID],
              now.timeIntervalSince(meta.attachGraceStart) > retentionInterval,
              !attached.contains(streamID),
              let info = hub.info(streamID: streamID) else { return false }
        return info.expiresAt == nil
    }
}
#endif
