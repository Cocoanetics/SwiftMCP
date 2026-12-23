#if Server
import Foundation

extension SessionManager {
    /// Returns the current number of bound SSE connections.
    var channelCount: Int {
        get async {
            await cleanupExpiredState()
            return hub.attachedStreamIDs().count
        }
    }

    /// Returns the number of bound connections a client holds open to receive
    /// server messages: GET streams, `subscriptions/listen` streams, and
    /// `events/stream` push streams. The per-request streams that carry one
    /// POST's reply are not counted.
    var connectionCount: Int {
        get async {
            await cleanupExpiredState()
            return hub.attachedStreamIDs().filter { isConnectionStream($0) }.count
        }
    }

    /// Whether the stream is a connection a client holds open — a GET stream, a
    /// `subscriptions/listen` stream, or an `events/stream` push stream — rather
    /// than the per-request stream that carries one POST's reply and closes with it.
    func isConnectionStream(_ streamID: UUID) -> Bool {
        streamMeta[streamID]?.kind.isGeneral == true
            || listenSubscriptions[streamID] != nil
            || eventPushStreamIDs.contains(streamID)
    }

    /// Record that `streamID` carries an `events/stream` push subscription the
    /// client holds open. Noted before the response is returned, so the bind
    /// logs it as a connection. A rejection still logs the matching removal when
    /// that short response finishes, even if the TCP connection stays up.
    func noteEventPushStream(_ streamID: UUID) {
        guard streamMeta[streamID]?.kind == .request else { return }
        eventPushStreamIDs.insert(streamID)
    }

    /// Create a new SSE stream for the given session and return the AsyncStream to write to the response
    /// — `nil` once the session is no longer the one kept under its id: removed, its client disconnected.
    /// A stream opened for it then would stay open, with nothing to close it.
    ///
    /// `resumable: false` (the modern era's per-request streams) opens the hub
    /// stream without a replay buffer or priming anchor: no `id:` fields reach the
    /// wire and nothing is retained for a `Last-Event-ID` resume — modern streams
    /// must not advertise or support resumability.
    func createStream(
        for session: Session,
        kind: SSEStreamKind,
        resumable: Bool = true
    ) async -> (AsyncStream<Data>, StreamRouteResponseInfo)? {
        await cleanupExpiredState()
        guard await unexpiredSession(id: session.id) === session else { return nil }
        await session.touchActivity()
        // Checked after the last suspension, so that no removal slips in before the stream is
        // registered: `destroySession` drops the session before it suspends.
        guard sessions[session.id] === session, !session.disconnection.isMarked else {
            return nil
        }
        let sessionID = session.id

        // The hub assigns the stream id, buffers replayable data events, and emits
        // the priming event for replayable streams. MCP kind maps to its flags:
        // legacy general streams are fire-and-forget; request streams stop
        // accepting once finished; general streams keep accepting.
        let (stream, streamID) = hub.open(
            replayable: resumable && kind != .legacyGeneral,
            primed: resumable && kind != .legacyGeneral,
            rejectsSendAfterCompletion: kind == .request
        )
        streamMeta[streamID] = StreamMeta(sessionID: sessionID, kind: kind)
        sessionStreams[sessionID, default: []].insert(streamID)

        if kind.isGeneral {
            primaryGeneralStreamIDs[sessionID] = streamID
        }

        return (stream, StreamRouteResponseInfo(sessionID: sessionID, streamID: streamID))
    }

    /// Resume an existing retained stream from the specified Last-Event-ID.
    ///
    /// Refused (`sessionGone`) once `session` is no longer the one kept under its
    /// id, its client disconnected, as ``createStream(for:kind:resumable:)`` refuses
    /// a new stream: checked before the stream is taken up again, and again after
    /// the last suspension.
    func resumeStream(
        for session: Session,
        after lastEventID: String
    ) async throws -> (AsyncStream<Data>, StreamRouteResponseInfo) {
        await cleanupExpiredState()
        let sessionID = session.id

        guard let eventID = SSEEventID(lastEventID) else {
            throw StreamResumeError.malformedEventID
        }
        guard await unexpiredSession(id: sessionID) === session, !session.disconnection.isMarked else {
            throw StreamResumeError.sessionGone
        }
        guard let meta = await unexpiredStreamMeta(id: eventID.streamID) else {
            throw StreamResumeError.unknownStream
        }
        guard meta.sessionID == sessionID else {
            throw StreamResumeError.sessionMismatch
        }

        let stream: AsyncStream<Data>
        do {
            stream = try hub.resume(streamID: eventID.streamID, after: eventID)
        } catch SSEStreamResumeError.unknownStream {
            throw StreamResumeError.unknownStream
        } catch SSEStreamResumeError.resumePointUnavailable {
            throw StreamResumeError.resumePointUnavailable
        }

        // The resume cleared the hub's retention deadline while the new
        // connection has not bound yet — restart the attach grace window so the
        // abandoned-stream reclaim doesn't misfire on (or miss) this stream.
        // Taken up before the first suspension below, so that a disconnect meanwhile
        // removes it with the session's other streams, not restores it afterwards.
        streamMeta[eventID.streamID] = StreamMeta(sessionID: meta.sessionID, kind: meta.kind)

        // The hub finishes + retains a stream that was already completed; mirror
        // the session-side reconciliation the original did via markStreamDisconnected.
        let completed = hub.info(streamID: eventID.streamID)?.isCompleted == true
        if completed, meta.kind.isGeneral {
            selectPrimaryGeneralStream(for: sessionID, keepRetainedCurrent: true)
        }
        await session.touchActivity()
        if completed {
            await updateSessionExpiry(for: sessionID)
        }
        // A disconnect during those suspensions removed the stream again.
        guard sessions[sessionID] === session, !session.disconnection.isMarked else {
            throw StreamResumeError.sessionGone
        }

        return (stream, StreamRouteResponseInfo(sessionID: sessionID, streamID: eventID.streamID))
    }

