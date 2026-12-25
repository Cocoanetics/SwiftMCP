#if Server
import Foundation

extension SessionManager {
    /// Broadcast an SSE message to every session, routing to each session's primary general stream.
    /// Messages for sessions whose channel is currently disconnected are buffered for replay on resume.
    func broadcastSSE(_ message: SSEMessage) async {
        await cleanupExpiredState()
        let sessionIDs = Array(sessions.keys)
        for sessionID in sessionIDs {
            _ = await routeSSEMessage(message, sessionID: sessionID, preferredStreamID: nil)
        }
    }

    /// Broadcast a log message to sessions, filtered by their ``Session/minimumLogLevel``.
    ///
    /// - Parameters:
    ///   - message: The log message to broadcast.
    ///   - onlyToSessionsThatAsked: When `true`, only sessions whose client asked for
    ///     log messages via `logging/setLevel` (``Session/hasRequestedLogging``) receive
    ///     the broadcast. Defaults to `false`, sending to all sessions.
    func broadcastLog(_ message: LogMessage, onlyToSessionsThatAsked: Bool = false) async {
        await cleanupExpiredState()
        for session in sessions.values {
            guard await unexpiredSession(id: session.id) === session else { continue }
            if onlyToSessionsThatAsked {
                guard await session.hasRequestedLogging else { continue }
            }
            await session.work { session in
                await session.sendLogNotification(message)
            }
        }
    }

    /// Broadcast a tools list-changed notification to all sessions.
    func broadcastToolsListChanged() async {
        await cleanupExpiredState()
        for session in sessions.values {
            guard await unexpiredSession(id: session.id) === session else { continue }
            await session.work { session in
                try? await session.sendToolListChanged()
            }
        }
        await deliverToListeners(method: "notifications/tools/list_changed") { $0.toolsListChanged }
    }

    /// Broadcast a resources list-changed notification to all sessions.
    func broadcastResourcesListChanged() async {
        await cleanupExpiredState()
        for session in sessions.values {
            guard await unexpiredSession(id: session.id) === session else { continue }
            await session.work { session in
                try? await session.sendResourceListChanged()
            }
        }
        await deliverToListeners(method: "notifications/resources/list_changed") { $0.resourcesListChanged }
    }

    /// Broadcast a prompts list-changed notification to all sessions.
    func broadcastPromptsListChanged() async {
        await cleanupExpiredState()
        for session in sessions.values {
            guard await unexpiredSession(id: session.id) === session else { continue }
            await session.work { session in
                try? await session.sendPromptListChanged()
            }
        }
        await deliverToListeners(method: "notifications/prompts/list_changed") { $0.promptsListChanged }
    }

    /// Send a resource-updated notification to all sessions subscribed to the given URI.
    ///
    /// Delivery failures are counted and logged (once per session per outage): a
    /// subscribed session the notification cannot reach used to drop it without
    /// a trace, leaving a healthy-looking session that never receives another
    /// push (the zombie-session incident).
    func broadcastResourceUpdated(uri: URL) async {
        await cleanupExpiredState()
        let resource = ResourceURI(uri.absoluteString)
        for session in sessions.values {
            guard await unexpiredSession(id: session.id) === session else { continue }
            guard await session.isSubscribed(to: resource) else { continue }
            let delivered = await deliverResourceUpdated(uri: uri, to: session)
            recordResourceUpdatedOutcome(delivered: delivered, sessionID: session.id, uri: resource.text)
        }
        await deliverToListeners(
            method: "notifications/resources/updated",
            params: ["uri": .string(resource.text)]
        ) { $0.resourceSubscriptions.contains(resource) }
    }

    /// Deliver through the session's own transport, reporting whether it went
    /// out. Every transport keeps its own delivery mechanism — SSE routing for
    /// ``HTTPSSETransport``, the connection write for ``TCPBonjourTransport``
    /// (which shares this manager and has no SSE streams at all) — and each
    /// throws when the client is unreachable. That throw is the delivery
    /// signal; it was previously swallowed by `try?`.
    private func deliverResourceUpdated(uri: URL, to session: Session) async -> Bool {
        // A `nil` weak transport makes `transport?.send` a silent no-op rather
        // than a throw, so it has to be checked separately.
        guard await session.transport != nil else {
            return false
        }

        do {
            try await session.work { try await $0.sendResourceUpdated(uri: uri) }
            return true
        } catch {
            return false
        }
    }

    /// Track per-session delivery of resource-updated broadcasts, logging the
    /// transitions (first drop, later recovery) rather than every occurrence.
    private func recordResourceUpdatedOutcome(delivered: Bool, sessionID: UUID, uri: String) {
        // The session can be destroyed while the delivery above is suspended.
        // `destroySession` already dropped its marker, so recording here would
        // both re-add a stale id and count a session that no longer exists.
        guard sessions[sessionID] != nil else {
            return
        }

        if delivered {
            if sessionsWithUndeliverableBroadcast.remove(sessionID) != nil {
                logger.info("resource-updated delivery recovered for session \(sessionID.abbreviated)")
            }
            return
        }

        undeliverableBroadcastCount += 1
        if sessionsWithUndeliverableBroadcast.insert(sessionID).inserted {
            let details = "resource-updated for \(uri) dropped: session \(sessionID.abbreviated) is subscribed"
                + " but is unreachable; dropping until its transport can deliver again"
            logger.warning("\(details)")
        }
    }

    /// Route an already-encoded JSON-RPC message to a specific stream.
    @discardableResult
    func sendJSONRPC(_ message: JSONRPCMessage, to streamID: UUID) async throws -> Bool {
        let data = try JSONRPCMessage.makeEncoder().encode(message)
        let text = (String(data: data, encoding: .utf8) ?? "").escapingUnicodeLineBreaksForSSE
        return await sendSSE(SSEMessage(data: text), to: streamID)
    }

    /// Route an SSE message to a preferred stream or the session's primary general stream.
    @discardableResult
    func routeSSEMessage(_ message: SSEMessage, sessionID: UUID, preferredStreamID: UUID?) async -> Bool {
        await cleanupExpiredState()

        if let preferredStreamID,
           await unexpiredStreamMeta(id: preferredStreamID)?.sessionID == sessionID {
            return await sendSSE(message, to: preferredStreamID)
        }

        guard let primaryStreamID = await primaryGeneralStreamID(for: sessionID) else {
            logger.debug("No primary general stream for session \(sessionID.abbreviated); SSE message not routed")
            return false
        }

        return await sendSSE(message, to: primaryStreamID)
    }

    @discardableResult
    func sendComment(_ comment: String, to streamID: UUID) async -> Bool {
        await sendSSE(SSEMessage(comment: comment), to: streamID)
    }

    // MARK: - Internal routing helpers

    /// Hand a message to the hub (which buffers/ids replayable data events and the
    /// completion guard), then touch the owning session's activity if it was sent.
    @discardableResult
    internal func sendSSE(_ message: SSEMessage, to streamID: UUID) async -> Bool {
        guard let meta = await unexpiredStreamMeta(id: streamID) else {
            return false
        }
        let sent = hub.send(message, to: streamID)
        if sent, let session = sessions[meta.sessionID] {
            await session.touchActivity()
        }
        return sent
    }
}
#endif
