#if Server
import Foundation

extension SessionManager {
    /// Check whether a session with the given identifier exists.
    func hasSession(id: UUID) async -> Bool {
        await cleanupExpiredState()
        return sessions[id] != nil
    }

    /// Retrieve an existing session without creating a new one.
    func existingSession(id: UUID) async -> Session? {
        await cleanupExpiredState()
        guard let existing = sessions[id] else {
            return nil
        }

        if await existing.transport == nil {
            await existing.setTransport(transport)
        }

        return existing
    }

    /// Retrieve or create a session for the given identifier.
    func session(id: UUID) async -> Session {
        await cleanupExpiredState()
        if let existing = await existingSession(id: id) {
            await existing.touchActivity()
            return existing
        }

        let session = Session(id: id)
        await session.setTransport(transport)
        await session.touchActivity()
        sessions[id] = session
        return session
    }

    /// Enumerate all sessions and call the provided block for each one.
    /// The session context is activated for each call.
    @discardableResult
    func forEachSession<T: Sendable>(_ block: @Sendable @escaping (Session) async throws -> T) async rethrows -> [T] {
        await cleanupExpiredState()
        var results: [T] = []
        for session in sessions.values {
            let result = try await session.work { session in
                try await block(session)
            }
            results.append(result)
        }
        return results
    }

    /// Close all channels and remove all sessions and streams.
    func removeAllSessions() async {
        let sessionIDs = Array(sessions.keys)
        for sessionID in sessionIDs {
            await removeSession(id: sessionID)
        }
    }

    /// Disconnect `session`'s client: its requests cancelled — those in flight and
    /// any that register later — and the session removed, so its client has to
    /// initialize again. A request admitted before holds the session itself (the
    /// route's `SessionHeaderResolution.existing`): it gets no stream for it
    /// (``createStream(for:kind:resumable:)``) and is cancelled as it registers.
    func disconnectSession(_ session: Session) async {
        // Marked before the first suspension: from here on nothing of the session's
        // begins, and no stream opens for it, though it is still kept a moment.
        session.disconnection.mark()
        await session.disconnectRequests()
        guard sessions[session.id] === session else {
            return
        }
        await removeSession(id: session.id)
    }

    /// Remove a session entirely, including all retained streams and pending state.
    func removeSession(id: UUID) async {
        await cleanupExpiredState()
        await destroySession(id: id)
    }

    // MARK: - Token lookup

    /// Return the first session whose stored accessToken matches `token` and is not expired.
    func session(forToken token: String) async -> Session? {
        await cleanupExpiredState()
        for session in sessions.values {
            if let stored = await session.accessToken,
               stored == token,
               (await session.accessTokenExpiry ?? Date.distantFuture) > Date() {
                return session
            }
        }
        return nil
    }

    /// Fetch and store user info for a session after token validation.
    func fetchAndStoreUserInfo(for sessionID: UUID, oauthConfiguration: OAuthConfiguration) async {
        guard let session = sessions[sessionID],
              let accessToken = await session.accessToken else {
            return
        }

        if await session.userInfo == nil {
            if let userInfo = await oauthConfiguration.fetchUserInfo(token: accessToken) {
                await session.setUserInfo(userInfo)
            }
        }
    }

    // MARK: - Internal helpers

    internal func destroySession(id sessionID: UUID) async {
        // Dropped before the first suspension: a stream asked for meanwhile is refused
        // (``createStream(for:kind:resumable:)``), not opened after the streams below are
        // removed and left open.
        let session = sessions.removeValue(forKey: sessionID)
        if let session {
            let subscriptions = await session.resourceSubscriptionCount
            session.disconnection.mark()
            await session.clearResourceSubscriptions()
            await session.disconnectRequests()
            if subscriptions > 0 {
                logger.info("unsubscribe session=\(sessionID) subscriptions=0 sessions=\(sessions.count)")
            }
        }
        let streamIDs = Array(sessionStreams[sessionID] ?? [])
        for streamID in streamIDs {
            await removeStream(id: streamID)
        }

        await session?.cancelAllWaitingTasks()

        primaryGeneralStreamIDs.removeValue(forKey: sessionID)
        sessionStreams.removeValue(forKey: sessionID)
        sessionsWithUndeliverableBroadcast.remove(sessionID)
    }

    internal func updateSessionExpiry(for sessionID: UUID) async {
        guard let session = sessions[sessionID] else {
            return
        }

        let streamIDs = sessionStreams[sessionID] ?? []
        if streamIDs.isEmpty {
            let lastActivity = await session.lastActivityAt
            await session.setExpiresAt(lastActivity.addingTimeInterval(sessionRetentionInterval))
            return
        }

        let activeExists = streamIDs.contains { hub.isActive(streamID: $0) }
        if activeExists {
            await session.setExpiresAt(nil)
            return
        }

        let latestStreamExpiry = streamIDs.compactMap { hub.info(streamID: $0)?.expiresAt }.max()
        let sessionExpiry = (await session.lastActivityAt).addingTimeInterval(sessionRetentionInterval)
        await session.setExpiresAt(max(sessionExpiry, latestStreamExpiry ?? sessionExpiry))
    }

    internal func cleanupExpiredState() async {
        let now = Date()

        let expiredStreamIDs = hub.expiredStreamIDs(now: now)
        for streamID in expiredStreamIDs where streamMeta[streamID] != nil {
            await removeStream(id: streamID)
        }

        // Reclaim streams that were opened (or resumed) but whose connection
        // never bound: the hub starts its retention clock only on disconnect or
        // finish, so these have no expiry at all and would otherwise survive
        // forever — and a general one keeps holding the session's primary slot,
        // silently black-holing every routed send for that session (the
        // zombie-session incident). One retention interval is ample time for an
        // adapter to bind the connection it was handed.
        let abandonedStreamIDs = streamMeta.compactMap { streamID, _ in
            isAbandoned(streamID: streamID, now: now) ? streamID : nil
        }
        for streamID in abandonedStreamIDs where isAbandoned(streamID: streamID, now: now) {
            logger.warning("Reclaiming SSE stream \(streamID) whose connection never bound")
            await removeStream(id: streamID)
        }

        let expiredSessionIDs = sessions.compactMap { sessionID, _ in
            sessionID
        }
        for sessionID in expiredSessionIDs {
            guard let session = sessions[sessionID] else { continue }
            if let expiresAt = await session.expiresAt, expiresAt <= now {
                await destroySession(id: sessionID)
            }
        }
    }

    /// Whether a stream has been waiting for a connection for longer than one
    /// retention interval: not attached, no retention deadline running, and its
    /// attach grace window has passed. Re-evaluated right before removal, since
    /// a bind can interleave with the cleanup loop's suspension points.
    private func isAbandoned(streamID: UUID, now: Date) -> Bool {
        guard let meta = streamMeta[streamID],
              let info = hub.info(streamID: streamID),
              info.expiresAt == nil,
              !hub.attachedStreamIDs().contains(streamID) else {
            return false
        }
        return now.timeIntervalSince(meta.attachGraceStart) > retentionInterval
    }
}
#endif