    /// Register a live connection for a specific stream.
    ///
    /// `connection` is true when this bind was logged as a connection. Captured before
    /// the activity touch, which suspends: a stream can finish during that await,
    /// and the caller still has to know not to log a request-stream registration.
    func register(
        connection: any SSEConnection, sessionID: UUID, streamID: UUID
    ) async -> (token: UUID, connection: Bool)? {
        await cleanupExpiredState()
        guard let meta = await unexpiredStreamMeta(id: streamID), meta.sessionID == sessionID else {
            return nil
        }

        let sink = SSEConnectionSink(connection: connection)
        guard let connectionToken = hub.attach(sink: sink, streamID: streamID) else {
            return nil
        }

        // A connection that is already dead (or a stream whose outbound
        // continuation is gone) can never drain this stream. Keeping the sink
        // bound would park the stream in a live-looking state that no cleanup
        // reclaims and that keeps winning the primary-general slot. Detach it
        // and start the retention clock instead, so the stream stays resumable
        // and expires normally.
        guard hub.isActive(streamID: streamID) else {
            logger.warning("Rejecting SSE registration for stream \(streamID): connection not live")
            hub.markDisconnected(streamID: streamID, connectionToken: connectionToken)
            // A reconnect may have replaced an announced sink with this dead one.
            retireAnnouncedConnection(streamID, remember: false)
            if meta.kind.isGeneral {
                selectPrimaryGeneralStream(for: meta.sessionID, keepRetainedCurrent: true)
            }
            await updateSessionExpiry(for: meta.sessionID)
            return nil
        }

        if meta.kind.isGeneral {
            primaryGeneralStreamIDs[sessionID] = streamID
        }

        // Before the next suspension, so a stream that finishes immediately
        // cannot log its removal before this registration. The peer is the
        // socket's host at attach time; a reconnect overwrites it.
        noteStreamPeer(streamID, connection: connection)
        let announced = announceConnection(streamID)

        if let session = sessions[sessionID] {
            await session.touchActivity()
        }

        return (connectionToken, announced)
    }

    /// Mark a stream's current connection as closed while retaining its buffer for resume.
    func markStreamDisconnected(streamID: UUID, connectionToken: UUID?) async {
        await cleanupExpiredState()
        guard let meta = await unexpiredStreamMeta(id: streamID) else {
            return
        }
        // The hub applies the connection-token dedup guard; a stale signal is a no-op.
        guard hub.markDisconnected(streamID: streamID, connectionToken: connectionToken) else {
            return
        }
        forgetStreamPeer(streamID)

        // A listen stream is not resumable: its client leaving ends the subscription.
        // Removal is logged from `removeStream`, which drops the sink's bookkeeping.
        if listenSubscriptions[streamID] != nil {
            await endListenStream(streamID: streamID)
            return
        }

        // The socket close is this call, so the id does not have to be remembered.
        retireAnnouncedConnection(streamID, remember: false)

        // An `events/stream` push stream writing here ends with its client.
        if meta.kind == .request, let session = sessions[meta.sessionID] {
            await session.requestStreamDisconnected(streamID)
        }

        if meta.kind.isGeneral {
            selectPrimaryGeneralStream(for: meta.sessionID, keepRetainedCurrent: true)
        }

        await updateSessionExpiry(for: meta.sessionID)
    }

