#if Server
import Foundation

extension SessionManager {
    /// Check whether a session with the given identifier exists.
    func hasSession(id: UUID) async -> Bool {
        await cleanupExpiredState()
        return await unexpiredSession(id: id) != nil
    }

    /// Retrieve an existing session without creating a new one.
    func existingSession(id: UUID) async -> Session? {
        await cleanupExpiredState()
        guard let existing = await unexpiredSession(id: id) else {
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
        await session.setAwaitsFirstMessage(sessionsAwaitFirstMessage)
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
            guard await unexpiredSession(id: session.id) === session else { continue }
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
            guard await unexpiredSession(id: session.id) === session else { continue }
            if let stored = await session.accessToken,
               stored == token,
               (await session.accessTokenExpiry ?? Date.distantFuture) > Date() {
                return session
            }
        }
        return nil
    }

    /// Fetch and store user info for a session after token validation. If the issuer does not
    /// answer, a later request asks again (``fetchMissingUserInfo(of:oauthConfiguration:)``).
    func fetchAndStoreUserInfo(for sessionID: UUID, oauthConfiguration: OAuthConfiguration) async {
        guard let session = await unexpiredSession(id: sessionID),
              let accessToken = await session.accessToken,
              await session.userInfo == nil else {
            return
        }
        await session.beginUserInfoRequest(for: accessToken)
        await requestUserInfo(of: session, token: accessToken, oauthConfiguration: oauthConfiguration)
    }

    /// Asks again for user info that the issuer did not deliver when the token was bound, at
    /// most once a minute.
    func fetchMissingUserInfo(of session: Session, oauthConfiguration: OAuthConfiguration) async {
        guard let accessToken = await session.tokenForUserInfoRetry() else { return }
        await requestUserInfo(of: session, token: accessToken, oauthConfiguration: oauthConfiguration)
    }

    private func requestUserInfo(
        of session: Session, token: String, oauthConfiguration: OAuthConfiguration
    ) async {
        do {
            let answer = try await oauthConfiguration.requestUserInfo(token: token)
            await session.setUserInfo(answer, answeredFor: token)
        } catch {
            // No answer: the session still knows that a later request has to ask again.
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
                logger.info("unsubscribe session=\(sessionID.abbreviated) subscriptions=0 sessions=\(sessions.count)")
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

}
#endif
