#if Server
import Foundation

extension SessionManager {
    /// A targeted check stays authoritative even when the global sweep is skipped.
    internal func unexpiredSession(id: UUID) async -> Session? {
        guard let session = sessions[id] else { return nil }
        let expiresAt = await session.expiresAt
        guard sessions[id] === session, !session.disconnection.isMarked else { return nil }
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
        let now = Date()
        let expired = info.expiresAt.map { $0 <= now } ?? false
        // Only old, never-bound streams need an attachment snapshot on this path.
        let abandoned = !info.isActive && info.expiresAt == nil
            && now.timeIntervalSince(meta.attachGraceStart) > retentionInterval
            && !Set(hub.attachedStreamIDs()).contains(id)
        if expired || abandoned {
            await removeStream(id: id)
            return nil
        }
        return meta
    }

    /// At most one scan per short interval, and never another while suspended.
    /// Diagnostics/tests can bypass the interval; overlapping requests coalesce.
    /// `beforeRemoval` is an internal suspension seam for deterministic race tests.
    internal func cleanupExpiredState(
        force: Bool = false,
        beforeRemoval: (@Sendable () async -> Void)? = nil
    ) async {
        let now = Date()
        guard !expirySweepInProgress, force || now >= nextExpirySweepAt else { return }
        expirySweepInProgress = true
        expirySweepCount += 1
        defer {
            expirySweepInProgress = false
            let interval = max(0, min(1, retentionInterval / 4, sessionRetentionInterval / 4))
            nextExpirySweepAt = Date().addingTimeInterval(interval)
        }

        for streamID in hub.expiredStreamIDs(now: now) {
            // A previous removal can suspend and allow a resume/attach to clear expiry.
            if let expiresAt = hub.info(streamID: streamID)?.expiresAt, expiresAt <= now {
                await removeStream(id: streamID)
            }
        }

        let attached = expiryAttachmentSnapshot()
        let abandoned = streamMeta.keys.filter { isAbandoned(streamID: $0, now: now, attached: attached) }
        await beforeRemoval?()
        if !abandoned.isEmpty {
            // Refresh after the last suspension, then remove the batch atomically.
            // Connections that bound meanwhile survive. No per-candidate set rebuild.
            let currentAttached = expiryAttachmentSnapshot()
            var affectedSessions: Set<UUID> = []
            for streamID in abandoned where isAbandoned(streamID: streamID, now: now, attached: currentAttached) {
                logger.warning("Reclaiming SSE stream \(streamID) whose connection never bound")
                if let sessionID = removeStreamState(id: streamID) { affectedSessions.insert(sessionID) }
            }
            for sessionID in affectedSessions { await updateSessionExpiry(for: sessionID) }
        }

        for sessionID in Array(sessions.keys) {
            _ = await unexpiredSession(id: sessionID)
        }
    }

    private func expiryAttachmentSnapshot() -> Set<UUID> {
        expiryAttachmentSnapshotCount += 1
        return Set(hub.attachedStreamIDs())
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