    /// Finish a stream after the server has emitted its terminal response.
    func finishStream(streamID: UUID) async {
        await cleanupExpiredState()
        guard let meta = await unexpiredStreamMeta(id: streamID) else {
            return
        }

        hub.finish(streamID: streamID)
        // The response has ended. The TCP connection often stays up (`keep-alive`),
        // so this is the removal the connection log has to record — not a later socket close.
        retireAnnouncedConnection(streamID, remember: true)

        if meta.kind.isGeneral {
            selectPrimaryGeneralStream(for: meta.sessionID, keepRetainedCurrent: true)
        }

        await updateSessionExpiry(for: meta.sessionID)
    }

    /// Return all active stream identifiers.
    func activeStreamIDs() async -> [UUID] {
        await cleanupExpiredState()
        return hub.activeStreamIDs()
    }

    /// Check if any stream for a session is currently active.
    func hasActiveConnection(for sessionID: UUID) async -> Bool {
        await cleanupExpiredState()
        guard await unexpiredSession(id: sessionID) != nil,
              let streamIDs = sessionStreams[sessionID] else {
            return false
        }
        return streamIDs.contains { hub.isActive(streamID: $0) }
    }

    /// Check whether the primary general stream is currently active.
    func hasActivePrimaryGeneralConnection(for sessionID: UUID) async -> Bool {
        await cleanupExpiredState()
        guard let streamID = await primaryGeneralStreamID(for: sessionID) else {
            return false
        }
        return hub.isActive(streamID: streamID)
    }

    func primaryGeneralStreamID(for sessionID: UUID) async -> UUID? {
        await cleanupExpiredState()
        while let streamID = primaryGeneralStreamIDs[sessionID] {
            if await unexpiredStreamMeta(id: streamID) != nil { return streamID }
            // Removal can select another retained general stream. Check it too.
            if primaryGeneralStreamIDs[sessionID] == streamID { return nil }
        }
        return nil
    }

    // MARK: - Internal helpers

    internal func removeStream(id streamID: UUID) async {
        if let sessionID = removeStreamState(id: streamID) {
            await updateSessionExpiry(for: sessionID)
        }
    }

    /// Remove bookkeeping without suspending, so a sweep can reconcile a batch
    /// against a single attachment snapshot before updating session deadlines.
    internal func removeStreamState(id streamID: UUID) -> UUID? {
        guard let meta = streamMeta.removeValue(forKey: streamID) else {
            return nil
        }
        forgetStreamPeer(streamID)
        listenSubscriptions.removeValue(forKey: streamID)
        eventPushStreamIDs.remove(streamID)

        // The hub finishes the continuation and force-closes a live sink.
        // Remember the id: `sink.close()` reports the socket close afterwards,
        // and that callback must not log a second removal.
        hub.remove(streamID: streamID)
        retireAnnouncedConnection(streamID, remember: true)

        if var streamIDs = sessionStreams[meta.sessionID] {
            streamIDs.remove(streamID)
            if streamIDs.isEmpty {
                sessionStreams.removeValue(forKey: meta.sessionID)
            } else {
                sessionStreams[meta.sessionID] = streamIDs
            }
        }

        if primaryGeneralStreamIDs[meta.sessionID] == streamID {
            selectPrimaryGeneralStream(for: meta.sessionID, keepRetainedCurrent: false)
        }

        return meta.sessionID
    }

    /// Pick the session's primary general stream. Synchronous — the hub is too —
    /// so this runs atomically within the actor, never interleaving with another
    /// stream mutation.
    internal func selectPrimaryGeneralStream(for sessionID: UUID, keepRetainedCurrent: Bool) {
        let currentPrimary = primaryGeneralStreamIDs[sessionID]
        let entries = (sessionStreams[sessionID] ?? [])
            .filter { streamMeta[$0]?.kind.isGeneral == true }
            .compactMap { id -> (id: UUID, info: SSEStreamInfo)? in
                guard let info = hub.info(streamID: id) else { return nil }
                return (id, info)
            }

        let activeGeneral = entries.filter { $0.info.isActive }
        if let replacement = activeGeneral.max(by: {
            ($0.info.lastConnectedAt ?? .distantPast) < ($1.info.lastConnectedAt ?? .distantPast)
        }) {
            primaryGeneralStreamIDs[sessionID] = replacement.id
            return
        }

        if keepRetainedCurrent,
           let currentPrimary,
           entries.contains(where: { $0.id == currentPrimary }) {
            primaryGeneralStreamIDs[sessionID] = currentPrimary
            return
        }

        if let retained = entries.max(by: { $0.info.lastActivityAt < $1.info.lastActivityAt }) {
            primaryGeneralStreamIDs[sessionID] = retained.id
        } else {
            primaryGeneralStreamIDs.removeValue(forKey: sessionID)
        }
    }
}
#endif
